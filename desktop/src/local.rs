//! Offline host for the shared session. Only existing local sources can be
//! changed. The service protocol, membership, branches and network are absent.
use super::{field, Journal, Session};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{
    decode, digest, encode,
    paths::{file_type, Policy},
    records::MAX_ASSET,
    Replica,
};
use coset_files::{
    folder_id, git_head, plain, private_directory, project_state, read_checked, read_policy,
    replace_source, require_local, target, TEXT_LIMIT,
};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use tempfile::NamedTempFile;

pub(super) struct Folder {
    root: PathBuf,
    home: PathBuf,
    registration: PathBuf,
    _lock: File,
    identity: (u64, u64),
    head: Option<String>,
    policy: Policy,
    files: BTreeMap<String, Source>,
    pdfs: BTreeSet<String>,
    changed: BTreeSet<String>,
}

struct Source {
    path: String,
    hash: String,
}

fn scan(
    root: &Path,
    prefix: &str,
    policy: &Policy,
    files: &mut Vec<String>,
    pdfs: &mut BTreeSet<String>,
) -> Result<()> {
    for entry in fs::read_dir(root.join(prefix))? {
        let entry = entry?;
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        let path = if prefix.is_empty() {
            name
        } else {
            format!("{prefix}/{name}")
        };
        let m = entry.metadata()?;
        if !plain(&m) || policy.skip(&path, m.is_dir()) {
            continue;
        }
        if m.is_dir() {
            scan(root, &path, policy, files, pdfs)?;
        } else if m.is_file() {
            match file_type(&path) {
                Some(false) => files.push(path),
                Some(true) if path.to_ascii_lowercase().ends_with(".pdf") => {
                    pdfs.insert(path);
                }
                _ => continue,
            }
            ensure!(
                files.len() + pdfs.len() <= 10_000,
                "Choose a smaller project folder."
            );
        }
    }
    Ok(())
}

impl Folder {
    fn open(root: &Path, state: &Path) -> Result<Self> {
        require_local(root)?;
        let root = coset_files::project_root(root)?;
        let identity = folder_id(&root)?;
        let head = git_head(&root)?;
        let policy = read_policy(&root)?;
        let state = coset_files::state_base(state, &root)?;
        let registration = project_state(&state, &root);
        let (home, lock) = coset_files::lock_folder(&state, identity)?;
        let folder = Self {
            root,
            home,
            registration,
            _lock: lock,
            identity,
            head,
            policy,
            files: BTreeMap::new(),
            pdfs: BTreeSet::new(),
            changed: BTreeSet::new(),
        };
        folder.check()?;
        Ok(folder)
    }

    fn journal(&self) -> Result<Journal> {
        // The queue is replaced after every save. Validate it independently
        // of the parent before reading pending data or writing a new base.
        private_directory(&Journal::directory(&self.home))?;
        Journal::open(&self.home, "")
    }

    fn check(&self) -> Result<()> {
        ensure!(
            !self.registration.join("replica.sqlite").try_exists()?,
            "This project is managed by the folder service. Open an independent local copy."
        );
        ensure!(
            folder_id(&self.root)? == self.identity,
            "The project folder moved or was replaced."
        );
        ensure!(
            git_head(&self.root)? == self.head,
            "Return to the original Git checkout."
        );
        ensure!(
            read_policy(&self.root)?.rules == self.policy.rules,
            "The .cosetignore rules changed. Reopen this project."
        );
        Ok(())
    }

    fn checkpoint(&self, doc: &mut Replica) -> Result<()> {
        let bytes = serde_json::to_vec(&json!({"root":self.root, "head":self.head,
            "rules":digest(self.policy.rules.as_bytes()), "data":encode(&doc.snapshot())}))?;
        ensure!(
            bytes.len() <= MAX_ASSET,
            "This project is too large for local recovery."
        );
        self.record("base.json", &bytes)
    }

