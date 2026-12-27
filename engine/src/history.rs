//! Read a local journal in order on a separate replica. Batching ordinary
//! events avoids rebuilding the Automerge text index on every keystroke.
use super::{File, Replica, Version};
use anyhow::{ensure, Context, Result};
use automerge::legacy::{Key, OpId, OpType};
use automerge::transaction::{CommitOptions, Transactable};
use automerge::{ActorId, Change, ChangeHash, ReadDoc, ROOT};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeSet, HashSet};

#[derive(Debug, PartialEq, Eq)]
pub struct HistoryPoint {
    pub heads: Version,
    pub marker: Option<(String, String)>,
}

/// Hints for presenting a sequence of ordinary edits. An actor identifies an
/// editing session, not a person. None of this is needed to reconstruct text.
#[derive(Debug)]
pub struct TextEdit {
    actor: ActorId,
    sequence: u64,
    pub balance: i64,
    shape: Shape,
}

#[derive(Debug)]
enum Shape {
    Insert { after: Option<OpId>, last: OpId },
    Delete { first: OpId, last: OpId },
    Mixed,
}

impl HistoryPoint {
    /// Only interpret a single, unambiguous change. A snapshot, merge or
    /// deferred dependency can represent several people's work. Keep those
    /// rows (and marked saves, restores and file operations) independent.
    pub fn text_edit(&self, bytes: &[u8]) -> Option<TextEdit> {
        let change = Change::try_from(bytes).ok()?;
        if self.heads.len() != 1
            || self.heads[0] != change.hash().to_string()
            || change.message().is_some()
            || !(2..=65_537).contains(&change.len())
        {
            return None;
        }
        // A normal text splice ends in one write to the file's live marker.
        // Bound decoding even for a very large paste or initial import.
        let expanded = change.decode();
        let (marker, ops) = expanded.operations.split_last()?;
        if !matches!(&marker.key, Key::Map(key) if key == "live") {
            return None;
        }
        let first = ops.first()?;
        let mut inserted = 0;
        for op in ops {
            if op.obj != first.obj || !matches!(op.key, Key::Seq(_)) {
                return None;
            }
            match (&op.action, op.insert) {
                (OpType::Put(_), true) => inserted += 1,
                (OpType::Delete, false) => {}
                _ => return None,
            }
        }
        let shape = if inserted == ops.len() {
            Shape::Insert {
                after: first.key.to_opid(),
                last: OpId::new(change.max_op() - 1, change.actor_id()),
            }
        } else if inserted == 0 {
            Shape::Delete {
                first: first.key.to_opid()?,
                last: ops.last()?.key.to_opid()?,
            }
        } else {
            Shape::Mixed
        };
        Some(TextEdit {
            actor: expanded.actor_id,
            sequence: expanded.seq,
            balance: 2 * inserted as i64 - ops.len() as i64,
            shape,
        })
    }
}

impl TextEdit {
    pub fn same_session(&self, next: &Self) -> bool {
        self.actor == next.actor
    }

    pub fn consecutive(&self, next: &Self) -> bool {
        self.same_session(next) && self.sequence.checked_add(1) == Some(next.sequence)
    }

    /// Without a timestamp, combine a delete followed by an insertion, or
    /// typing and backspacing that continue along the same character IDs.
    pub fn continues(&self, next: &Self) -> bool {
        use Shape::*;
        match (&self.shape, &next.shape) {
            (Delete { .. }, Insert { .. }) => true,
            (
                Insert { last, .. },
                Insert {
                    after: Some(anchor),
                    ..
                },
            ) => last == anchor,
            (Delete { first, .. }, Delete { last, .. }) => {
                first.actor() == last.actor()
                    && last.counter().checked_add(1) == Some(first.counter())
            }
            _ => false,
        }
    }
}

impl Replica {
    /// Replay one bounded page of the local journal. Use the same causal
    /// checks and fallback as history, without computing file markers.
    pub fn replay_journal(&mut self, records: &[Vec<u8>]) -> Result<()> {
        self.replay_versions(records).map(drop)
    }

    /// Return the exact state after each record, including concurrent edits.
    /// Use the normal loader for snapshots, bundles and out-of-order changes.
    /// Those can release queued dependencies as a side effect of one event.
    fn replay_versions(&mut self, records: &[Vec<u8>]) -> Result<Vec<Vec<ChangeHash>>> {
        let mut versions = Vec::with_capacity(records.len());
        while versions.len() < records.len() {
            let start = versions.len();
            let mut changes = Vec::new();
            if !self.missing_dependencies() {
                let mut heads: BTreeSet<_> = self.doc.get_heads().into_iter().collect();
                let mut pending = HashSet::new();
                for data in &records[start..] {
                    let Ok(change) = Change::try_from(data.as_slice()) else {
                        break;
                    };
                    let mut known = |hash: &ChangeHash| {
                        pending.contains(hash) || self.doc.get_change_meta_by_hash(hash).is_some()
                    };
                    if known(&change.hash()) || !change.deps().iter().all(known) {
                        break;
                    }
                    for dep in change.deps() {
                        heads.remove(dep);
                    }
                    pending.insert(change.hash());
                    heads.insert(change.hash());
                    versions.push(heads.iter().copied().collect::<Vec<_>>());
                    changes.push(change);
                }
            }
            if changes.is_empty() {
                self.receive(&records[start])?;
                versions.push(self.doc.get_heads());
            } else {
                self.doc.apply_changes(changes)?;
                ensure!(
                    versions.last() == Some(&self.doc.get_heads()),
                    "Inconsistent local history"
                );
            }
        }
        Ok(versions)
    }

