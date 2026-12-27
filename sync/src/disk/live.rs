//! A branch switch owns the disk adapter for its full duration. It saves the
//! overlay before Git runs, then projects the selected draft without importing
//! the intermediate checkout. A durable intent blocks ordinary reconciliation
//! until an interrupted switch has either finished or restored the old draft.
use super::{local_git::Checkout, read_checked, read_policy, target, Base, Workspace};
use crate::branches::{Branch, Fork};
use crate::store::Store;
use anyhow::{ensure, Context, Result};
use coset_core::{digest, path_key, Replica};
use coset_files::{create_new, plain, Prepared, PrivateTempDir};
use rusqlite::params;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{ErrorKind, Write};
use std::path::{Path, PathBuf};

const INTENT: &str = "live_switch";
const PENDING: &str = "live_switch_pending";

#[derive(Serialize, Deserialize)]
struct FileState {
    before: Option<String>,
    parked: Option<String>,
    checkout: Option<String>,
    after: Option<String>,
}

#[derive(Serialize, Deserialize)]
struct Transition {
    directory: String,
    rules: String,
    from: String,
    to: String,
    git: Option<Checkout>,
    fork: Option<Fork>,
    files: BTreeMap<String, FileState>,
    projection: BTreeMap<String, Base>,
}

#[derive(Clone, Copy, PartialEq)]
enum Step {
    Park,
    Finish,
    Undo,
}

impl Workspace {
    /// Old Mac clients put unsent edits in state/Outbox unconditionally.
    /// Giving each draft a separate state path prevents their retry files
    /// from entering the original draft when a newer client takes over.
    pub(crate) fn draft_state(&self) -> PathBuf {
        self.branch_state(self.store.branch_id())
    }

    fn branch_state(&self, id: &str) -> PathBuf {
        if id.is_empty() {
            self.home.clone()
        } else {
            self.home.join("Drafts").join(id)
        }
    }

    pub(crate) fn check_outbox(&self, id: &str) -> Result<()> {
        self.store.verify_branch(id)?;
        let outbox = self.branch_state(id).join("Outbox");
        if outbox.try_exists()? {
            for entry in fs::read_dir(outbox)? {
                ensure!(
                    entry?.path().extension().is_none_or(|e| e != "pending"),
                    "Open the draft with pending edits and wait for Coset to save them."
                );
            }
        }
        Ok(())
    }

    pub(crate) fn switch_pending(&self) -> Result<bool> {
        Ok(self.store.get::<bool>(PENDING)?.unwrap_or(false))
    }

    fn document_for(&self, id: &str) -> Result<Replica> {
        let mut reader = Store::open(&self.home)?;
        reader.select_branch(id)?;
        let mut doc = reader.load()?;
        ensure!(
            !doc.missing_dependencies(),
            "The selected live branch is still downloading."
        );
        Ok(doc)
    }

    pub(crate) fn switch_live(
        &mut self,
        to: &str,
        create: Option<&str>,
        author: Option<&str>,
    ) -> Result<()> {
        self.check_branch()?;
        self.check_outbox(self.store.branch_id())?;
        ensure!(
            !self.doc.missing_dependencies(),
            "Wait for this draft to finish downloading."
        );
        ensure!(
            self.outside.is_empty()
                && !self
                    .store
                    .0
                    .query_row("SELECT EXISTS(SELECT 1 FROM reviews)", [], |r| r
                        .get::<_, bool>(0))?,
            "Review or dismiss pending external saves before switching branches."
        );
        ensure!(
            !self.store.0.query_row(
                "SELECT EXISTS(SELECT 1 FROM meta WHERE key='writing')",
                [],
                |r| r.get::<_, bool>(0)
            )?,
            "Wait for the current file to finish saving."
        );
        let (branch, fork, mut doc) = if let Some(name) = create {
            let fork = self.store.fork_for(name, author)?;
            (
                fork.branch.clone(),
                Some(fork),
                Replica::load(&self.doc.snapshot())?,
            )
        } else {
            let all = self.store.branches()?;
            let selected = all
                .iter()
                .find(|b| b.id == to)
                .context("Choose an existing live branch.")?;
            ensure!(
                selected.id != self.store.branch_id(),
                "Already on this live branch."
            );
            (selected.clone(), None, self.document_for(to)?)
        };
        let plan = self.begin_switch(&branch, fork, &mut doc)?;
        let result = if let Some(git) = &plan.git {
            plan.write(self, Step::Park).and_then(|_| git.switch(self))
        } else {
            Ok(())
        };
        match result {
            Ok(()) => self.finish_switch(&plan, true, Some(doc)),
            Err(error) => {
                // Git can refuse a checkout (for instance if another worktree
                // holds the branch). Restore the live overlay in that case.
                self.recover_switch()
                    .context("The draft is saved. The branch switch needs attention.")?;
                if self.store.branch_id() == plan.to {
                    Ok(())
                } else {
                    Err(error)
                }
            }
        }
    }

