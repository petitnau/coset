//! Bidirectional, ordinary-file projection. Filesystem notifications only
//! schedule scans: correctness never depends on receiving every event.
use crate::store::{Origin, Store, ASSET, CHANGE, MAX_ASSET};
use anyhow::{bail, ensure, Context, Result};
use coset_core::paths::{file_type, Policy};
use coset_core::{digest, path_key, variant, Replica, Version};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::io::Write;
#[cfg(unix)]
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use tempfile::NamedTempFile;

mod checkout;
mod external;
mod live;
pub(crate) mod local_git;
mod review;

pub(crate) use coset_files::target;
use coset_files::{
    check_path, plain, read_checked, read_policy, relative_path, Prepared, Stamp, TEXT_LIMIT,
};
#[derive(Clone, Debug, Serialize, Deserialize)]
struct Base {
    path: String,
    hash: String,
    version: Version,
    stamp: Option<Stamp>,
    asset: bool,
    #[serde(default)]
    through: i64,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    earlier: Vec<Version>,
}
#[derive(Clone, Debug)]
struct Seen {
    path: String,
    stamp: Stamp,
    hash: String,
    asset: bool,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
struct Intent {
    id: String,
    next: Base,
    previous: Option<Base>,
}

#[cfg(windows)]
pub use coset_files::private_directory as mkdir_private;

#[cfg(unix)]
pub fn mkdir_private(dir: &Path) -> Result<()> {
    fs::create_dir_all(dir)?;
    let m = fs::symlink_metadata(dir)?;
    ensure!(
        m.is_dir() && m.uid() == unsafe { libc::geteuid() },
        "Unsafe private data folder"
    );
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))?;
    Ok(())
}
// Inodes can be reassigned immediately when a directory is removed. Pin
// creation time where supported, in addition to the portable device/inode
// pair. Never use mtime or ctime: both change when a paper is edited.
#[derive(Clone, Copy)]
struct RootIdentity {
    location: (u64, u64),
    birth: Option<(u64, u32)>,
}
impl RootIdentity {
    fn read(path: &Path) -> Result<Self> {
        let meta = path.symlink_metadata()?;
        let birth = meta
            .created()
            .ok()
            .and_then(|date| date.duration_since(std::time::UNIX_EPOCH).ok())
            .filter(|t| !t.is_zero())
            .map(|t| (t.as_secs(), t.subsec_nanos()));
        Ok(Self {
            location: coset_files::folder_id(path)?,
            birth,
        })
    }
    fn matches(&self, current: Self) -> bool {
        self.location == current.location && (self.birth.is_none() || self.birth == current.birth)
    }
    fn stored(store: &Store) -> Result<Option<Self>> {
        let Some(location) = store.get("root_id")? else {
            return Ok(None);
        };
        Ok(Some(Self {
            location,
            birth: store.get("root_created")?,
        }))
    }
    fn pin(store: &Store, path: &Path) -> Result<Self> {
        let current = Self::read(path)?;
        let prior = Self::stored(store)?;
        if let Some(old) = prior {
            ensure!(old.matches(current),"Folder identity changed. Choose a new folder to avoid overwriting a different project.");
        } else {
            store.set("root_id", &current.location)?;
        }
        // Keep the original root_id format readable by prior helpers.
        if let Some(birth) = current.birth {
            if prior.and_then(|id| id.birth).is_none() {
                store.set("root_created", &birth)?;
            }
        }
        Ok(current)
    }
}
pub(crate) fn same_root(store: &Store, path: &Path) -> Result<bool> {
    let current = RootIdentity::read(path)?;
    Ok(RootIdentity::stored(store)?.is_some_and(|id| id.matches(current)))
}

pub struct Workspace {
    pub root: PathBuf,
    pub home: PathBuf,
    pub store: Store,
    pub doc: Replica,
    projected: BTreeMap<String, Base>,
    outside: BTreeMap<String, external::Pending>,
    cached_assets: HashMap<String, Stamp>,
    bootstrap: bool,
    root_id: RootIdentity,
    policy: Policy,
    pub warnings: Vec<String>,
}

