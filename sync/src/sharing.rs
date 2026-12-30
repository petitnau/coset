//! Each attachment has a single route, fixed in the client binary.
//! There is no host field in project state or in editor commands.
use crate::disk::Workspace;
use crate::net::{Event, Link, Signal};
use crate::shared_git::{ProjectShare, PROJECT_CHANGED};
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
    #[serde(default, skip_serializing_if = "Option::is_none")]
    git_review: Option<String>,
}
#[derive(Clone, Serialize, Deserialize)]
pub struct Settings {
    key: RecordKey,
    member: Member,
    // Password sign-ins grant this process a ticket. Never persist one in
    // the project database, including on pause, a role change or shutdown.
    #[serde(default)]
    password_session: bool,
    pub paused: bool,
    #[serde(default)]
    reviewer: bool,
    // Older builds require this field. Never restore their always-on setting.
    #[serde(default)]
    background: bool,
    #[serde(default)]
    pub removed: bool,
}
impl Settings {
    fn save(&self, db: &Store) -> Result<()> {
        if self.password_session {
            let mut local = self.clone();
            local.member.ticket.clear();
            db.set(STATE, &local)
        } else {
            db.set(STATE, self)
        }
    }
    fn needs_sign_in(&self) -> bool {
        self.password_session && self.member.ticket.is_empty()
    }
    fn forget_session(&mut self) {
        if self.password_session {
            self.member.ticket.clear();
        }
    }
}

pub struct Sharing {
    pub config: Option<Settings>,
    pub(crate) git_head: Option<String>,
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
    pub(crate) fn git_access(&self) -> Option<(RecordKey, Member)> {
        let current = self.config.as_ref()?;
        if current.removed
            || current.paused
            || current.needs_sign_in()
            || !self
                .links
                .first()
                .is_some_and(|link| link["online"] == true)
        {
            return None;
        }
        Some((current.key.clone(), current.member.clone()))
    }

    pub(crate) fn room(&self) -> Option<String> {
        self.config.as_ref().map(|settings| settings.key.room())
    }
    pub fn reviewer(&self) -> bool {
        self.config.as_ref().is_some_and(|s| s.reviewer)
    }
    pub fn set_role(&mut self, db: &Store, reviewer: bool) -> Result<()> {
        if let Some(c) = &mut self.config {
            if c.reviewer != reviewer {
                c.reviewer = reviewer;
                c.save(db)?;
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
            git_head: None,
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
                "passwordSession":c.password_session,"signInRequired":c.needs_sign_in(),
                "paused":c.paused})
            }
        }
    }
    pub fn access_removed(&mut self, db: &Store) -> Result<()> {
        self.links.clear();
        if let Some(settings) = &mut self.config {
            settings.removed = true;
            settings.forget_session();
            settings.save(db)?;
        }
        Ok(())
    }
    pub async fn restore(&mut self, db: &Store, home: &Path) -> Result<()> {
        // Old peer settings can never reconnect. Keep original history intact.
        self.config = db.get(STATE)?;
        if let Some(c) = &mut self.config {
            c.forget_session();
            if c.background {
                c.background = false;
                c.save(db)?;
            }
        }
        if let Some(c) = &self.config {
            db.enable_branches(&c.key)?;
        }
        self.start(home).await;
        Ok(())
    }
    pub async fn idle(&mut self) {
        self.suspend().await;
        if let Some(c) = &mut self.config {
            c.forget_session();
        }
    }
    async fn suspend(&mut self) {
        self.git_head = None;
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
        if c.paused || c.removed || c.needs_sign_in() {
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
    pub fn prepare(&self, folder: &Workspace, v: &Value) -> Result<Value> {
        ensure!(self.config.is_none(), "This project is already shared.");
        let db = &folder.store;
        let user = crate::directory::username(
            v["username"]
                .as_str()
                .context("Activate an account first.")?,
        )?;
        let name = crate::directory::project_name(v)?.to_owned();
        let count: i64 =
            db.0.query_row("SELECT count(*) FROM events", [], |row| row.get(0))?;
        ensure!(count > 0, "Create a file before sharing this project.");
        let git_review = ProjectShare::confirmed(folder, v)?.map(|review| review.token);
        let pending = if let Some(mut p) = db.get::<Pending>(PREPARING)? {
            ensure!(p.user == user, "Finish sharing with the original account.");
            p.git_review = git_review;
            p
        } else {
            Pending {
                key: RecordKey::fresh(),
                user,
                name,
                count,
                git_review,
            }
        };
        db.set(PREPARING, &pending)?;
        let mut seed = json!({"key":coset_core::encode(&pending.key.key),"room":pending.key.room(),"name":pending.name,
            "events":pending.count,"through":db.latest()?});
        if let Some(review) = pending.git_review {
            seed["gitReview"] = json!(review);
        }
        Ok(seed)
    }
    pub async fn configure(&mut self, folder: &Workspace, v: &Value) -> Result<Value> {
        let db = &folder.store;
        let home = &folder.home;
        let mut git = None;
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
                let password_session = v["passwordSession"] == true;
                ensure!(
                    !password_session || device.is_some(),
                    "Missing computer ID."
                );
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
                    let same = !c.removed
                        && c.member.device == device
                        && c.member.ticket == ticket
                        && c.password_session == password_session;
                    let renew = c.needs_sign_in() && password_session;
                    if renew {
                        // Only the same account, unsealing the same room, may
                        // reconnect. Do not send an older installation's edits
                        // silently, even after a successful password reset.
                        let pending = crate::net::uploads(db, &key.room())?.0;
                        ensure!(
                            !c.removed && (c.member.device == device || pending == 0)
                                || (v["confirmReconnect"].as_str() == c.member.device.as_deref()
                                    && v["confirmThrough"] == db.latest()?),
                            "Review this folder’s local changes before reconnecting it."
                        );
                    }
                    ensure!((migration && !password_session) || same || renew,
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
                    ensure!(
                        p.git_review.as_deref() == v["gitReview"].as_str(),
                        PROJECT_CHANGED
                    );
                    git = ProjectShare::confirmed(folder, v)?;
                    ensure!(
                        git.is_none() || v["reviewer"] != true,
                        "Only editors can share Git history."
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
                    password_session,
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
                let key = &next.as_ref().context("Missing new project.")?.key;
                db.prepare_room(key)?;
                if let Some(plan) = git {
                    plan.enqueue(db, &key.room())?;
                }
                db.delete(PREPARING)?;
            }
            match &next {
                Some(c) => c.save(db)?,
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