    pub fn receive_history(&mut self, id: &str, records: &[Vec<u8>]) -> Result<Vec<HistoryPoint>> {
        self.replay_versions(records)?
            .into_iter()
            .map(|heads| {
                Ok(HistoryPoint {
                    marker: self.text_marker_at(id, &heads)?,
                    heads: heads.iter().map(ToString::to_string).collect(),
                })
            })
            .collect()
    }

    /// Lightweight identity for the history reader. Each edit, including a
    /// rename, changes "live". Avoid decoding every file on every keystroke.
    fn text_marker_at(&self, id: &str, heads: &[ChangeHash]) -> Result<Option<(String, String)>> {
        let Some((_, obj)) = self.doc.get_at(ROOT, id, heads)? else {
            return Ok(None);
        };
        let live = self.doc.get_all_at(&obj, "live", heads)?;
        let markers: BTreeSet<_> = live.iter().filter_map(|(v, _)| v.to_str()).collect();
        if !markers.iter().any(|m| !m.is_empty()) || self.doc.get_at(&obj, "body", heads)?.is_none()
        {
            return Ok(None);
        }
        let path = self
            .doc
            .get_at(&obj, "path", heads)?
            .and_then(|(v, _)| v.to_str().map(str::to_owned))
            .context("Missing file path")?;
        Ok(Some((
            path,
            markers.into_iter().collect::<Vec<_>>().join("."),
        )))
    }

    /// Read directly from immutable heads. Never fork or isolate the writer
    /// just to inspect a previous version.
    pub fn text_at(&mut self, id: &str, version: &Version) -> Result<String> {
        let heads = self.checked_heads(version)?;
        let obj = self
            .doc
            .get_at(ROOT, id, &heads)?
            .context("Unknown historical file")?
            .1;
        let body = self
            .doc
            .get_at(obj, "body", &heads)?
            .context("Expected text file")?
            .1;
        Ok(self.doc.text_at(body, &heads)?)
    }
}

