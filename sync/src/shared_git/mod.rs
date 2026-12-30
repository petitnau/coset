//! Git and the live paper share membership, not a cursor or a working tree
//! transaction. Only the exact tips reviewed in Share Project or Git can
//! start an upload. Reopening or attaching a folder never grants consent.
mod actions;
mod checkout;
mod exchange;
mod incoming;
mod objects;
mod project;

pub(crate) use project::{ProjectShare, CHANGED as PROJECT_CHANGED};

use crate::{
    branches::{valid_id, valid_name},
    disk::{local_git::conflicts, Workspace},
    sharing::Sharing,
};
use anyhow::{ensure, Context, Result};
use exchange::ResultOfTransfer;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use tokio::{
    task::JoinHandle,
    time::{Duration, Instant},
};

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
struct Tip {
    name: String,
    oid: String,
}
type Tips = BTreeMap<String, Tip>;
fn validate(tips: &Tips) -> Result<()> {
    ensure!(
        !tips.is_empty() && tips.len() <= 512,
        "Choose up to 512 live branches."
    );
    let mut names = Vec::<&str>::new();
    let size = tips.values().next().unwrap().oid.len();
    ensure!(matches!(size, 40 | 64), "Invalid Git object size.");
    for (id, tip) in tips {
        ensure!(
            (id.is_empty() || valid_id(id))
                && valid_name(&tip.name)
                && !names.iter().any(|name| conflicts(name, &tip.name))
                && tip.oid.len() == size
                && tip
                    .oid
                    .bytes()
                    .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
                && !tip.oid.bytes().all(|c| c == b'0'),
            "Invalid shared Git branch."
        );
        names.push(&tip.name);
    }
    Ok(())
}

