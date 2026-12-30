//! Central service. The directory owns account and membership state.
//! Only authenticated members can send or receive project records.
//! The relay handles encrypted documents and keeps cursor traffic ephemeral.
use crate::directory;
use crate::store::PRESENCE;
use crate::wire::{websocket_config, Control, Hello, Receipt};
use anyhow::{anyhow, bail, ensure, Context, Result};
use coset_core::records::{BRANCH_REVIEW, REVIEW};
use coset_core::{encode, records::validate_packet};
use futures_util::{SinkExt, StreamExt};
use rusqlite::{params, Connection, OptionalExtension};
use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::sync::{
    atomic::{AtomicU64, Ordering},
    Arc, Mutex,
};
use std::time::Duration;
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::broadcast;
use tokio::time::{interval, timeout, Instant};
use tokio_tungstenite::{
    accept_async_with_config,
    tungstenite::{Bytes, Message},
};
mod git;

#[derive(Clone)]
enum Notice {
    Dirty,
    Git {
        room: String,
    },
    Live {
        origin: String,
        room: String,
        bytes: Bytes,
    },
}
type Frame = (i64, Vec<u8>, Option<Receipt>);

#[derive(Clone)]
pub struct Relay {
    db: Arc<Mutex<Connection>>,
    events: broadcast::Sender<Notice>,
    project_limit: Arc<AtomicU64>,
    last_refusal: Arc<AtomicU64>,
    last_pressure: Arc<AtomicU64>,
}
impl Relay {
    pub fn open(path: &Path) -> Result<Self> {
        let c = Connection::open(path)?;
        c.busy_timeout(Duration::from_secs(8))?;
        c.execute_batch("PRAGMA trusted_schema=OFF;
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS rooms(room TEXT PRIMARY KEY,epoch TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS frames(seq INTEGER PRIMARY KEY,room TEXT NOT NULL,tag BLOB NOT NULL,data BLOB NOT NULL,UNIQUE(room,tag));
            CREATE INDEX IF NOT EXISTS byroom ON frames(room,seq);")?;
        directory::initialize(&c)?;
        git::initialize(&c)?;
        // Rebuild on startup as an older relay can have written new
        // records while this version was offline. The backup format has
        // no triggers or executable schema objects.
        c.execute_batch(
            "BEGIN IMMEDIATE;
            INSERT INTO project_usage
                SELECT p.room,coalesce(sum(length(f.data)),0),count(f.seq) FROM projects p
                LEFT JOIN frames f USING(room) GROUP BY p.room
                ON CONFLICT(room) DO UPDATE SET bytes=excluded.bytes, entries=excluded.entries;
            UPDATE project_usage SET bytes=bytes+coalesce(
                (SELECT sum(length(data)) FROM git_history WHERE git_history.room=project_usage.room),0);
            COMMIT;",
        )?;
        Ok(Self {
            db: Arc::new(Mutex::new(c)),
            project_limit: Arc::new(AtomicU64::new(512 * 1024 * 1024)),
            last_refusal: Arc::default(),
            last_pressure: Arc::default(),
            events: broadcast::channel(256).0,
        })
    }
    /// Bound persistent data and keep the WAL small between checkpoints.
    /// SQLite returns SQLITE_FULL instead of acknowledging a dropped edit.
    pub fn limit_mib(&self, size: u32) -> Result<()> {
        ensure!(size >= 1, "Storage budget must be positive");
        let db = self.db.lock().unwrap();
        let page_size: i64 = db.query_row("PRAGMA page_size", [], |row| row.get(0))?;
        let limit = (size as i64 * 1024 * 1024) / page_size;
        let actual: i64 = db.query_row(&format!("PRAGMA max_page_count={limit}"), [], |row| {
            row.get(0)
        })?;
        ensure!(
            actual == limit,
            "Current relay database is larger than its budget"
        );
        db.execute_batch("PRAGMA wal_autocheckpoint=512; PRAGMA journal_size_limit=8388608;")?;
        Ok(())
    }
    pub fn limit_project_mib(&self, size: u32) -> Result<()> {
        ensure!(size > 0, "Project budget must be positive");
        self.project_limit
            .store(u64::from(size) * 1024 * 1024, Ordering::Relaxed);
        Ok(())
    }
    fn check(&self, h: &Hello) -> Result<()> {
        ensure!(
            h.version == 2 && h.after >= 0,
            "Open this project from the latest Coset project list."
        );
        let db = self.db.lock().unwrap();
        ensure!(
            directory::permitted(&db, &h.room, &h.member)?,
            "This account no longer has access to the project."
        );
        ensure!(
            h.reviews || !directory::needs_review_client(&db, &h.room)?,
            "Update Coset to open this project with reviewers."
        );
        Ok(())
    }
    fn join(&self, h: &Hello) -> Result<(String, i64)> {
        self.check(h)?;
        let db = self.db.lock().unwrap();
        if let Some(device) = &h.member.device {
            directory::touch(&db, &h.member.username, device)?;
        }
        let epoch = db.query_row("SELECT epoch FROM rooms WHERE room=?", [&h.room], |r| {
            r.get(0)
        })?;
        let latest = db.query_row(
            "SELECT coalesce(max(seq),0) FROM frames WHERE room=?",
            [&h.room],
            |r| r.get(0),
        )?;
        Ok((epoch, latest))
    }
    fn store(&self, h: &Hello, packet: &[u8]) -> Result<()> {
        ensure!(packet.len() >= 33, "Incomplete record.");
        let room = h.room.as_str();
        let mut db = self.db.lock().unwrap();
        let tx = db.transaction()?;
        ensure!(
            directory::permitted(&tx, room, &h.member)?,
            "Project access has ended."
        );
        ensure!(
            h.reviews || !directory::needs_review_client(&tx, room)?,
            "Update Coset to open this project with reviewers."
        );
        ensure!(
            !directory::reviewer(&tx, room, &h.member.username)?
                || matches!(packet.first(), Some(&REVIEW | &BRANCH_REVIEW)),
            "Reviewers can only suggest changes and comment."
        );
        if matches!(packet.first(), Some(&REVIEW | &BRANCH_REVIEW)) {
            ensure!(
                h.reviews && directory::needs_review_client(&tx, room)?,
                "This project does not use review records."
            );
        }
        let changed = tx.execute(
            "INSERT OR IGNORE INTO frames(room,tag,data) VALUES(?,?,?)",
            params![room, &packet[1..33], packet],
        )?;
        if changed > 0 {
            directory::record_receipt(&tx, &h.member.username)?;
            let bytes: u64 = tx.query_row(
                "SELECT bytes FROM project_usage WHERE room=?",
                [room],
                |r| r.get(0),
            )?;
            if bytes > self.project_limit.load(Ordering::Relaxed) {
                self.refused();
                bail!("Project storage is full. New edits remain on this computer.");
            }
            tx.execute(
                "UPDATE projects SET updated=unixepoch() WHERE room=?",
                [room],
            )?;
        }
        tx.commit()?;
        if changed > 0 {
            let _ = self.events.send(Notice::Dirty);
        }
        Ok(())
    }
    fn next(&self, h: &Hello, after: i64) -> Result<Option<Frame>> {
        let db = self.db.lock().unwrap();
        ensure!(
            directory::permitted(&db, &h.room, &h.member)?,
            "Project access has ended."
        );
        ensure!(
            h.reviews || !directory::needs_review_client(&db, &h.room)?,
            "Update Coset to open this project with reviewers."
        );
        Ok(db
            .query_row(
                "SELECT f.seq,f.data,i.received,i.uploader FROM frames f LEFT JOIN frame_info i ON i.seq=f.seq
                 WHERE f.room=? AND f.seq>? ORDER BY f.seq LIMIT 1",
                params![h.room, after],
                |r| {
                    let receipt = match r.get::<_,Option<i64>>(2)? {
                        Some(received) => Some(Receipt { received, uploaded_by:r.get(3)? }),
                        None => None,
                    };
                    Ok((r.get(0)?,r.get(1)?,receipt))
                },
            )
            .optional()?)
    }
    fn directory(&self, request: &Value) -> Value {
        let result = directory::handle(&mut self.db.lock().unwrap(), request);
        match result {
            Ok(data) => {
                if matches!(
                    request["op"].as_str(),
                    Some(
                        "remove"
                            | "passwordFinish"
                            | "signOut"
                            | "enableDevices"
                            | "removeDevice"
                            | "enrollDevice"
                            | "accept"
                            | "leave"
                            | "acceptOwnership"
                            | "deleteProject"
                    )
                ) {
                    let _ = self.events.send(Notice::Dirty);
                }
                json!({"ok":true,"result":data})
            }
            Err(error) => {
                let reason = if error.is::<rusqlite::Error>() {
                    self.refused();
                    "The server could not save this request. Try again.".to_string()
                } else {
                    error.to_string()
                };
                json!({"ok":false,"error":reason,"accessRemoved":reason.starts_with("Access removed.") || reason.starts_with("Account suspended.")})
            }
        }
    }
    fn rejection(&self, h: &Hello, message: String) -> Control {
        if directory::removed(&self.db.lock().unwrap(), &h.member).unwrap_or(false) {
            Control::AccessRemoved
        } else {
            Control::Error { message }
        }
    }

    pub async fn run(self, listener: TcpListener) -> Result<()> {
        self.run_with_health(listener, None).await
    }

    fn refused(&self) {
        self.last_refusal.store(unix_time(), Ordering::Relaxed);
    }

    // Public probes disclose only one bit. Exercise both directory and
    // history tables on the same connection the actual client uses.
    fn ready(&self) -> bool {
        self.db.lock().is_ok_and(|db| {
            db.query_row(
                "SELECT (SELECT 1 FROM accounts LIMIT 1),
                   (SELECT 1 FROM projects LIMIT 1),(SELECT 1 FROM frames LIMIT 1)",
                [],
                |_| Ok(()),
            )
            .is_ok()
        })
    }

    fn report(&self, path: &Path, sessions: usize) -> Result<()> {
        let dest = path.parent().context("Missing health directory")?;
        let (bytes, limit, largest): (u64, u64, u64) = {
            let db = self
                .db
                .lock()
                .map_err(|_| anyhow!("Unavailable relay store"))?;
            let page: u64 = db.query_row("PRAGMA page_size", [], |r| r.get(0))?;
            let pages: u64 = db.query_row("PRAGMA page_count", [], |r| r.get(0))?;
            let capacity: u64 = db.query_row("PRAGMA max_page_count", [], |r| r.get(0))?;
            let largest: u64 = db.query_row(
                "SELECT coalesce(max(bytes),0) FROM project_usage",
                [],
                |r| r.get(0),
            )?;
            (page * pages, capacity * page, largest)
        };
        let report = json!({
            "format":1, "checked":unix_time(), "connections":sessions,
            "databaseBytes":bytes, "databaseLimit":limit, "largestProjectBytes":largest,
            "projectLimit":self.project_limit.load(Ordering::Relaxed),
            "lastRefusal":self.last_refusal.load(Ordering::Relaxed),
            "lastConnectionLimit":self.last_pressure.load(Ordering::Relaxed)
        });
        let mut next = tempfile::NamedTempFile::new_in(dest)?;
        serde_json::to_writer(&mut next, &report)?;
        next.persist(path)?;
        Ok(())
    }

    pub async fn run_with_health(
        self,
        listener: TcpListener,
        health: Option<PathBuf>,
    ) -> Result<()> {
        // Only local operators can request aggregate telemetry. No request
        // details, document IDs, addresses, tokens or identities go to logs.
        if let Some(path) = &health {
            self.report(path, 0)?;
        }
        let mut reports = interval(Duration::from_secs(30));
        reports.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        // Bound total sessions, including short-lived directory requests.
        let mut clients = tokio::task::JoinSet::new();
        // The operator can suspend an account from a separate process.
        // data_version changes only for commits by another connection.
        let mut external = interval(Duration::from_secs(1));
        let mut last_version = 0i64;
        let mut expiry = interval(Duration::from_secs(60));
        loop {
            tokio::select! {
                _=expiry.tick()=>{
                    match directory::expire_sessions(&self.db.lock().unwrap()) {
                        Ok(true) => { let _ = self.events.send(Notice::Dirty); }
                        Ok(false) => {}
                        Err(_) => self.refused(),
                    }
                }
                _=external.tick()=>{
                    if let Ok(value)=self.db.lock().unwrap().query_row("PRAGMA data_version",[],|row|row.get::<_,i64>(0)) {
                        if value!=last_version {
                            last_version=value;
                            let _=self.events.send(Notice::Dirty);
                        }
                    }
                }
                _=reports.tick(), if health.is_some()=>{
                    if self.report(health.as_ref().unwrap(),clients.len()).is_err() {
                        eprintln!("Coset could not refresh its private health report.");
                    }
                }
                accept=listener.accept()=>{
                    let (socket,_)=accept?;
                    if clients.len()>=64{self.last_pressure.store(unix_time(),Ordering::Relaxed);continue}
                    let relay=self.clone();
                    clients.spawn(async move{let _=relay.serve(socket).await;});
                }
                _=clients.join_next(), if !clients.is_empty()=>{}
            }
        }
    }
    async fn serve(&self, socket: TcpStream) -> Result<()> {
        socket.set_nodelay(true)?;
        let mut ws = timeout(
            Duration::from_secs(10),
            accept_async_with_config(
                socket,
                Some(
                    websocket_config()
                        .max_frame_size(Some(65536))
                        .max_message_size(Some(65536)),
                ),
            ),
        )
        .await??;
        let msg = timeout(Duration::from_secs(10), ws.next())
            .await?
            .context("No handshake")??;
        ensure!(
            msg.is_text() && msg.len() <= 65536,
            "Expected a small request"
        );
        let request: Value = serde_json::from_str(msg.to_text()?)?;
        if request == json!({"type":"health","version":1}) {
            let reply = json!({"ready":self.ready()});
            timeout(
                Duration::from_secs(3),
                ws.send(Message::Text(reply.to_string().into())),
            )
            .await??;
            let _ = timeout(Duration::from_secs(3), ws.close(None)).await;
            return Ok(());
        }
        if request["type"] == "directory" {
            let response = self.directory(&request);
            timeout(
                Duration::from_secs(10),
                ws.send(Message::Text(response.to_string().into())),
            )
            .await??;
            let _ = timeout(Duration::from_secs(3), ws.close(None)).await;
            return Ok(());
        }
        if request["type"] == "git-v1" {
            return self.git_session(ws, serde_json::from_value(request)?).await;
        }
        let Ok(h) = serde_json::from_value::<Hello>(request) else {
            ws.send(control(Control::Error {
                message:
                    "Open the project from Coset’s project list. A registered account is required."
                        .into(),
            })?)
            .await?;
            return Ok(());
        };
        let mut events = self.events.subscribe();
        let (epoch, through) = match self.join(&h) {
            Ok(ok) => ok,
            Err(e) => {
                ws.send(control(self.rejection(&h, e.to_string()))?).await?;
                return Err(e);
            }
        };
        // Clients wait for Welcome before sending any project bytes. Increase
        // the frame budget only after the account and room have been checked.
        let mut ws = tokio_tungstenite::WebSocketStream::from_raw_socket(
            ws.into_inner(),
            tokio_tungstenite::tungstenite::protocol::Role::Server,
            Some(websocket_config()),
        )
        .await;
        let mut seq = if epoch == h.epoch && h.after <= through {
            h.after
        } else {
            0
        };
        let reviewer = directory::reviewer(&self.db.lock().unwrap(), &h.room, &h.member.username)?;
        let mut git = h.shared_git.then(|| self.git_tag(&h.room)).transpose()?;
        ws.send(control(Control::Welcome {
            reviewer,
            epoch,
            through,
            timeline: h.timeline,
            git: git.clone(),
        })?)
        .await?;
        let origin = coset_core::uid();
        let mut pending = true;
        let mut heart = interval(Duration::from_secs(12));
        let mut last = Instant::now();
        loop {
            tokio::select! {
                _=heart.tick()=>{
                    if let Err(error)=self.check(&h){
                        ws.send(control(self.rejection(&h,error.to_string()))?).await?;
                        return Ok(());
                    }
                    if let Some(device)=&h.member.device {
                        directory::touch(&self.db.lock().unwrap(),&h.member.username,device)?;
                    }
                    ensure!(last.elapsed()<Duration::from_secs(50),"Connection expired");
                    ws.send(Message::Ping(Bytes::new())).await?;
                    pending=true;
                }
                event=events.recv()=>{
                    if let Err(error)=self.check(&h){
                        ws.send(control(self.rejection(&h,error.to_string()))?).await?;
                        return Ok(());
                    }
                    if h.shared_git && (matches!(&event,Ok(Notice::Git{room}) if room==&h.room) || event.is_err()) {
                        let tag=self.git_tag(&h.room)?;
                        if git.as_ref()!=Some(&tag) {
                            ws.send(control(Control::GitHead{tag:tag.clone()})?).await?;
                            git=Some(tag);
                        }
                    }
                    match event{
                        Ok(Notice::Git{..})=>{},
                        Ok(Notice::Live{origin:peer,room,bytes})=>{
                            if peer!=origin&&room==h.room{ws.send(Message::Binary(bytes)).await?}
                        }
                        _=>pending=true,
                    }
                }
                _=std::future::ready(()), if pending=>{
                    let frame=match self.next(&h,seq) {
                        Ok(frame)=>frame,
                        Err(e)=>{ws.send(control(self.rejection(&h,"Project access has ended.".into()))?).await?; return Err(e);}
                    };
                    if let Some((next,data,receipt))=frame{
                        let mut out=Vec::with_capacity(data.len()+41);
                        out.extend_from_slice(&next.to_be_bytes());
                        if h.timeline { Receipt::write(receipt.as_ref(), &mut out); }
                        out.extend_from_slice(&data);
                        timeout(Duration::from_secs(35),ws.send(Message::Binary(out.into()))).await??;
                        seq=next;
                    }else{pending=false}
                }
                msg=ws.next()=>{
                    last=Instant::now();
                    match msg.transpose()?{
                        None|Some(Message::Close(_))=>return Ok(()),
                        Some(Message::Ping(_))=>ws.flush().await?,
                        Some(Message::Pong(_))=>{},
                        Some(Message::Binary(bytes))=>{
                            if let Err(error)=self.check(&h){
                                ws.send(control(self.rejection(&h,error.to_string()))?).await?;
                                return Ok(());
                            }
                            validate_packet(&bytes)?;
                            if bytes[0]==PRESENCE {
                                // Stamp the authenticated identity outside the private cursor payload.
                                let mut out=vec![0;8];
                                out.push(h.member.username.len() as u8);
                                out.extend_from_slice(h.member.username.as_bytes());
                                out.extend_from_slice(&bytes);
                                let _=self.events.send(Notice::Live{origin:origin.clone(),room:h.room.clone(),bytes:out.into()});
                            }else{
                                if let Err(e)=self.store(&h,&bytes){
                                    let reason=if e.is::<rusqlite::Error>() {self.refused();"Relay storage unavailable. Your changes remain saved locally.".into()} else {e.to_string()};
                                    ws.send(control(self.rejection(&h,reason))?).await?;
                                    return Err(e);
                                }
                                ws.send(control(Control::Ack{tag:encode(&bytes[1..33])})?).await?;
                            }
                        }
                        _=>bail!("Expected encrypted record"),
                    }
                }
            }
        }
    }
}
fn unix_time() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

/// A bounded, read-only WebSocket trip through the normal relay path.
pub async fn probe(url: &str) -> Result<()> {
    timeout(Duration::from_secs(8), async {
        let config = websocket_config()
            .max_frame_size(Some(4096))
            .max_message_size(Some(4096));
        let (mut socket, _) =
            tokio_tungstenite::connect_async_with_config(url, Some(config), true).await?;
        socket
            .send(Message::Text(
                json!({"type":"health","version":1}).to_string().into(),
            ))
            .await?;
        let reply = socket.next().await.context("Missing health response")??;
        ensure!(
            reply.is_text()
                && serde_json::from_str::<Value>(reply.to_text()?)? == json!({"ready":true}),
            "Coset relay unavailable"
        );
        Ok(())
    })
    .await
    .context("Coset relay did not respond")?
}

pub fn control(value: Control) -> Result<Message> {
    Ok(Message::Text(
        serde_json::to_string(&value)
            .map_err(|e| anyhow!(e))?
            .into(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn health_checks_the_live_store_without_personal_data() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("health.json");
        let relay = Relay::open(&dir.path().join("health.sqlite"))?;
        relay.limit_mib(16)?;
        relay.limit_project_mib(3)?;
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let url = format!("ws://{}/sync", listener.local_addr()?);
        let task = tokio::spawn(relay.clone().run_with_health(listener, Some(path.clone())));
        probe(&url).await?;
        let read = || -> Result<Value> { Ok(serde_json::from_slice(&std::fs::read(&path)?)?) };
        let report = read()?;
        assert_eq!(report["databaseLimit"], 16 * 1024 * 1024);
        assert_eq!(report["projectLimit"], 3 * 1024 * 1024);
        assert_eq!(report["lastRefusal"], 0);
        assert!(report.as_object().unwrap().values().all(Value::is_u64));
        relay.refused();
        relay.report(&path, 1)?;
        assert!(read()?["lastRefusal"].as_u64().unwrap() > 0);
        relay
            .db
            .lock()
            .unwrap()
            .execute("ALTER TABLE accounts RENAME TO offline", [])?;
        assert!(probe(&url).await.is_err());
        task.abort();
        Ok(())
    }

    pub(super) fn fixture(relay: &Relay) -> Result<Hello> {
        use crate::wire::Member;
        let room = "a".repeat(64);
        let ticket = encode(&[3; 32]);
        let hash = coset_core::digest(format!("folder:{room}:ada:{ticket}").as_bytes());
        let db = relay.db.lock().unwrap();
        db.execute("INSERT INTO accounts VALUES('ada','test','test',0)", [])?;
        db.execute("INSERT INTO rooms VALUES(?,'epoch')", [&room])?;
        db.execute("INSERT INTO projects VALUES(?,'Sample','ada',0,0)", [&room])?;
        db.execute(
            "INSERT INTO members VALUES(?,'ada','opaque',?,0)",
            params![room, hash],
        )?;
        Ok(Hello {
            version: 2,
            timeline: true,
            reviews: true,
            shared_git: true,
            room,
            epoch: String::new(),
            after: 0,
            member: Member {
                username: "ada".into(),
                ticket,
                device: None,
            },
        })
    }
    #[test]
    fn old_rooms_are_preserved_but_cannot_be_joined_or_claimed() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let path = temp.path().join("relay.sqlite");
        let old = Connection::open(&path)?;
        old.execute_batch("CREATE TABLE rooms(room TEXT PRIMARY KEY,epoch TEXT NOT NULL);
            CREATE TABLE frames(seq INTEGER PRIMARY KEY,room TEXT NOT NULL,tag BLOB NOT NULL,data BLOB NOT NULL,UNIQUE(room,tag));")?;
        let legacy = "b".repeat(64);
        old.execute("INSERT INTO rooms VALUES(?,'original')", [&legacy])?;
        old.execute(
            "INSERT INTO frames(room,tag,data) VALUES(?,x'AA',x'ABCD')",
            [&legacy],
        )?;
        drop(old);
        let relay = Relay::open(&path)?;
        let mut h = fixture(&relay)?;
        assert!(relay.join(&h).is_ok());
        h.version = 1;
        assert!(relay.join(&h).is_err());
        h.version = 2;
        h.room = legacy.clone();
        assert!(relay.join(&h).is_err());
        assert!(relay.next(&h, 0).is_err());
        assert!(relay.store(&h, &[2; 128]).is_err());
        let db = relay.db.lock().unwrap();
        assert_eq!(
            db.query_row(
                "SELECT hex(data) FROM frames WHERE room=?",
                [&legacy],
                |r| r.get::<_, String>(0)
            )?,
            "ABCD"
        );
        assert_eq!(
            db.query_row(
                "SELECT count(*) FROM members WHERE room=?",
                [&legacy],
                |r| r.get::<_, u32>(0)
            )?,
            0
        );
        Ok(())
    }
    #[test]
    fn replay_by_a_different_member_preserves_first_receipt() -> Result<()> {
        let relay = Relay::open(Path::new(":memory:"))?;
        let mut h = fixture(&relay)?;
        let packet = [1; 128];
        relay.store(&h, &packet)?;
        let (seq, _, first) = relay.next(&h, 0)?.unwrap();
        let first = first.unwrap();
        assert_eq!(first.uploaded_by, "ada");
        assert!(first.received > 0);
        h.member.username = "bruno".into();
        let hash =
            coset_core::digest(format!("folder:{}:bruno:{}", h.room, h.member.ticket).as_bytes());
        {
            let db = relay.db.lock().unwrap();
            db.execute(
                "INSERT INTO accounts VALUES('bruno','bruno-hash','bruno-public-key',0)",
                [],
            )?;
            db.execute(
                "INSERT INTO members VALUES(?,'bruno','opaque',?,0)",
                params![h.room, hash],
            )?;
        }
        relay.store(&h, &packet)?;
        let (again, _, receipt) = relay.next(&h, 0)?.unwrap();
        let receipt = receipt.unwrap();
        assert_eq!(again, seq);
        assert_eq!(receipt.received, first.received);
        assert_eq!(receipt.uploaded_by, "ada");
        assert!(relay.next(&h, seq)?.is_none());
        Ok(())
    }
    #[test]
    fn membership_is_checked_on_every_read_and_write() -> Result<()> {
        let relay = Relay::open(Path::new(":memory:"))?;
        let mut h = fixture(&relay)?;
        assert!(relay.join(&h).is_ok());
        relay.store(&h, &[1; 128])?;
        assert!(relay.next(&h, 0)?.is_some());
        h.member.username = "eve".into();
        assert!(relay.join(&h).is_err());
        h.member.username = "ada".into();
        relay
            .db
            .lock()
            .unwrap()
            .execute("DELETE FROM members", [])?;
        assert!(relay.join(&h).is_err());
        assert!(relay.next(&h, 0).is_err());
        assert!(relay.store(&h, &[2; 128]).is_err());
        Ok(())
    }
    #[test]
    fn reviewer_records_require_room_support_and_recheck_permissions() -> Result<()> {
        let relay = Relay::open(Path::new(":memory:"))?;
        let mut h = fixture(&relay)?;
        h.reviews = false;
        relay.join(&h)?;
        relay.store(&h, &[1; 128])?;
        assert!(relay.store(&h, &[REVIEW; 128]).is_err());
        {
            let db = relay.db.lock().unwrap();
            db.execute("INSERT INTO review_rooms VALUES(?)", [&h.room])?;
            db.execute(
                "INSERT INTO member_options(room,username,reviewer) VALUES(?,'ada',1)",
                [&h.room],
            )?;
        }
        assert!(relay.join(&h).is_err());
        assert!(relay.next(&h, 0).is_err());
        assert!(relay.store(&h, &[1; 128]).is_err());
        h.reviews = true;
        relay.join(&h)?;
        assert!(relay.store(&h, &[1; 128]).is_err());
        assert!(relay.store(&h, &[2; 128]).is_err());
        relay.store(&h, &[REVIEW; 128])?;
        relay.store(&h, &[BRANCH_REVIEW; 128])?;
        assert_eq!(relay.next(&h, 1)?.unwrap().1[0], REVIEW);
        assert_eq!(relay.next(&h, 2)?.unwrap().1[0], BRANCH_REVIEW);
        Ok(())
    }

    #[test]
    fn project_limit_rolls_back_receipts_and_preserves_upload_barrier() -> Result<()> {
        let tmp = tempfile::tempdir()?;
        let file = tmp.path().join("relay.sqlite");
        let relay = Relay::open(&file)?;
        relay.limit_project_mib(1)?;
        let h = fixture(&relay)?;
        relay
            .db
            .lock()
            .unwrap()
            .execute("INSERT INTO initial_upload VALUES(?,2)", [&h.room])?;
        let packet = vec![1; 650_000];
        relay.store(&h, &packet)?;
        relay.store(&h, &packet)?;
        assert!(relay.store(&h, &vec![2; 600_000]).is_err());
        let inspect = |relay: &Relay| -> Result<(i64, i64, i64, i64)> {
            let db = relay.db.lock().unwrap();
            Ok(db.query_row("SELECT bytes,entries,(SELECT count(*) FROM frame_info),(SELECT count(*) FROM initial_upload) FROM project_usage WHERE room=?",
                [&h.room],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?,r.get(3)?)))?)
        };
        assert_eq!(inspect(&relay)?, (650_000, 1, 1, 1));
        drop(relay);
        let relay = Relay::open(&file)?;
        assert_eq!(inspect(&relay)?, (650_000, 1, 1, 1));
        relay.store(&h, &[2; 200])?;
        assert_eq!(inspect(&relay)?, (650_200, 2, 2, 0));
        Ok(())
    }
    #[test]
    fn database_limit_preserves_prior_records() -> Result<()> {
        let folder = tempfile::tempdir()?;
        let relay = Relay::open(&folder.path().join("relay.sqlite"))?;
        relay.limit_mib(1)?;
        let member = fixture(&relay)?;
        let first = vec![1_u8; 1024];
        relay.store(&member, &first)?;
        assert!(relay.store(&member, &vec![2_u8; 1_050_000]).is_err());
        assert_eq!(relay.next(&member, 0)?.unwrap().1, first);
        assert!(relay.next(&member, 1)?.is_none());
        Ok(())
    }
}