    // The base and per-source receipts retire in the same rename as the
    // pending deltas. A partially saved batch must retain all dependencies.
    fn record(&self, name: &str, bytes: &[u8]) -> Result<()> {
        let queue = Journal::directory(&self.home);
        let mut tmp = NamedTempFile::new_in(&queue)?;
        tmp.write_all(bytes)?;
        tmp.as_file().sync_all()?;
        tmp.persist(queue.join(name))?;
        #[cfg(unix)]
        File::open(&queue)?.sync_all()?;
        Ok(())
    }

    fn saved(&mut self, id: &str, hash: String) -> Result<()> {
        self.record(&format!("{id}.saved"), hash.as_bytes())?;
        self.files.get_mut(id).unwrap().hash = hash;
        self.changed.remove(id);
        Ok(())
    }

    fn load(&mut self, pending: &[Value]) -> Result<Replica> {
        let mut sources = Vec::new();
        scan(&self.root, "", &self.policy, &mut sources, &mut self.pdfs)?;
        sources.sort();
        let mut doc = if pending.is_empty() {
            let mut doc = Replica::new();
            let mut total = 0;
            for path in &sources {
                let bytes =
                    read_checked(&target(&self.root, path, false)?, false).with_context(|| {
                        format!("Cannot open {path}. Check the file or exclude it in .cosetignore.")
                    })?;
                total += bytes.len();
                ensure!(
                    total <= 16 * 1024 * 1024,
                    "Open a folder with at most 16 MiB of source text."
                );
                doc.new_text(path, std::str::from_utf8(&bytes)?)?;
            }
            doc
        } else {
            // Recover IDs and causal history from the exact base that the
            // queued deltas refer to. Never apply them to a fresh disk scan.
            let data = read_checked(&Journal::directory(&self.home).join("base.json"), true)
                .context("The base for unsaved edits is missing. Keep the recovery files.")?;
            let saved: Value = serde_json::from_slice(&data)?;
            ensure!(
                saved["root"] == json!(self.root)
                    && saved["head"] == json!(self.head)
                    && saved["rules"] == digest(self.policy.rules.as_bytes()),
                "Restore the previous folder, checkout and exclusions to recover unsaved edits."
            );
            Replica::load(&decode(field(&saved, "data")?)?)?
        };
        for file in doc.entries()? {
            ensure!(
                file.is_text() && self.policy.allowed(&file.path),
                "Invalid local source."
            );
            let hash = digest(doc.text(&file.id)?.as_bytes());
            self.files.insert(
                file.id,
                Source {
                    path: file.path,
                    hash,
                },
            );
        }
        ensure!(
            !self.files.is_empty(),
            "Choose a project folder containing UTF-8 source files."
        );
        Session::replay(&mut doc, pending)?;
        if !pending.is_empty() {
            // A previous save may have written some files. Keep their new
            // baselines even if typing continued before the process exited.
            for id in self.files.keys().cloned().collect::<Vec<_>>() {
                let receipt = Journal::directory(&self.home).join(format!("{id}.saved"));
                let source = self.files.get_mut(&id).unwrap();
                if receipt.try_exists()? {
                    let hash = String::from_utf8(read_checked(&receipt, false)?)?;
                    ensure!(
                        hash.len() == 64 && hash.bytes().all(|c| c.is_ascii_hexdigit()),
                        "Invalid local save receipt. Keep the recovery files."
                    );
                    source.hash = hash;
                }
                let wanted = digest(doc.text(&id)?.as_bytes());
                if wanted != source.hash {
                    // A crash between replacement and its receipt is safe to
                    // acknowledge only if the exact intended bytes survived.
                    let observed = target(&self.root, &source.path, false)
                        .and_then(|path| read_checked(&path, false));
                    if observed.is_ok_and(|bytes| digest(&bytes) == wanted) {
                        self.saved(&id, wanted)?;
                    } else {
                        self.changed.insert(id);
                    }
                }
            }
        }
        self.check()?;
        Ok(doc)
    }