// Commit messages travel inside the existing authenticated ciphertext. A
// version name is an empty Automerge change. Even an old editor can retain and
// relay it without receiving a fake source file or a text modification.
const NAME: &str = "coset/name/1 ";
pub(crate) const EXTERNAL: &str = "coset/external/1";
pub(crate) const RESTORE: &str = "coset/restore/1";
const STRUCTURE: &str = "coset/files/1";
pub(crate) const SUGGEST: &str = "coset/suggest/1";
pub(crate) const DISCUSS: &str = "coset/discuss/1";
pub(crate) const ACCEPT: &str = "coset/accept/1";
pub(crate) const APPROVAL: &str = "coset/approved-by/1";
pub(crate) const CLOSE: &str = "coset/close/1";
pub(crate) const REOPEN: &str = "coset/reopen/1";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct Bookmark {
    pub title: String,
    pub version: Version,
}
impl Bookmark {
    fn valid(&self) -> bool {
        self.title.trim() == self.title
            && !self.title.is_empty()
            && self.title.chars().count() <= 80 && !self.title.chars().any(|c| {
            c.is_control()
                || matches!(c,'\u{2028}'|'\u{2029}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
        }) && !self.version.is_empty() && self.version.len() <= 256
            && self.version.windows(2).all(|p| p[0] < p[1])
            && self
                .version
                .iter()
                .all(|h| h.len() == 64 && h.bytes().all(|v| v.is_ascii_hexdigit()))
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Activity {
    Edit,
    Structure,
    External,
    Restore,
    Suggestion,
    Comment,
    Accepted,
    Closed,
    Reopened,
    Merge(String),
    Named(Bookmark),
}
impl Activity {
    pub fn names_version(data: &[u8]) -> bool {
        matches!(Self::read(data), Self::Named(_))
    }

    fn read(data: &[u8]) -> Self {
        if let Ok(change) = Change::try_from(data) {
            match change.message().map(String::as_str) {
                Some(EXTERNAL) => return Self::External,
                Some(RESTORE) => return Self::Restore,
                Some(STRUCTURE) => return Self::Structure,
                Some(SUGGEST) => return Self::Suggestion,
                Some(DISCUSS) => return Self::Comment,
                Some(ACCEPT) => return Self::Accepted,
                Some(CLOSE) => return Self::Closed,
                Some(REOPEN) => return Self::Reopened,
                Some(message) if message.starts_with(crate::merge::PREFIX) => {
                    if let Some(link) = crate::merge::Link::read(message) {
                        return Self::Merge(link.name);
                    }
                }
                Some(message) if change.is_empty() && message.len() <= 20_000 => {
                    if let Some(value) = message.strip_prefix(NAME) {
                        if let Ok(bookmark) = serde_json::from_str::<Bookmark>(value) {
                            if bookmark.valid() {
                                return Self::Named(bookmark);
                            }
                        }
                    }
                }
                _ => {}
            }
        }
        Self::Edit
    }
}

impl Replica {
    fn checked_heads(&mut self, version: &Version) -> Result<Vec<ChangeHash>> {
        let heads = Self::hashes(version)?;
        ensure!(
            !heads.is_empty()
                && heads
                    .iter()
                    .all(|h| self.doc.get_change_meta_by_hash(h).is_some()),
            "Missing local history"
        );
        Ok(heads)
    }

    pub fn version_available(&mut self, version: &Version) -> bool {
        self.checked_heads(version).is_ok()
    }

    pub fn entries_at(&mut self, version: &Version) -> Result<Vec<File>> {
        let heads = self.checked_heads(version)?;
        self.entries_for(Some(&heads))
    }

    pub fn receive_project_history(
        &mut self,
        records: &[Vec<u8>],
    ) -> Result<Vec<(Version, Activity)>> {
        Ok(self
            .replay_versions(records)?
            .into_iter()
            .zip(records)
            .map(|(heads, data)| {
                (
                    heads.iter().map(ToString::to_string).collect(),
                    Activity::read(data),
                )
            })
            .collect())
    }

    fn mark_activity(&mut self, message: &'static str) {
        if self.doc.pending_ops() > 0 {
            self.doc
                .commit_with(CommitOptions::default().with_message(message));
        }
    }

    pub fn mark_external(&mut self) {
        self.mark_activity(EXTERNAL);
    }

    pub(crate) fn mark_structure(&mut self) {
        self.mark_activity(STRUCTURE);
    }

    pub(crate) fn mark_restore(&mut self) {
        self.mark_activity(RESTORE);
    }

    /// The caller journals these bytes through the usual receive path. The
    /// target is an immutable set of heads, independent of server sequence.
    pub fn bookmark(&mut self, version: Version, title: &str) -> Result<Vec<u8>> {
        let mark = Bookmark {
            title: title.trim().to_owned(),
            version,
        };
        ensure!(
            mark.valid(),
            "Use a name of 1–80 characters on one line and a valid project version."
        );
        self.checked_heads(&mark.version)?;
        let mut branch = self.fork();
        let base = branch.version();
        let message = format!("{NAME}{}", serde_json::to_string(&mark)?);
        branch
            .doc
            .empty_change(CommitOptions::default().with_message(message));
        branch.delta(&base)
    }
}

impl Replica {
    /// Apply the contents to the same file ID in an isolated branch.
    /// Keep a later rename. Revive a deleted ID only if its path is free.
    pub fn restore_file(&mut self, file: &File, version: &Version) -> Result<Vec<u8>> {
        let id = &file.id;
        let old = self
            .entries_at(version)?
            .into_iter()
            .find(|f| f.id == *id)
            .context("This file did not exist in that version.")?;
        ensure!(
            old == *file && !old.conflicted,
            "Choose an unambiguous file version."
        );
        let now = self.entries()?.into_iter().find(|f| f.id == *id);
        if let Some(item) = &now {
            ensure!(
                !item.conflicted && item.is_text() == old.is_text(),
                "Resolve the current conflict first."
            );
        } else {
            self.check_name(None, &old.path)?;
        }
        let base = self.version();
        let mut branch = self.fork();
        let obj = branch.object(id)?;
        if now.is_none() {
            branch.doc.put(&obj, "path", old.path)?;
        }
        match old.blob {
            Some(hash) => {
                if let Some(item) = now {
                    ensure!(
                        item.blob.as_ref() != Some(&hash),
                        "The figure is already current."
                    );
                }
                branch.doc.put(&obj, "blob", hash)?;
            }
            None => {
                let text = self.text_at(id, version)?;
                ensure!(
                    text.len() <= 4 * 1024 * 1024 && !text.contains('\0'),
                    "Invalid historical text."
                );
                if now.is_some() {
                    ensure!(branch.text(id)? != text, "The text is already current.");
                }
                let body = branch.body(id)?;
                branch.doc.update_text(&body, &text)?;
            }
        }
        branch.touch(&obj)?;
        branch.mark_restore();
        branch.delta(&base)
    }
}