pub(crate) fn finish_move(store: &Store, root: &Path) -> Result<()> {
    if store.get::<PathBuf>("moving_to")?.as_deref() != Some(root) {
        return Ok(());
    }
    ensure!(same_root(store, root)?, "The moved folder changed.");
    let mut pinned: Value = store.get("root")?.context("Missing project location.")?;
    if pinned.is_string() {
        pinned = serde_json::json!(root)
    } else if pinned["liveRoot"].is_string() {
        pinned["liveRoot"] = serde_json::json!(root)
    } else if pinned["reviewRoot"].is_string() {
        pinned["reviewRoot"] = serde_json::json!(root)
    } else {
        bail!("Unknown replica format.")
    }
    let tx = store.write_transaction()?;
    store.set("root", &pinned)?;
    store.delete("moving_to")?;
    tx.commit()?;
    Ok(())
}

impl Workspace {
    pub fn open(root: &Path, home: &Path) -> Result<Self> {
        let root = coset_files::project_root(root)?;
        mkdir_private(home)?;
        ensure!(
            !home.canonicalize()?.starts_with(&root),
            "The service database cannot be inside the project"
        );
        let store = Store::open(home)?;
        finish_move(&store, &root)?;
        let existing = store.get::<Value>("root")?;
        let bootstrap = existing.is_none() && store.latest()? == 0;
        if let Some(existing) = existing {
            // Older helpers only understand a single draft. They must fail
            // closed before opening a folder displaying an alternate branch.
            let path = existing
                .as_str()
                .or_else(|| existing["liveRoot"].as_str())
                .or_else(|| existing["reviewRoot"].as_str())
                .context("Unknown replica format")?;
            ensure!(Path::new(path) == root, "Wrong replica folder")
        } else {
            store.set("root", &root)?
        }
        store.verify_branch(store.branch_id())?;
        let doc = store.load()?;
        let projected = store.get("projection")?.unwrap_or_default();
        let outside = external::load(&store)?;
        let root_id = RootIdentity::pin(&store, &root)?;
        let policy = read_policy(&root)?;
        let mut w = Self {
            root,
            home: home.to_owned(),
            store,
            doc,
            projected,
            outside,
            cached_assets: HashMap::new(),
            bootstrap,
            root_id,
            policy,
            warnings: vec![],
        };
        // A pending write belongs to the pinned branch. Reconcile will
        // retry recovery when the user returns to that branch.
        if w.switch_pending()? {
            // If another tool changed a file while we were down, stay paused
            // and let the user resolve it. Never fall into ordinary import.
            let _ = w.recover_switch();
        }
        if w.check_branch().is_ok() {
            w.recover_intent()?;
        }
        Ok(w)
    }
    pub fn rules(&self) -> &str {
        &self.policy.rules
    }
    pub fn file_is_allowed(&self, name: &str) -> bool {
        self.policy.allowed(name)
    }
    pub fn ensure_shareable(&self) -> Result<()> {
        for f in self.doc.entries()? {
            ensure!(self.policy.allowed(&f.path),
                "{} is already in local history and now excluded. Copy only the intended files to a fresh folder before sharing.",f.path);
        }
        Ok(())
    }
    pub fn validate(&self) -> Result<()> {
        self.checked_files().map(|_| ())
    }
    fn checked_files(&self) -> Result<Vec<coset_core::File>> {
        Self::validate_document(&self.doc)
    }
    pub(crate) fn validate_document(doc: &Replica) -> Result<Vec<coset_core::File>> {
        let files = doc.entries()?;
        ensure!(files.len() <= 10_000, "Project exceeds 10,000 files");
        for f in &files {
            check_path(&f.path)?;
            ensure!(
                !Policy::reserved(&f.path) && file_type(&f.path) == Some(!f.is_text()),
                "Unsupported or mismatched file type: {}",
                f.path
            );
            if f.is_text() && doc.length(&f.id)? > TEXT_LIMIT / 3 {
                ensure!(
                    doc.text(&f.id)?.len() <= TEXT_LIMIT,
                    "Source file too large: {}",
                    f.path
                )
            }
        }
        Ok(files)
    }
    /// Store the accepted bytes exactly once. Rebuild the in-memory copy from
    /// the last durable state if a malformed client or a disk error interrupts it.
    pub fn receive(&mut self, kind: u8, bytes: &[u8], source: Option<&str>) -> Result<bool> {
        self.record(kind, bytes, source.map_or(Origin::Local, Origin::Remote))
    }
    pub(crate) fn record(&mut self, kind: u8, bytes: &[u8], origin: Origin<'_>) -> Result<bool> {
        if self.store.contains(kind, &digest(bytes))? {
            return Ok(false);
        }
        if kind == ASSET {
            return self.store.commit_event(kind, bytes, origin, &[]);
        }
        ensure!(kind == CHANGE && !bytes.is_empty(), "Invalid edit");
        let result = (|| -> Result<bool> {
            let before = if matches!(origin, Origin::Remote(_)) && !self.projected.is_empty() {
                self.doc
                    .entries()?
                    .into_iter()
                    .filter(|f| f.is_text())
                    .map(|f| (f.id, f.revision))
                    .collect::<HashMap<_, _>>()
            } else {
                HashMap::new()
            };
            self.doc.receive(bytes)?;
            let after = self.checked_files()?;
            let touched = after
                .iter()
                .filter(|f| f.is_text() && before.get(&f.id).is_some_and(|rev| *rev != f.revision))
                .map(|f| f.id.as_str())
                .collect::<Vec<_>>();
            self.store.commit_event(kind, bytes, origin, &touched)
        })();
        if result.is_err() {
            self.doc = self.store.load()?;
        }
        result
    }
    fn recover_intent(&mut self) -> Result<()> {
        if let Some(i) = self.store.get::<Intent>("writing")? {
            let path = target(&self.root, &i.next.path, false)?;
            if path.try_exists()? && digest(&read_checked(&path, i.next.asset)?) == i.next.hash {
                if let Some(old) = i.previous {
                    if path_key(&old.path) != path_key(&i.next.path) {
                        self.retire(&old)?
                    }
                }
                self.projected.insert(i.id, i.next);
                self.store.set("projection", &self.projected)?;
            }
            self.store.delete("writing")?;
        }
        Ok(())
    }

