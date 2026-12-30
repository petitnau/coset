use super::{
    checkout, incoming,
    objects::{self, local},
    Draft, Sync, Tip, Tips,
};
use crate::{
    disk::{local_git::reference, Workspace},
    sharing::Sharing,
};
use anyhow::{bail, ensure, Context, Result};
use coset_core::digest;
use serde_json::{json, Value};

const STALE: &str = "The Git history changed. Review the commits again.";
const BUSY: &str = "Wait for the shared Git update to finish.";
pub(super) fn index(root: &std::path::Path) -> Result<String> {
    local(
        root,
        &[
            "diff",
            "--cached",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--ignore-submodules=none",
            "--raw",
            "--no-abbrev",
            "-z",
            "--",
        ],
    )
}
fn review(w: &Workspace, room: &str, tag: &str) -> Result<(Tips, Value)> {
    let tips = if tag.is_empty() {
        checkout::current(w)?
    } else {
        // Share Local Commits is about the branch shown in the sidebar.
        // An unrelated branch may contain private terminal commits too.
        let id = w.store.branch_id();
        Tips::from([(id.to_owned(), checkout::linked(w, id)?)])
    };
    let token = digest(&serde_json::to_vec(&(room, tag, &tips))?);
    let branches = branches(&tips);
    Ok((tips, json!({"token":token,"branches":branches})))
}

pub(super) fn branches(tips: &Tips) -> Vec<Value> {
    tips.iter()
        .map(|(id, t)| json!({"id":id,"name":t.name,"commit":t.oid}))
        .collect()
}

fn field<'a>(v: &'a Value, name: &str) -> Result<&'a str> {
    v[name].as_str().context("Review Git again.")
}
impl Sync {
    /// Validate every parent before a pull, merge or fork changes anything.
    /// An unreviewed terminal commit on the source branch would otherwise
    /// be reachable from the automatically published merge commit.
    pub(crate) fn check_parents(&self, s: &Sharing, parents: &[(&str, &str)]) -> Result<()> {
        if !self.state.enabled {
            return Ok(());
        }
        ensure!(
            self.transfer.is_none() && self.state.queue.is_empty() && self.state.follow.is_empty(),
            BUSY
        );
        ensure!(
            s.git_head
                .as_ref()
                .is_none_or(|head| head == &self.state.tag),
            STALE
        );
        for &(id, oid) in parents {
            ensure!(
                self.state.tips.get(id).is_some_and(|t| t.oid == oid),
                "Open Git and share the local commits on this branch first."
            );
        }
        Ok(())
    }

    pub(crate) fn command(
        &mut self,
        w: &Workspace,
        s: &Sharing,
        op: &str,
        v: &Value,
    ) -> Result<Value> {
        ensure!(
            s.room().as_deref() == Some(self.room.as_str()) && !self.room.is_empty(),
            "Share the paper first."
        );
        ensure!(self.transfer.is_none(), BUSY);
        if matches!(op, "previewGitUpdate" | "applyGitUpdate") {
            let pending = self.review.as_ref().context(STALE)?;
            ensure!(
                self.state.enabled
                    && self.state.follow.contains(&pending.id)
                    && s.config.as_ref().is_some_and(|c| !c.removed)
                    && s.git_head.as_ref().is_none_or(|tag| *tag == self.state.tag),
                STALE
            );
            let tip = self.state.tips.get(&pending.id).context(STALE)?;
            let token = if op == "applyGitUpdate" {
                Some(field(v, "token")?)
            } else {
                None
            };
            let result = checkout::resolve(
                w,
                pending,
                tip,
                incoming::Review {
                    room: &self.room,
                    tag: &self.state.tag,
                    token,
                },
            )?;
            if token.is_some() || result.is_none() {
                self.resume();
            }
            // Staging may have changed outside Coset since the issue arose.
            // Only the normal follow path may proceed without a review.
            return Ok(result.unwrap_or_else(|| json!({"retry":true})));
        }
        if op == "retryGit" {
            self.resume();
            if !self.state.follow.is_empty() {
                if let Err(e) = self.follow(w) {
                    self.fail(e);
                    bail!("{}", self.error);
                }
            }
            return Ok(json!({}));
        }
        if op == "followGit" {
            ensure!(
                s.git_head.as_ref().is_some_and(|t| !t.is_empty()) && !self.state.enabled,
                STALE
            );
            w.check_branch()?;
            let mut next = self.state.clone();
            next.enabled = true;
            next.fresh = w.git_head()?.is_none();
            if !next.fresh {
                checkout::check(w)?;
            }
            self.persist(w, next)?;
            self.resume();
            return Ok(json!({}));
        }
        ensure!(
            !s.reviewer() && s.config.as_ref().is_some_and(|c| !c.removed),
            "Only editors can publish Git commits."
        );
        ensure!(
            self.state.follow.is_empty() && self.state.queue.is_empty(),
            BUSY
        );
        ensure!(
            s.git_head
                .as_ref()
                .is_none_or(|head| head == &self.state.tag),
            STALE
        );
        match op {
            "previewGitShare" | "shareGit" => {
                ensure!(
                    s.git_head.is_some() && s.git_access().is_some(),
                    "Connect to a server with shared Git first."
                );
                let (tips, plan) = review(w, &self.room, &self.state.tag)?;
                if op == "previewGitShare" {
                    // A local history rewrite can also happen after we
                    // fetched the last shared commit. Show the comparison
                    // before offering to publish an impossible update.
                    let id = w.store.branch_id();
                    if let (Some(shared), Some(here)) = (self.state.tips.get(id), tips.get(id)) {
                        if !objects::descends(&w.root, &shared.oid, &here.oid)? {
                            let mut next = self.state.clone();
                            next.follow.insert(id.to_owned());
                            let pending = incoming::Pending {
                                id: id.to_owned(),
                                name: here.name.clone(),
                                diverged: true,
                            };
                            let comparison = checkout::resolve(
                                w,
                                &pending,
                                shared,
                                incoming::Review {
                                    room: &self.room,
                                    tag: &self.state.tag,
                                    token: None,
                                },
                            )?;
                            self.persist(w, next)?;
                            if let Some(comparison) = comparison {
                                self.fail(pending.into());
                                return Ok(comparison);
                            }
                            self.resume();
                            return Ok(json!({"retry":true}));
                        }
                    }
                    return Ok(plan);
                }
                ensure!(v["token"] == plan["token"], STALE);
                let mut queue = Tips::new();
                for (id, mut tip) in tips {
                    if let Some(old) = self.state.tips.get(&id) {
                        if old.oid == tip.oid {
                            continue;
                        }
                        ensure!(
                            objects::descends(&w.root, &old.oid, &tip.oid)?,
                            "The local branch {} has diverged. Reconcile it before sharing.",
                            tip.name
                        );
                        tip.name.clone_from(&old.name);
                    }
                    queue.insert(id, tip);
                }
                ensure!(!queue.is_empty(), "These commits are already shared.");
                let mut next = self.state.clone();
                next.draft = None;
                next.queue = queue;
                next.enabled = true;
                next.fresh = false;
                self.persist(w, next)?;
                self.resume();
                Ok(json!({"queued":true}))
            }
            "commitGit" => self.commit(w, v),
            _ => bail!("Unknown shared Git action."),
        }
    }

