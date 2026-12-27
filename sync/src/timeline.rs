//! Project History. Replay confirmed changes in relay order, independent of
//! the local folder's offline edits, asset transfers and private review queue.
//! A local-only folder uses its own journal order instead.
use crate::disk::{mkdir_private, target, Workspace};
use crate::store::{ASSET, MAX_ASSET};
use anyhow::{ensure, Context, Result};
use coset_core::{
    authorship::{valid_username, Authorship},
    digest,
    history::Activity,
    paths::{file_type, Policy},
    File, Replica, Version,
};
use coset_files::{create_new, public_path, PrivateTempDir};
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::Write;
use std::path::Path;

pub enum Query {
    List {
        expanded: bool,
        named: bool,
        sessions: bool,
        before: i64,
    },
    Files(Version),
    ReviewPoint(Option<Version>),
    File(Version, String),
    Asset {
        version: Option<Version>,
        id: String,
        hash: String,
    },
    Export(Version),
    ExportLocal,
    Stage {
        version: Option<Version>,
        root: std::path::PathBuf,
        extra: Vec<String>,
    },
}
pub struct Request {
    shared: bool,
    branch: String,
    through: i64,
    generation: String,
    query: Query,
}

pub fn version(v: &Value) -> Result<Version> {
    let ver: Version =
        serde_json::from_value(v["version"].clone()).context("Choose a project version.")?;
    ensure!(
        !ver.is_empty()
            && ver.len() <= 256
            && ver
                .iter()
                .all(|s| s.len() == 64 && s.bytes().all(|c| c.is_ascii_hexdigit())),
        "Invalid version reference."
    );
    Ok(ver)
}

impl Request {
    pub fn parse(folder: &Workspace, shared: bool, v: &Value) -> Result<Self> {
        let current = v["op"] == "stagePaper" && v.get("version").is_none();
        let shared = shared && v["op"] != "exportLocalCopy" && !current;
        let query = match v["op"].as_str() {
            Some("timeline") => Query::List {
                expanded: v["expanded"].as_bool().unwrap_or(false),
                named: v["named"].as_bool().unwrap_or(false),
                sessions: v["sessions"].as_bool().unwrap_or(false),
                before: v["before"].as_i64().unwrap_or(i64::MAX),
            },
            Some("versionFiles") => Query::Files(version(v)?),
            Some("reviewPoint") => Query::ReviewPoint(if v.get("version").is_some() {
                ensure!(
                    v["generation"].is_string(),
                    "Choose a review point from this history."
                );
                Some(version(v)?)
            } else {
                None
            }),
            Some("versionFile") => Query::File(
                version(v)?,
                v["id"].as_str().context("Missing file ID")?.to_owned(),
            ),
            Some("versionAsset") => {
                let id = v["id"].as_str().context("Missing file ID")?;
                let hash = v["hash"].as_str().context("Missing asset revision")?;
                let version = if v.get("version").is_some() {
                    Some(version(v)?)
                } else {
                    // Capture the current file before handing the job to the
                    // worker. A hash alone is never permission to read an asset.
                    ensure!(
                        folder.doc.entries()?.iter().any(|f| f.id == id
                            && f.blob.as_deref() == Some(hash)
                            && folder.file_is_allowed(&f.path)),
                        "The figure changed. Compare again."
                    );
                    None
                };
                Query::Asset {
                    version,
                    id: id.to_owned(),
                    hash: hash.to_owned(),
                }
            }
            Some("exportVersion") => Query::Export(version(v)?),
            Some("exportLocalCopy") => Query::ExportLocal,
            Some("stagePaper") => {
                let extra: Vec<String> = v
                    .get("extras")
                    .cloned()
                    .map(serde_json::from_value)
                    .transpose()?
                    .unwrap_or_default();
                ensure!(
                    current || extra.is_empty(),
                    "This version has no local extras."
                );
                Query::Stage {
                    version: if current { None } else { Some(version(v)?) },
                    root: folder.root.clone(),
                    extra,
                }
            }
            _ => anyhow::bail!("Unknown history operation"),
        };
        let db = &folder.store;
        let (generation, through) = if shared {
            let tx = db.0.unchecked_transaction()?;
            let generation = db.get::<String>("shared_generation")?.unwrap_or_default();
            let position = db.shared_through()?;
            tx.commit()?;
            (generation, position)
        } else {
            ("local".to_owned(), db.latest()?)
        };
        let branch = db.branch_id().to_owned();
        let generation = scoped(&branch, generation);
        if let Some(previous) = v["generation"].as_str() {
            ensure!(
                generation == previous,
                "The project history changed. Refresh versions."
            );
        }
        Ok(Self {
            shared,
            branch,
            through,
            generation,
            query,
        })
    }
}

