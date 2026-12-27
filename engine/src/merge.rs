//! A live merge is one edit of the destination. An extra parent in its
//! message links to the exact source version. Importing the source's raw
//! Automerge operations would also import private-to-that-branch reviews,
//! and could replay text the reviewer deliberately chose to leave out.
use crate::{check_path, encode, path_key, Replica, Version};
use anyhow::{ensure, Context, Result};
use automerge::{
    transaction::{CommitOptions, Transactable},
    ActorId, ChangeHash, ObjType, ReadDoc, ROOT,
};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};

pub(crate) const PREFIX: &str = "coset/merge/1 ";

#[derive(Serialize, Deserialize)]
pub struct Link {
    pub source: String,
    pub name: String,
    pub heads: Version,
}

fn valid_id(id: &str) -> bool {
    id.len() == 22
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'-'))
}

impl Link {
    pub(crate) fn read(message: &str) -> Option<Self> {
        let json = message.strip_prefix(PREFIX)?;
        if json.len() > 20_000 {
            return None;
        }
        let link: Self = serde_json::from_str(json).ok()?;
        ((link.source.is_empty() || valid_id(&link.source))
            && (1..=100).contains(&link.name.len())
            && link
                .name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"-_./".contains(&c))
            && !link.heads.is_empty()
            && link.heads.len() <= 256
            && Replica::hashes(&link.heads).is_ok())
        .then_some(link)
    }
}

/// Read-only graph, including both ordinary dependencies and the additional
/// parent of a live merge. No timestamp, receipt order or branch name is used
/// to decide what somebody already merged.
#[derive(Default)]
pub struct Lineage {
    parents: HashMap<ChangeHash, Vec<ChangeHash>>,
    links: Vec<(String, Vec<ChangeHash>)>,
}
impl Lineage {
    pub fn include(&mut self, doc: &mut Replica) -> Result<()> {
        ensure!(
            !doc.missing_dependencies(),
            "Some edits are still downloading. Try again after sync."
        );
        for change in doc.doc.get_changes_meta(&[]) {
            if self.parents.contains_key(&change.hash) {
                continue;
            }
            let mut parents = change.deps;
            if let Some(link) = change.message.as_deref().and_then(Link::read) {
                let heads = Replica::hashes(&link.heads)?;
                parents.extend_from_slice(&heads);
                self.links.push((link.source, heads));
            }
            self.parents.insert(change.hash, parents);
        }
        Ok(())
    }

    pub fn missing_sources(&self) -> BTreeSet<String> {
        self.links
            .iter()
            .filter(|(_, heads)| heads.iter().any(|h| !self.parents.contains_key(h)))
            .map(|(id, _)| id.clone())
            .collect()
    }

    fn past(&self, tip: &Version) -> Result<HashSet<ChangeHash>> {
        let mut todo = Replica::hashes(tip)?;
        let mut seen = HashSet::new();
        while let Some(h) = todo.pop() {
            if seen.insert(h) {
                todo.extend_from_slice(
                    self.parents
                        .get(&h)
                        .context("A previous merge is still downloading. Try again after sync.")?,
                );
            }
        }
        Ok(seen)
    }

    pub fn common(&self, from: &Version, to: &Version) -> Result<Version> {
        let left = self.past(from)?;
        let right = self.past(to)?;
        let mut base: BTreeSet<_> = left.intersection(&right).copied().collect();
        // Every ancestor of a common change is itself common. Removing
        // immediate parents leaves just the maximal common frontier.
        for hash in left.intersection(&right) {
            for dep in &self.parents[hash] {
                base.remove(dep);
            }
        }
        ensure!(
            !base.is_empty(),
            "These branches have no shared version on this computer."
        );
        Ok(base.iter().map(ToString::to_string).collect())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, Eq, PartialEq)]
pub struct Document {
    pub path: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub blob: Option<String>,
}

pub type Changes = BTreeMap<String, Option<Document>>;

impl Replica {
    /// Build a single delta in isolation. Keep object identities for existing
    /// text (including anchors), and the source ID for an added file, so a
    /// later rename or edit can be followed across the same two branches.
    pub fn live_merge(&mut self, link: Link, changes: &Changes) -> Result<Vec<u8>> {
        let message = format!("{PREFIX}{}", serde_json::to_string(&link)?);
        ensure!(Link::read(&message).is_some(), "Invalid merge parent.");
        self.apply_merged_files(changes, message)
    }

