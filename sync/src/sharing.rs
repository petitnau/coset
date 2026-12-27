//! Each attachment has a single route, fixed in the client binary.
//! There is no host field in project state or in editor commands.
use crate::net::{Event, Link, Signal};
use crate::store::Store;
use crate::wire::Member;
use anyhow::{bail, ensure, Context, Result};
use coset_core::{decode, records::RecordKey};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::path::Path;
use tokio::sync::{broadcast, mpsc};
use tokio::task::JoinHandle;

const STATE: &str = "coset_account_v2";
const PREPARING: &str = "pending_publication";
#[derive(Serialize, Deserialize)]
struct Pending {
    key: RecordKey,
    user: String,
    name: String,
    count: i64,
}
#[derive(Clone, Serialize, Deserialize)]
pub struct Settings {
    key: RecordKey,
    member: Member,
    pub paused: bool,
    #[serde(default)]
    reviewer: bool,
    // Older builds require this field. Never restore their always-on setting.
    #[serde(default)]
    background: bool,
    #[serde(default)]
    pub removed: bool,
}
pub struct Sharing {
    pub config: Option<Settings>,
    pub signal: broadcast::Sender<Signal>,
    pub generation: u64,
    pub links: Vec<Value>,
    task: Option<JoinHandle<()>>,
    sender: mpsc::Sender<Event>,
}
impl Drop for Sharing {
    fn drop(&mut self) {
        if let Some(task) = self.task.take() {
            task.abort();
        }
    }
}
impl Sharing {
    pub fn reviewer(&self) -> bool {
        self.config.as_ref().is_some_and(|s| s.reviewer)
    }
    pub fn set_role(&mut self, db: &Store, reviewer: bool) -> Result<()> {
        if let Some(c) = &mut self.config {
            if c.reviewer != reviewer {
                c.reviewer = reviewer;
                db.set(STATE, c)?;
            }
        }
        Ok(())
    }
    pub fn username(&self) -> Option<&str> {
        self.config
            .as_ref()
            .map(|settings| settings.member.username.as_str())
    }

