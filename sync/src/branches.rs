//! A project still has a single encrypted relay log. The original draft uses
//! ordinary change packets. Alternate drafts use authenticated project blobs:
//! an older Mac can store, acknowledge and re-offer them without ever applying
//! their Automerge changes to the original document.
use crate::store::{Origin, Store, ASSET, MAX_ASSET};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{authorship::valid_username, digest, records::RecordKey, uid};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

const PREFIX: &[u8] = b"\0Coset live branch\x01";
const FORK: u8 = 1;
const EDIT: u8 = 2;
const ID_BYTES: usize = 22;
const MAC_KEY: &str = "live_packet_key";

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub(crate) struct Branch {
    pub id: String,
    pub name: String,
    pub parent: String,
    pub author: Option<String>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct Fork {
    pub branch: Branch,
    // Transport hashes are independent of local sequence numbers, receipt
    // times, server restores, and which Mac uploaded an offline edit first.
    base: Vec<String>,
}

pub(crate) enum Packet<'a> {
    Asset,
    Fork(&'a [u8]),
    Edit { id: &'a str, delta: &'a [u8] },
}

pub(crate) fn valid_name(name: &str) -> bool {
    (1..=100).contains(&name.len())
        && name.as_bytes()[0].is_ascii_alphanumeric()
        && !name.eq_ignore_ascii_case("HEAD")
        && !name.contains("..")
        && name
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b"-_./".contains(&c))
        && name.split('/').all(|part| {
            !part.is_empty()
                && !part.starts_with('.')
                && !part.ends_with('.')
                && !part.to_ascii_lowercase().ends_with(".lock")
        })
}

pub(crate) fn valid_id(id: &str) -> bool {
    id.len() == ID_BYTES
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || c == b'_' || c == b'-')
}

pub(crate) fn initialize(db: &Connection) -> Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS live_forks(
            id TEXT PRIMARY KEY, name TEXT NOT NULL, parent TEXT NOT NULL, author TEXT,
            seq INTEGER UNIQUE NOT NULL REFERENCES events(seq), expected INTEGER NOT NULL);
         CREATE TABLE IF NOT EXISTS live_inherited(
            branch TEXT NOT NULL REFERENCES live_forks(id), packet TEXT NOT NULL,
            PRIMARY KEY(branch,packet)) WITHOUT ROWID;
         CREATE TABLE IF NOT EXISTS live_edits(
            seq INTEGER PRIMARY KEY REFERENCES events(seq), branch TEXT NOT NULL,
            hash TEXT NOT NULL, data BLOB NOT NULL, UNIQUE(branch,hash));
         CREATE INDEX IF NOT EXISTS live_edit_order ON live_edits(branch,seq);
         CREATE INDEX IF NOT EXISTS live_edit_hash ON live_edits(hash);
         CREATE TABLE IF NOT EXISTS live_snapshots(
            branch TEXT PRIMARY KEY, seq INTEGER NOT NULL, data BLOB NOT NULL);
         CREATE TABLE IF NOT EXISTS live_previous(
            id TEXT PRIMARY KEY, path TEXT NOT NULL, data BLOB NOT NULL);
         CREATE INDEX IF NOT EXISTS packet_digest ON events(hash);",
    )?;
    Ok(())
}