    fn discover(
        &self,
        folder: &Path,
        known: &HashMap<String, &Base>,
        held: &HashMap<&str, &external::Pending>,
        disk: &mut BTreeMap<String, Seen>,
    ) -> Result<()> {
        for item in fs::read_dir(folder)? {
            let item = item?;
            let ty = item.file_type()?;
            let entry = item.path();
            let Some(path) = relative_path(entry.strip_prefix(&self.root)?) else {
                continue;
            };
            if self.policy.skip(&path, ty.is_dir()) {
                continue;
            }
            check_path(&path)?;
            let ordinary = plain(&item.metadata()?);
            if ordinary && ty.is_dir() {
                self.discover(&entry, known, held, disk)?;
                continue;
            }
            let key = path_key(&path);
            if !ordinary || !ty.is_file() {
                let prefix = format!("{key}/");
                if known.contains_key(&key) || known.keys().any(|k| k.starts_with(&prefix)) {
                    bail!("Tracked path is now a link or special file: {path}")
                }
                continue;
            }
            let Some(asset) = file_type(&path) else {
                continue;
            };
            // Ignore common compiler output, even when the user runs LaTeX in-place.
            if path.ends_with(".pdf")
                && entry.with_extension("tex").try_exists()?
                && !known.contains_key(&key)
            {
                continue;
            }
            let Some(stamp) = Stamp::inspect(&entry)? else {
                ensure!(
                    !known.contains_key(&key),
                    "Tracked file is now a link: {path}"
                );
                continue;
            };
            let hash =
                if let Some(base) = known.get(&key).filter(|b| b.stamp.as_ref() == Some(&stamp)) {
                    base.hash.clone()
                } else if let Some(hash) = held
                    .get(path.as_str())
                    .filter(|s| s.stamp.as_ref() == Some(&stamp))
                    .and_then(|s| s.hash.as_ref())
                {
                    hash.clone()
                } else {
                    digest(&read_checked(&entry, asset).with_context(|| {
                        format!("Cannot import {path}. Add it to .cosetignore to skip it.")
                    })?)
                };
            ensure!(
                disk.insert(
                    key,
                    Seen {
                        path: path.clone(),
                        stamp,
                        hash,
                        asset
                    }
                )
                .is_none(),
                "Case-colliding paths: {path}"
            );
            ensure!(disk.len() <= 10000, "Choose a smaller project folder");
        }
        Ok(())
    }
    fn read_seen(&self, s: &Seen) -> Result<Vec<u8>> {
        let data = read_checked(&target(&self.root, &s.path, false)?, s.asset)?;
        ensure!(
            digest(&data) == s.hash,
            "{} changed during scan. Will retry.",
            s.path
        );
        if s.asset {
            self.check_branch()?;
            self.store.append(ASSET, &data, None)?;
        }
        Ok(data)
    }
    fn absorb(&mut self, id: &str, base: &Base, seen: Option<&Seen>) -> Result<()> {
        if let Some(s) = seen {
            ensure!(s.asset == base.asset, "File type changed: {}", s.path);
        }
        let data = seen
            .filter(|s| s.hash != base.hash)
            .map(|s| self.read_seen(s))
            .transpose()?;
        self.check_branch()?;
        let (version, bytes) = self.doc.edit_at(&base.version, |external| {
            let Some(s) = seen else {
                return external.remove(id);
            };
            if s.path != base.path {
                external.rename(id, &s.path)?;
            }
            if let Some(data) = data {
                if s.asset {
                    external.update_asset(id, &s.hash)?
                } else {
                    external.update(id, std::str::from_utf8(&data)?)?
                }
            }
            Ok(())
        })?;
        if !bytes.is_empty() {
            self.record(CHANGE, &bytes, Origin::External)?;
        }
        if let Some(s) = seen {
            self.projected.insert(
                id.to_owned(),
                Base {
                    path: s.path.clone(),
                    hash: s.hash.clone(),
                    version,
                    stamp: Some(s.stamp.clone()),
                    asset: s.asset,
                    through: base.through,
                    earlier: base.earlier.clone(),
                },
            );
        } else {
            self.projected.remove(id);
        }
        self.store.set("projection", &self.projected)?;
        Ok(())
    }
    fn import(&mut self, approved: &BTreeMap<String, String>) -> Result<()> {
        let known: HashMap<_, _> = self
            .projected
            .values()
            .map(|b| (path_key(&b.path), b))
            .collect();
        let mut seen = BTreeMap::new();
        let held = self
            .outside
            .values()
            .map(|pending| (pending.path.as_str(), pending))
            .collect();
        self.discover(&self.root, &known, &held, &mut seen)?;
        self.check_branch()?;
        let mut new: HashSet<_> = seen
            .keys()
            .filter(|k| !known.contains_key(*k))
            .cloned()
            .collect();
        let mut pending = HashSet::new();
        for (id, base) in self.projected.clone() {
            if !self.policy.allowed(&base.path) {
                continue;
            }
            let key = path_key(&base.path);
            let mut observed = seen.remove(&key);
            if observed.is_none() {
                let matches: Vec<_> = new
                    .iter()
                    .filter(|k| {
                        let s = &seen[*k];
                        s.asset == base.asset
                            && (self.outside.get(&id).is_some_and(|p| p.path == s.path)
                                || s.hash == base.hash
                                || base.stamp.as_ref().is_some_and(|b| {
                                    b.device == s.stamp.device && b.inode == s.stamp.inode
                                }))
                    })
                    .cloned()
                    .collect();
                if matches.len() == 1 {
                    new.remove(&matches[0]);
                    observed = seen.remove(&matches[0]);
                }
            }
            if observed
                .as_ref()
                .is_none_or(|s| s.hash != base.hash || s.path != base.path)
                || self.outside.contains_key(&id)
            {
                let expected = match &observed {
                    Some(s) => {
                        approved.get(&s.path) == Some(&s.hash)
                            && (s.path == base.path
                                || approved.get(&base.path).is_some_and(String::is_empty))
                    }
                    None => approved.get(&base.path).is_some_and(String::is_empty),
                };
                if expected && !self.outside.contains_key(&id) {
                    self.absorb(&id, &base, observed.as_ref())
                        .with_context(|| format!("Could not import {}", base.path))?;
                } else {
                    self.hold(&id, Some(&base), observed.as_ref())?;
                    pending.insert(id);
                }
            } else if let Some(s) = observed {
                self.projected.get_mut(&id).unwrap().stamp = Some(s.stamp);
            }
        }
        let mut accepted = vec![];
        for (key, s) in seen {
            if !new.contains(&key) {
                continue;
            }
            let previous = self
                .outside
                .values()
                .find(|p| p.original.is_none() && path_key(&p.path) == key);
            if self.bootstrap || (previous.is_none() && approved.get(&s.path) == Some(&s.hash)) {
                accepted.push((key, s));
            } else {
                let id = previous
                    .map(|p| p.id.clone())
                    .unwrap_or_else(coset_core::uid);
                self.hold(&id, None, Some(&s))?;
                pending.insert(id);
            }
        }
        self.expire_additions(&pending)?;
        if accepted.is_empty() {
            return Ok(());
        }
        let mut changes = self.doc.fork();
        let version = changes.version();
        let existing: HashMap<_, _> = changes
            .entries()?
            .into_iter()
            .map(|f| (path_key(&f.path), f))
            .collect();
        let mut bases = vec![];
        for (key, s) in accepted {
            let data = self.read_seen(&s)?;
            let id = if let Some(f) = existing.get(&key) {
                let equal = if let Some(hash) = &f.blob {
                    hash == &s.hash
                } else {
                    digest(changes.text(&f.id)?.as_bytes()) == s.hash
                };
                if !equal {
                    let alt = variant(&s.path, &format!("local {}", &s.hash[..8]));
                    self.backup(&s.path, &data)?;
                    if s.asset {
                        changes.new_asset(&alt, &s.hash)?
                    } else {
                        changes.new_text(&alt, std::str::from_utf8(&data)?)?
                    }
                } else {
                    f.id.clone()
                }
            } else if s.asset {
                changes.new_asset(&s.path, &s.hash)?
            } else {
                changes.new_text(&s.path, std::str::from_utf8(&data)?)?
            };
            bases.push((id, s));
        }
        self.check_branch()?;
        changes.mark_external();
        let bytes = changes.delta(&version)?;
        if !bytes.is_empty() {
            self.record(CHANGE, &bytes, Origin::External)?;
        }
        let latest = self.doc.version();
        let through = self.store.latest()?;
        for (id, s) in bases {
            self.projected.insert(
                id,
                Base {
                    path: s.path,
                    hash: s.hash,
                    version: latest.clone(),
                    stamp: Some(s.stamp),
                    asset: s.asset,
                    through,
                    earlier: vec![],
                },
            );
        }
        self.store.set("projection", &self.projected)?;
        Ok(())
    }
    fn recovered_path(&self, path: &str, hash: &str) -> Result<PathBuf> {
        let root = self.home.join("Recovered");
        mkdir_private(&root)?;
        let name = Path::new(path)
            .file_name()
            .context("Missing file name")?
            .to_string_lossy();
        let tag = hash.get(..12).context("Invalid recovery digest")?;
        ensure!(
            tag.bytes().all(|b| b.is_ascii_hexdigit()),
            "Invalid recovery digest"
        );
        Ok(root.join(format!("{tag}-{name}")))
    }
    fn backup(&self, path: &str, bytes: &[u8]) -> Result<()> {
        let dest = self.recovered_path(path, &digest(bytes))?;
        if !dest.try_exists()? {
            let mut stage = NamedTempFile::new_in(dest.parent().unwrap())?;
            stage.write_all(bytes)?;
            stage.as_file_mut().sync_all()?;
            stage.persist_noclobber(&dest)?;
        }
        ensure!(
            read_checked(&dest, true)? == bytes,
            "Could not verify the recovery copy"
        );
        Ok(())
    }
    fn retire(&self, base: &Base) -> Result<()> {
        let full = self.root.join(&base.path);
        if !full.try_exists()? {
            return Ok(());
        }
        let full = target(&self.root, &base.path, false)?;
        let data = read_checked(&full, base.asset)?;
        ensure!(
            digest(&data) == base.hash,
            "{} changed before removal, rescan needed",
            base.path
        );
        self.backup(&base.path, &data)?;
        let current = Stamp::read(&full)?;
        if base.stamp.as_ref().is_some_and(|s| *s != current) {
            ensure!(
                digest(&read_checked(&full, base.asset)?) == base.hash,
                "File changed while retiring"
            );
        }
        self.check_branch()?;
        fs::remove_file(full)?;
        Ok(())
    }
    fn write_file(
        &mut self,
        id: &str,
        bytes: &[u8],
        mut base: Base,
        prev: Option<Base>,
    ) -> Result<Base> {
        let path = target(&self.root, &base.path, true)?;
        let tmp = Prepared::new(&path, bytes)?;
        self.store.set(
            "writing",
            &Intent {
                id: id.to_owned(),
                next: base.clone(),
                previous: prev.clone(),
            },
        )?;
        if let Some(old) = prev
            .as_ref()
            .filter(|old| path_key(&old.path) == path_key(&base.path))
        {
            tmp.replace(
                &target(&self.root, &base.path, false)?,
                &old.hash,
                old.asset,
                || self.check_branch(),
            )?;
        } else {
            self.check_branch()?;
            tmp.create(&target(&self.root, &base.path, false)?)
                .with_context(|| format!("Will not overwrite an existing {}", base.path))?;
            if let Some(old) = &prev {
                self.retire(old)?
            }
        }
        base.stamp = Some(Stamp::read(&path)?);
        self.projected.insert(id.to_owned(), base.clone());
        self.store.set("projection", &self.projected)?;
        self.store.delete("writing")?;
        Ok(base)
    }
    fn project(&mut self) -> Result<()> {
        if self.outside.is_empty() {
            self.cached_assets.clear();
        }
        let files = self.doc.entries()?;
        let version = self.doc.version();
        let through = self.store.latest()?;
        self.clear_matches(&files, &version, through)?;
        let mut destinations = HashMap::new();
        for f in &files {
            destinations.insert(path_key(&f.path), f.id.as_str());
            for (end, _) in f.path.match_indices('/') {
                destinations.insert(path_key(&f.path[..end]), "");
            }
        }
        let ids: HashSet<_> = files.iter().map(|f| f.id.as_str()).collect();
        let held: HashSet<_> = self
            .outside
            .values()
            .flat_map(|p| {
                std::iter::once(path_key(&p.path)).chain(p.original.as_deref().map(path_key))
            })
            .collect();
        for (id, base) in self.projected.clone() {
            if self.outside.contains_key(&id) || held.contains(&path_key(&base.path)) {
                continue;
            }
            // A concurrent add can displace an existing file into a conflict
            // copy. Free all reassigned names before creating any winners.
            let reassigned = destinations
                .get(&path_key(&base.path))
                .is_some_and(|s| *s != id);
            if (reassigned || !ids.contains(id.as_str())) && self.policy.allowed(&base.path) {
                self.retire(&base)?;
                self.projected.remove(&id);
                self.store.set("projection", &self.projected)?;
            }
        }
        for f in files {
            if self.outside.contains_key(&f.id) || held.contains(&path_key(&f.path)) {
                if let Some(hash) = &f.blob {
                    self.cache_live_asset(hash)?;
                }
                continue;
            }
            if !self.policy.allowed(&f.path) {
                self.warnings.push(format!(
                    "{} is ignored on this computer but remains in recorded history.",
                    f.path
                ));
                continue;
            }
            let prior = self
                .projected
                .get(&f.id)
                .filter(|b| self.policy.allowed(&b.path))
                .cloned();
            if f.conflicted {
                for h in &f.alternatives {
                    if let Some(bytes) = self.store.asset(h)? {
                        self.backup(&f.path, &bytes)?
                    }
                }
                self.warnings
                    .push(format!("Review conflicting edits in {}", f.path));
            }
            if prior
                .as_ref()
                .is_some_and(|b| !b.version.is_empty() && b.path == f.path && b.version == version)
            {
                continue;
            }
            if let Some(b) = prior
                .as_ref()
                .filter(|b| b.path == f.path && b.version.is_empty())
            {
                let hash = match &f.blob {
                    Some(hash) => hash.clone(),
                    None => digest(self.doc.text(&f.id)?.as_bytes()),
                };
                if b.hash == hash {
                    self.projected.insert(
                        f.id,
                        Base {
                            version: version.clone(),
                            through,
                            ..b.clone()
                        },
                    );
                    self.store.set("projection", &self.projected)?;
                    continue;
                }
            }
            let data = if let Some(hash) = &f.blob {
                if prior
                    .as_ref()
                    .is_some_and(|b| b.path == f.path && b.hash == *hash)
                {
                    continue;
                }
                let Some(data) = self.store.asset(hash)? else {
                    self.warnings.push(format!("Waiting for {}", f.path));
                    continue;
                };
                data
            } else {
                self.doc.text(&f.id)?.into_bytes()
            };
            let hash = digest(&data);
            if prior
                .as_ref()
                .is_some_and(|b| b.path == f.path && b.hash == hash)
            {
                // The projected bytes still describe the earlier causal base.
                continue;
            }
            let base = Base {
                path: f.path.clone(),
                hash,
                version: version.clone(),
                stamp: None,
                asset: f.blob.is_some(),
                through,
                earlier: self.prior_versions(&f.id, prior.as_ref())?,
            };
            self.write_file(&f.id, &data, base, prior)?;
        }
        Ok(())
    }
    pub fn reconcile(&mut self) -> Result<()> {
        self.reconcile_approved(&BTreeMap::new())
    }

    // A user-reviewed pull can intentionally restore an earlier paragraph.
    // Trust only the exact Git bytes and path during this single scan. A save
    // from another editor remains private until reviewed.
    pub(crate) fn reconcile_approved(&mut self, approved: &BTreeMap<String, String>) -> Result<()> {
        self.check_branch()?;
        self.policy = read_policy(&self.root)?;
        self.warnings.clear();
        self.recover_intent()?;
        let result = self.import(approved);
        self.bootstrap = false;
        result?;
        self.project()?;
        Ok(())
    }
}