fn scoped(branch: &str, generation: String) -> String {
    if branch.is_empty() {
        generation
    } else {
        format!("{generation}/{branch}")
    }
}

struct Step {
    position: i64,
    version: Version,
    activity: Activity,
    received: Option<i64>,
    uploader: Option<String>,
    writer: Option<Authorship>,
}
impl Step {
    fn named(&self) -> bool {
        matches!(self.activity, Activity::Named(_))
    }
    fn group(&self, next: &Self, sessions: bool) -> bool {
        let Some((a, b)) = self.writer.as_ref().zip(next.writer.as_ref()) else {
            return false;
        };
        matches!(self.activity, Activity::Edit | Activity::Suggestion)
            && next.activity == self.activity
            && self.uploader == next.uploader
            && (a.session == b.session || (a.username.is_some() && a.username == b.username))
            && if sessions {
                crate::history::same_session_time(self.received, next.received)
                    || (self.received.is_none()
                        && next.received.is_none()
                        && a.session == b.session)
            } else {
                self.received
                    .zip(next.received)
                    .is_some_and(|(a, b)| (0..=60_000).contains(&b.saturating_sub(a)))
            }
    }
    fn target(&self) -> &Version {
        match &self.activity {
            Activity::Named(mark) => &mark.version,
            _ => &self.version,
        }
    }
}

#[derive(Default)]
pub struct Index {
    generation: String,
    through: i64,
    doc: Replica,
    steps: Vec<Step>,
}

const SHARED: &str = "SELECT s.position,e.data,s.received,s.uploader,e.hash
    FROM shared_order s JOIN live_events e ON s.event=e.seq
    WHERE s.position>? AND s.position<=? ORDER BY s.position LIMIT 512";
const LOCAL: &str = "SELECT e.seq,e.data,i.recorded,NULL,e.hash
    FROM live_events e LEFT JOIN event_info i ON i.seq=e.seq
    WHERE e.seq>? AND e.seq<=? ORDER BY e.seq LIMIT 512";

impl Index {
    fn advance(&mut self, db: &Connection, req: &Request) -> Result<()> {
        if self.generation != req.generation || self.through > req.through {
            *self = Self {
                generation: req.generation.clone(),
                ..Self::default()
            };
        }
        let mut query = db.prepare(if req.shared { SHARED } else { LOCAL })?;
        while self.through < req.through {
            let mut rows = query.query(params![self.through, req.through])?;
            let mut items = Vec::new();
            let mut changes = Vec::new();
            let mut bytes = 0;
            while let Some(row) = rows.next()? {
                let data: Vec<u8> = row.get(1)?;
                ensure!(
                    digest(&data) == row.get_ref(4)?.as_str()?,
                    "A project change failed its integrity check."
                );
                let uploader = row
                    .get::<_, Option<String>>(3)?
                    .filter(|s| valid_username(s));
                items.push((row.get(0)?, row.get(2)?, uploader));
                bytes += data.len();
                changes.push(data);
                if bytes >= 4 * 1024 * 1024 {
                    break;
                }
            }
            drop(rows);
            if changes.is_empty() {
                self.through = req.through;
                break;
            }
            let points = self.doc.receive_project_history(&changes)?;
            for (((position, received, uploader), (version, activity)), data) in
                items.into_iter().zip(points).zip(&changes)
            {
                self.through = position;
                // A recovery can re-offer a name before its dependencies.
                // Keep its receipt in order even if Automerge deferred it.
                if !matches!(activity, Activity::Named(_))
                    && (version.is_empty()
                        || self.steps.last().is_some_and(|s| s.version == version))
                {
                    continue;
                }
                let writer = self.doc.record_writer(data, &version);
                let activity = if writer.as_ref().and_then(|w| w.operation) == Some("accept") {
                    Activity::Accepted
                } else {
                    activity
                };
                self.steps.push(Step {
                    position,
                    received,
                    uploader,
                    writer,
                    version,
                    activity,
                });
            }
        }
        if req.shared {
            let stored: Option<String> = db
                .query_row(
                    "SELECT value FROM meta WHERE key='shared_generation'",
                    [],
                    |r| r.get(0),
                )
                .optional()?;
            let current: String = stored
                .map(|s| serde_json::from_str(&s))
                .transpose()?
                .unwrap_or_default();
            ensure!(
                req.generation == scoped(&req.branch, current),
                "This project was reconnected. Refresh history."
            );
        }
        Ok(())
    }