    fn begin_switch(
        &self,
        branch: &Branch,
        fork: Option<Fork>,
        doc: &mut Replica,
    ) -> Result<Transition> {
        let stage = PrivateTempDir::new(&self.home, "Switch-")?;
        let plan = Transition::prepare(self, &stage, branch, fork, doc)?;
        self.check_branch()?;
        let tx = self.store.write_transaction()?;
        self.store.set("root", &json!({"liveRoot":self.root}))?;
        self.store.set(INTENT, &plan)?;
        self.store.set(PENDING, &true)?;
        tx.commit()?;
        let _ = stage.keep();
        Ok(plan)
    }

    pub(crate) fn recover_switch(&mut self) -> Result<()> {
        let plan = self
            .store
            .get::<Transition>(INTENT)?
            .context("No interrupted branch switch.")?;
        ensure!(
            plan.from == self.store.branch_id(),
            "The original branch has changed."
        );
        let forward = if let Some(git) = &plan.git {
            let head = self.git_head()?;
            ensure!(
                head.as_ref() == Some(&git.start) || head.as_ref() == Some(&git.end),
                "Return to the original or destination Git branch before resuming."
            );
            head.as_ref() == Some(&git.end)
        } else {
            true
        };
        self.finish_switch(&plan, forward, None)
    }

    fn finish_switch(
        &mut self,
        plan: &Transition,
        forward: bool,
        prepared: Option<Replica>,
    ) -> Result<()> {
        if let Some(git) = &plan.git {
            git.verify(self, forward)?;
        }
        plan.write(self, if forward { Step::Finish } else { Step::Undo })?;
        if let Some(git) = &plan.git {
            git.verify(self, forward)?;
        }
        let dir = plan.dir(self)?;
        let selected = if forward { &plan.to } else { &plan.from };
        let next = if forward {
            if let Some(fork) = &plan.fork {
                if !self
                    .store
                    .branches()?
                    .iter()
                    .any(|b| b.id == fork.branch.id)
                {
                    self.store.publish_fork(fork)?;
                }
            }
            // Only the uninterrupted path can reuse the verified document.
            // A retry can have newer remote edits waiting in the journal.
            Some(if let Some(doc) = prepared {
                doc
            } else {
                self.document_for(selected)?
            })
        } else {
            None
        };
        // Change the checkout pin, projection and active journal together.
        // A restart sees either the whole previous draft or the new one.
        let tx = self.store.write_transaction()?;
        if forward {
            self.store
                .set(&format!("live_projection_{}", plan.from), &self.projected)?;
            // Only keep the previous bytes for source paths that actually
            // changed. An old open buffer should get a private review instead
            // of silently replacing the text in the newly selected draft.
            tx.execute("DELETE FROM live_previous", [])?;
            for (id, base) in &plan.projection {
                if base.asset {
                    continue;
                }
                let Some(hash) = plan
                    .files
                    .get(&base.path)
                    .and_then(|f| f.before.as_ref())
                    .filter(|hash| **hash != base.hash)
                else {
                    continue;
                };
                let old = read_checked(&dir.join(hash), false)?;
                ensure!(
                    digest(&old) == *hash,
                    "Could not verify the previous live text."
                );
                tx.execute(
                    "INSERT INTO live_previous(id,path,data) VALUES(?,?,?)",
                    params![id, base.path, old],
                )?;
            }
            if let Some(git) = &plan.git {
                let mut refs = self
                    .store
                    .get::<BTreeMap<String, String>>("live_git_names")?
                    .unwrap_or_default();
                refs.insert(plan.from.clone(), git.original()?.into());
                refs.insert(plan.to.clone(), git.selected()?.into());
                self.store.set("live_git_names", &refs)?;
                self.store.set("branch", &git.end)?;
            }
            self.store.set("live_branch", selected)?;
            self.store.set("projection", &plan.projection)?;
        }
        if selected.is_empty() {
            self.store.set("root", &self.root)?;
        }
        self.store.delete(INTENT)?;
        self.store.delete(PENDING)?;
        tx.commit()?;
        if let Some(next) = next {
            self.store.select_branch(selected)?;
            self.doc = next;
            self.projected = plan.projection.clone();
        }
        self.warnings.clear();
        // Only this private, generated directory is retired. The journal
        // still holds both drafts and Git retains every local commit.
        let _ = fs::remove_dir_all(dir);
        Ok(())
    }
}

