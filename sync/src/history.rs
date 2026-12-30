//! Local, read-only views over the append-only change journal. Never rewind
//! the live document. A cold read only replays CHANGE records, skipping assets.
//! One bounded worker per active folder keeps replay off the sync event loop.
use crate::{disk::Workspace, timeline};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{
    authorship::{valid_username, Authorship},
    digest,
    history::{Activity, TextEdit},
    paths::Policy,
    Replica, Version,
};
use rusqlite::{params, Connection, OpenFlags};
use serde_json::{json, Value};
use std::cell::OnceCell;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{sync_channel, RecvTimeoutError, SyncSender};
use std::time::Duration;

#[derive(Default)]
pub struct Reader(Option<SyncSender<Job>>);

struct Job {
    id: String,
    branch: String,
    through: i64,
    shared: bool,
    rules: String,
    query: Query,
    reply: Box<dyn FnOnce(Result<Value>) + Send>,
}

enum Query {
    List {
        expanded: bool,
        before: i64,
        members: bool,
        sessions: bool,
    },
    Text(i64),
    Blame,
    Project(timeline::Request),
    Compare(crate::comparison::Request),
    Merge(crate::merge::Request),
    ProjectShare(crate::shared_git::ProjectShare),
}

impl Reader {
    pub fn submit(
        &mut self,
        folder: &Workspace,
        shared: bool,
        request: &Value,
        reply: impl FnOnce(Result<Value>) + Send + 'static,
    ) -> Result<()> {
        let id = request["id"].as_str().unwrap_or_default();
        let through = folder.store.latest()?;
        let query = if request["op"] == "previewProjectShare" {
            ensure!(!shared, "This project is already shared.");
            Query::ProjectShare(crate::shared_git::ProjectShare::snapshot(folder, request)?)
        } else if matches!(
            request["op"].as_str(),
            Some("previewMerge" | "mergeBranches" | "revertMerge" | "mergeGitAsset")
        ) {
            Query::Merge(crate::merge::Request::parse(folder, request)?)
        } else if matches!(
            request["op"].as_str(),
            Some("compareBranch" | "suggestBranch")
        ) {
            Query::Compare(crate::comparison::Request::parse(request)?)
        } else if matches!(
            request["op"].as_str(),
            Some("history" | "revision" | "blame")
        ) {
            ensure!(
                folder
                    .doc
                    .entries()?
                    .iter()
                    .any(|f| f.id == id && f.is_text() && folder.file_is_allowed(&f.path)),
                "Choose a source file in this project."
            );
            if request["op"] == "history" {
                Query::List {
                    expanded: request["expanded"].as_bool().unwrap_or(false),
                    before: request["before"].as_i64().unwrap_or(i64::MAX),
                    members: request["members"].as_bool().unwrap_or(false),
                    sessions: request["sessions"].as_bool().unwrap_or(false),
                }
            } else if request["op"] == "blame" {
                Query::Blame
            } else {
                Query::Text(request["revision"].as_i64().context("Missing revision")?)
            }
        } else {
            Query::Project(timeline::Request::parse(folder, shared, request)?)
        };
        if self.0.is_none() {
            self.0 = Some(start(folder.home.join("replica.sqlite"))?);
        }
        let job = Job {
            id: id.to_owned(),
            branch: folder.store.branch_id().to_owned(),
            through,
            shared,
            rules: folder.rules().to_owned(),
            query,
            reply: Box::new(reply),
        };
        self.0
            .as_ref()
            .unwrap()
            .try_send(job)
            .map_err(|_| anyhow::anyhow!("History is busy. Try again in a moment."))
    }
}

fn start(path: PathBuf) -> Result<SyncSender<Job>> {
    let (tx, rx) = sync_channel::<Job>(8);
    std::thread::Builder::new()
        .name("project-history".into())
        .spawn(move || {
            let mut index = Index::default();
            let mut project = timeline::Index::default();
            loop {
                let job = match rx.recv_timeout(Duration::from_secs(60)) {
                    Ok(job) => job,
                    Err(RecvTimeoutError::Disconnected) => return,
                    Err(RecvTimeoutError::Timeout) => {
                        index = Index::default();
                        project = timeline::Index::default();
                        continue;
                    }
                };
                let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| match &job
                    .query
                {
                    Query::ProjectShare(plan) => plan.preview(),
                    Query::Merge(request) => {
                        request.read(&path, &job.branch, &Policy::parse(&job.rules)?)
                    }
                    Query::Compare(request) => {
                        request.read(&path, &job.branch, &Policy::parse(&job.rules)?)
                    }
                    Query::Project(request) => {
                        project.read(&path, request, &Policy::parse(&job.rules)?)
                    }
                    _ => index.read(&path, &job),
                }))
                .unwrap_or_else(|_| Err(anyhow::anyhow!("Could not read this version safely.")));
                if result.is_err() {
                    index = Index::default();
                    project = timeline::Index::default();
                }
                (job.reply)(result);
            }
        })?;
    Ok(tx)
}

