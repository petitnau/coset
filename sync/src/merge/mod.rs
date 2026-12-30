//! Prepare on the read-only history worker, then check both tips again on
//! the sole folder writer. Until that last step nothing is applied to either
//! live branch, the checkout, the Git index, or the branch references.
mod git;
mod plan;
pub(crate) mod text;

use crate::{disk::Workspace, store::Store};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{
    digest, encode,
    merge::{Lineage, Link},
    paths::Policy,
    Replica, Version,
};
use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

pub(crate) const STALE: &str =
    "A branch changed during review. Refresh to see the latest edits before merging.";

pub(crate) struct Request {
    root: PathBuf,
    from: String,
    to: String,
    apply: Option<Value>,
}

fn load(store: &mut Store, id: &str, history: &mut Lineage) -> Result<Replica> {
    store.select_branch(id)?;
    let mut doc = store.load()?;
    history.include(&mut doc)?;
    Ok(doc)
}

struct Versions {
    source: Version,
    destination: Version,
    base: Version,
    plan: plan::Plan,
    record: bool,
    doc: Replica,
}

impl Versions {
    fn new(store: &mut Store, from: &str, to: &str, policy: &Policy) -> Result<Self> {
        let mut history = Lineage::default();
        let mut a = load(store, to, &mut history)?;
        let mut b = load(store, from, &mut history)?;
        let source = b.version();
        let destination = a.version();
        let mut others = BTreeMap::new();
        // An intermediate branch can contain the most recent common parent.
        // Load it only when that history isn't already present in either tip.
        while let Some(id) = history.missing_sources().into_iter().next() {
            ensure!(
                id != to && id != from && !others.contains_key(&id),
                "A previous merge is still downloading. Try again after sync."
            );
            let doc = load(store, &id, &mut history)?;
            others.insert(id, doc);
        }
        let base = history.common(&source, &destination)?;
        let old = if a.version_available(&base) {
            plan::read(&mut a, Some(&base))?
        } else if b.version_available(&base) {
            plan::read(&mut b, Some(&base))?
        } else {
            let Some(doc) = others
                .values_mut()
                .find_map(|doc| doc.version_available(&base).then_some(doc))
            else {
                bail!("These branches have multiple independent merge bases. Review them separately before merging.");
            };
            plan::read(doc, Some(&base))?
        };
        let current = plan::read(&mut a, None)?;
        let incoming = plan::read(&mut b, None)?;
        let record = old != incoming;
        let plan = plan::Plan::build(old, current, incoming, policy)?;
        Ok(Self {
            source,
            destination,
            base,
            plan,
            record,
            doc: a,
        })
    }
}

impl Request {
    pub fn parse(folder: &Workspace, v: &Value) -> Result<Self> {
        if v["op"] == "revertMerge" {
            let active = folder.store.branch_id().to_owned();
            return Ok(Self {
                root: folder.root.clone(),
                from: active.clone(),
                to: active,
                apply: Some(v.clone()),
            });
        }
        let from = v["from"].as_str().context("Choose a source branch.")?;
        let to = v["to"].as_str().context("Choose a destination branch.")?;
        ensure!(
            from != to && [from, to].contains(&folder.store.branch_id()),
            "Choose another branch to merge with the current one."
        );
        Ok(Self {
            root: folder.root.clone(),
            from: from.to_owned(),
            to: to.to_owned(),
            apply: (v["op"] != "previewMerge").then(|| v.clone()),
        })
    }

