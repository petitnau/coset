//! Outside files have no trustworthy editing base. Keep their bytes and
//! permissions off the relay until a writer explicitly reviews the difference.
//! One private candidate per path survives helper restarts and later saves.
use super::*;
use crate::store::now_ms;
use coset_core::{uid, File, ReviewedEdit};
use rusqlite::params;
use serde_json::json;

const STALE: &str = "The external file changed. Compare the latest save.";
const LIVE: &str = "The live file changed. Compare it again.";

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Pending {
    pub id: String,
    pub original: Option<String>,
    pub path: String,
    pub hash: Option<String>,
    pub asset: bool,
    token: String,
    recorded: i64,
    branch: String,
    pub stamp: Option<Stamp>,
    // Compare at most once per live file revision and outside save.
    #[serde(skip)]
    checked: Option<String>,
}

pub(super) fn load(store: &Store) -> Result<BTreeMap<String, Pending>> {
    let mut statement = store.0.prepare("SELECT proposal FROM external_files")?;
    let mut changes = BTreeMap::new();
    for row in statement.query_map([], |r| r.get::<_, String>(0))? {
        let change: Pending = serde_json::from_str(&row?)?;
        ensure!(
            change.branch == store.branch_id(),
            "Finish the external review on the original branch."
        );
        check_path(&change.path)?;
        changes.insert(change.id.clone(), change);
    }
    Ok(changes)
}

impl Pending {
    fn summary(&self) -> Value {
        json!({"external":true,"id":self.id,"token":self.token,"path":self.path,"original":self.original,
               "asset":self.asset,"deleted":self.hash.is_none(),"recorded":self.recorded})
    }

    fn live(&self, files: Vec<File>) -> Option<File> {
        // A live rename keeps its identity. If the original disappeared and
        // another writer reused the name, show the replacement explicitly.
        let key = path_key(&self.path);
        let mut replacement = None;
        for f in files {
            if f.id == self.id {
                return Some(f);
            }
            if (self.original.is_none() || self.hash.is_none()) && path_key(&f.path) == key {
                replacement = Some(f);
            }
        }
        replacement
    }

    fn read(&self, folder: &Workspace) -> Result<Option<Vec<u8>>> {
        let data: Option<Vec<u8>> = folder.store.0.query_row(
            "SELECT data FROM external_files WHERE id=?",
            [&self.id],
            |r| r.get(0),
        )?;
        ensure!(
            data.as_deref().map(digest) == self.hash,
            "The private copy could not be verified."
        );
        Ok(data)
    }

    fn verify(&self, folder: &Workspace) -> Result<()> {
        ensure!(
            self.branch == folder.store.branch_id()
                && folder.file_is_allowed(&self.path)
                && self
                    .original
                    .as_ref()
                    .is_none_or(|p| folder.file_is_allowed(p)),
            "Restore this file’s inclusion in the project before reviewing it."
        );
        if let Some(hash) = &self.hash {
            let path = target(&folder.root, &self.path, false)?;
            ensure!(digest(&read_checked(&path, self.asset)?) == *hash, STALE);
        } else {
            ensure!(
                matches!(fs::symlink_metadata(folder.root.join(&self.path)),
                Err(e) if e.kind() == std::io::ErrorKind::NotFound),
                STALE
            );
        }
        if let Some(prior) = &self.original {
            if path_key(prior) != path_key(&self.path) {
                ensure!(
                    matches!(fs::symlink_metadata(folder.root.join(prior)),
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound),
                    STALE
                );
            }
        }
        folder.check_branch()
    }
}