    fn manifest(&mut self, version: &Version, policy: &Policy) -> Result<Vec<File>> {
        ensure!(
            self.steps
                .iter()
                .any(|s| s.target() == version || &s.version == version),
            "Unknown project version. Refresh history."
        );
        manifest(&mut self.doc, version, policy)
    }

    fn list(
        &mut self,
        policy: &Policy,
        before: i64,
        expanded: bool,
        named: bool,
        sessions: bool,
    ) -> Result<(Vec<Value>, bool)> {
        let mut end = self.steps.partition_point(|s| s.position < before);
        let mut list = Vec::new();
        // Reuse the manifest at the shared boundary of adjacent rows.
        let mut previous = None;
        while end > 0 {
            let item = &self.steps[end - 1];
            if (named && !item.named())
                || (item.named() && !self.doc.version_available(item.target()))
            {
                end -= 1;
                continue;
            }
            if list.len() >= 60 {
                return Ok((list, true));
            }
            let mut start = end - 1;
            // Keep the first project version and named versions separate.
            while !expanded
                && start > 1
                && (sessions || end - start < 100)
                && self.steps[start - 1].group(&self.steps[start], sessions)
            {
                start -= 1;
            }
            let has_prior = start > 0 && !self.steps[start - 1].version.is_empty();
            let (kind, name, paths) = match &item.activity {
                Activity::Named(mark) => {
                    previous = None;
                    ("named", Some(&mark.title), vec![])
                }
                event => {
                    let after = match previous.take() {
                        Some(files) => files,
                        None => manifest(&mut self.doc, &item.version, policy)?,
                    };
                    let prior = if has_prior {
                        manifest(&mut self.doc, &self.steps[start - 1].version, policy)?
                    } else {
                        vec![]
                    };
                    let (operation, paths) = describe(&prior, &after);
                    previous = Some(prior);
                    let kind = match event {
                        _ if !has_prior => "start",
                        Activity::External => "external",
                        Activity::Restore => "restore",
                        Activity::Suggestion => "suggest",
                        Activity::Comment => "discuss",
                        Activity::Accepted => "accept",
                        Activity::Closed => "close",
                        Activity::Reopened => "reopen",
                        Activity::Merge(_) => "merge",
                        _ => operation,
                    };
                    let name = match event {
                        Activity::Merge(source) => Some(source),
                        _ => None,
                    };
                    (kind, name, paths)
                }
            };
            let mut row = json!({"seq":item.position,"first":self.steps[start].position, "count":end-start,
                "version":item.target(),"kind":kind,"name":name,"received":item.received,
                "author":item.writer.as_ref().and_then(|w| w.username.as_deref()),
                "session":item.writer.as_ref().and_then(Authorship::session_label),
                "uploader":item.uploader,"paths":paths.iter().take(3).collect::<Vec<_>>(),
                "fileCount":paths.len()});
            if sessions {
                row["started"] = json!(self.steps[start].received);
            }
            if !item.named() && has_prior {
                row["prior"] = json!(self.steps[start - 1].version);
            }
            list.push(row);
            end = start;
        }
        Ok((list, false))
    }