struct Revision {
    seq: i64,
    path: String,
    heads: Version,
    origin: String,
    recorded: Option<i64>,
    writer: Option<Authorship>,
    local: bool,
    edit: Option<TextEdit>,
    after_bookmark: bool,
    fingerprint: OnceCell<String>,
}

/// Times come from this computer's journal (file history) or the ordered receipt
/// stream (project history). They describe observed activity, not time worked.
pub(crate) fn same_session_time(first: Option<i64>, next: Option<i64>) -> bool {
    first
        .zip(next)
        .is_some_and(|(a, b)| (0..=600_000).contains(&b.saturating_sub(a)))
}

impl Revision {
    fn credit(&self, receipts: &Receipts) -> Value {
        let writer = self.writer.as_ref();
        json!({
            "seq": self.seq, "recorded": self.recorded,
            "author": writer.and_then(|w| w.username.as_deref()),
            "operation": writer.and_then(|w| w.operation),
            "session": writer.and_then(Authorship::session_label),
            "local": self.local,
            "uploader": receipts.get(&self.seq).and_then(|r| r.uploader.as_deref()),
        })
    }

    fn same_run(&self, next: &Self, sessions: bool) -> bool {
        let (Some(a), Some(b)) = (&self.edit, &next.edit) else {
            return false;
        };
        if self.path != next.path || self.origin != next.origin || self.local != next.local {
            return false;
        }
        if sessions {
            if next.after_bookmark {
                return false;
            }
            if self.recorded.is_some() {
                return a.same_session(b) && same_session_time(self.recorded, next.recorded);
            }
        }
        match (self.recorded, next.recorded) {
            (Some(t), Some(u)) => a.same_session(b) && (0..=15_000).contains(&u.saturating_sub(t)),
            (None, None) => a.consecutive(b),
            _ => false,
        }
    }

    fn grouped_with(&self, next: &Self, sessions: bool) -> bool {
        self.same_run(next, sessions)
            && (sessions
                || self.recorded.is_some()
                || self
                    .edit
                    .as_ref()
                    .zip(next.edit.as_ref())
                    .is_some_and(|(a, b)| a.continues(b)))
    }

    fn fingerprint(&self, doc: &mut Replica, id: &str) -> Result<&str> {
        if let Some(value) = self.fingerprint.get() {
            return Ok(value);
        }
        let hash = digest(doc.text_at(id, &self.heads)?.as_bytes());
        Ok(self.fingerprint.get_or_init(|| hash))
    }
}

struct Receipt {
    position: i64,
    uploader: Option<String>,
}

type Receipts = HashMap<i64, Receipt>;

// An upload can be acknowledged long after a local edit was indexed. Keep
// delivery metadata separate from the immutable, encrypted writer label.
fn receipts(path: &Path, job: &Job, first: i64, last: i64) -> Result<Receipts> {
    if !job.shared || first > last {
        return Ok(Receipts::new());
    }
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    let mut statement = db.prepare(
        "SELECT event, position, uploader FROM shared_order WHERE event BETWEEN ? AND ?",
    )?;
    let mut rows = statement.query(params![first, last])?;
    let mut result = Receipts::new();
    while let Some(row) = rows.next()? {
        let uploader = row
            .get::<_, Option<String>>(2)?
            .filter(|s| valid_username(s));
        result.insert(
            row.get(0)?,
            Receipt {
                position: row.get(1)?,
                uploader,
            },
        );
    }
    Ok(result)
}