impl Workspace {
    /// File > Add Files is explicit. Never authorize a subsequent scan by
    /// pathname alone and never sweep neighbouring unreviewed files into it.
    pub fn add_selected(&mut self, path: &str, data: &[u8]) -> Result<Vec<u8>> {
        self.check_branch()?;
        check_path(path)?;
        let asset = file_type(path).context("Unsupported file type.")?;
        ensure!(
            self.file_is_allowed(path)
                && !path.contains('/')
                && data.len() <= if asset { MAX_ASSET } else { TEXT_LIMIT },
            "Check the selected file’s size, name and project exclusions."
        );
        ensure!(
            matches!(fs::symlink_metadata(self.root.join(path)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound)
                && !self
                    .doc
                    .entries()?
                    .iter()
                    .any(|f| path_key(&f.path) == path_key(path))
                && !self
                    .outside
                    .values()
                    .any(|s| path_key(&s.path) == path_key(path)),
            "That file already exists. Review the existing copy first."
        );
        let current = self.doc.version();
        let mut candidate = self.doc.fork();
        if asset {
            candidate.new_asset(path, &digest(data))?;
        } else {
            ensure!(!data.contains(&0), "Expected UTF-8 source.");
            candidate.new_text(path, std::str::from_utf8(data)?)?;
        }
        Self::validate_document(&candidate)?;
        let bytes = candidate.delta(&current)?;
        self.check_branch()?;
        let tx = self.store.write_transaction()?;
        if asset {
            self.store.commit_event(ASSET, data, Origin::Local, &[])?;
        }
        ensure!(
            self.store
                .commit_event(CHANGE, &bytes, Origin::Local, &[])?,
            "Couldn’t add the file."
        );
        tx.commit()?;
        self.doc = candidate;
        Ok(bytes)
    }

    pub(super) fn external_rows(&self) -> Vec<Value> {
        self.outside.values().map(Pending::summary).collect()
    }

    pub(super) fn hold(
        &mut self,
        id: &str,
        base: Option<&Base>,
        seen: Option<&Seen>,
    ) -> Result<()> {
        let path = seen
            .map(|s| &s.path)
            .or_else(|| base.map(|b| &b.path))
            .context(STALE)?;
        let hash = seen.map(|s| s.hash.clone());
        if let Some(last) = self.outside.get_mut(id) {
            if last.path == *path && last.hash == hash {
                last.stamp = seen.map(|s| s.stamp.clone());
                return Ok(());
            }
        }
        if let Some(last) = self.outside.get(id) {
            if last.path != *path
                || seen.is_none()
                || base.is_some_and(|b| hash.as_ref() == Some(&b.hash))
            {
                if let Some(prior) = last.read(self)? {
                    self.backup(&last.path, &prior)?;
                }
            }
        }
        // Never call read_seen here. It adds assets to the upload journal.
        let data = seen
            .map(|s| read_checked(&target(&self.root, path, false)?, s.asset))
            .transpose()?;
        ensure!(data.as_deref().map(digest) == hash, STALE);
        let item = Pending {
            token: uid(),
            id: id.into(),
            path: path.clone(),
            original: base.map(|b| b.path.clone()),
            hash,
            recorded: now_ms(),
            branch: self.store.branch_id().into(),
            asset: seen.map_or_else(|| base.is_some_and(|b| b.asset), |s| s.asset),
            stamp: seen.map(|s| s.stamp.clone()),
            checked: None,
        };
        self.check_branch()?;
        let tx = self.store.write_transaction()?;
        // Older helpers auto-imported these files. Fail closed if one tries
        // to reopen the same folder during review.
        self.store.set("root", &json!({"reviewRoot":self.root}))?;
        tx.execute(
            "INSERT OR REPLACE INTO external_files(id,proposal,data) VALUES(?,?,?)",
            params![id, serde_json::to_string(&item)?, data],
        )?;
        tx.commit()?;
        self.outside.insert(id.to_owned(), item);
        Ok(())
    }

    /// There is nothing to publish if an outside editor restores the live
    /// file, or if a coauthor independently makes exactly the same change.
    /// Compare to the actual live bytes, never to an earlier disk projection.
    pub(super) fn clear_matches(
        &mut self,
        files: &[File],
        version: &Version,
        through: i64,
    ) -> Result<()> {
        if self.outside.is_empty() {
            return Ok(());
        }
        // Both replicas can remove a file independently. Drop only the
        // private comparison and its obsolete disk baseline, in one commit.
        // Never retire a path here: the user may have re-created it.
        if self.outside.values().any(|change| change.hash.is_none()) {
            let ids: HashSet<_> = files.iter().map(|f| f.id.as_str()).collect();
            let paths: HashSet<_> = files.iter().map(|f| path_key(&f.path)).collect();
            let resolved: Vec<_> = self
                .outside
                .values()
                .filter(|s| {
                    s.hash.is_none()
                        && s.original.is_some()
                        && !ids.contains(s.id.as_str())
                        && !paths.contains(&path_key(&s.path))
                        && self.file_is_allowed(&s.path)
                })
                .collect();
            if !resolved.is_empty() {
                let mut projected = self.projected.clone();
                let tx = self.store.write_transaction()?;
                for item in &resolved {
                    item.verify(self)?;
                    ensure!(item.read(self)?.is_none(), STALE);
                    projected.remove(&item.id);
                    self.finish_private(&item.id)?;
                }
                self.store.set("projection", &projected)?;
                self.check_branch()?;
                tx.commit()?;
                self.projected = projected;
                let ids: Vec<_> = resolved.into_iter().map(|s| s.id.clone()).collect();
                for id in ids {
                    self.outside.remove(&id);
                }
            }
        }
        // Two independent additions have distinct IDs even if the path
        // and every byte agree. Adopt the live ID as the disk baseline.
        let additions: HashMap<_, _> = self
            .outside
            .values()
            .filter(|s| s.original.is_none())
            .map(|s| (path_key(&s.path), s.id.clone()))
            .collect();
        for file in files {
            let key = if self.outside.contains_key(&file.id) {
                &file.id
            } else if let Some(key) = additions.get(&path_key(&file.path)) {
                key
            } else {
                continue;
            };
            let Some(item) = self.outside.get(key) else {
                continue;
            };
            if item.path != file.path
                || item.hash.is_none()
                || item.asset != file.blob.is_some()
                || file.conflicted
                || !self.file_is_allowed(&file.path)
                || item.checked.as_ref() == Some(&file.revision)
            {
                continue;
            }
            let hash = match &file.blob {
                Some(hash) => hash.clone(),
                None => digest(self.doc.text(&file.id)?.as_bytes()),
            };
            if item.hash.as_ref() != Some(&hash) {
                if let Some(item) = self.outside.get_mut(key) {
                    item.checked = Some(file.revision.clone());
                }
                continue;
            }
            item.verify(self)?;
            let mut projected = self.projected.clone();
            projected.insert(
                file.id.clone(),
                Base {
                    path: file.path.clone(),
                    stamp: item.stamp.clone(),
                    hash,
                    version: version.clone(),
                    asset: item.asset,
                    through,
                    earlier: self.prior_versions(&file.id, self.projected.get(&file.id))?,
                },
            );
            let tx = self.store.write_transaction()?;
            self.store.set("projection", &projected)?;
            self.finish_private(key)?;
            tx.commit()?;
            self.projected = projected;
            self.outside.remove(key);
        }
        Ok(())
    }

    pub(super) fn expire_additions(&mut self, present: &HashSet<String>) -> Result<()> {
        let gone: Vec<_> = self
            .outside
            .values()
            .filter(|s| {
                s.original.is_none() && !present.contains(&s.id) && self.file_is_allowed(&s.path)
            })
            .cloned()
            .collect();
        for change in gone {
            if let Some(data) = change.read(self)? {
                self.backup(&change.path, &data)?;
            }
            let tx = self.store.write_transaction()?;
            self.finish_private(&change.id)?;
            tx.commit()?;
            self.outside.remove(&change.id);
        }
        Ok(())
    }

    fn finish_private(&self, id: &str) -> Result<()> {
        ensure!(
            self.store
                .0
                .execute("DELETE FROM external_files WHERE id=?", [id])?
                == 1,
            STALE
        );
        // A scan can reconcile several matching deletions together. The
        // in-memory map changes only when the transaction succeeds.
        if !self
            .store
            .0
            .query_row("SELECT EXISTS(SELECT 1 FROM external_files)", [], |r| {
                r.get::<_, bool>(0)
            })?
        {
            if self.store.branch_id().is_empty() {
                self.store.set("root", &self.root)?;
            } else {
                self.store.set("root", &json!({"liveRoot":self.root}))?;
            }
        }
        Ok(())
    }

    pub(super) fn cache_live_asset(&mut self, hash: &str) -> Result<()> {
        let dir = self.home.join("LiveAssets");
        mkdir_private(&dir)?;
        let path = dir.join(hash);
        if path.try_exists()? {
            let stamp = Stamp::read(&path)?;
            if self.cached_assets.get(hash) == Some(&stamp) {
                return Ok(());
            }
            if digest(&read_checked(&path, true)?) == hash {
                self.cached_assets.insert(hash.into(), stamp);
                return Ok(());
            }
        }
        if let Some(data) = self.store.asset(hash)? {
            ensure!(digest(&data) == hash, "Cannot verify the live figure.");
            let mut stage = NamedTempFile::new_in(&dir)?;
            stage.write_all(&data)?;
            stage.persist(&path)?;
            self.cached_assets.insert(hash.into(), Stamp::read(&path)?);
        }
        Ok(())
    }

    fn pending_change(&self, request: &Value) -> Result<Pending> {
        let item = self
            .outside
            .get(request["id"].as_str().context(STALE)?)
            .filter(|s| request["review"] == s.token)
            .context(STALE)?;
        item.verify(self)?;
        Ok(item.clone())
    }

    pub fn external_comparison(&mut self, request: &Value) -> Result<Value> {
        let item = self.pending_change(request)?;
        let file = item.live(self.doc.entries()?);
        let data = item.read(self)?;
        let mut reply = item.summary();
        reply["version"] = json!(self.doc.version());
        reply["file"] = json!(file);
        if let Some(f) = &file {
            ensure!(
                self.file_is_allowed(&f.path),
                "Live file is excluded on this computer."
            );
            if f.is_text() {
                reply["live"] = json!(self.doc.text(&f.id)?);
            }
        }
        if let Some(bytes) = data {
            if item.asset {
                if bytes.len() <= 8 * 1024 * 1024 {
                    reply["preview"] = json!(coset_core::encode(&bytes));
                }
                reply["hash"] = json!(item.hash);
                reply["size"] = json!(bytes.len());
            } else {
                reply["externalText"] = json!(String::from_utf8(bytes)?);
            }
        }
        Ok(reply)
    }

    /// The caller serializes this with incoming collaboration and scans.
    /// No filesystem version is ever interpreted as the editor's editing base.
    pub fn resolve_external(&mut self, request: &Value) -> Result<Vec<u8>> {
        let item = self.pending_change(request)?;
        let decision = request["decision"]
            .as_str()
            .context("Choose what to do with the external file.")?;
        let is_text = !item.asset && item.hash.is_some();
        let data = item.read(self)?;
        let version: Version = serde_json::from_value(request["version"].clone()).context(LIVE)?;
        let current = self.doc.version();
        let mut candidate = self.doc.fork();
        let files = self.doc.entries()?;
        let file = item.live(files.clone());
        let mut disk_id = file
            .as_ref()
            .map(|f| f.id.clone())
            .unwrap_or_else(|| item.id.clone());
        let mut import_asset = false;
        if let Some(file) = &file {
            ensure!(
                self.file_is_allowed(&file.path),
                "Live file is excluded on this computer."
            );
        }
        let prior = if version.is_empty() {
            ensure!(current.is_empty() || decision == "keep", LIVE);
            None
        } else {
            ensure!(version.len() <= 256, LIVE);
            item.live(self.doc.entries_at(&version)?)
        };
        let merged = decision == "apply" || decision == "suggest";
        if merged {
            let active = file.as_ref().context(LIVE)?;
            let previous = prior.as_ref().context(LIVE)?;
            ensure!(
                is_text
                    && active.is_text()
                    && !active.conflicted
                    && previous.id == active.id
                    && previous.path == active.path,
                LIVE
            );
            let edits: Vec<ReviewedEdit> = serde_json::from_value(request["edits"].clone())?;
            let mapped = self.doc.reviewed_edits(&active.id, &version, &edits)?;
            if decision == "suggest" {
                candidate.propose_reviewed(&active.id, &mapped, now_ms() as u64)?;
            } else {
                candidate.apply_reviewed_edits(&active.id, &mapped)?;
            }
        } else if decision == "file" {
            // Whole-file operations require the exact reviewed live stamp.
            // A coauthor may still change unrelated files during the review.
            ensure!(
                file == prior && file.as_ref().is_none_or(|f| !f.conflicted),
                LIVE
            );
            match (&file, data.as_deref()) {
                (Some(f), None) => {
                    // A delete of the previous occupant is never permission
                    // to remove a different or renamed paper file.
                    if f.id != item.id || f.path != item.path {
                        ensure!(request["confirmedFile"] == f.id, LIVE);
                    }
                    candidate.remove(&f.id)?;
                }
                (None, None) => (),
                (Some(f), Some(bytes)) => {
                    ensure!(f.is_text() == is_text, LIVE);
                    if item.asset {
                        candidate.update_asset(&f.id, item.hash.as_deref().context(STALE)?)?;
                        import_asset = true;
                    } else if candidate.text(&f.id)?.as_bytes() != bytes {
                        candidate.update(&f.id, std::str::from_utf8(bytes)?)?;
                    }
                }
                (None, Some(bytes)) => {
                    if item.asset {
                        disk_id = candidate
                            .new_asset(&item.path, item.hash.as_deref().context(STALE)?)?;
                        import_asset = true;
                    } else {
                        disk_id = candidate.new_text(&item.path, std::str::from_utf8(bytes)?)?;
                    }
                }
            }
        } else {
            ensure!(decision == "keep", "Unknown external review action");
        }
        if decision != "keep" && decision != "suggest" {
            if let Some(f) = &file {
                if item.hash.is_some()
                    && item.original.as_ref().is_some_and(|p| *p != item.path)
                    && f.path != item.path
                {
                    ensure!(item.original.as_ref() == Some(&f.path), LIVE);
                    if decision == "file" || request["rename"] == true {
                        candidate.rename(&f.id, &item.path)?;
                    }
                }
            }
            if item.hash.is_some()
                && (file.is_none() || item.original.as_ref().is_some_and(|p| *p != item.path))
            {
                ensure!(
                    !files
                        .iter()
                        .any(|f| f.id != disk_id && path_key(&f.path) == path_key(&item.path)),
                    "That filename is already in use."
                );
            }
            candidate.mark_external();
        }
        Self::validate_document(&candidate)?;
        let bytes = candidate.delta(&current)?;
        if let Some(saved) = &data {
            // Even the unchecked parts of a partial application stay private
            // and recoverable after the live projection replaces the file.
            self.backup(&item.path, saved)?;
        }
        item.verify(self)?;
        let mut projection = self.projected.clone();
        projection.remove(&item.id);
        if let Some(hash) = item.hash.as_ref() {
            // These bytes are an overwrite precondition, not a document
            // version. Empty heads force the next projection to check them.
            projection.insert(
                disk_id,
                Base {
                    path: item.path.clone(),
                    hash: hash.clone(),
                    version: vec![],
                    stamp: None,
                    asset: item.asset,
                    through: 0,
                    earlier: vec![],
                },
            );
        }
        let tx = self.store.write_transaction()?;
        if import_asset {
            self.store.commit_event(
                ASSET,
                data.as_deref().context(STALE)?,
                Origin::External,
                &[],
            )?;
        }
        if !bytes.is_empty() {
            ensure!(
                self.store
                    .commit_event(CHANGE, &bytes, Origin::External, &[])?,
                STALE
            );
        }
        self.store.set("projection", &projection)?;
        self.finish_private(&item.id)?;
        tx.commit()?;
        self.projected = projection;
        self.outside.remove(&item.id);
        if !bytes.is_empty() {
            self.doc = candidate;
        }
        Ok(bytes)
    }
}