fn stage(dir: &Path, bytes: &[u8]) -> Result<String> {
    let hash = digest(bytes);
    let path = dir.join(&hash);
    if !path.try_exists()? {
        let mut f = create_new(&path, false)?;
        f.write_all(bytes)?;
        f.sync_all()?;
    }
    Ok(hash)
}

fn disk_hash(root: &Path, path: &str) -> Result<Option<String>> {
    let file = match target(root, path, false) {
        Ok(file) => file,
        Err(e)
            if e.downcast_ref::<std::io::Error>()
                .is_some_and(|e| e.kind() == ErrorKind::NotFound) =>
        {
            return Ok(None)
        }
        Err(e) => return Err(e),
    };
    match fs::symlink_metadata(&file) {
        Err(e) if e.kind() == ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
        Ok(m) => {
            ensure!(
                plain(&m) && m.is_file(),
                "Cannot switch over a link or directory at {path}."
            );
            Ok(Some(digest(&read_checked(&file, true)?)))
        }
    }
}

fn content(folder: &Workspace, doc: &Replica, file: &coset_core::File) -> Result<Vec<u8>> {
    if let Some(hash) = &file.blob {
        let bytes = folder
            .store
            .asset(hash)?
            .with_context(|| format!("Waiting for {}. Try again after sync.", file.path))?;
        ensure!(
            digest(&bytes) == *hash,
            "A saved figure failed its integrity check."
        );
        Ok(bytes)
    } else {
        Ok(doc.text(&file.id)?.into_bytes())
    }
}