/// Work backwards from a fixed page boundary. Keep insert/delete pairs
/// together, then look for exact returns to an earlier draft. An operation
/// balance can rule out a match but can never establish one. A rename,
/// writer change or marked save ends the search.
fn group(
    revs: &[Revision],
    end: usize,
    doc: &mut Replica,
    id: &str,
    checks: &mut usize,
    sessions: bool,
) -> Result<(usize, bool)> {
    let last = &revs[end - 1];
    let Some(edit) = &last.edit else {
        return Ok((end - 1, false));
    };
    let mut balance = edit.balance;
    let mut start = end - 1;
    let mut normal = None;
    let mut candidates = Vec::new();
    loop {
        let joins = start > 0 && revs[start - 1].grouped_with(&revs[start], sessions);
        if !joins {
            normal.get_or_insert(start);
            if balance == 0 && end - start > 1 && start > 0 && revs[start - 1].path == last.path {
                candidates.push(start);
            }
        }
        // A whole session has at most one net-zero candidate. With no
        // timestamps we require contiguous changes by the very same actor.
        // Old clients expect a fixed upper bound on the number of members.
        if start == 0
            || (!sessions && end - start == 100)
            || !revs[start - 1].same_run(&revs[start], sessions)
        {
            break;
        }
        start -= 1;
        balance += revs[start].edit.as_ref().unwrap().balance;
    }
    // Prefer one row for an entire undo/redo sequence. Bound full-text
    // reads per page, including for a long series of equal-sized rewrites.
    for candidate in candidates.into_iter().rev() {
        if *checks == 0 {
            break;
        }
        *checks -= 1;
        if last.fingerprint(doc, id)? == revs[candidate - 1].fingerprint(doc, id)? {
            return Ok((candidate, true));
        }
    }
    Ok((normal.unwrap_or(start), false))
}

#[derive(Default)]
struct Index {
    id: String,
    branch: String,
    through: i64,
    doc: Replica,
    marker: Option<(String, String)>,
    revisions: Vec<Revision>,
    bookmark: bool,
}

impl Index {
    fn advance(&mut self, path: &Path, id: &str, branch: &str, through: i64) -> Result<()> {
        if self.id != id || self.branch != branch || self.through > through {
            *self = Self {
                id: id.to_owned(),
                branch: branch.to_owned(),
                ..Self::default()
            };
        }
        if self.through == through {
            return Ok(());
        }
        let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        crate::branches::select_history(&db, branch)?;
        // A fixed upper bound gives a coherent view even as writers append.
        // Release the WAL read lock between batches for long papers.
        while self.through < through {
            let mut query = db.prepare(
                "SELECT e.seq,e.data,i.recorded,coalesce(i.origin,'legacy'),e.hash,e.source IS NULL
                 FROM live_events e LEFT JOIN event_info i ON e.seq=i.seq
                 WHERE e.seq>? AND e.seq<=? ORDER BY e.seq LIMIT 512",
            )?;
            let mut rows = query.query(params![self.through, through])?;
            let mut items = Vec::new();
            let mut changes = Vec::new();
            let mut bytes = 0;
            while let Some(row) = rows.next()? {
                let data: Vec<u8> = row.get(1)?;
                ensure!(
                    digest(&data) == row.get_ref(4)?.as_str()?,
                    "A saved change failed its integrity check. Keep a copy of the project and its local history."
                );
                bytes += data.len();
                items.push((
                    row.get(0)?,
                    row.get(2)?,
                    row.get::<_, String>(3)?,
                    row.get(5)?,
                ));
                changes.push(data);
                if bytes >= 4 * 1024 * 1024 {
                    break;
                }
            }
            drop(rows);
            if changes.is_empty() {
                self.through = through;
                break;
            }
            let points = self.doc.receive_history(id, &changes)?;
            for (((seq, recorded, origin, local), point), data) in
                items.into_iter().zip(points).zip(&changes)
            {
                self.through = seq;
                if point.marker == self.marker {
                    self.bookmark |= Activity::names_version(data);
                    continue;
                }
                if let Some((name, _)) = &point.marker {
                    let edit = if self.marker.as_ref().is_some_and(|(old, _)| old == name)
                        && matches!(origin.as_str(), "local" | "remote" | "legacy")
                    {
                        point.text_edit(data)
                    } else {
                        None
                    };
                    self.revisions.push(Revision {
                        seq,
                        path: name.clone(),
                        writer: self.doc.record_writer(data, &point.heads),
                        local,
                        heads: point.heads,
                        origin,
                        recorded,
                        edit,
                        after_bookmark: std::mem::take(&mut self.bookmark),
                        fingerprint: OnceCell::new(),
                    });
                }
                self.marker = point.marker;
            }
        }
        Ok(())
    }