    pub fn read(&mut self, path: &Path, req: &Request, policy: &Policy) -> Result<Value> {
        let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
        crate::branches::select_history(&db, &req.branch)?;
        self.advance(&db, req)?;
        let result = match &req.query {
            Query::List {
                expanded,
                named,
                sessions,
                before,
            } => {
                let (items, more) = self.list(policy, *before, *expanded, *named, *sessions)?;
                json!({"versions":items,"more":more,"through":self.through,
                    "generation":self.generation,"shared":req.shared})
            }
            Query::Files(version) => json!({"files":self.manifest(version,policy)?}),
            Query::ReviewPoint(previous) => self.review_point(previous.as_ref(), policy)?,
            Query::File(version, id) => {
                let item = self
                    .manifest(version, policy)?
                    .into_iter()
                    .find(|f| f.id == *id)
                    .context("This file is unavailable in that version.")?;
                let mut out = json!({"file":item});
                if item.is_text() {
                    out["text"] = json!(self.doc.text_at(id, version)?);
                }
                out
            }
            Query::Asset { version, id, hash } => {
                if let Some(version) = version {
                    ensure!(
                        self.manifest(version, policy)?
                            .iter()
                            .any(|f| f.id == *id && f.blob.as_ref() == Some(hash)),
                        "This figure is unavailable in that version."
                    );
                }
                let bytes = asset(&db, hash)?;
                // Bound expansion on the JSON bridge. Full fidelity assets
                // remain available through exportVersion and restoreFile.
                if bytes.len() <= 8 * 1024 * 1024 {
                    json!({"data":coset_core::encode(&bytes)})
                } else {
                    json!({"oversize":true})
                }
            }
            Query::Stage {
                version,
                root,
                extra,
            } => {
                let version = version.clone().unwrap_or_else(|| self.doc.version());
                let files = self.manifest(&version, policy)?;
                let dest = path
                    .parent()
                    .context("Missing private storage")?
                    .join("Exports");
                let info = export(&db, &dest, &files, &version, &mut self.doc)?;
                let snapshot = Path::new(info["folder"].as_str().context("Missing snapshot.")?);
                if let Err(e) = crate::paper::supplement(root, snapshot, extra, policy) {
                    let _ = std::fs::remove_dir_all(snapshot);
                    return Err(e);
                }
                info
            }
            Query::Export(_) | Query::ExportLocal => {
                let local;
                let version = if let Query::Export(version) = &req.query {
                    version
                } else {
                    local = self.doc.version();
                    &local
                };
                let files = self.manifest(version, policy)?;
                let dest = path
                    .parent()
                    .context("Missing private storage")?
                    .join("Recovered");
                export(&db, &dest, &files, version, &mut self.doc)?
            }
        };
        Ok(result)
    }

    // A named step can refer to an older version. The review boundary is the
    // actual merged state at the receipt, never the named step's target.
    fn review_point(&mut self, previous: Option<&Version>, policy: &Policy) -> Result<Value> {
        let last = self
            .steps
            .iter()
            .rev()
            .find(|step| !step.version.is_empty())
            .context("No confirmed version of this branch is available yet.")?;
        let latest = last.version.clone();
        let mut result = json!({"generation":self.generation, "through":self.through,
            "seq":last.position, "version":latest, "received":last.received, "files":[]});
        let Some(previous) = previous else {
            return Ok(result);
        };
        let mut before = self
            .manifest(previous, policy)?
            .into_iter()
            .map(|file| (file.id.clone(), file))
            .collect::<BTreeMap<_, _>>();
        let mut rows = vec![];
        for file in self.manifest(&latest, policy)? {
            let old = before.remove(&file.id);
            if old.as_ref() == Some(&file) {
                continue;
            }
            // Content identity outlives the event stamp. Typing followed
            // by deleting the same sentence must disappear from this view.
            let content = match &old {
                Some(earlier) if earlier.is_text() && file.is_text() => {
                    self.doc.text_at(&file.id, previous)? != self.doc.text_at(&file.id, &latest)?
                }
                Some(earlier) => {
                    earlier.blob != file.blob || earlier.alternatives != file.alternatives
                }
                None => true,
            };
            if !content
                && old.as_ref().is_some_and(|earlier| {
                    earlier.path == file.path && earlier.conflicted == file.conflicted
                })
            {
                continue;
            }
            rows.push(json!({"before":old, "after":file, "content":content}));
        }
        for file in before.values() {
            rows.push(json!({"before":file, "after":null,"content":true}));
        }
        result["files"] = Value::Array(rows);
        Ok(result)
    }
}

