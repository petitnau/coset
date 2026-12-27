//! Persistent, append-only operations. Disk projection has its own checkpoint.
//! A crashed writer can replay all committed changes even if the editor or
//! relay had not yet seen the acknowledgement.
use anyhow::{ensure, Context, Result};
use coset_core::{digest, Replica};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{de::DeserializeOwned, Serialize};
use std::path::Path;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as i64
}

pub use coset_core::records::{ASSET, CHANGE, MAX_ASSET, MAX_CHANGE, PRESENCE};

#[derive(Debug)]
pub struct Record {
    pub seq: i64,
    pub kind: u8,
    pub bytes: Vec<u8>,
}
pub struct Store(pub Connection, pub(crate) String);

#[derive(Clone, Copy)]
pub(crate) enum Origin<'a> {
    Local,
    Remote(&'a str),
    External,
    Restore(Option<&'a str>),
}

impl Store {
    /// The folder worker and the receipt worker have separate WAL connections.
    /// Reserve the write slot before the first read of a read-modify-write.
    /// Upgrading a deferred read after another writer starts can fail with
    /// SQLITE_BUSY immediately, even with a busy timeout. Read-only history
    /// snapshots remain deferred and do not contend for this slot.
    pub(crate) fn write_transaction(&self) -> rusqlite::Result<rusqlite::Transaction<'_>> {
        rusqlite::Transaction::new_unchecked(&self.0, rusqlite::TransactionBehavior::Immediate)
    }

    pub fn open(home: &Path) -> Result<Self> {
        let c = Connection::open(home.join("replica.sqlite"))?;
        c.busy_timeout(Duration::from_secs(8))?;
        c.execute_batch("PRAGMA journal_mode=WAL;
            PRAGMA synchronous=FULL;
            PRAGMA foreign_keys=ON;
            CREATE TABLE IF NOT EXISTS events (
                seq INTEGER PRIMARY KEY,
                kind INTEGER NOT NULL,
                hash TEXT NOT NULL,
                data BLOB NOT NULL,
                source TEXT,
                UNIQUE(kind,hash)
            );
            CREATE INDEX IF NOT EXISTS local_events ON events(seq) WHERE source IS NULL;
            CREATE TABLE IF NOT EXISTS event_info (
                seq INTEGER PRIMARY KEY REFERENCES events(seq),
                recorded INTEGER NOT NULL,
                origin TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS shared_order (
                position INTEGER PRIMARY KEY,
                event INTEGER UNIQUE NOT NULL REFERENCES events(seq),
                received INTEGER, uploader TEXT
            );
            CREATE TABLE IF NOT EXISTS ignored_reviews(position INTEGER PRIMARY KEY);
            CREATE TABLE IF NOT EXISTS reviews (
                token TEXT PRIMARY KEY, id TEXT NOT NULL, path TEXT NOT NULL,
                hash TEXT NOT NULL, recorded INTEGER NOT NULL,
                UNIQUE(id,path,hash)
            );
            -- Private pending files. This is intentionally outside events,
            -- assets, snapshots, shared_order and all upload queries.
            CREATE TABLE IF NOT EXISTS external_files (
                id TEXT PRIMARY KEY, proposal TEXT NOT NULL, data BLOB
            );
            CREATE TABLE IF NOT EXISTS incoming_files (
                id TEXT PRIMARY KEY, seq INTEGER NOT NULL REFERENCES events(seq)
            );
            CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS snapshot (id INTEGER PRIMARY KEY CHECK(id=1),seq INTEGER NOT NULL,data BLOB NOT NULL);")?;
        crate::branches::initialize(&c)?;
        let mut store = Self(c, String::new());
        store.1 = store.get("live_branch")?.unwrap_or_default();
        crate::branches::select_history(&store.0, &store.1)?;
        Ok(store)
    }
    pub fn get<T: DeserializeOwned>(&self, key: &str) -> Result<Option<T>> {
        let opt: Option<String> = self
            .0
            .query_row("SELECT value FROM meta WHERE key=?", [key], |r| r.get(0))
            .optional()?;
        Ok(opt.map(|s| serde_json::from_str(&s)).transpose()?)
    }
    pub fn set<T: Serialize + ?Sized>(&self, key: &str, value: &T) -> Result<()> {
        self.0.execute(
            "INSERT OR REPLACE INTO meta(key,value) VALUES (?,?)",
            params![key, serde_json::to_string(value)?],
        )?;
        Ok(())
    }
    pub fn delete(&self, key: &str) -> Result<()> {
        self.0.execute("DELETE FROM meta WHERE key=?", [key])?;
        Ok(())
    }
    pub fn latest(&self) -> Result<i64> {
        Ok(self
            .0
            .query_row("SELECT coalesce(max(seq),0) FROM events", [], |r| r.get(0))?)
    }
    /// The relay's order differs from local insertion order after offline
    /// writing. Map positions to existing rows without duplicating their data.
    pub(crate) fn shared_through(&self) -> Result<i64> {
        Ok(self.0.query_row(
            "SELECT max(coalesce((SELECT max(position) FROM shared_order),0),coalesce((SELECT max(position) FROM ignored_reviews),0))",
            [],
            |r| r.get(0),
        )?)
    }

    pub(crate) fn reset_order(&self, epoch: &str) -> Result<()> {
        self.0.execute("DELETE FROM shared_order", [])?;
        self.0.execute("DELETE FROM ignored_reviews", [])?;
        self.set("shared_epoch", &epoch)?;
        // Give in-flight readers a way to recognize even a same-epoch rebuild.
        self.set("shared_generation", &coset_core::uid())
    }

    pub(crate) fn map_receipt(
        &self,
        position: i64,
        kind: u8,
        hash: &str,
        receipt: Option<&crate::wire::Receipt>,
    ) -> Result<()> {
        let added = self.0.execute(
            "INSERT INTO shared_order(position,event,received,uploader)
             SELECT ?,seq,?,? FROM events WHERE kind=? AND hash=?",
            params![
                position,
                receipt.map(|r| r.received),
                receipt.map(|r| r.uploaded_by.as_str()),
                kind,
                hash
            ],
        )?;
        ensure!(added == 1, "Missing change for server receipt");
        Ok(())
    }

    pub fn contains(&self, kind: u8, hash: &str) -> Result<bool> {
        if kind == CHANGE && !self.1.is_empty() {
            // Look up a single candidate digest first. A full live_events
            // scan here would revisit the entire fork on every keystroke.
            return Ok(self.0.query_row(
                "SELECT EXISTS(SELECT 1 FROM live_edits WHERE branch=?1 AND hash=?2)
                    OR EXISTS(SELECT 1 FROM live_inherited b JOIN events e ON e.hash=b.packet
                        WHERE b.branch=?1 AND b.packet=?2 AND e.kind=1)
                    OR EXISTS(SELECT 1 FROM live_edits d JOIN events e ON e.seq=d.seq
                        JOIN live_inherited b ON b.packet=e.hash AND b.branch=?1 WHERE d.hash=?2)",
                params![self.1, hash],
                |r| r.get(0),
            )?);
        }
        self.contains_packet(kind, hash)
    }

    pub(crate) fn contains_packet(&self, kind: u8, hash: &str) -> Result<bool> {
        Ok(self.0.query_row(
            "SELECT EXISTS(SELECT 1 FROM events WHERE kind=? AND hash=?)",
            params![kind, hash],
            |r| r.get(0),
        )?)
    }
    pub fn next_review(&self, seq: i64) -> Result<Option<Record>> {
        Ok(self.0.query_row("SELECT seq,kind,data FROM events WHERE seq>? AND source IS NULL ORDER BY seq LIMIT 1",[seq],
            |r|Ok(Record{seq:r.get(0)?,kind:r.get(1)?,bytes:r.get(2)?})).optional()?)
    }

    pub fn next(&self, seq: i64, source: &str) -> Result<Option<Record>> {
        Ok(self.0.query_row("SELECT seq,kind,data FROM events WHERE seq>? AND (source IS NULL OR source<>?) ORDER BY seq LIMIT 1", params![seq,source],
            |r|Ok(Record{seq:r.get(0)?,kind:r.get(1)?,bytes:r.get(2)?})).optional()?)
    }
    pub fn asset(&self, hash: &str) -> Result<Option<Vec<u8>>> {
        Ok(self
            .0
            .query_row(
                "SELECT data FROM events WHERE kind=2 AND hash=?",
                [hash],
                |r| r.get(0),
            )
            .optional()?)
    }
    pub fn append(&self, kind: u8, bytes: &[u8], source: Option<&str>) -> Result<bool> {
        self.commit_event(
            kind,
            bytes,
            source.map_or(Origin::Local, Origin::Remote),
            &[],
        )
    }

    pub(crate) fn commit_event(
        &self,
        kind: u8,
        bytes: &[u8],
        origin: Origin<'_>,
        incoming_files: &[&str],
    ) -> Result<bool> {
        if kind == CHANGE && !self.1.is_empty() {
            let packet = self.wrap_edit(bytes)?;
            return self.commit_packet(ASSET, &packet, origin, incoming_files);
        }
        self.commit_packet(kind, bytes, origin, incoming_files)
    }

    pub(crate) fn commit_packet(
        &self,
        kind: u8,
        bytes: &[u8],
        origin: Origin<'_>,
        incoming_files: &[&str],
    ) -> Result<bool> {
        ensure!(matches!(kind, CHANGE | ASSET), "Invalid persistent record");
        ensure!(
            bytes.len() <= if kind == ASSET { MAX_ASSET } else { MAX_CHANGE },
            "Record too large"
        );
        // Metadata describes receipt on this computer, never an inferred author or
        // time of composition. Old helpers can continue inserting just events.
        let (source, label) = match origin {
            Origin::Local => (None, "local"),
            Origin::External => (None, "external"),
            Origin::Remote(epoch) => (Some(epoch), "remote"),
            Origin::Restore(_) => (None, "restore"),
        };
        // An external review commits its paper edit, any figure and the
        // projection handoff in one enclosing transaction.
        let outer = if self.0.is_autocommit() {
            Some(self.write_transaction()?)
        } else {
            None
        };
        let tx = &self.0;
        let inserted = tx.execute(
            "INSERT OR IGNORE INTO events(kind,hash,data,source) VALUES(?,?,?,?)",
            params![kind, digest(bytes), bytes, source],
        )? != 0;
        let seq = tx.last_insert_rowid();
        let branch_change = if inserted && kind == ASSET {
            self.index_packet(seq, bytes)?
        } else {
            false
        };
        if inserted && (kind == CHANGE || branch_change) {
            tx.execute(
                "INSERT INTO event_info(seq,recorded,origin) VALUES(?,?,?)",
                params![seq, now_ms(), label],
            )?;
            for id in incoming_files {
                tx.execute(
                    "INSERT INTO incoming_files(id,seq) VALUES(?,?)
                            ON CONFLICT(id) DO UPDATE SET seq=excluded.seq",
                    params![id, seq],
                )?;
            }
        }
        if let Origin::Restore(Some(token)) = origin {
            ensure!(
                inserted && tx.execute("DELETE FROM reviews WHERE token=?", [token])? == 1,
                "The proposed save has already been reviewed."
            );
        }
        if let Some(tx) = outer {
            tx.commit()?;
        }
        Ok(inserted)
    }
    fn load_checkpoint(&self) -> Result<Option<(i64, Vec<u8>)>> {
        if self.1.is_empty() {
            return Ok(self
                .0
                .query_row("SELECT seq,data FROM snapshot WHERE id=1", [], |r| {
                    Ok((r.get(0)?, r.get(1)?))
                })
                .optional()?);
        }
        let own = self
            .0
            .query_row(
                "SELECT seq,data FROM live_snapshots WHERE branch=?",
                [&self.1],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?;
        if own.is_some() {
            return Ok(own);
        }
        // A newly downloaded branch can share thousands of edits with main.
        // Sequence numbers are global, including inactive drafts. The prefix
        // must match in BOTH directions: never leak newer main edits into a
        // fork or skip branch edits that arrived before the checkpoint.
        Ok(self
            .0
            .query_row(
                "SELECT s.seq,s.data FROM snapshot s WHERE s.id=1
             AND NOT EXISTS (SELECT seq FROM events WHERE kind=1 AND seq<=s.seq
                             EXCEPT SELECT seq FROM live_events WHERE seq<=s.seq)
             AND NOT EXISTS (SELECT seq FROM live_events WHERE seq<=s.seq
                             EXCEPT SELECT seq FROM events WHERE kind=1 AND seq<=s.seq)",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .optional()?)
    }

    pub fn load(&self) -> Result<Replica> {
        let (seq, doc) = match self.load_checkpoint()? {
            Some((seq, data)) => (
                seq,
                Replica::load(&data).context("Corrupt local checkpoint")?,
            ),
            None => (0, Replica::new()),
        };
        self.replay(
            doc,
            "SELECT data,hash FROM live_events WHERE seq>? ORDER BY seq",
            [seq],
        )
    }

    /// The fork is a set of transport digests, not a prefix of the local
    /// journal. Use the parent's view so an unrelated packet cannot fill a gap.
    pub(crate) fn fork_heads(&self, child: &str) -> Result<coset_core::Version> {
        self.verify_branch(child)?;
        let complete: bool = self.0.query_row(
            "SELECT expected=(SELECT count(*) FROM live_events e JOIN live_inherited b
                ON e.packet=b.packet WHERE b.branch=?1)
             FROM live_forks WHERE id=?1 AND parent=?2",
            params![child, self.branch_id()],
            |row| row.get(0),
        )?;
        ensure!(
            complete,
            "The original fork is missing changes on this computer. Reconnect and finish syncing."
        );
        let mut base = self.replay(
            Replica::new(),
            "SELECT e.data,e.hash FROM live_events e JOIN live_inherited b ON e.packet=b.packet
             WHERE b.branch=? ORDER BY e.seq",
            [child],
        )?;
        ensure!(
            !base.missing_dependencies(),
            "The original fork is incomplete. Reconnect and finish syncing."
        );
        Ok(base.version())
    }

    fn replay(
        &self,
        mut doc: Replica,
        sql: &str,
        params: impl rusqlite::Params,
    ) -> Result<Replica> {
        let mut stmt = self.0.prepare(sql)?;
        let mut rows = stmt.query(params)?;
        let mut page = Vec::new();
        let mut size = 0;
        while let Some(row) = rows.next()? {
            let data: Vec<u8> = row.get(0)?;
            ensure!(
                digest(&data) == row.get_ref(1)?.as_str()?,
                "A saved change failed its integrity check. Keep a copy of the project and its local history."
            );
            size += data.len();
            page.push(data);
            if page.len() >= 1024 || size >= 4 * 1024 * 1024 {
                doc.replay_journal(&page)
                    .context("Cannot replay local changes")?;
                page.clear();
                size = 0;
            }
        }
        doc.replay_journal(&page)
            .context("Cannot replay local changes")?;
        Ok(doc)
    }
    pub fn checkpoint(&self, doc: &mut Replica) -> Result<()> {
        if doc.missing_dependencies() {
            return Ok(());
        }
        self.save_checkpoint(&doc.snapshot()).map(drop)
    }

    pub(crate) fn save_checkpoint(&self, snapshot: &[u8]) -> Result<i64> {
        let seq = self.latest()?;
        if !self.1.is_empty() {
            self.0.execute(
                "INSERT OR REPLACE INTO live_snapshots(branch,seq,data) VALUES(?,?,?)",
                params![self.1, seq, snapshot],
            )?;
            return Ok(seq);
        }
        self.0.execute(
            "INSERT OR REPLACE INTO snapshot(id,seq,data) VALUES(1,?,?)",
            params![seq, snapshot],
        )?;
        Ok(seq)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn receipt_cannot_invalidate_private_review_between_check_and_removal() -> Result<()> {
        let home = tempdir()?;
        let folder = Store::open(home.path())?;
        let network = Store::open(home.path())?;
        // Simulate the receipt connection trying to write at exactly the
        // point the folder has verified the candidate but not yet removed it.
        // No sleeps and no dependence on the scheduler or the relay.
        network.0.busy_timeout(Duration::ZERO)?;
        let mut doc = Replica::new();
        doc.new_text("main.tex", "A")?;
        let event = doc.snapshot();
        folder.append(CHANGE, &event, None)?;
        folder.0.execute(
            "INSERT INTO external_files(id,proposal,data) VALUES ('old','{}',NULL)",
            [],
        )?;
        let send = || network.map_receipt(1, CHANGE, &digest(&event), None);
        let tx = folder.write_transaction()?;
        let private: Option<Vec<u8>> = tx.query_row(
            "SELECT data FROM external_files WHERE id='old'",
            [],
            |row| row.get(0),
        )?;
        assert!(private.is_none());
        assert_eq!(network.latest()?, 1); // WAL readers can still run.
        let receipt = send();
        tx.execute("DELETE FROM external_files WHERE id='old'", [])?;
        folder.set("projection", &"checked")?;
        tx.commit()?;
        let busy = receipt.unwrap_err();
        assert_eq!(
            busy.downcast_ref::<rusqlite::Error>()
                .and_then(rusqlite::Error::sqlite_error_code),
            Some(rusqlite::ErrorCode::DatabaseBusy)
        );
        // Production uses the busy timeout to wait. Here retry explicitly
        // after commit, then check both outcomes without another paper edit.
        send()?;
        assert_eq!(folder.shared_through()?, 1);
        assert_eq!(folder.latest()?, 1);
        assert_eq!(
            network.get::<String>("projection")?.as_deref(),
            Some("checked")
        );
        assert_eq!(
            network
                .0
                .query_row("SELECT count(*) FROM external_files", [], |row| row
                    .get::<_, i64>(0))?,
            0
        );
        Ok(())
    }

    #[test]
    fn a_fork_reuses_only_an_identical_main_prefix() -> Result<()> {
        let home = tempdir()?;
        let mut store = Store::open(home.path())?;
        let mut main = Replica::new();
        let id = main.new_text("main.tex", "A")?;
        store.append(CHANGE, &main.snapshot(), None)?;
        store.checkpoint(&mut main)?;
        let mut proof = main.fork();
        let start = proof.version();
        let fork = store.fork_for("proof", None)?;
        store.publish_fork(&fork)?;
        store.select_branch(&fork.branch.id)?;
        assert_eq!(store.load_checkpoint()?.unwrap().0, 1);
        proof.splice(&id, 1, 0, "B")?;
        store.append(CHANGE, &proof.delta(&start)?, None)?;
        assert_eq!(store.load()?.version(), proof.version());

        // The global checkpoint sequence can cover events from an inactive
        // branch that are absent from the checkpoint's actual document.
        store.select_branch("")?;
        store.checkpoint(&mut main)?;
        store.select_branch(&fork.branch.id)?;
        assert!(store.load_checkpoint()?.is_none());
        assert_eq!(store.load()?.text(&id)?, "AB");
        let nested = store.fork_for("nested", None)?;
        store.publish_fork(&nested)?;
        store.select_branch(&nested.branch.id)?;
        assert!(store.load_checkpoint()?.is_none());
        assert_eq!(store.load()?.version(), proof.version());
        store.checkpoint(&mut proof)?;
        assert!(store.load_checkpoint()?.is_some());

        // In the other direction, main can have advanced without the fork.
        store.select_branch("")?;
        let sibling = store.fork_for("sibling", None)?;
        store.publish_fork(&sibling)?;
        main.splice(&id, 1, 0, "C")?;
        store.append(CHANGE, &main.delta(&start)?, None)?;
        store.checkpoint(&mut main)?;
        store.select_branch(&sibling.branch.id)?;
        assert!(store.load_checkpoint()?.is_none());
        assert_eq!(store.load()?.text(&id)?, "A");
        store.select_branch(&nested.branch.id)?;
        assert_eq!(store.load()?.text(&id)?, "AB");
        store.select_branch("")?;
        assert_eq!(store.load()?.text(&id)?, "AC");
        Ok(())
    }

    #[test]
    fn replay_crosses_pages_and_preserves_out_of_order_dependencies() -> Result<()> {
        let home = tempdir()?;
        let store = Store::open(home.path())?;
        let mut doc = Replica::new();
        let id = doc.new_text("main.tex", "π")?;
        store.append(CHANGE, &doc.snapshot(), None)?;
        for i in 1..1023 {
            let before = doc.version();
            doc.splice(&id, i, 0, "x")?;
            store.append(CHANGE, &doc.delta(&before)?, None)?;
        }
        let before = doc.version();
        doc.splice(&id, 0, 0, "α")?;
        let earlier = doc.delta(&before)?;
        let before = doc.version();
        doc.splice(&id, 0, 0, "β")?;
        store.append(CHANGE, &doc.delta(&before)?, None)?;
        assert!(store.load()?.missing_dependencies());
        store.append(CHANGE, &earlier, None)?;
        let mut loaded = store.load()?;
        assert!(!loaded.missing_dependencies());
        assert_eq!(loaded.version(), doc.version());
        assert_eq!(loaded.text(&id)?, doc.text(&id)?);
        store
            .0
            .execute("UPDATE events SET data=x'00' WHERE seq=512", [])?;
        assert!(store
            .load()
            .err()
            .unwrap()
            .to_string()
            .contains("integrity"));
        Ok(())
    }
}