/// This view is private to the connection. In particular a read-only history
/// job cannot jump to a different branch between pages of a long replay.
pub(crate) fn select_history(db: &Connection, id: &str) -> Result<()> {
    db.execute_batch("DROP VIEW IF EXISTS temp.live_events;")?;
    if id.is_empty() {
        db.execute_batch(
            "CREATE TEMP VIEW live_events AS
            SELECT seq,data,hash,source,hash AS packet FROM events WHERE kind=1;",
        )?;
    } else {
        ensure!(valid_id(id), "Invalid live branch reference");
        db.execute_batch(
            "CREATE TEMP TABLE IF NOT EXISTS live_context(id TEXT NOT NULL);
            DELETE FROM live_context;",
        )?;
        db.execute("INSERT INTO live_context VALUES(?)", [id])?;
        db.execute_batch("CREATE TEMP VIEW live_events AS
            SELECT e.seq,coalesce(d.data,e.data) AS data,coalesce(d.hash,e.hash) AS hash,e.source,e.hash AS packet
              FROM live_inherited b JOIN events e ON e.hash=b.packet
              LEFT JOIN live_edits d ON d.seq=e.seq
              WHERE b.branch=(SELECT id FROM live_context) AND (e.kind=1 OR d.seq IS NOT NULL)
            UNION ALL
            SELECT e.seq,d.data,d.hash,e.source,e.hash AS packet
              FROM live_edits d JOIN events e ON e.seq=d.seq
              WHERE d.branch=(SELECT id FROM live_context);")?;
    }
    Ok(())
}

impl Store {
    pub(crate) fn branch_id(&self) -> &str {
        &self.1
    }

    pub(crate) fn select_branch(&mut self, id: &str) -> Result<()> {
        self.verify_branch(id)?;
        select_history(&self.0, id)?;
        self.1 = id.to_owned();
        Ok(())
    }

    pub(crate) fn branches(&self) -> Result<Vec<Branch>> {
        let mut branches = vec![Branch {
            id: String::new(),
            name: "main".into(),
            parent: String::new(),
            author: None,
        }];
        let mut q = self
            .0
            .prepare("SELECT id,name,parent,author FROM live_forks ORDER BY name,id")?;
        for row in q.query_map([], |r| {
            Ok(Branch {
                id: r.get(0)?,
                name: r.get(1)?,
                parent: r.get(2)?,
                author: r.get(3)?,
            })
        })? {
            branches.push(row?);
        }
        Ok(branches)
    }

    pub(crate) fn branch_status(&self) -> Result<Value> {
        let branches = self.branches()?;
        let current = branches
            .iter()
            .find(|b| b.id == self.1)
            .context("The active branch is unavailable.")?;
        let names = self
            .get::<std::collections::BTreeMap<String, String>>("live_git_names")?
            .unwrap_or_default();
        Ok(json!({"id":current.id,"name":current.name,"branches":branches,"gitNames":names}))
    }

    pub(crate) fn fork_for(&self, name: &str, author: Option<&str>) -> Result<Fork> {
        ensure!(valid_name(name), "Choose a branch name starting with a letter or number. Use letters, numbers, slashes, dots, underscores or hyphens.");
        ensure!(
            !self
                .branches()?
                .iter()
                .any(|b| b.name.eq_ignore_ascii_case(name)),
            "This live branch already exists. Choose it from the list."
        );
        if self.get::<[u8; 32]>(MAC_KEY)?.is_none() {
            ensure!(
                author.is_none(),
                "Reconnect the shared project before creating a branch."
            );
            self.enable_branches(&RecordKey::fresh())?;
        }
        let mut q = self
            .0
            .prepare("SELECT packet FROM live_events ORDER BY seq")?;
        let base = q
            .query_map([], |row| row.get::<_, String>(0))?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        ensure!(
            !base.is_empty(),
            "Wait until the project has opened before creating a branch."
        );
        ensure!(
            base.len() <= (MAX_ASSET - 1024) / 67,
            "This project has too many revisions for a new branch."
        );
        Ok(Fork {
            branch: Branch {
                id: uid(),
                name: name.into(),
                parent: self.1.clone(),
                author: author.map(str::to_owned),
            },
            base,
        })
    }

    /// Only control packets signed with this project's distinct domain key
    /// can select a branch. A file with the same magic bytes is just a file.
    pub(crate) fn enable_branches(&self, key: &RecordKey) -> Result<()> {
        let secret = blake3::derive_key("Coset live branch records v1", &key.key);
        if let Some(old) = self.get::<[u8; 32]>(MAC_KEY)? {
            ensure!(old == secret, "Branch history belongs to another project.");
        } else {
            self.set(MAC_KEY, &secret)?;
        }
        // A 0.4 client may already have downloaded the opaque branch records.
        // Index only the prefix we haven't examined since our last opening.
        let after = self.get::<i64>("live_indexed")?.unwrap_or(0);
        let through = self.latest()?;
        if through <= after {
            return Ok(());
        }
        let tx = self.write_transaction()?;
        {
            let mut query = tx.prepare(
                "SELECT seq,data FROM events WHERE kind=2 AND seq>? AND seq<=?
                   AND substr(data,1,?)=? ORDER BY seq",
            )?;
            let mut rows = query.query(params![after, through, PREFIX.len(), PREFIX])?;
            while let Some(row) = rows.next()? {
                let seq = row.get(0)?;
                let data = row.get_ref(1)?.as_blob()?;
                self.index_packet(seq, data)?;
            }
        }
        self.set("live_indexed", &through)?;
        tx.commit()?;
        Ok(())
    }

    /// Publishing always gets a fresh room. Only branch transport envelopes
    /// and inherited packet references depend on its key. Leave Automerge
    /// changes, file IDs, authorship, assets and local sequence numbers alone.
    /// The caller sets membership in the same SQLite transaction.
    pub(crate) fn prepare_room(&self, key: &RecordKey) -> Result<()> {
        ensure!(
            !self.0.is_autocommit(),
            "Sharing requires an atomic journal transition."
        );
        let branches = self.branches()?;
        for b in &branches {
            self.verify_branch(&b.id)?;
        }
        let secret = blake3::derive_key("Coset live branch records v1", &key.key);
        self.set(MAC_KEY, &secret)?;
        self.0.execute_batch(
            "CREATE TEMP TABLE packet_moves(before TEXT PRIMARY KEY,after TEXT NOT NULL);",
        )?;
        {
            let mut rows = self
                .0
                .prepare("SELECT seq,branch,data FROM live_edits ORDER BY seq")?;
            let mut edits = rows.query([])?;
            while let Some(row) = edits.next()? {
                let seq: i64 = row.get(0)?;
                let packet =
                    self.wrap_edit_for(row.get_ref(1)?.as_str()?, row.get_ref(2)?.as_blob()?)?;
                let hash = digest(&packet);
                self.0.execute(
                    "INSERT INTO packet_moves SELECT hash,? FROM events WHERE seq=?",
                    params![hash, seq],
                )?;
                self.0.execute(
                    "UPDATE events SET data=?,hash=? WHERE seq=?",
                    params![packet, hash, seq],
                )?;
            }
        }
        self.0.execute_batch(
            "UPDATE live_inherited SET packet=(SELECT after FROM packet_moves WHERE before=packet)
            WHERE packet IN (SELECT before FROM packet_moves); DROP TABLE packet_moves;",
        )?;
        for b in branches.into_iter().skip(1) {
            self.verify_branch(&b.id)?;
            let base=self.0.prepare("SELECT i.packet FROM live_inherited i JOIN events e ON i.packet=e.hash WHERE i.branch=? ORDER BY e.seq")?
                .query_map([&b.id],|r|r.get::<_,String>(0))?.collect::<rusqlite::Result<Vec<_>>>()?;
            let fork = Fork { branch: b, base };
            let packet = self.wrap(FORK, "", &serde_json::to_vec(&fork)?)?;
            let hash = digest(&packet);
            self.0.execute(
                "UPDATE events SET data=?,hash=? WHERE seq=(SELECT seq FROM live_forks WHERE id=?)",
                params![packet, hash, fork.branch.id],
            )?;
        }
        self.0
            .execute("UPDATE events SET source=NULL WHERE source IS NOT NULL", [])?;
        self.set("live_indexed", &self.latest()?)?;
        self.reset_order("")?;
        Ok(())
    }

    fn wrap(&self, kind: u8, id: &str, data: &[u8]) -> Result<Vec<u8>> {
        let secret = self
            .get::<[u8; 32]>(MAC_KEY)?
            .context("Open the shared project to use live branches.")?;
        let mut packet = Vec::with_capacity(PREFIX.len() + 33 + id.len() + data.len());
        packet.extend_from_slice(PREFIX);
        packet.extend_from_slice(&[0; 32]);
        packet.push(kind);
        packet.extend_from_slice(id.as_bytes());
        packet.extend_from_slice(data);
        ensure!(
            packet.len() <= MAX_ASSET,
            "This edit is too large to send as one branch change."
        );
        let tag = blake3::keyed_hash(&secret, &packet[PREFIX.len() + 32..]);
        packet[PREFIX.len()..PREFIX.len() + 32].copy_from_slice(tag.as_bytes());
        Ok(packet)
    }

    pub(crate) fn wrap_edit(&self, delta: &[u8]) -> Result<Vec<u8>> {
        self.wrap_edit_for(&self.1, delta)
    }

    pub(crate) fn wrap_edit_for(&self, id: &str, delta: &[u8]) -> Result<Vec<u8>> {
        ensure!(valid_id(id), "Choose an alternate branch.");
        self.wrap(EDIT, id, delta)
    }

    pub(crate) fn publish_fork(&self, fork: &Fork) -> Result<()> {
        let data = self.wrap(FORK, "", &serde_json::to_vec(fork)?)?;
        ensure!(
            self.commit_packet(ASSET, &data, Origin::Local, &[])?,
            "Branch already saved."
        );
        Ok(())
    }

    pub(crate) fn packet<'a>(&self, bytes: &'a [u8]) -> Result<Packet<'a>> {
        let Some(body) = bytes.strip_prefix(PREFIX).filter(|b| b.len() > 33) else {
            return Ok(Packet::Asset);
        };
        let Some(secret) = self.get::<[u8; 32]>(MAC_KEY)? else {
            return Ok(Packet::Asset);
        };
        let (mac, payload) = body.split_at(32);
        if blake3::keyed_hash(&secret, payload) != blake3::Hash::from_bytes(mac.try_into()?) {
            return Ok(Packet::Asset);
        }
        match payload[0] {
            FORK => Ok(Packet::Fork(&payload[1..])),
            EDIT if payload.len() > ID_BYTES + 1 => {
                let id = std::str::from_utf8(&payload[1..=ID_BYTES])?;
                ensure!(valid_id(id), "Invalid branch reference");
                Ok(Packet::Edit {
                    id,
                    delta: &payload[ID_BYTES + 1..],
                })
            }
            _ => bail!("Unknown live branch packet"),
        }
    }

    pub(crate) fn index_packet(&self, seq: i64, data: &[u8]) -> Result<bool> {
        match self.packet(data)? {
            Packet::Asset => Ok(false),
            Packet::Edit { id, delta } => {
                self.0.execute(
                    "INSERT OR IGNORE INTO live_edits(seq,branch,hash,data) VALUES(?,?,?,?)",
                    params![seq, id, digest(delta), delta],
                )?;
                Ok(true)
            }
            Packet::Fork(data) => {
                let fork: Fork = serde_json::from_slice(data)?;
                let b = &fork.branch;
                ensure!(
                    valid_id(&b.id)
                        && valid_name(&b.name)
                        && !b.name.eq_ignore_ascii_case("main")
                        && (b.parent.is_empty() || valid_id(&b.parent))
                        && b.id != b.parent
                        && b.author.as_deref().is_none_or(valid_username)
                        && !fork.base.is_empty()
                        && fork
                            .base
                            .iter()
                            .all(|h| h.len() == 64 && h.bytes().all(|c| c.is_ascii_hexdigit())),
                    "Invalid live branch description"
                );
                let added = self.0.execute(
                    "INSERT OR IGNORE INTO live_forks(id,name,parent,author,seq,expected) VALUES(?,?,?,?,?,?)",
                    params![b.id,b.name,b.parent,b.author,seq,fork.base.len()])?;
                if added == 1 {
                    let mut q = self
                        .0
                        .prepare("INSERT INTO live_inherited(branch,packet) VALUES(?,?)")?;
                    for hash in &fork.base {
                        q.execute(params![b.id, hash])?;
                    }
                }
                Ok(false)
            }
        }
    }

    pub(crate) fn verify_branch(&self, branch: &str) -> Result<()> {
        if branch.is_empty() {
            return Ok(());
        }
        let counts:Option<(i64,i64)>=self.0.query_row(
            "SELECT expected,(SELECT count(*) FROM live_inherited b JOIN events e ON e.hash=b.packet
                LEFT JOIN live_edits d ON e.seq=d.seq WHERE b.branch=?1 AND (e.kind=1 OR d.seq IS NOT NULL))
                FROM live_forks WHERE id=?1", [branch], |r|Ok((r.get(0)?,r.get(1)?))).optional()?;
        let (expected, actual) = counts.context("The live branch is no longer available.")?;
        ensure!(
            expected == actual,
            "The branch is still downloading. Try again after sync."
        );
        Ok(())
    }

    pub(crate) fn next_edit(&self, after: i64) -> Result<Option<(i64, Vec<u8>)>> {
        // A switch can only select a complete base. Any change produced by the
        // current scan must therefore be in this draft's own append stream.
        if !self.1.is_empty() {
            return Ok(self
                .0
                .query_row(
                    "SELECT seq,data FROM live_edits WHERE branch=? AND seq>? ORDER BY seq LIMIT 1",
                    params![self.1, after],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?);
        }
        Ok(self
            .0
            .query_row(
                "SELECT seq,data FROM live_events WHERE seq>? ORDER BY seq LIMIT 1",
                [after],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::CHANGE;
    use coset_core::Replica;
    use tempfile::tempdir;

    #[test]
    fn a_blob_cannot_accidentally_open_a_branch() -> Result<()> {
        let dir = tempdir()?;
        let store = Store::open(dir.path())?;
        store.enable_branches(&RecordKey::fresh())?;
        let mut data = PREFIX.to_vec();
        data.extend_from_slice(&[0; 96]);
        assert!(store.append(ASSET, &data, None)?);
        assert!(matches!(store.packet(&data)?, Packet::Asset));
        assert_eq!(store.asset(&digest(&data))?, Some(data));
        let foreign = tempdir()?;
        let other = Store::open(foreign.path())?;
        other.enable_branches(&RecordKey::fresh())?;
        let encoded = other.wrap(EDIT, &uid(), b"test")?;
        assert!(matches!(store.packet(&encoded)?, Packet::Asset));
        assert!(store.append(ASSET, &encoded, None)?);
        assert_eq!(store.branches()?.len(), 1);
        assert!(store.load()?.entries()?.is_empty());
        Ok(())
    }

    #[test]
    fn a_partial_fork_waits_for_its_base_and_never_uses_an_unrelated_change() -> Result<()> {
        let first = tempdir()?;
        let second = tempdir()?;
        let a = Store::open(first.path())?;
        let mut b = Store::open(second.path())?;
        let key = RecordKey::fresh();
        a.enable_branches(&key)?;
        b.enable_branches(&key)?;
        let mut source = Replica::new();
        let id = source.new_text("main.tex", "Base")?;
        let initial = source.snapshot();
        a.append(CHANGE, &initial, None)?;
        let fork = a.fork_for("proof", None)?;
        a.publish_fork(&fork)?;
        let packet = a.next(1, "")?.unwrap();
        b.append(ASSET, &packet.bytes, Some("relay"))?;
        let mut unrelated = Replica::new();
        unrelated.new_text("other.tex", "Later on main")?;
        b.append(CHANGE, &unrelated.snapshot(), None)?;
        assert!(b.fork_heads(&fork.branch.id).is_err());
        assert!(b.select_branch(&fork.branch.id).is_err());
        assert!(b.branch_id().is_empty());
        b.append(CHANGE, &initial, Some("relay"))?;
        assert_eq!(b.fork_heads(&fork.branch.id)?, source.version());
        assert!(b.branch_id().is_empty());
        b.select_branch(&fork.branch.id)?;
        let mut doc = b.load()?;
        assert_eq!(doc.entries()?.len(), 1);
        assert_eq!(doc.text(&id)?, "Base");
        b.checkpoint(&mut doc)?;
        let prior = doc.version();
        doc.splice(&id, 4, 0, " plus proof")?;
        let edit = doc.delta(&prior)?;
        b.append(CHANGE, &edit, None)?;
        assert!(b.contains(CHANGE, &digest(&edit))?);
        assert!(b.contains(CHANGE, &digest(&initial))?);
        let nested = b.fork_for("nested", None)?;
        b.publish_fork(&nested)?;
        assert_eq!(b.fork_heads(&nested.branch.id)?, doc.version());
        b.select_branch(&nested.branch.id)?;
        assert!(b.contains(CHANGE, &digest(&edit))?);
        assert_eq!(b.load()?.text(&id)?, "Base plus proof");
        b.select_branch("")?;
        assert!(b.fork_heads(&nested.branch.id).is_err());
        assert!(!b.contains(CHANGE, &digest(&edit))?);
        assert_eq!(b.load()?.text(&id)?, "Base");
        Ok(())
    }
}

#[cfg(test)]
mod publication_tests {
    use super::*;
    use crate::store::CHANGE;
    use coset_core::Replica;

    #[test]
    fn publish_and_republish_preserve_nested_branches_and_journal() -> Result<()> {
        let source = tempfile::tempdir()?;
        let mut a = Store::open(source.path())?;
        let mut doc = Replica::new();
        let id = doc.new_text("main.tex", "Base")?;
        a.append(CHANGE, &doc.snapshot(), Some("previous-room"))?;
        let mut paths = Vec::new();
        for name in ["proof", "nested"] {
            let fork = a.fork_for(name, None)?;
            a.publish_fork(&fork)?;
            a.select_branch(&fork.branch.id)?;
            let before = doc.version();
            doc.update(&id, name)?;
            a.append(CHANGE, &doc.delta(&before)?, None)?;
            paths.push(fork.branch.id.clone());
        }
        let count = a.latest()?;
        for _ in 0..2 {
            let key = RecordKey::fresh();
            let tx = a.write_transaction()?;
            a.prepare_room(&key)?;
            tx.commit()?;
            assert_eq!(a.latest()?, count);
            assert_eq!(a.load()?.text(&id)?, "nested");
            let destination = tempfile::tempdir()?;
            let mut b = Store::open(destination.path())?;
            b.enable_branches(&key)?;
            let mut at = 0;
            while let Some(record) = a.next(at, "previous-room")? {
                b.append(record.kind, &record.bytes, Some("new-room"))?;
                at = record.seq;
            }
            assert_eq!(b.latest()?, count);
            assert_eq!(b.load()?.text(&id)?, "Base");
            b.select_branch(&paths[0])?;
            assert_eq!(b.load()?.text(&id)?, "proof");
            b.select_branch(&paths[1])?;
            assert_eq!(b.load()?.text(&id)?, "nested");
            assert_eq!(b.load()?.version(), doc.version());
        }
        Ok(())
    }
}