fn manifest(doc: &mut Replica, version: &Version, policy: &Policy) -> Result<Vec<File>> {
    let mut files = doc.entries_at(version)?;
    files.retain(|f| policy.allowed(&f.path) && file_type(&f.path) == Some(!f.is_text()));
    Ok(files)
}

fn describe(before: &[File], after: &[File]) -> (&'static str, Vec<String>) {
    let mut prior = before
        .iter()
        .map(|f| (&f.id, f))
        .collect::<BTreeMap<_, _>>();
    let mut paths = Vec::new();
    let mut action = "edit";
    for f in after {
        match prior.remove(&f.id) {
            Some(old) if old == f => continue,
            Some(old) if old.path != f.path => action = "rename",
            None => action = "create",
            _ => {}
        }
        paths.push(f.path.clone());
    }
    for f in prior.values() {
        action = "delete";
        paths.push(f.path.clone());
    }
    if paths.len() != 1 {
        action = "edit";
    }
    (action, paths)
}

fn asset(db: &Connection, hash: &str) -> Result<Vec<u8>> {
    let bytes: Vec<u8> = db
        .query_row(
            "SELECT data FROM events WHERE kind=? AND hash=?",
            params![ASSET, hash],
            |r| r.get(0),
        )
        .optional()?
        .context("Waiting for the asset. Try again after sync.")?;
    ensure!(
        bytes.len() <= MAX_ASSET && digest(&bytes) == hash,
        "Could not verify the asset."
    );
    Ok(bytes)
}

fn export(
    db: &Connection,
    destination: &Path,
    files: &[File],
    version: &Version,
    doc: &mut Replica,
) -> Result<Value> {
    ensure!(!files.is_empty(), "No included files in this version.");
    mkdir_private(destination)?;
    // A brand new folder every time. Never target a user-supplied path, open
    // an existing file for writing, or expose a partial export as a success.
    let folder = PrivateTempDir::new(destination, "Coset version ")?;
    for f in files {
        let data = if let Some(hash) = &f.blob {
            asset(db, hash).with_context(|| format!("Cannot save {}", f.path))?
        } else {
            let text = doc.text_at(&f.id, version)?;
            ensure!(
                text.len() <= 4 * 1024 * 1024 && !text.contains('\0'),
                "Invalid historical text."
            );
            text.into_bytes()
        };
        let path = target(folder.path(), &f.path, true)?;
        let mut writer = create_new(&path, false)?;
        writer.write_all(&data)?;
        writer.sync_all()?;
    }
    let path = public_path(folder.path())?;
    folder.keep();
    Ok(json!({"folder":path,"count":files.len()}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::store::{Store, CHANGE};

    #[test]
    fn deferred_name_becomes_readable_with_its_dependencies() -> Result<()> {
        let home = tempfile::tempdir()?;
        let path = home.path().join("replica.sqlite");
        let store = Store::open(home.path())?;
        let mut writer = Replica::new();
        let id = writer.new_text("chapter.tex", "A later proof.")?;
        let seed = writer.delta(&vec![])?;
        let version = writer.version();
        let name = writer.bookmark(version.clone(), "Draft")?;
        let policy = Policy::parse("")?;
        let mut index = Index::default();
        let mut req = Request {
            shared: false,
            branch: String::new(),
            generation: "local".into(),
            through: 1,
            query: Query::List {
                expanded: false,
                named: false,
                sessions: true,
                before: i64::MAX,
            },
        };
        store.append(CHANGE, &name, None)?;
        assert_eq!(index.read(&path, &req, &policy)?["versions"], json!([]));
        store.append(CHANGE, &seed, None)?;
        req.through = 2;
        let result = index.read(&path, &req, &policy)?;
        assert_eq!(result["versions"][0]["kind"], "start");
        assert_eq!(result["versions"][1]["name"], "Draft");
        assert_eq!(result["versions"][1]["version"], json!(version));
        req.query = Query::File(version, id);
        assert_eq!(index.read(&path, &req, &policy)?["text"], "A later proof.");
        Ok(())
    }
}