    fn save(&mut self, doc: &Replica) -> Result<()> {
        self.check()?;
        let mut writes = Vec::new();
        // Preflight the entire batch so a known conflict never leaves an
        // earlier source saved. After a crash a prefix may already be on disk.
        for id in &self.changed {
            let source = &self.files[id];
            let bytes = doc.text(id)?.into_bytes();
            let observed = read_checked(&target(&self.root, &source.path, false)?, false)?;
            let done = observed == bytes;
            ensure!(
                done || digest(&observed) == source.hash,
                "{} changed outside Coset. Copy your edits before reopening.",
                source.path
            );
            writes.push((id.clone(), bytes, done));
        }
        for (id, bytes, done) in writes {
            self.check()?;
            let source = &self.files[&id];
            if !done {
                replace_source(&self.root, &source.path, &source.hash, &bytes)?;
            }
            self.saved(&id, digest(&bytes))?;
        }
        Ok(())
    }

    fn pdf(&self, path: &str) -> Result<Value> {
        self.check()?;
        ensure!(self.pdfs.contains(path), "Choose a PDF in this project.");
        Ok(json!({"data":encode(&read_checked(&target(&self.root,path,false)?,true)?)}))
    }
}

impl Session {
    pub(super) fn local_command(&mut self, op: &str, v: &Value) -> Result<Value> {
        ensure!(!self.failed, "Copy your edits before closing this project.");
        if op == "openLocal" {
            ensure!(self.journal.is_none(), "Close the previous project first.");
            let mut folder =
                Folder::open(Path::new(field(v, "root")?), Path::new(field(v, "state")?))?;
            let mut journal = folder.journal()?;
            let pending = journal.pending()?;
            let mut doc = folder.load(&pending)?;
            if !pending.is_empty() && folder.changed.is_empty() {
                // All writes completed before an interrupted queue cleanup.
                // Reopen from disk to include any later outside saves.
                journal.retire()?;
                folder.files.clear();
                folder.pdfs.clear();
                doc = folder.load(&[])?;
            }
            let mut files = doc.entries()?;
            files.sort_by(|a, b| a.path.cmp(&b.path));
            let reply =
                json!({"files":files,"pdfs":folder.pdfs,"dirty":!folder.changed.is_empty()});
            *self = Self {
                local: Some(folder),
                doc,
                journal: Some(journal),
                ..Self::default()
            };
            return Ok(reply);
        }
        let folder = self.local.as_mut().context("Open a local folder first.")?;
        let journal = self.journal.as_mut().context("Missing recovery journal.")?;
        match op {
            "text" | "historyState" => self.command(op, v),
            "readLocalPDF" => folder.pdf(field(v, "path")?),
            "saveLocal" | "discardLocal" => {
                if op == "saveLocal" {
                    folder.save(&self.doc)?;
                }
                journal.retire()?;
                if op == "discardLocal" {
                    *self = Self::default();
                }
                Ok(json!({"dirty":false}))
            }
            "edit" | "undo" | "redo" => {
                let id = field(v, "id")?;
                let source = folder.files.get(id).context("Unknown source file.")?;
                if op == "edit" {
                    let text = field(v, "text")?;
                    let current = self.doc.text(id)?.len();
                    ensure!(
                        !text.contains('\0')
                            && current.saturating_sub(field(v, "before")?.len()) + text.len()
                                <= TEXT_LIMIT,
                        "Use UTF-8 source up to 4 MiB."
                    );
                }
                if journal.count() == 0 {
                    *journal = folder.journal()?;
                    folder.checkpoint(&mut self.doc)?;
                }
                let base = source.hash.clone();
                let mut reply = self.command(op, v)?;
                let folder = self.local.as_mut().unwrap();
                if digest(self.doc.text(id)?.as_bytes()) == base {
                    folder.changed.remove(id);
                } else {
                    folder.changed.insert(id.to_owned());
                }
                if folder.changed.is_empty() {
                    self.failed = true;
                    self.journal.as_mut().unwrap().retire()?;
                    self.failed = false;
                }
                reply["dirty"] = json!(!folder.changed.is_empty());
                Ok(reply)
            }
            _ => bail!("This action needs the folder service."),
        }
    }
}