impl Transition {
    fn prepare(
        folder: &Workspace,
        dir: &PrivateTempDir,
        to: &Branch,
        fork: Option<Fork>,
        doc: &mut Replica,
    ) -> Result<Self> {
        let git = Checkout::plan(folder, to, fork.is_some())?;
        let version = doc.version();
        let through = folder.store.latest()?;
        let mut projection = BTreeMap::new();
        let mut old = BTreeMap::new();
        let mut new = BTreeMap::new();
        let mut paths = BTreeSet::new();
        for file in folder.checked_files()? {
            if !folder.file_is_allowed(&file.path) {
                continue;
            }
            let base = folder
                .projected
                .get(&file.id)
                .context("Wait for files to finish saving.")?;
            ensure!(
                base.path == file.path,
                "A file was renamed. Wait for the save to finish."
            );
            let data = content(folder, &folder.doc, &file)?;
            ensure!(
                digest(&data) == base.hash,
                "Wait for {} to finish saving.",
                file.path
            );
            paths.insert(file.path.clone());
            old.insert(file.path, base.hash.clone());
        }
        let saved = if fork.is_some() {
            folder.projected.clone()
        } else {
            folder
                .store
                .get::<BTreeMap<String, Base>>(&format!("live_projection_{}", to.id))?
                .unwrap_or_default()
        };
        for f in Workspace::validate_document(doc)? {
            if !folder.file_is_allowed(&f.path) {
                continue;
            }
            let bytes = content(folder, doc, &f)?;
            let hash = digest(&bytes);
            if old.get(&f.path) != Some(&hash) {
                stage(dir.path(), &bytes)?;
            }
            paths.insert(f.path.clone());
            new.insert(f.path.clone(), hash.clone());
            let earlier = saved
                .get(&f.id)
                .filter(|base| !base.asset && base.path == f.path)
                .map(|base| base.prior_heads(base.hash != hash))
                .unwrap_or_default();
            projection.insert(
                f.id,
                Base {
                    path: f.path,
                    hash,
                    version: version.clone(),
                    stamp: None,
                    asset: f.blob.is_some(),
                    through,
                    earlier,
                },
            );
        }
        let mut git_changes = BTreeMap::new();
        if let Some(git) = &git {
            git.changes(folder,|path,before,after|{
                // A tracked file outside the live draft must never be silently
                // imported from a checkout or removed from the user's folder.
                ensure!(old.contains_key(path)||new.contains_key(path)||after.is_none(),
                    "{path} is only in the destination Git checkout. Use a separate folder to review it first.");
                let before=before.as_deref().map(|b|stage(dir.path(),b)).transpose()?;
                let after=after.as_deref().map(digest);
                git_changes.insert(path.to_owned(),(before,after));
                paths.insert(path.to_owned());
                Ok(())
            })?;
        }
        let mut keys = BTreeSet::new();
        let mut files = BTreeMap::new();
        for path in paths {
            ensure!(
                keys.insert(path_key(&path)),
                "The branch switch has paths differing only in case or normalization."
            );
            let before = old.remove(&path);
            let after = new.remove(&path);
            let (parked, checkout) = git_changes
                .remove(&path)
                .unwrap_or_else(|| (before.clone(), before.clone()));
            ensure!(
                disk_hash(&folder.root, &path)? == before,
                "{path} changed while preparing the switch. Save and try again."
            );
            if before == after && before == parked && before == checkout {
                continue;
            }
            if let Some(hash) = &before {
                let data = read_checked(&target(&folder.root, &path, false)?, true)?;
                ensure!(
                    stage(dir.path(), &data)? == *hash,
                    "{path} changed while saving the previous draft."
                );
            }
            files.insert(
                path,
                FileState {
                    before,
                    parked,
                    checkout,
                    after,
                },
            );
        }
        Ok(Self {
            directory: dir
                .path()
                .file_name()
                .context("Missing branch recovery folder")?
                .to_string_lossy()
                .into_owned(),
            rules: folder.rules().to_owned(),
            from: folder.store.branch_id().into(),
            to: to.id.clone(),
            git,
            fork,
            files,
            projection,
        })
    }

