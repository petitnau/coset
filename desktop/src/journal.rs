//! One durable outbox per live branch. The agent checks this directory before it
//! replaces a draft, approves an external save or switches branches.
use anyhow::{ensure, Context, Result};
use coset_core::{decode, digest};
use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::fs;
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};
use tempfile::NamedTempFile;

pub struct Journal {
    path: PathBuf,
    branch: String,
    awaiting: BTreeSet<String>,
    newest: SystemTime,
}

impl Journal {
    pub fn directory(state: &Path) -> PathBuf {
        state.join("Outbox")
    }

    pub fn open(state: &Path, branch: &str) -> Result<Self> {
        ensure!(state.is_absolute(), "Missing private project directory");
        let path = Self::directory(state);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            fs::DirBuilder::new()
                .mode(0o700)
                .recursive(true)
                .create(&path)?;
            ensure!(
                path.symlink_metadata()?.is_dir(),
                "Invalid recovery directory"
            );
        }
        #[cfg(windows)]
        {
            fs::create_dir_all(state)?;
            coset_files::private_directory(&path)?;
        }
        Ok(Self {
            path,
            branch: branch.to_owned(),
            awaiting: BTreeSet::new(),
            newest: SystemTime::UNIX_EPOCH,
        })
    }

    pub fn same_draft(&self, other: &Self) -> bool {
        self.path == other.path && self.branch == other.branch
    }

    fn file(&self, token: &str) -> Result<PathBuf> {
        ensure!(
            token.len() == 64 && token.bytes().all(|c| c.is_ascii_hexdigit()),
            "Invalid edit token"
        );
        Ok(self.path.join(format!("{token}.pending")))
    }

    pub fn remember(&mut self, branch: &str, edit: &Value) -> Result<()> {
        ensure!(branch == self.branch, "Edit from another draft");
        let data = edit["data"].as_str().context("Missing edit")?;
        let token = digest(&decode(data)?);
        ensure!(
            !data.is_empty() && token == edit["token"],
            "Invalid local edit"
        );
        let path = self.file(&token)?;
        let mut tmp = NamedTempFile::new_in(&self.path)?;
        tmp.write_all(data.as_bytes())?;
        let time = tmp.as_file().metadata()?.modified()?;
        // Fast typing can create two files in a single filesystem clock tick.
        self.newest = if time > self.newest {
            time
        } else {
            let time = self.newest + Duration::from_micros(1);
            tmp.as_file().set_modified(time)?;
            time
        };
        tmp.as_file().sync_all()?;
        tmp.persist_noclobber(path)?;
        self.awaiting.insert(token);
        #[cfg(unix)]
        fs::File::open(&self.path)?.sync_all()?;
        Ok(())
    }

    pub fn pending(&mut self) -> Result<Vec<Value>> {
        let mut edits = Vec::new();
        for entry in self.path.read_dir()? {
            let path = entry?.path();
            if path.extension().is_none_or(|e| e != "pending") {
                continue;
            }
            let file = coset_files::open_regular(&path)?;
            let meta = file.metadata()?;
            ensure!(meta.len() <= 96 * 1024 * 1024, "Invalid recovery file");
            let data = std::io::read_to_string(file)?;
            let token = digest(&decode(&data)?);
            ensure!(
                !data.is_empty() && self.file(&token)? == path,
                "A queued edit failed its integrity check. Keep the recovery files."
            );
            let time = meta.modified()?;
            self.newest = self.newest.max(time);
            edits.push((time, token, data));
        }
        edits.sort_unstable();
        self.awaiting
            .extend(edits.iter().map(|(_, token, _)| token.clone()));
        Ok(edits
            .into_iter()
            .map(|(_, token, data)| json!({"token":token, "data":data}))
            .collect())
    }

    pub fn acknowledge(&mut self, branch: &str, token: &str) -> Result<()> {
        ensure!(branch == self.branch, "Receipt from another draft");
        // Only a token replayed or written by this queue can remove a file.
        // A late receipt from another window cannot consume an unseen edit.
        if self.awaiting.contains(token) {
            match fs::remove_file(self.file(token)?) {
                Err(e) if e.kind() == ErrorKind::NotFound => (),
                result => result?,
            }
            self.awaiting.remove(token);
        }
        Ok(())
    }

    /// Only the exclusive local host may retire a whole queue. A crash
    /// partway through deleting individual deltas could strand descendants.
    #[cfg(feature = "local-folder")]
    pub fn retire(&mut self) -> Result<()> {
        if self.awaiting.is_empty() && !self.path.try_exists()? {
            return Ok(());
        }
        let home = self.path.parent().context("Missing recovery folder")?;
        let done = tempfile::tempdir_in(home)?;
        fs::rename(&self.path, done.path().join("Outbox"))?;
        self.awaiting.clear();
        Ok(())
    }

    #[cfg(any(test, feature = "local-folder"))]
    pub fn count(&self) -> usize {
        self.awaiting.len()
    }
}