    pub fn new(sender: mpsc::Sender<Event>) -> Self {
        Self {
            config: None,
            signal: broadcast::channel(128).0,
            generation: 0,
            links: vec![],
            task: None,
            sender,
        }
    }
    pub fn summary(&self, db: &Store) -> Value {
        match &self.config {
            None => {
                json!({"mode":"local","links":[],"online":false,"paused":false})
            }
            Some(c) => {
                let room = c.key.room();
                let progress = crate::net::uploads(db, &room).ok();
                let pending = progress.map(|(count, _)| count);
                json!({"mode":"project","room":room,"username":c.member.username,"links":self.links,
                "reviewer":c.reviewer,"pending":pending, "lastUpload":progress.and_then(|(_,last)| last),
                "historyThrough":db.shared_through().ok(),
                "online":self.links.first().is_some_and(|l|l["online"]==true),
                "synced":pending==Some(0) && self.links.first().is_some_and(|l|l["synced"]==true),
                "device":c.member.device,"removed":c.removed,
                "paused":c.paused})
            }
        }
    }
    pub fn access_removed(&mut self, db: &Store) -> Result<()> {
        self.links.clear();
        if let Some(settings) = &mut self.config {
            settings.removed = true;
            db.set(STATE, settings)?;
        }
        Ok(())
    }
    pub async fn restore(&mut self, db: &Store, home: &Path) -> Result<()> {
        // Old peer settings can never reconnect. Keep original history intact.
        self.config = db.get(STATE)?;
        if let Some(c) = &mut self.config {
            if c.background {
                c.background = false;
                db.set(STATE, c)?;
            }
        }
        if let Some(c) = &self.config {
            db.enable_branches(&c.key)?;
        }
        self.start(home).await;
        Ok(())
    }
    pub async fn suspend(&mut self) {
        self.generation += 1;
        self.links.clear();
        if let Some(task) = self.task.take() {
            task.abort();
            let _ = task.await;
        }
    }
    pub async fn start(&mut self, home: &Path) {
        self.suspend().await;
        let Some(c) = &self.config else { return };
        if c.paused || c.removed {
            return;
        }
        let link = Link {
            key: c.key.clone(),
            member: c.member.clone(),
            home: home.to_owned(),
            slot: 0,
            input: self.sender.clone(),
            signal: self.signal.clone(),
            generation: self.generation,
        };
        self.links
            .push(json!({"online":false,"synced":false,"note":"Connecting"}));
        self.task = Some(tokio::spawn(link.run()));
    }
    /// Retry after a lost directory reply with the same room and ticket.
    /// The raw key never leaves the local editor/helper connection.
    pub fn prepare(&self, db: &Store, v: &Value) -> Result<Value> {
        ensure!(self.config.is_none(), "This project is already shared.");
        let user = crate::directory::username(
            v["username"]
                .as_str()
                .context("Activate an account first.")?,
        )?;
        let name = crate::directory::project_name(v)?.to_owned();
        let count: i64 =
            db.0.query_row("SELECT count(*) FROM events", [], |row| row.get(0))?;
        ensure!(count > 0, "Create a file before sharing this project.");
        let pending = if let Some(p) = db.get::<Pending>(PREPARING)? {
            ensure!(p.user == user, "Finish sharing with the original account.");
            p
        } else {
            let p = Pending {
                key: RecordKey::fresh(),
                user,
                name,
                count,
            };
            db.set(PREPARING, &p)?;
            p
        };
        Ok(
            json!({"key":coset_core::encode(&pending.key.key),"room":pending.key.room(),"name":pending.name,
            "events":pending.count,"through":db.latest()?}),
        )
    }
    pub async fn configure(&mut self, db: &Store, home: &Path, v: &Value) -> Result<Value> {
        let op = v["op"].as_str().context("Expected a sync operation")?;
        let mut next = self.config.clone();
        match op {
            "attach" | "publish" => {
                ensure!(
                    v.get("url").is_none()
                        && v.get("address").is_none()
                        && v.get("nearby").is_none(),
                    "The server is fixed."
                );
                let key = RecordKey::parse(v["key"].as_str().context("Missing project key")?)?;
                ensure!(v["room"] == key.room(), "Wrong project key.");
                let username = crate::directory::username(
                    v["username"].as_str().context("Missing username")?,
                )?;
                let ticket = v["ticket"]
                    .as_str()
                    .context("Missing project access")?
                    .to_owned();
                ensure!(decode(&ticket)?.len() == 32, "Invalid project access.");
                let device = v
                    .get("device")
                    .map(|d| {
                        d.as_str()
                            .filter(|s| s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit()))
                            .map(str::to_owned)
                            .context("Invalid computer ID.")
                    })
                    .transpose()?;
                if let Some(c) = &next {
                    ensure!(
                        c.key.room() == key.room() && c.member.username == username,
                        "Another project already uses this folder."
                    );
                    // Re-enrollment must never drain an old outbox. Only
                    // the explicit first migration may rebind a legacy
                    // folder, after proving its prior grant on this computer.
                    let migration = c.member.device.is_none()
                        && device.is_some()
                        && v["previousTicket"] == c.member.ticket;
                    ensure!(migration || (!c.removed && c.member.device==device && c.member.ticket==ticket),
                        "This folder belongs to a previous installation. Open a new folder and review any private changes separately.");
                } else if op == "publish" {
                    let p = db
                        .get::<Pending>(PREPARING)?
                        .context("Start sharing from the local project.")?;
                    ensure!(
                        p.user == username
                            && p.key.room() == key.room()
                            && v["through"] == db.latest()?,
                        "The paper changed. Confirm sharing again."
                    );
                } else {
                    ensure!(
                        db.latest()? == 0,
                        "Choose a new, empty folder for this project."
                    );
                }
                if op != "publish" || next.is_some() {
                    db.enable_branches(&key)?;
                }
                next = Some(Settings {
                    key,
                    member: Member {
                        username,
                        ticket,
                        device,
                    },
                    removed: false,
                    reviewer: v["reviewer"].as_bool().unwrap_or_else(|| self.reviewer()),
                    paused: next.as_ref().is_some_and(|c| c.paused),
                    background: false,
                });
            }
            "pause" | "resume" => {
                ensure!(
                    !next.as_ref().is_some_and(|c| c.removed),
                    "Access removed. This folder remains private."
                );
                next.as_mut().context("No connected project")?.paused = op == "pause"
            }
            "disconnect" => {
                if let Some(room) = v.get("room") {
                    ensure!(
                        next.as_ref().is_some_and(|s| *room == s.key.room()),
                        "This folder is connected to a different project."
                    );
                }
                next = None
            }
            _ => bail!("Unknown sync operation"),
        }
        if op == "disconnect" {
            self.suspend().await;
        }
        let result = (|| -> Result<()> {
            let tx = db.write_transaction()?;
            if op == "publish" && self.config.is_none() {
                db.prepare_room(&next.as_ref().context("Missing new project.")?.key)?;
                db.delete(PREPARING)?;
            }
            match &next {
                Some(c) => db.set(STATE, c)?,
                None => db.delete(STATE)?,
            }
            tx.commit()?;
            Ok(())
        })();
        if let Err(e) = result {
            if op == "disconnect" {
                self.start(home).await;
            }
            return Err(e);
        }
        self.config = next;
        self.start(home).await;
        Ok(self.summary(db))
    }
}