    fn dir(&self, folder: &Workspace) -> Result<PathBuf> {
        ensure!(
            self.directory.starts_with("Switch-")
                && self
                    .directory
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || c == b'-'),
            "Invalid branch recovery folder"
        );
        let path = folder.home.join(&self.directory);
        let metadata = fs::symlink_metadata(&path)?;
        ensure!(
            plain(&metadata) && metadata.is_dir(),
            "Missing branch recovery folder"
        );
        Ok(path)
    }

    fn verify_head(&self, folder: &Workspace, step: Step) -> Result<()> {
        let expected = self.git.as_ref().map(|g| {
            if step == Step::Finish {
                &g.end
            } else {
                &g.start
            }
        });
        ensure!(
            folder.git_head()?.as_ref() == expected,
            "The local Git checkout changed again during the switch."
        );
        Ok(())
    }

    fn write(&self, folder: &Workspace, step: Step) -> Result<()> {
        let dir = self.dir(folder)?;
        self.verify_head(folder, step)?;
        ensure!(
            read_policy(&folder.root)?.rules == self.rules,
            "The .cosetignore rules changed during the switch."
        );
        for (path, item) in &self.files {
            let (expected, wanted) = match step {
                Step::Park => (&item.before, &item.parked),
                Step::Finish => (&item.checkout, &item.after),
                Step::Undo => (&item.parked, &item.before),
            };
            let current = disk_hash(&folder.root, path)?;
            if &current == wanted {
                continue;
            }
            ensure!(&current==expected,
                "{path} changed outside Coset during the switch. Keep a private copy and restore the expected checkout before retrying.");
            let destination = target(&folder.root, path, true)?;
            if let Some(hash) = wanted {
                ensure!(
                    hash.len() == 64 && hash.bytes().all(|n| n.is_ascii_hexdigit()),
                    "Invalid branch recovery file."
                );
                let bytes = read_checked(&dir.join(hash), true)?;
                ensure!(
                    digest(&bytes) == *hash,
                    "Cannot verify the saved copy of {path}."
                );
                let tmp = Prepared::new(&destination, &bytes)?;
                let destination = target(&folder.root, path, false)?;
                if let Some(prior) = current {
                    tmp.replace(&destination, &prior, true, || {
                        self.verify_head(folder, step)
                    })?;
                } else {
                    self.verify_head(folder, step)?;
                    tmp.create(&destination)?;
                }
            } else {
                self.verify_head(folder, step)?;
                ensure!(
                    disk_hash(&folder.root, path)? == current,
                    "{path} changed before retiring the old copy."
                );
                fs::remove_file(destination)?;
            }
        }
        self.verify_head(folder, step)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn tempdir() -> Result<PrivateTempDir> {
        PrivateTempDir::new(&std::env::temp_dir(), "coset-test-")
    }

    fn git(folder: &Path, args: &[&str]) -> Result<String> {
        let out = crate::disk::local_git::command(folder)?
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .args([
                "-c",
                "user.name=Test Writer",
                "-c",
                "user.email=test@example.invalid",
                "-c",
                "core.hooksPath=/dev/null",
                "-c",
                "commit.gpgSign=false",
            ])
            .args(args)
            .output()?;
        ensure!(
            out.status.success(),
            "{}",
            String::from_utf8_lossy(&out.stderr)
        );
        Ok(String::from_utf8(out.stdout)?.trim_end().to_owned())
    }

    #[test]
    fn two_parent_git_merge_keeps_live_edits_off_the_index() -> Result<()> {
        use crate::merge;
        let root = PrivateTempDir::new(&std::env::temp_dir(), "Coset paper -")?;
        let home = tempdir()?;
        let folder = root.path();
        let name = "chapters/étude.tex";
        let path = folder.join(name);
        fs::create_dir(folder.join("chapters"))?;
        fs::write(&path, "A\none\nB\ntwo\nC\n")?;
        git(folder, &["init", "-b", "trunk"])?;
        git(folder, &["config", "user.name", "Test Writer"])?;
        git(folder, &["config", "user.email", "test@example.invalid"])?;
        git(folder, &["add", "--", name])?;
        git(folder, &["commit", "-m", "Initial"])?;
        let mut work = Workspace::open(folder, home.path())?;
        work.reconcile()?;
        let save = |work: &mut Workspace, text: &str| -> Result<()> {
            fs::write(&path, text)?;
            work.reconcile_approved(&BTreeMap::from([(name.into(), digest(text.as_bytes()))]))
        };
        work.switch_live("", Some("proof"), None)?;
        let proof = work.store.branch_id().to_owned();
        save(&mut work, "A\nproof\nB\ntwo\nC\n")?;
        git(folder, &["commit", "-am", "Proof"])?;
        let source = git(folder, &["rev-parse", "HEAD"])?;
        save(&mut work, "A\nproof draft\nB\ntwo\nC\n")?;
        work.switch_live("", None, None)?;
        save(&mut work, "A\none\nB\nmain\nC\n")?;
        git(folder, &["commit", "-am", "Main"])?;
        let target = git(folder, &["rev-parse", "HEAD"])?;
        let read = |command| {
            merge::Request::parse(&work, &command)?.read(
                &home.path().join("replica.sqlite"),
                "",
                &work.policy,
            )
        };
        let preview = read(json!({"op":"previewMerge", "from":proof, "to":""}))?;
        assert_eq!(preview["git"]["mode"], "merge");
        let plan = read(json!({"op":"mergeBranches", "from":proof, "to":"",
            "token":preview["token"],"gitToken":preview["git"]["token"],
            "resolutions":{}, "gitResolutions":{}}))?;
        let lock = merge::lock(&work, &plan)?.context("Missing Git index lock")?;
        let data = coset_core::decode(plan["data"].as_str().unwrap())?;
        work.receive(crate::store::CHANGE, &data, None)?;
        lock.finish()?;
        work.reconcile()?;
        assert_eq!(
            git(folder, &["log", "-1", "--format=%P"])?,
            format!("{target} {source}")
        );
        assert_eq!(
            git(folder, &["show", &format!(":{name}")])?,
            "A\nproof\nB\nmain\nC"
        );
        assert_eq!(fs::read_to_string(path)?, "A\nproof draft\nB\nmain\nC\n");
        assert!(!folder.join(".git/index.lock").try_exists()?);
        Ok(())
    }

    #[test]
    fn interruption_before_and_after_git_moved() -> Result<()> {
        for stage in 0..=4 {
            let root = tempdir()?;
            let home = tempdir()?;
            let folder = root.path();
            let path = folder.join("main.tex");
            let second = folder.join("appendix.tex");
            fs::write(&path, "Committed on main.")?;
            fs::write(&second, "Appendix on main.")?;
            git(folder, &["init", "-b", "main"])?;
            git(folder, &["add", "--", "main.tex", "appendix.tex"])?;
            git(folder, &["commit", "-m", "Initial"])?;
            let mut work = Workspace::open(folder, home.path())?;
            work.reconcile()?;
            fs::write(&path, "Live on main.")?;
            work.reconcile_approved(&BTreeMap::from([(
                "main.tex".into(),
                digest(b"Live on main."),
            )]))?;
            work.switch_live("", Some("proof"), None)?;
            let proof = work.store.branch_id().to_string();
            fs::write(&path, "Committed on proof.")?;
            fs::write(&second, "Appendix on proof.")?;
            work.reconcile_approved(&BTreeMap::from([
                ("main.tex".into(), digest(b"Committed on proof.")),
                ("appendix.tex".into(), digest(b"Appendix on proof.")),
            ]))?;
            git(folder, &["commit", "-am", "Proof"])?;
            fs::write(&path, "Live on proof.")?;
            work.reconcile_approved(&BTreeMap::from([(
                "main.tex".into(),
                digest(b"Live on proof."),
            )]))?;
            let count = work.store.latest()?;
            let mut target = work.document_for("")?;
            let plan = work.begin_switch(&work.store.branches()?[0], None, &mut target)?;
            if stage >= 1 {
                plan.write(&work, Step::Park)?;
            }
            if stage >= 2 {
                plan.git.as_ref().unwrap().switch(&work)?;
            }
            if stage == 3 {
                plan.write(&work, Step::Finish)?;
            }
            if stage == 4 {
                fs::write(&path, "An outside edit while Coset was down.")?;
            }
            drop(work);
            let mut restored = Workspace::open(folder, home.path())?;
            if stage == 4 {
                assert!(restored.switch_pending()?);
                assert!(restored.reconcile().is_err());
                assert_eq!(restored.store.latest()?, count);
                assert_eq!(
                    fs::read_to_string(&path)?,
                    "An outside edit while Coset was down."
                );
                fs::write(&path, "Committed on main.")?;
                restored.recover_switch()?;
            }
            assert!(!restored.switch_pending()?);
            restored.reconcile()?;
            assert_eq!(restored.store.latest()?, count);
            let current = restored.store.branch_id();
            if stage >= 2 {
                assert!(current.is_empty());
                assert_eq!(fs::read_to_string(&path)?, "Live on main.");
                assert_eq!(fs::read_to_string(&second)?, "Appendix on main.");
                restored.switch_live(&proof, None, None)?;
            } else {
                assert_eq!(current, proof);
            }
            assert_eq!(fs::read_to_string(&path)?, "Live on proof.");
            assert_eq!(fs::read_to_string(&second)?, "Appendix on proof.");
            assert_eq!(restored.store.latest()?, count);
        }
        Ok(())
    }

    #[test]
    fn unfinished_non_git_fork_is_completed_once() -> Result<()> {
        let root = tempdir()?;
        let home = tempdir()?;
        fs::write(root.path().join("main.tex"), "Offline draft")?;
        let mut work = Workspace::open(root.path(), home.path())?;
        work.reconcile()?;
        let count = work.store.latest()?;
        let fork = work.store.fork_for("review", None)?;
        let branch = fork.branch.clone();
        let mut target = Replica::load(&work.doc.snapshot())?;
        let plan = work.begin_switch(&branch, Some(fork), &mut target)?;
        // A crash between publishing the branch record and committing the
        // local projection must not republish a second branch on restart.
        work.store.publish_fork(plan.fork.as_ref().unwrap())?;
        drop(work);
        let mut restored = Workspace::open(root.path(), home.path())?;
        assert_eq!(restored.store.branch_id(), branch.id);
        assert_eq!(restored.store.branches()?.len(), 2);
        assert!(!restored.switch_pending()?);
        restored.reconcile()?;
        assert_eq!(restored.store.latest()?, count + 1);
        Ok(())
    }
}
