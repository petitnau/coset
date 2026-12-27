//! Private branch reads run on the bounded history worker. A proposal is
//! prepared there too, then returned *internally* to the folder writer for
//! a final compare-and-append. Neither operation switches the active view.
use crate::store::{now_ms, Store};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{encode, paths::Policy, File};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use std::{collections::HashMap, path::Path};

pub(crate) const STALE: &str =
    "This passage changed in one of the drafts. Refresh the comparison and review it again.";

pub(crate) struct Request {
    child: String,
    selection: Option<Selection>,
}

struct Selection {
    file: String,
    token: String,
    explicit: bool,
    username: Option<String>,
}

impl Store {
    pub(crate) fn last_edit(&self, branch: &str) -> Result<i64> {
        if branch.is_empty() {
            return Ok(self.0.query_row(
                "SELECT coalesce(max(seq),0) FROM events WHERE kind=1",
                [],
                |r| r.get(0),
            )?);
        }
        Ok(self.0.query_row(
            "SELECT coalesce(max(seq),0) FROM live_edits WHERE branch=?",
            [branch],
            |r| r.get(0),
        )?)
    }
}

impl Request {
    pub fn parse(v: &Value) -> Result<Self> {
        let child = v["from"]
            .as_str()
            .filter(|s| !s.is_empty())
            .context("Choose a child of the open branch.")?
            .to_owned();
        let selection = if v["op"] == "suggestBranch" {
            Some(Selection {
                file: v["id"].as_str().context("Choose a file.")?.to_owned(),
                token: v["token"].as_str().context("Choose a passage.")?.to_owned(),
                explicit: v["explicit"] == true,
                username: v["username"].as_str().map(str::to_owned),
            })
        } else {
            None
        };
        Ok(Self { child, selection })
    }

    pub fn read(&self, path: &Path, parent: &str, policy: &Policy) -> Result<Value> {
        let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        // Pin the three reads to the same WAL snapshot. Temporary views are
        // connection-local. No scan, projection, checkout or checkpoint.
        db.execute_batch("BEGIN")?;
        let mut store = Store(db, String::new());
        let source = &self.child;
        ensure!(store.branches()?.iter().any(|b| b.id == *source && b.parent == parent),
            "Compare a direct child of the open branch. If the branch is missing, reconnect and finish syncing.");
        store.select_branch(parent)?;
        let fork = store.fork_heads(source)?;
        let mut to = store.load()?;
        store.select_branch(source)?;
        let mut from = store.load()?;
        ensure!(
            !to.missing_dependencies()
                && !from.missing_dependencies()
                && to.version_available(&fork)
                && from.version_available(&fork),
            "Some branch history is missing on this computer. Reconnect and finish syncing."
        );
        let eligible = |f: &File| f.is_text() && policy.allowed(&f.path);
        let index = |files: Vec<File>| {
            files
                .into_iter()
                .filter(eligible)
                .map(|f| (f.id.clone(), f))
                .collect::<HashMap<_, _>>()
        };
        let base = index(to.entries_at(&fork)?);
        let child = index(from.entries()?);
        let mut files = vec![];
        let mut size = 0;
        for file in to.entries()?.into_iter().filter(eligible) {
            let id = &file.id;
            if self.selection.as_ref().is_some_and(|s| s.file != *id) {
                continue;
            }
            let (Some(old), Some(new)) = (base.get(id), child.get(id)) else {
                continue;
            };
            if old.revision == new.revision || file.revision == new.revision {
                continue;
            }
            let comparison = if old.conflicted || new.conflicted || file.conflicted {
                Err(anyhow::anyhow!(
                    "Resolve the file conflict before comparing this passage."
                ))
            } else {
                to.compare_passages(&mut from, &fork, source, id)
            };
            let passages = match comparison {
                Ok(passages) => passages,
                Err(e) if self.selection.is_none() => {
                    files.push(json!({"id":id,"path":file.path,"error":e.to_string()}));
                    continue;
                }
                Err(e) => return Err(e),
            };
            if let Some(s) = &self.selection {
                let passage = passages
                    .iter()
                    .find(|p| p.token == s.token)
                    .context(STALE)?;
                let heads = to.version();
                to.set_writer(s.username.as_deref())?;
                let bytes = to.suggest_passage(passage, s.explicit, now_ms())?;
                return Ok(
                    json!({"data":encode(&bytes),"thread":passage.thread,"id":id,"parent":parent,
                    "from":source,"heads":heads,"lastEdit":store.last_edit(source)?,
                    "username":s.username,"rules":policy.rules}),
                );
            }
            if !passages.is_empty() {
                // One immutable destination snapshot for all passage previews.
                let row = json!({"id":id,"path":file.path,"text":to.text(id)?,"passages":passages});
                size += serde_json::to_vec(&row)?.len();
                ensure!(
                    size < crate::agent::LINE_LIMIT - 4096,
                    "Too much text to display in one comparison."
                );
                files.push(row);
            }
        }
        if self.selection.is_some() {
            bail!(STALE);
        }
        Ok(json!({"files":files,"seq":store.latest()?,"parent":parent,"from":source}))
    }
}