#[derive(Default, Clone, Serialize, Deserialize)]
struct State {
    tag: String,
    tips: Tips,
    enabled: bool,
    fresh: bool,
    // The exact approved objects are durable. An ordinary terminal commit
    // can never enter this queue by way of a folder watcher.
    queue: Tips,
    candidate: Option<String>,
    // Keep the affected live IDs until both refs and index are durable.
    // A catch-up needs only the latest tip for each of those branches.
    follow: BTreeSet<String>,
    // Local only. Offer the message again after losing a commit race, but
    // only against the exact stage reviewed by the author.
    draft: Option<Draft>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Draft {
    branch: String,
    index: String,
    message: String,
}
struct Transfer {
    generation: u64,
    uploading: bool,
    task: JoinHandle<Result<ResultOfTransfer>>,
}
impl Drop for Transfer {
    fn drop(&mut self) {
        self.task.abort();
    }
}
#[derive(Default)]
pub(crate) struct Sync {
    room: String,
    state: State,
    transfer: Option<Transfer>,
    error: String,
    review: Option<incoming::Pending>,
    retry: Option<Instant>,
    revision: u64,
}

impl Sync {
    pub(crate) fn enabled(&self) -> bool {
        self.state.enabled
    }
    fn key(room: &str) -> String {
        format!("shared_git_v1:{room}")
    }
    pub(crate) fn load(&mut self, w: &Workspace, sharing: &Sharing, fresh: bool) -> Result<()> {
        // Drop the previous publication even if reading the next room fails.
        // A reconnect must never reuse another project's consent or queue.
        *self = Self::default();
        let room = sharing.room().unwrap_or_default();
        let state = if room.is_empty() {
            State::default()
        } else {
            w.store.get::<State>(&Self::key(&room))?.unwrap_or(State {
                fresh,
                ..State::default()
            })
        };
        self.room = room;
        self.state = state;
        if fresh {
            self.persist(w, self.state.clone())?;
        }
        Ok(())
    }
    pub(crate) fn recover(w: &Workspace) -> Result<()> {
        checkout::recover(w)
    }
    fn persist(&mut self, w: &Workspace, state: State) -> Result<()> {
        ensure!(
            !self.room.is_empty(),
            "Reconnect this paper to share commits."
        );
        w.store.set(&Self::key(&self.room), &state)?;
        self.state = state;
        self.revision = self.revision.wrapping_add(1);
        Ok(())
    }
    pub(crate) fn status(&self, s: &Sharing, branch: &str) -> Value {
        if self.room.is_empty() {
            return Value::Null;
        }
        let remote = s.git_head.as_deref();
        let available = remote.is_some_and(|tag| !tag.is_empty()) || !self.state.tag.is_empty();
        let queued = !self.state.queue.is_empty();
        let enabled = self.state.enabled;
        let draft = self
            .state
            .draft
            .as_ref()
            .filter(|d| d.branch == branch && !queued && self.state.follow.is_empty());
        json!({"supported":remote.is_some(),"available":available,"enabled":enabled,
            "canShare":!s.reviewer() && remote==Some("") && self.state.tag.is_empty(),
            "busy":self.transfer.is_some(),"queued":queued,"following":!self.state.follow.is_empty(),
            "head":self.state.tips.get(branch).map(|t|t.oid.as_str()),"tag":self.state.tag,
            "revision":self.revision,"error":self.error,"review":self.review.is_some(),"draft":draft})
    }
    pub(crate) fn fail(&mut self, error: anyhow::Error) {
        self.review = error.downcast_ref::<incoming::Pending>().cloned();
        self.error = format!("{error:#}").chars().take(360).collect();
        self.retry = None;
    }
    fn resume(&mut self) {
        self.review = None;
        self.error.clear();
        self.retry = None;
    }
    fn follow(&mut self, w: &Workspace) -> Result<()> {
        let tips = self
            .state
            .tips
            .iter()
            .filter(|(id, _)| self.state.follow.contains(*id))
            .map(|(id, tip)| (id.clone(), tip.clone()))
            .collect();
        checkout::follow(w, &tips)?;
        let mut next = self.state.clone();
        if next
            .draft
            .as_ref()
            .is_some_and(|d| d.branch == w.store.branch_id())
            && next.queue.is_empty()
        {
            let index = actions::index(&w.root)?;
            if next
                .draft
                .as_ref()
                .is_some_and(|d| d.index != coset_core::digest(index.as_bytes()))
            {
                next.draft = None;
            }
        }
        next.follow.clear();
        self.persist(w, next)?;
        self.resume();
        Ok(())
    }
    // A branch switch, including one on another writer, can arrive on the
    // paper stream just after the corresponding Git pack.
    pub(crate) fn draft_arrived(&mut self) {
        if !self.state.follow.is_empty() && self.error.starts_with("Waiting for the shared draft") {
            self.resume();
        }
    }

    fn complete(
        &mut self,
        w: &Workspace,
        s: &mut Sharing,
        result: ResultOfTransfer,
        uploading: bool,
    ) -> Result<()> {
        match result {
            ResultOfTransfer::Refused(message) => {
                if uploading {
                    // This is a definitive refusal, never a lost receipt.
                    // Keep the private ref and stage. A corrected proposal
                    // can be reviewed without retrying an impossible upload.
                    let mut next = self.state.clone();
                    next.enabled = !next.tag.is_empty();
                    next.queue.clear();
                    next.candidate = None;
                    next.draft = None;
                    self.persist(w, next)?;
                }
                anyhow::bail!("{message}")
            }
            ResultOfTransfer::Changed(tag) => {
                s.git_head = Some(tag);
                return Ok(());
            }
            ResultOfTransfer::Record { tag, changes, pack } => {
                let mut next = self.state.clone();
                let confirmed = next.queue == changes;
                let collides = changes.keys().any(|id| next.queue.contains_key(id));
                if confirmed || collides {
                    if confirmed {
                        next.draft = None;
                    }
                    next.queue.clear();
                    next.candidate = None;
                }
                next.tips.extend(changes.clone());
                validate(&next.tips)?;
                ensure!(
                    next.tips.contains_key(""),
                    "Missing the original Git branch."
                );
                checkout::begin(w, &next.tips, next.fresh)?;
                objects::import(&w.root, &self.room, &changes, &pack)?;
                next.enabled = true;
                next.fresh = false;
                next.follow.extend(changes.into_keys());
                next.tag = tag.clone();
                if uploading && s.git_head.as_ref() == Some(&self.state.tag) {
                    s.git_head = Some(tag.clone());
                }
                self.persist(w, next)?;
                if s.git_head.as_deref() == Some(&tag) {
                    self.follow(w)?;
                }
            }
        }
        Ok(())
    }