    /// Only the exact merge head and its real destination parents can be
    /// undone in bulk. Concurrent or subsequent work requires a file review.
    pub fn revert_merge(
        &mut self,
        version: &Version,
        previous: &Version,
        changes: &Changes,
    ) -> Result<Vec<u8>> {
        let current = self.version();
        ensure!(
            version.len() == 1 && &current == version,
            "The paper changed after this merge. Review individual files instead."
        );
        let hash = Self::hashes(version)?[0];
        let change = self
            .doc
            .get_change_meta_by_hash(&hash)
            .context("This merge is unavailable.")?;
        ensure!(
            change.message.as_deref().and_then(Link::read).is_some()
                && !changes.is_empty()
                && change.deps == Self::hashes(previous)?,
            "Choose the latest merge and its preceding version."
        );
        self.apply_merged_files(changes, crate::history::RESTORE.to_owned())
    }

    fn apply_merged_files(&mut self, changes: &Changes, message: String) -> Result<Vec<u8>> {
        let before = self.version();
        let mut names = BTreeSet::new();
        let mut reserve = |path: &str| -> Result<()> {
            check_path(path)?;
            ensure!(
                names.insert(path_key(path)),
                "Two files would use {path}. Rename one before merging."
            );
            Ok(())
        };
        for file in self.entries()? {
            if !changes.contains_key(&file.id) {
                reserve(&file.path)?;
            } else {
                ensure!(
                    !file.conflicted,
                    "Resolve the conflict in {} before merging.",
                    file.path
                );
            }
        }
        for item in changes.values().flatten() {
            reserve(&item.path)?;
        }
        for name in &names {
            for (end, _) in name.match_indices('/') {
                ensure!(
                    !names.contains(&name[..end]),
                    "A file would block the folder for {name}."
                );
            }
        }

        // Two reviewers making the identical merge must produce
        // identical operations, even for an insertion at the same cursor.
        let mut seed = blake3::Hasher::new_derive_key("Coset live merge v1");
        seed.update(&serde_json::to_vec(&(&before, &message, changes))?);
        let mut branch = self.fork();
        let identity = seed.finalize();
        branch
            .doc
            .set_actor(ActorId::from(&identity.as_bytes()[..16]));
        for (id, value) in changes {
            ensure!(valid_id(id), "Invalid merge file.");
            let Some(file) = value else {
                branch.remove(id)?;
                continue;
            };
            let obj = match branch.doc.get(ROOT, id.as_str())? {
                Some((_, obj)) => obj,
                None => branch.doc.put_object(ROOT, id.as_str(), ObjType::Map)?,
            };
            branch.doc.put(&obj, "path", file.path.as_str())?;
            match (&file.text, &file.blob) {
                (Some(text), None) => {
                    ensure!(
                        !text.contains('\0')
                            && text.len() <= 4 * 1024 * 1024
                            && branch.doc.get(&obj, "blob")?.is_none(),
                        "Invalid source for {}.",
                        file.path
                    );
                    if let Some((_, body)) = branch.doc.get(&obj, "body")? {
                        if branch.doc.text(&body)? != *text {
                            branch.doc.update_text(&body, text)?;
                        }
                    } else {
                        let body = branch.doc.put_object(&obj, "body", ObjType::Text)?;
                        branch.doc.splice_text(&body, 0, 0, text)?;
                    }
                }
                (None, Some(blob)) => {
                    ensure!(
                        blob.len() == 64
                            && blob.bytes().all(|b| b.is_ascii_hexdigit())
                            && branch.doc.get(&obj, "body")?.is_none(),
                        "Invalid asset for {}.",
                        file.path
                    );
                    branch.doc.put(&obj, "blob", blob.as_str())?;
                }
                _ => anyhow::bail!("Incomplete merge result."),
            }
            let mut marker = seed.clone();
            marker.update(id.as_bytes());
            branch
                .doc
                .put(&obj, "live", encode(&marker.finalize().as_bytes()[..16]))?;
        }
        let options = CommitOptions::default().with_message(message);
        if branch.doc.pending_ops() == 0 {
            branch.doc.empty_change(options);
        } else {
            branch.doc.commit_with(options);
        }
        let after = branch.entries()?;
        for (id, expected) in changes {
            let item = after.iter().find(|f| f.id == *id);
            if let Some(file) = expected {
                let actual = item.context("The merged file is missing.")?;
                ensure!(
                    actual.path == file.path && actual.blob == file.blob && !actual.conflicted,
                    "Could not safely merge {}.",
                    file.path
                );
                if let Some(text) = &file.text {
                    ensure!(
                        branch.text(id)? == *text,
                        "Could not verify the merged text."
                    );
                }
            } else {
                ensure!(item.is_none(), "Could not remove the file safely.");
            }
        }
        branch.delta(&before)
    }
}