    fn commit(&mut self, w: &Workspace, v: &Value) -> Result<Value> {
        let id = w.store.branch_id();
        let branch = checkout::check(w)?;
        let current = self
            .state
            .tips
            .get(id)
            .context("Share this branch’s Git history first.")?;
        let root = &w.root;
        ensure!(
            self.state.enabled
                && v["branch"] == branch
                && v["head"] == current.oid
                && reference(root, "HEAD")?.as_ref() == Some(&current.oid),
            STALE
        );
        let message = field(v, "message")?.trim();
        let author = field(v, "author")?.trim();
        let email = field(v, "email")?.trim();
        ensure!(
            !message.is_empty() && message.len() <= 16 * 1024,
            "Enter a commit message of up to 16 KiB."
        );
        ensure!(
            [author, email].iter().all(|s| !s.is_empty()
                && s.len() <= 512
                && !s.contains(['<', '>'])
                && !s.chars().any(char::is_control)),
            "Enter the name and email for this commit."
        );
        let approved = field(v, "index")?;
        ensure!(
            !approved.is_empty() && index(root)? == approved,
            "Staged content changed. Review the staged files again."
        );
        let tree = local(root, &["write-tree"])?;
        ensure!(
            index(root)? == approved
                && reference(root, "HEAD")?.as_ref() == Some(&current.oid)
                && checkout::check(w)? == branch,
            STALE
        );
        // Keep the candidate reachable locally until delivery. Do not move
        // HEAD before the relay has decided which writer committed first.
        let mut git = objects::git(root)?;
        git.env("GIT_AUTHOR_NAME", author)
            .env("GIT_COMMITTER_NAME", author)
            .env("GIT_AUTHOR_EMAIL", email)
            .env("GIT_COMMITTER_EMAIL", email);
        let oid = objects::run(
            git,
            &["commit-tree", &tree, "-p", &current.oid, "-F", "-"],
            Some(format!("{message}\n").as_bytes()),
        )?;
        let mut next = self.state.clone();
        next.queue.insert(
            id.into(),
            Tip {
                name: current.name.clone(),
                oid: oid.clone(),
            },
        );
        super::validate(&next.queue)?;
        next.candidate = Some(oid.clone());
        next.draft = Some(Draft {
            branch: id.into(),
            index: digest(approved.as_bytes()),
            message: message.into(),
        });
        local(
            root,
            &[
                "update-ref",
                "--no-deref",
                &format!("refs/coset/{}/pending", self.room),
                &oid,
            ],
        )?;
        self.persist(w, next)?;
        self.resume();
        Ok(json!({"queued":true,"commit":oid}))
    }

    /// After an approved pull, a real Git merge or a live fork, publish
    /// only the explicitly moved branch. Never sweep up other local refs.
    pub(crate) fn advanced(
        &mut self,
        w: &Workspace,
        s: &Sharing,
        id: &str,
        parent: &str,
        oid: &str,
    ) -> Result<()> {
        if !self.state.enabled || self.state.tag.is_empty() || s.reviewer() {
            return Ok(());
        }
        let mut next = self.state.clone();
        let before = next.tips.get(id);
        if before.is_some_and(|tip| tip.oid == oid) {
            return Ok(());
        }
        let original = before.or_else(|| next.tips.get(parent)).context(STALE)?;
        if before.is_none() {
            ensure!(
                original.oid == oid,
                "Share the local commits before sharing this new Git branch."
            );
        } else {
            ensure!(
                original.oid == parent && objects::descends(&w.root, parent, oid)?,
                STALE
            );
        }
        self.check_parents(s, &[])?;
        let mut after = checkout::linked(w, id)?;
        ensure!(after.oid == oid, STALE);
        if let Some(old) = before {
            after.name.clone_from(&old.name);
        }
        next.queue.insert(id.to_owned(), after);
        self.persist(w, next)?;
        self.resume();
        Ok(())
    }
}
