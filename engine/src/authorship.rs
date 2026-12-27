//! Attribution is part of the encrypted document. The username is the
//! writer's label. The relay's independently authenticated uploader may be
//! someone else, especially when re-uploading a recovered project.
use crate::{random, Replica};
use anyhow::{ensure, Context, Result};
use automerge::{ActorId, Change, ReadDoc};
use std::collections::HashMap;

// Keep all 128 random bits first. Two Macs using one account, or an import
// made on a fork, must never share an Automerge sequence counter.
const WRITER: &[u8] = b"coset/user/1/";

pub fn valid_username(s: &str) -> bool {
    (3..=24).contains(&s.len())
        && s.as_bytes()[0].is_ascii_lowercase()
        && s.bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'_')
}

pub(crate) fn name(actor: &ActorId) -> Option<&str> {
    let bytes = actor.to_bytes().get(16..)?.strip_prefix(WRITER)?;
    std::str::from_utf8(bytes)
        .ok()
        .filter(|s| valid_username(s))
}

fn actor(username: &str) -> ActorId {
    labelled_actor(random::<16>(), Some(username))
}

pub(crate) fn labelled_actor(id: [u8; 16], username: Option<&str>) -> ActorId {
    let mut bytes = id.to_vec();
    let Some(username) = username.filter(|s| valid_username(s)) else {
        return ActorId::from(bytes);
    };
    bytes.extend_from_slice(WRITER);
    bytes.extend_from_slice(username.as_bytes());
    ActorId::from(bytes)
}

#[derive(Debug)]
pub struct Authorship {
    pub change: [u8; 32],
    pub accepted_steps: Vec<[u8; 32]>,
    pub session: [u8; 32],
    pub username: Option<String>,
    pub operation: Option<&'static str>,
}

impl Authorship {
    /// Short, non-identifying display label for an older editing session.
    /// Use the full hash (or the actual actor) for comparisons.
    pub fn session_label(&self) -> Option<String> {
        self.username
            .is_none()
            .then(|| blake3::Hash::from(self.session).to_hex()[..6].to_owned())
    }

    /// Multi-change bundles and records that release queued dependencies
    /// don't necessarily have a single author. Don't guess based on a head.
    pub fn read(data: &[u8], heads: &[String]) -> Option<Self> {
        let change = Change::try_from(data).ok()?;
        let hash = change.hash();
        if !heads.contains(&hash.to_string()) {
            return None;
        }
        Some(Self {
            change: hash.0,
            accepted_steps: Vec::new(),
            session: *blake3::hash(change.actor_id().to_bytes()).as_bytes(),
            username: name(change.actor_id()).map(str::to_owned),
            // Only explicit markers can identify how a change was made.
            operation: match change.message().map(String::as_str) {
                Some(crate::history::EXTERNAL) => Some("external"),
                Some(crate::history::RESTORE) => Some("restore"),
                Some(crate::history::ACCEPT) => Some("accept"),
                Some(m) if crate::merge::Link::read(m).is_some() => Some("merge"),
                _ => None,
            },
        })
    }
}

impl Replica {
    /// One review action may accept a chain of typed revisions in one
    /// record. Link every surviving character to that single file revision.
    /// Only attribute a bundle whose bytes *exactly* match the consecutive
    /// acceptance changes. A snapshot or unrelated merge stays unattributed.
    pub fn record_writer(&mut self, data: &[u8], heads: &[String]) -> Option<Authorship> {
        if let Some(writer) = Authorship::read(data, heads) {
            return Some(writer);
        }
        // A named reviewer can append a metadata-only receipt. It is
        // deliberately *outside* the deterministic source edit. Check the
        // exact suffix and only follow its immediate parent changes.
        for key in heads {
            let hash = key.parse().ok()?;
            if self.doc.get_change_meta_by_hash(&hash)?.message.as_deref()
                != Some(crate::history::APPROVAL)
            {
                continue;
            }
            let receipt = self.doc.get_change_by_hash(&hash)?;
            let Some(changes) = data.strip_suffix(receipt.raw_bytes()) else {
                continue;
            };
            if receipt.len() != 1 || changes.is_empty() {
                return None;
            }
            let op = receipt.decode().operations.pop()?;
            if !matches!(&op.key, automerge::legacy::Key::Map(key) if key == "acceptedBy") {
                return None;
            }
            let parents = receipt
                .deps()
                .iter()
                .map(ToString::to_string)
                .collect::<Vec<_>>();
            return self.accepted_writer(changes, &parents);
        }
        self.accepted_writer(data, heads)
    }

