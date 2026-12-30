use crate::store::{Store, PRESENCE};
use crate::wire::{endpoint, websocket_config, Control, Hello, Member, Receipt};
use anyhow::{anyhow, bail, ensure, Context, Result};
use coset_core::records::{RecordKey, ASSET, BRANCH_REVIEW, CHANGE, REVIEW};
use coset_core::{digest, encode};
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;
use std::path::PathBuf;
use std::time::Duration;
use tokio::sync::{broadcast, mpsc, oneshot};
use tokio::time::{interval, sleep, timeout, Instant};
use tokio_tungstenite::{
    connect_async_with_config,
    tungstenite::{Bytes, Message},
};

#[derive(Clone, Debug)]
pub enum Signal {
    Changed,
    Presence(Vec<u8>),
}
pub enum Input {
    AccessRemoved,
    Role(bool),
    GitHead(Option<String>),
    Received {
        kind: u8,
        body: Vec<u8>,
        epoch: String,
        review: Option<String>,
        ack: oneshot::Sender<Result<bool>>,
    },
    Presence(Vec<u8>),
    Status {
        online: bool,
        synced: bool,
        note: String,
    },
}
pub struct Event {
    pub generation: u64,
    pub slot: usize,
    pub input: Input,
}
pub struct Link {
    pub key: RecordKey,
    pub member: Member,
    pub home: PathBuf,
    pub slot: usize,
    pub generation: u64,
    pub input: mpsc::Sender<Event>,
    pub signal: broadcast::Sender<Signal>,
}

#[derive(Default, Serialize, Deserialize)]
struct Progress {
    epoch: String,
    read: i64,
    sent: i64,
    #[serde(default)]
    last_upload: Option<i64>,
}

fn progress_key(room: &str) -> String {
    format!(
        "link:{}",
        digest(format!("{}-{room}", endpoint()).as_bytes())
    )
}

/// Count locally authored changes and assets, including those still in flight.
/// A durable local write is not a receipt from the remote server.
pub(crate) fn uploads(db: &Store, room: &str) -> Result<(i64, Option<i64>)> {
    let state: Progress = db.get(&progress_key(room))?.unwrap_or_default();
    let count = db.0.query_row(
        "SELECT count(*) FROM (SELECT 1 FROM events WHERE source IS NULL AND seq>? LIMIT 1001)",
        [state.sent],
        |row| row.get::<_, i64>(0),
    )?;
    Ok((count, state.last_upload))
}