    pub fn read(&self, path: &Path, active: &str, policy: &Policy) -> Result<Value> {
        let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        db.execute_batch("BEGIN")?;
        let mut store = Store(db, String::new());
        if let Some(request) = &self.apply {
            if request["op"] == "mergeGitAsset" {
                return git::Review::open(
                    &self.root, &store, active, &self.from, &self.to, policy,
                )?
                .context("Git is no longer available.")?
                .asset(request);
            }
            if request["op"] == "revertMerge" {
                store.select_branch(active)?;
                let mut doc = store.load()?;
                let version: Version = serde_json::from_value(request["version"].clone())?;
                let prior: Version = serde_json::from_value(request["prior"].clone())?;
                ensure!(
                    doc.version() == version && !doc.missing_dependencies(),
                    "The paper changed after this merge. Review individual files instead."
                );
                let current = plan::read(&mut doc, None)?;
                let previous = plan::read(&mut doc, Some(&prior))?;
                let changes = plan::Plan::build(current.clone(), current, previous, policy)?
                    .resolve(plan::Choices::default())?;
                for hash in changes
                    .values()
                    .flatten()
                    .filter_map(|file| file.blob.as_ref())
                {
                    verified_asset(&store, hash)?;
                }
                let bytes = doc.revert_merge(&version, &prior, &changes)?;
                doc.receive(&bytes)?;
                Workspace::validate_document(&doc)?;
                let last = store.last_edit(active)?;
                return Ok(
                    json!({"from":active,"to":active,"active":active,"rules":policy.rules,
                    "username":request["username"],"a":last,"b":last,"data":encode(&bytes)}),
                );
            }
        }
        let branches = store.branches()?;
        let source = branches
            .iter()
            .find(|b| b.id == self.from)
            .context("The source branch isn't available.")?;
        let target = branches
            .iter()
            .find(|b| b.id == self.to)
            .context("The destination branch isn't available.")?;
        let mut v = Versions::new(&mut store, &source.id, &target.id, policy)?;
        let token = digest(&serde_json::to_vec(&(
            &self.from,
            &self.to,
            &v.source,
            &v.destination,
            &v.base,
            &policy.rules,
            &v.plan,
        ))?);
        let seq = store.latest()?;
        let git = || git::Review::open(&self.root, &store, active, &self.from, &self.to, policy);
        let Some(apply) = &self.apply else {
            let local = match git() {
                Ok(Some(review)) => review.describe()?,
                Ok(None) => Value::Null,
                Err(error) => json!({"mode":"unavailable","reason":format!("{error:#}")}),
            };
            let result = json!({"from":source,"to":target,"token":token,"seq":seq,
                "live":v.plan,"record":v.record,"git":local});
            ensure!(
                serde_json::to_vec(&result)?.len() < crate::agent::LINE_LIMIT - 4096,
                "The source files are too large to review in one merge."
            );
            return Ok(result);
        };
        ensure!(apply["token"].as_str() == Some(token.as_str()), STALE);
        let changes = v.plan.resolve(
            serde_json::from_value(apply["resolutions"].clone())
                .context("Missing live resolutions.")?,
        )?;
        for file in changes.values().flatten() {
            if let Some(hash) = &file.blob {
                verified_asset(&store, hash)
                    .with_context(|| format!("Waiting for {}.", file.path))?;
            }
        }
        let delta = if v.record {
            let link = Link {
                source: self.from.clone(),
                name: source.name.clone(),
                heads: v.source,
            };
            let delta = v.doc.live_merge(link, &changes)?;
            v.doc.receive(&delta)?;
            Workspace::validate_document(&v.doc)?;
            delta
        } else {
            vec![]
        };
        let git = if let Some(token) = apply["gitToken"].as_str() {
            ensure!(!token.is_empty(), "Review the Git commits first.");
            git()?
                .context("The local Git repository is missing.")?
                .prepare(
                    token,
                    serde_json::from_value(apply["gitResolutions"].clone())?,
                )?
        } else {
            ensure!(
                apply["gitToken"].is_null() && apply["gitResolutions"].is_null(),
                "Review the local Git merge first."
            );
            Value::Null
        };
        ensure!(!delta.is_empty() || !git.is_null(), "Already up to date.");
        Ok(
            json!({"from":self.from,"to":self.to,"active":active,"rules":policy.rules,
            "a":store.last_edit(&self.from)?,"b":store.last_edit(&self.to)?,
            "username":apply["username"],"data":encode(&delta),"git":git}),
        )
    }
}

pub(crate) fn verified_asset(store: &Store, hash: &str) -> Result<Vec<u8>> {
    ensure!(
        hash.len() == 64 && hash.bytes().all(|c| c.is_ascii_hexdigit()),
        "Invalid asset."
    );
    let data = store
        .asset(hash)?
        .context("The figure is still downloading.")?;
    ensure!(
        digest(&data) == hash && matches!(store.packet(&data)?, crate::branches::Packet::Asset),
        "Couldn’t verify this figure."
    );
    Ok(data)
}

pub(crate) fn lock(folder: &Workspace, plan: &Value) -> Result<Option<git::Lock>> {
    if plan["git"].is_null() {
        return Ok(None);
    }
    Ok(Some(git::Lock::acquire(folder, plan)?))
}