    fn accepted_writer(&mut self, data: &[u8], heads: &[String]) -> Option<Authorship> {
        for key in heads {
            let hash = key.parse().ok()?;
            if self.doc.get_change_meta_by_hash(&hash)?.message.as_deref()
                != Some(crate::history::ACCEPT)
            {
                continue;
            }
            let mut change = self.doc.get_change_by_hash(&hash)?;
            let Some(mut remaining) = data.strip_suffix(change.raw_bytes()) else {
                continue;
            };
            let mut writer = Authorship::read(change.raw_bytes(), heads)?;
            while !remaining.is_empty() {
                let parent = change.deps().iter().find_map(|h| {
                    let meta = self.doc.get_change_meta_by_hash(h)?;
                    if meta.message.as_deref() != Some(crate::history::ACCEPT) {
                        return None;
                    }
                    let parent = self.doc.get_change_by_hash(h)?;
                    if name(parent.actor_id()) != writer.username.as_deref() {
                        return None;
                    }
                    remaining.ends_with(parent.raw_bytes()).then_some(parent)
                })?;
                remaining = remaining.strip_suffix(parent.raw_bytes())?;
                writer.accepted_steps.push(parent.hash().0);
                change = parent;
            }
            return Some(writer);
        }
        None
    }

    /// Changing accounts starts a new writer. Reloading history or receiving
    /// someone else's edits never adopts their actor or rewrites old changes.
    pub fn set_writer(&mut self, username: Option<&str>) -> Result<()> {
        ensure!(
            username.is_none_or(valid_username),
            "Invalid Coset username"
        );
        if self.writer() != username {
            self.doc
                .set_actor(username.map_or_else(ActorId::random, actor));
        }
        Ok(())
    }

    pub fn writer(&self) -> Option<&str> {
        name(self.doc.get_actor())
    }

    /// Attribute surviving text by immutable operation ID. A repeated word
    /// or identical line elsewhere in the source doesn't affect the result.
    /// Newlines belong to blank lines only. Inserting a complete line above
    /// another writer's paragraph must not reassign the paragraph to us.
    pub fn line_sources(
        &self,
        id: &str,
        versions: &HashMap<[u8; 32], i64>,
    ) -> Result<Vec<Vec<i64>>> {
        let body = self.body(id)?;
        let mut lines = Vec::new();
        let mut line = Vec::new();
        let mut space = 0;
        let mut finish = |line: &mut Vec<i64>, fallback| -> Result<()> {
            ensure!(
                lines.len() < 100_000,
                "Line authors are available for files up to 100,000 lines."
            );
            if line.is_empty() {
                line.push(fallback);
            }
            line.sort_unstable_by(|a, b| b.cmp(a));
            line.dedup();
            lines.push(std::mem::take(line));
            Ok(())
        };
        for item in self.doc.list_range(&body, ..) {
            let seq = self
                .doc
                .hash_for_opid(&item.id())
                .and_then(|hash| versions.get(&hash.0).copied())
                .unwrap_or_default();
            let value = item.value.into_value();
            for ch in value
                .to_str()
                .context("Unsupported text in this source")?
                .chars()
            {
                if ch == '\n' {
                    finish(&mut line, space.max(seq))?;
                    space = 0;
                } else if ch.is_whitespace() {
                    space = space.max(seq);
                } else if line.last() != Some(&seq) {
                    line.push(seq);
                }
            }
        }
        finish(&mut line, space)?;
        Ok(lines)
    }
}