impl Link {
    async fn emit(&self, input: Input) -> Result<()> {
        self.input
            .send(Event {
                generation: self.generation,
                slot: self.slot,
                input,
            })
            .await
            .map_err(|_| anyhow!("Service stopped"))
    }
    async fn status(&self, online: bool, synced: bool, note: &str) -> Result<()> {
        self.emit(Input::Status {
            online,
            synced,
            note: note.to_string(),
        })
        .await
    }
    pub async fn run(self) {
        let mut wait = 1;
        loop {
            let at = Instant::now();
            let reason = match self.attempt().await {
                Ok(()) => "Disconnected".to_string(),
                Err(e) if e.is::<Removed>() => {
                    let _ = self.emit(Input::AccessRemoved).await;
                    break;
                }
                Err(e) => format!("{e:#}"),
            };
            if self.status(false, false, &reason).await.is_err() {
                break;
            }
            if at.elapsed() > Duration::from_secs(8) {
                wait = 1;
            }
            sleep(Duration::from_secs(wait)).await;
            wait = (wait * 2).min(16);
        }
    }
    async fn attempt(&self) -> Result<()> {
        let mut outgoing = self.signal.subscribe();
        let db = Store::open(&self.home)?;
        let room = self.key.room();
        let index = progress_key(&room);
        let mut state: Progress = db.get(&index)?.unwrap_or_default();
        let (mut ws, _) = timeout(
            Duration::from_secs(12),
            connect_async_with_config(&endpoint(), Some(websocket_config()), true),
        )
        .await
        .context("Connection timed out")??;
        // Old helpers persisted the download cursor without the mapping.
        // Re-read that prefix once. Incoming records deduplicate against the
        // existing local journal, including edits this computer uploaded earlier.
        let same_epoch = db.get::<String>("shared_epoch")?.as_ref() == Some(&state.epoch);
        let cached = if same_epoch { db.shared_through()? } else { 0 };
        let hello = Hello {
            version: 2,
            timeline: true,
            reviews: true,
            shared_git: true,
            room,
            epoch: state.epoch.clone(),
            after: cached,
            member: self.member.clone(),
        };
        ws.send(Message::Text(serde_json::to_string(&hello)?.into()))
            .await?;
        let initial = timeout(Duration::from_secs(12), ws.next())
            .await?
            .context("Relay closed")??;
        let (epoch, through, timeline, reviewer, git) =
            match serde_json::from_str::<Control>(initial.to_text()?)? {
                Control::Welcome {
                    epoch,
                    through,
                    timeline,
                    reviewer,
                    git,
                } => (epoch, through, timeline, reviewer, git),
                Control::Error { message } => bail!("{message}"),
                Control::AccessRemoved => return Err(Removed.into()),
                _ => bail!("Bad relay handshake"),
            };
        ensure!(
            epoch.len() <= 128 && !epoch.is_empty() && through >= 0,
            "Invalid relay epoch"
        );
        self.emit(Input::Role(reviewer)).await?;
        self.emit(Input::GitHead(git)).await?;
        if state.epoch != epoch || cached > through || !same_epoch {
            let tx = db.write_transaction()?;
            if state.epoch != epoch || state.read > through || cached > through {
                state.sent = 0;
                state.last_upload = None;
            }
            state.read = 0;
            state.epoch = epoch.clone();
            db.reset_order(&epoch)?;
            db.set(&index, &state)?;
            tx.commit()?;
        } else {
            // A 0.4 client may have been used on this folder since our last
            // connection. Its newer download cursor isn't an indexed position.
            if state.read > through {
                state.sent = 0;
                state.last_upload = None;
            }
            state.read = cached;
            db.set(&index, &state)?;
        }
        let mut ticker = interval(Duration::from_secs(8));
        let mut last = Instant::now();
        let mut dirty = true;
        // Pipeline short edits over high-latency links. Only acknowledge
        // contiguous receipts and leave a single large asset in flight.
        let mut waiting = VecDeque::<(String, i64, usize)>::new();
        let mut pending_bytes = 0;
        let mut synced = false;
        self.status(true, false, "Catching up").await?;
        loop {
            while dirty && waiting.len() < 24 && pending_bytes < 262_144 && state.read >= through {
                let sent = waiting.back().map(|(_, seq, _)| *seq).unwrap_or(state.sent);
                if let Some(record) = if reviewer {
                    db.next_review(sent)?
                } else {
                    db.next(sent, &epoch)?
                } {
                    if synced {
                        self.status(true, false, "Sending edits").await?;
                        synced = false;
                    }
                    let kind = if reviewer {
                        if record.kind == CHANGE {
                            REVIEW
                        } else {
                            BRANCH_REVIEW
                        }
                    } else {
                        record.kind
                    };
                    let packet = self.key.seal(kind, &record.bytes)?;
                    pending_bytes += packet.len();
                    waiting.push_back((encode(&packet[1..33]), record.seq, packet.len()));
                    timeout(
                        Duration::from_secs(35),
                        ws.send(Message::Binary(packet.into())),
                    )
                    .await??;
                } else {
                    dirty = false;
                }
            }
            if waiting.is_empty() && !dirty && !synced {
                self.status(true, true, "Up to date").await?;
                synced = true;
            }
            tokio::select! {
                _=ticker.tick()=>{
                    ensure!(last.elapsed()<Duration::from_secs(40),"Relay timed out");
                    ws.send(Message::Ping(Bytes::new())).await?;
                    dirty=true;
                }
                next=outgoing.recv()=>match next{
                    Ok(Signal::Changed)|Err(broadcast::error::RecvError::Lagged(_))=>{dirty=true;},
                    Ok(Signal::Presence(data))=>{
                        ws.send(Message::Binary(self.key.seal(PRESENCE,&data)?.into())).await?;
                    }
                    Err(broadcast::error::RecvError::Closed)=>return Ok(()),
                },
                msg=ws.next()=>{
                    last=Instant::now();
                    match msg.transpose()?{
                        None|Some(Message::Close(_))=>return Ok(()),
                        Some(Message::Ping(_))=>ws.flush().await?,
                        Some(Message::Pong(_))=>{},
                        Some(Message::Binary(frame))=>{
                            ensure!(frame.len()>=8,"Incomplete relay message");
                            let seq=i64::from_be_bytes(frame[..8].try_into()?);
                            if seq==0 {
                                let end=9+*frame.get(8).context("Missing username")? as usize;
                                ensure!(end<=frame.len()&&end<=33,"Invalid username");
                                let user=std::str::from_utf8(&frame[9..end])?;
                                ensure!(crate::directory::username(user)?==user,"Invalid username");
                                let (kind,body)=self.key.open(&frame[end..])?;
                                ensure!(kind==PRESENCE,"Invalid presence");
                                if let Ok(serde_json::Value::Object(mut v))=serde_json::from_slice(&body) {
                                    v.insert("name".to_owned(),serde_json::Value::String(user.to_owned()));
                                    self.emit(Input::Presence(serde_json::to_vec(&v)?)).await?;
                                }
                            }else{
                                let (receipt,packet) = if timeline {
                                    Receipt::read(&frame[8..])?
                                } else { (None,&frame[8..]) };
                                let (wire_kind,body)=self.key.open(packet)?;
                                let (kind,review) = match wire_kind {
                                    REVIEW=>(CHANGE,Some(receipt.as_ref().map(|r|r.uploaded_by.clone()).unwrap_or_default())),
                                    BRANCH_REVIEW=>(ASSET,Some(receipt.as_ref().map(|r|r.uploaded_by.clone()).unwrap_or_default())),
                                    _=>(wire_kind,None)
                                };
                                let hash = digest(&body);
                                ensure!(kind!=PRESENCE&&seq>state.read,"Out of sequence");
                                let (tx,rx)=oneshot::channel();
                                self.emit(Input::Received{kind,body,review,epoch:epoch.clone(),ack:tx}).await?;
                                let accepted=rx.await??;
                                // A crash between journal append and mapping is safe.
                                // Never advance the cursor without a durable mapping.
                                let tx = db.write_transaction()?;
                                if accepted {
                                    db.map_receipt(seq,kind,&hash,receipt.as_ref())?;
                                } else {
                                    db.0.execute("INSERT OR REPLACE INTO ignored_reviews VALUES(?)",[seq])?;
                                }
                                state.read=seq;
                                db.set(&index,&state)?;
                                tx.commit()?;
                            }
                        }
                        Some(Message::Text(t))=>match serde_json::from_str::<Control>(&t)?{
                            Control::GitHead{tag}=>self.emit(Input::GitHead(Some(tag))).await?,
                            Control::Ack{tag}=>{
                                let(expected,seq,len)=waiting.pop_front().context("Unexpected receipt")?;
                                pending_bytes-=len;
                                ensure!(tag==expected,"Invalid receipt");
                                state.sent=seq;
                                state.last_upload=Some(crate::store::now_ms());
                                db.set(&index,&state)?;
                            }
                            Control::Error{message}=>bail!("{message}"),
                            Control::AccessRemoved=>return Err(Removed.into()),
                            _=>bail!("Unexpected control"),
                        }
                        _=>bail!("Unsupported packet"),
                    }
                }
            }
        }
    }
}

#[derive(Debug)]
struct Removed;
impl std::fmt::Display for Removed {
    fn fmt(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
        f.write_str("Access removed")
    }
}
impl std::error::Error for Removed {}

#[cfg(test)]
mod tests {
    #[test]
    #[allow(deprecated)] // Mirror the builder used by tokio-tungstenite 0.28.
    fn wss_has_a_tls_provider() {
        // The WebSocket crate leaves provider choice to the application.
        // This panics if Cargo features no longer select exactly one provider.
        let _ = rustls::ClientConfig::builder();
    }
}