    // Polling a JoinHandle never waits for a network round trip on the
    // single paper writer. A paused or detached room invalidates its job.
    pub(crate) async fn tick(&mut self, w: &Workspace, s: &mut Sharing) -> bool {
        if let Some(task) = self.transfer.as_ref() {
            if task.generation != s.generation
                || s.config.as_ref().is_none_or(|c| c.removed || c.paused)
            {
                self.transfer = None;
                return true;
            }
            if !task.task.is_finished() {
                return false;
            }
            let mut task = self.transfer.take().unwrap();
            let result = (&mut task.task).await;
            match result {
                Ok(Ok(reply)) => {
                    if let Err(e) = self.complete(w, s, reply, task.uploading) {
                        self.fail(e);
                    }
                }
                Ok(Err(e)) => {
                    let temporary = e.chain().any(|c| {
                        c.is::<std::io::Error>()
                            || c.is::<tokio_tungstenite::tungstenite::Error>()
                            || c.is::<tokio::time::error::Elapsed>()
                    });
                    if temporary {
                        self.error = "Git connection interrupted. Retrying…".into();
                        self.retry = Some(Instant::now() + Duration::from_secs(5));
                    } else {
                        self.fail(e);
                    }
                }
                Err(e) => self.fail(e.into()),
            }
            return true;
        }
        if self.room.is_empty() || (!self.state.enabled && !self.state.fresh) {
            return false;
        }
        let Some(remote) = s.git_head.as_ref() else {
            return false;
        };
        // A later commit may already contain the staged change. Fetch the
        // new tip and invalidate any open review instead of blocking forever.
        if self.review.is_some() && remote != &self.state.tag {
            self.resume();
        }
        if !self.error.is_empty() {
            if self.retry.is_none_or(|at| Instant::now() < at) {
                return false;
            }
            self.resume();
        }
        let uploading = remote == &self.state.tag;
        if uploading && !self.state.follow.is_empty() {
            if let Err(e) = self.follow(w) {
                self.fail(e);
            }
            return true;
        }
        if uploading && self.state.queue.is_empty() {
            return false;
        }
        if uploading && s.reviewer() {
            self.fail(anyhow::anyhow!("Only editors can publish Git commits."));
            return true;
        }
        let Some(access) = s.git_access() else {
            return false;
        };
        if access.0.room() != self.room {
            self.fail(anyhow::anyhow!(
                "Reopen the project to sync its Git history."
            ));
            return true;
        }
        if self.state.fresh && !self.state.enabled && w.root.join(".git").exists() {
            // The folder was empty on attachment, but someone has since
            // created a repository. Get their approval before changing it.
            let mut next = self.state.clone();
            next.fresh = false;
            if let Err(e) = self.persist(w, next) {
                self.fail(e);
            }
            return true;
        }
        let base = self.state.tag.clone();
        let prior = self.state.tips.clone();
        let cache = w.home.join(format!("Git-{}", self.room));
        let send = uploading.then(|| (w.root.clone(), prior.clone(), self.state.queue.clone()));
        let task = tokio::spawn(async move {
            let record = exchange::transfer(access, base, send, cache.clone()).await?;
            match record {
                ResultOfTransfer::Record { tag, changes, pack } if !uploading => {
                    tokio::task::spawn_blocking(move || {
                        let data = match objects::verify(&cache, &prior, &changes, &pack) {
                            Ok(data) => data,
                            Err(error) => {
                                return Ok(ResultOfTransfer::Refused(format!("{error:#}")))
                            }
                        };
                        Ok(ResultOfTransfer::Record {
                            tag,
                            changes,
                            pack: data,
                        })
                    })
                    .await
                    .context("Git verification stopped.")?
                }
                other => Ok(other),
            }
        });
        self.transfer = Some(Transfer {
            generation: s.generation,
            uploading,
            task,
        });
        true
    }
}