    fn blame(&self, path: &Path, job: &Job, policy: &Policy) -> Result<Value> {
        let mut versions = HashMap::new();
        let mut by_seq = HashMap::new();
        for r in &self.revisions {
            if policy.allowed(&r.path) {
                if let Some(writer) = &r.writer {
                    versions.insert(writer.change, r.seq);
                    for h in &writer.accepted_steps {
                        versions.entry(*h).or_insert(r.seq);
                    }
                    by_seq.insert(r.seq, (r, writer));
                }
            }
        }
        let mut lines = self.doc.line_sources(&self.id, &versions)?;
        let receipts = receipts(path, job, 1, job.through)?;
        let mut labels = BTreeMap::new();
        let mut contributors = HashSet::new();
        for line in &mut lines {
            // Confirmed edits have the same ordering on every Mac. Include
            // unacknowledged edits using their local journal order.
            line.sort_unstable_by_key(|s| {
                std::cmp::Reverse(receipts.get(s).map_or((true, *s), |r| (false, r.position)))
            });
            contributors.clear();
            line.retain(|s| {
                let Some(&(r, writer)) = by_seq.get(s) else {
                    return false;
                };
                let key = writer.username.as_deref().ok_or(writer.session);
                if !contributors.insert(key) {
                    return false;
                }
                labels.entry(*s).or_insert_with(|| r.credit(&receipts));
                true
            });
            ensure!(
                line.len() <= 256 && labels.len() <= 100_000,
                "Too many edits to show line authors for this file."
            );
        }
        Ok(json!({
            "seq": job.through, "stamp": self.marker.as_ref().map(|(_,stamp)| stamp),
            "lines":lines, "revisions":labels.into_values().collect::<Vec<_>>(),
        }))
    }

    fn read(&mut self, path: &Path, job: &Job) -> Result<Value> {
        // Older revisions are immutable. More typing since the list was
        // opened shouldn't delay a read of an already indexed revision.
        let through = match job.query {
            Query::Text(seq) if seq > 0 && seq <= job.through => seq,
            _ => job.through,
        };
        if self.id != job.id
            || self.branch != job.branch
            || self.through < through
            || self.through > job.through
        {
            self.advance(path, &job.id, &job.branch, through)?;
        }
        let policy = Policy::parse(&job.rules)?;
        let revs = &self.revisions;
        match job.query {
            Query::Project(_) | Query::Compare(_) | Query::Merge(_) | Query::ProjectShare(_) => {
                unreachable!("routed to project index")
            }
            Query::Blame => self.blame(path, job, &policy),
            Query::Text(seq) => {
                let Ok(index) = revs.binary_search_by_key(&seq, |r| r.seq) else {
                    bail!("No such file revision on this computer.");
                };
                let revision = &revs[index];
                ensure!(
                    policy.allowed(&revision.path),
                    "That path is excluded on this computer."
                );
                let text = self.doc.text_at(&self.id, &revision.heads)?;
                let mut row = revision.credit(&receipts(path, job, seq, seq)?);
                row["seq"] = json!(job.through);
                row["revision"] = json!(seq);
                row["text"] = json!(text);
                row["path"] = json!(revision.path);
                Ok(row)
            }
            Query::List {
                expanded,
                before,
                members,
                sessions,
            } => {
                let mut end = revs.partition_point(|rev| rev.seq < before);
                let mut page = Vec::new();
                let mut more = false;
                let mut checks = 16;
                while end > 0 {
                    let r = &revs[end - 1];
                    if !policy.allowed(&r.path) {
                        end -= 1;
                        continue;
                    }
                    if page.len() >= 80 {
                        more = true;
                        break;
                    }
                    let (start, unchanged) = if expanded {
                        (end - 1, false)
                    } else {
                        group(revs, end, &mut self.doc, &self.id, &mut checks, sessions)?
                    };
                    page.push((start, end, unchanged));
                    end = start;
                }
                let first = page.last().map_or(1, |&(i, _, _)| revs[i].seq);
                let last = page.first().map_or(0, |&(_, i, _)| revs[i - 1].seq);
                let receipts = receipts(path, job, first, last)?;
                let mut result = Vec::with_capacity(page.len());
                for (start, end, unchanged) in page {
                    let r = &revs[end - 1];
                    let mut row = r.credit(&receipts);
                    row["first"] = json!(revs[start].seq);
                    row["path"] = json!(r.path);
                    row["origin"] = json!(r.origin);
                    row["count"] = json!(end - start);
                    if sessions {
                        row["started"] = json!(revs[start].recorded);
                    }
                    if revs[start..end].iter().any(|v| {
                        receipts.get(&v.seq).and_then(|r| r.uploader.as_ref())
                            != receipts.get(&r.seq).and_then(|r| r.uploader.as_ref())
                    }) {
                        row["uploader"] = Value::Null;
                    }
                    if unchanged {
                        row["unchangedSince"] = json!(revs[start - 1].seq);
                    }
                    if members && end - start > 1 {
                        row["members"] = Value::Array(
                            // A session can contain thousands of edits. Read
                            // the rest with expanded=true and before=oldest.
                            revs[start.max(end.saturating_sub(100))..end]
                                .iter()
                                .rev()
                                .map(|v| v.credit(&receipts))
                                .collect(),
                        );
                    }
                    result.push(row);
                }
                Ok(json!({"seq":job.through,"revisions":result,"more":more,
                    "stamp":self.marker.as_ref().map(|(_,stamp)| stamp)}))
            }
        }
    }
}
