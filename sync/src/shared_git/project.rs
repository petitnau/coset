//! First publication of a local folder. Snapshot only live branch mappings.
//! Packaging and counting run on the bounded history worker. The writer
//! compares the exact tips again before reserving and attaching the room.
use super::{actions, checkout, exchange, objects, State, Sync, Tips};
use crate::{disk::Workspace, store::Store};
use anyhow::{ensure, Context, Result};
use coset_core::digest;
use serde_json::{json, Value};
use std::path::PathBuf;

pub(crate) const CHANGED: &str =
    "The Git history changed. Check the updated project before sharing.";

pub(crate) struct ProjectShare {
    root: PathBuf,
    enclosing: bool,
    tips: Tips,
    pub(crate) token: String,
}

impl ProjectShare {
    pub(crate) fn snapshot(w: &Workspace, request: &Value) -> Result<Self> {
        let user = crate::directory::username(
            request["username"]
                .as_str()
                .context("Sign in before sharing.")?,
        )?;
        let root = w.root.clone();
        let mut tips = Tips::new();
        let mut enclosing = false;
        w.check_branch()?;
        if w.git_head()?.is_some() {
            if !root.join(".git").try_exists()? {
                // A paper can be one directory inside an unrelated monorepo.
                enclosing = true;
            } else if crate::disk::local_git::reference(&root, "HEAD")?.is_none() {
                checkout::check(w)?;
                ensure!(
                    objects::local(
                        &root,
                        &[
                            "for-each-ref",
                            "--count=1",
                            "--format=%(objectname)",
                            "refs/heads/"
                        ]
                    )?
                    .is_empty(),
                    "Make a first commit on the current branch before sharing."
                );
            } else {
                tips = checkout::current(w)?;
            }
        }
        // Bind the empty case too. An initial commit made while the sheet
        // is open must never silently turn a paper-only review into an upload.
        let token = digest(&serde_json::to_vec(&(
            "project-git-v1",
            user,
            w.home.as_os_str().as_encoded_bytes(),
            w.store.branch_id(),
            enclosing,
            &tips,
        ))?);
        Ok(Self {
            root,
            enclosing,
            tips,
            token,
        })
    }

    pub(crate) fn preview(&self) -> Result<Value> {
        let commits = if self.tips.is_empty() {
            0
        } else {
            // Use one traversal of the union. Two drafts can share ancestors
            // or even have identical tips. No other ref is part of the count.
            let mut ids = String::new();
            for tip in self.tips.values() {
                ids.push_str(&tip.oid);
                ids.push('\n');
            }
            let count = objects::run(
                objects::git(&self.root)?,
                &["rev-list", "--count", "--stdin"],
                Some(ids.as_bytes()),
            )?
            .parse::<u64>()?;
            ensure!(count > 0, "No readable Git commits on these branches.");
            // Check the actual compressed transfer limit before the directory
            // creates a project. No pack is saved by a canceled preview.
            let pack = objects::pack(&self.root, &Tips::new(), &self.tips)?;
            objects::check_pack(&pack)?;
            exchange::manifest(String::new(), self.tips.clone(), pack.len())?;
            count
        };
        Ok(
            json!({"token":self.token, "branches":actions::branches(&self.tips),
                  "commits":commits, "enclosing":self.enclosing}),
        )
    }

    pub(crate) fn confirmed(w: &Workspace, request: &Value) -> Result<Option<Self>> {
        // Older clients have no disclosure, so they cannot enable Git here.
        let Some(token) = request.get("gitReview") else {
            return Ok(None);
        };
        let plan = Self::snapshot(w, request)?;
        ensure!(token == &plan.token, CHANGED);
        Ok(Some(plan))
    }

    pub(crate) fn enqueue(self, db: &Store, room: &str) -> Result<()> {
        if self.tips.is_empty() {
            return Ok(());
        }
        let key = Sync::key(room);
        ensure!(
            !db.0.is_autocommit() && db.get::<State>(&key)?.is_none(),
            CHANGED
        );
        db.set(
            &key,
            &State {
                enabled: true,
                queue: self.tips,
                ..State::default()
            },
        )
    }
}
