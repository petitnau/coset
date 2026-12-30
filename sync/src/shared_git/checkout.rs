//! Journal a ref and index update. Never write or rescan a paper file on
//! behalf of an incoming commit.
use super::{
    incoming::{Pending, Review, Update},
    objects::{self, descends, git, local, run},
    Tip, Tips,
};
use crate::disk::{
    local_git::{check_operation, conflicts, local_name, reference},
    Workspace,
};
use anyhow::{ensure, Context, Result};
use coset_files::{plain, Stamp};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

const INTENT: &str = "shared_git_index_intent";
const CHANGED: &str = "The Git checkout changed. Review it before syncing commits.";

#[derive(Serialize, Deserialize)]
struct Intent {
    branch: String,
    next: String,
    lock: Stamp,
    backup: Option<(String, String)>,
}

pub(super) fn check(w: &Workspace) -> Result<String> {
    w.check_branch()?;
    let head = w
        .git_head()?
        .context("Initialize Git at the project root first.")?;
    let name = local_name(&head)?.to_string();
    let dir = w.root.join(".git");
    let meta = dir
        .symlink_metadata()
        .context("Open the folder at the Git repository root.")?;
    ensure!(
        meta.is_dir()
            && plain(&meta)
            && !dir.join("commondir").try_exists()?
            && !dir.join("info/sparse-checkout").try_exists()?
            && !dir.join("shallow").try_exists()?,
        "Git sharing requires a complete repository in the project folder."
    );
    ensure!(
        Path::new(&local(&w.root, &["rev-parse", "--show-toplevel"])?).canonicalize()? == w.root,
        CHANGED
    );
    check_operation(&w.root)?;
    Ok(name)
}
fn direct(root: &Path, branch: &str) -> Result<Option<String>> {
    let full = format!("refs/heads/{branch}");
    ensure!(
        git(root)?
            .args(["symbolic-ref", "-q", &full])
            .output()?
            .status
            .code()
            == Some(1),
        "Use an ordinary Git branch, not an alias."
    );
    reference(root, &full)
}

pub(super) fn linked(w: &Workspace, id: &str) -> Result<Tip> {
    let here = check(w)?;
    let name = if id == w.store.branch_id() {
        here
    } else {
        w.store
            .get::<BTreeMap<String, String>>("live_git_names")?
            .and_then(|mut names| names.remove(id))
            .context(CHANGED)?
    };
    ensure!(crate::branches::valid_name(&name), CHANGED);
    let oid = direct(&w.root, &name)?.context("A linked Git branch is missing.")?;
    Ok(Tip { name, oid })
}

pub(super) fn current(w: &Workspace) -> Result<Tips> {
    let here = check(w)?;
    let mut names = w
        .store
        .get::<BTreeMap<String, String>>("live_git_names")?
        .unwrap_or_default();
    names.insert(w.store.branch_id().into(), here);
    let mut result = Tips::new();
    for b in w.store.branches()? {
        if let Some(name) = names.get(&b.id) {
            ensure!(crate::branches::valid_name(name), CHANGED);
            let oid = direct(&w.root, name)?.context("A linked Git branch is missing.")?;
            result.insert(
                b.id,
                Tip {
                    name: name.clone(),
                    oid,
                },
            );
        }
    }
    ensure!(
        result.contains_key(""),
        "Make a first commit on the main draft before sharing Git."
    );
    super::validate(&result)?;
    Ok(result)
}

pub(super) fn begin(w: &Workspace, changes: &Tips, allow_init: bool) -> Result<()> {
    recover(w)?;
    w.check_branch()?;
    if w.git_head()?.is_none() {
        ensure!(
            allow_init && !w.root.join(".git").try_exists()?,
            "Git is missing. Open Git to review the repository."
        );
        let first = changes
            .get(w.store.branch_id())
            .or_else(|| changes.get(""))
            .context("Missing main Git commit.")?;
        objects::init(&w.root, first, false)?;
    }
    check(w)?;
    Ok(())
}

pub(super) fn recover(w: &Workspace) -> Result<()> {
    let Some(plan) = w.store.get::<Intent>(INTENT)? else {
        return Ok(());
    };
    let dir = w.root.join(".git");
    ensure!(
        crate::branches::valid_name(&plan.branch) && plain(&dir.symlink_metadata()?),
        CHANGED
    );
    let lock = dir.join("index.lock");
    if lock.try_exists()? {
        ensure!(
            Stamp::read(&lock)? == plan.lock,
            "Another Git operation owns the index. Wait for it to finish."
        );
        ensure!(
            local(&w.root, &["symbolic-ref", "HEAD"])? == format!("refs/heads/{}", plan.branch),
            CHANGED
        );
        let saved = match &plan.backup {
            Some((name, oid)) => {
                crate::branches::valid_name(name) && direct(&w.root, name)?.as_ref() == Some(oid)
            }
            None => true,
        };
        if saved && direct(&w.root, &plan.branch)?.as_deref() == Some(&plan.next) {
            fs::rename(lock, dir.join("index"))
                .context("Could not finish saving the Git index. Retry in Git.")?;
        } else {
            fs::remove_file(lock)?;
        }
    }
    w.store.delete(INTENT)
}

struct Lock(Option<PathBuf>);
impl Drop for Lock {
    fn drop(&mut self) {
        if let Some(path) = &self.0 {
            let _ = fs::remove_file(path);
        }
    }
}

pub(super) fn resolve(
    w: &Workspace,
    pending: &Pending,
    tip: &Tip,
    review: Review<'_>,
) -> Result<Option<Value>> {
    recover(w)?;
    let branch = linked(w, &pending.id)?;
    ensure!(branch.name == pending.name, CHANGED);
    let update = Update {
        id: &pending.id,
        name: &branch.name,
        next: &tip.oid,
        active: pending.id == w.store.branch_id(),
    };
    advance(w, update, true, Some(review))
}

fn advance(
    w: &Workspace,
    update: Update<'_>,
    known: bool,
    review: Option<Review<'_>>,
) -> Result<Option<Value>> {
    let Update {
        name, next, active, ..
    } = update;
    let root = &w.root;
    let before = direct(root, name)?;
    ensure!(
        known || before.is_none(),
        "A private Git branch already uses {name}. Rename it before receiving this shared branch."
    );
    if before.as_deref() == Some(next) {
        return Ok(None);
    }
    let mut diverged = false;
    if let Some(old) = before.as_ref() {
        // An existing clone may already contain the incoming commit and a
        // later, private commit. Never rewind it or publish the later one.
        if known && descends(root, next, old)? {
            return Ok(None);
        }
        diverged = !descends(root, old, next)?;
    }
    let full = format!("refs/heads/{name}");
    let expected = before.clone().unwrap_or_else(|| "0".repeat(next.len()));
    let dir = root.join(".git");
    let lock = dir.join("index.lock");
    let mut file = coset_files::create_new(&lock, false)
        .context("Git is updating the checkout. Try again.")?;
    let mut guard = Lock(Some(lock.clone()));
    let worktrees = local(root, &["worktree", "list", "--porcelain", "-z"])?;
    if before.is_some() {
        let needle = format!("branch {full}");
        ensure!(
            worktrees.split('\0').filter(|line| *line == needle).count() == usize::from(active),
            "Close the other working copy of {name} before syncing Git."
        );
    }
    let selected = local(root, &["symbolic-ref", "HEAD"])?;
    ensure!((selected == full) == active, CHANGED);
    check_operation(root)?;
    let plan = update.plan(w, before.as_deref(), diverged, review.as_ref())?;
    if let Some(request) = &review {
        // A changed index can make the review unnecessary. A preview is
        // always read-only and an old approval never becomes an auto-sync.
        if request.token.is_none() {
            return Ok(plan.preview);
        }
        ensure!(
            plan.preview.is_none() && (diverged || plan.index.is_some()),
            CHANGED
        );
    }
    let replace = plan.index.is_some();
    if let Some(index) = &plan.index {
        file.write_all(index)?;
        file.sync_all()?;
    }
    drop(file);
    if replace {
        w.store.set(
            INTENT,
            &Intent {
                branch: name.to_owned(),
                next: next.to_owned(),
                lock: Stamp::read(&lock)?,
                backup: plan.backup.clone(),
            },
        )?;
    }
    // Both branch updates succeed together or neither does. Never reuse
    // or overwrite an existing backup name.
    let mut refs = format!("update {full} {next} {expected}\n");
    if let Some((branch, saved)) = &plan.backup {
        refs.push_str(&format!("create refs/heads/{branch} {saved}\n"));
    }
    let changed = run(
        git(root)?,
        &[
            "update-ref",
            "--no-deref",
            "-m",
            "Coset shared commit",
            "--stdin",
        ],
        Some(refs.as_bytes()),
    );
    if replace {
        guard.0.take();
        recover(w)?;
    }
    changed.context(CHANGED)?;
    Ok(review
        .map(|_| serde_json::json!({"applied":true,"backup":plan.backup.map(|(branch,_)|branch)})))
}

pub(super) fn follow(w: &Workspace, tips: &Tips) -> Result<()> {
    recover(w)?;
    let here = check(w)?;
    let active = w.store.branch_id();
    let mut names = w
        .store
        .get::<BTreeMap<String, String>>("live_git_names")?
        .unwrap_or_default();
    names.insert(active.to_string(), here);
    let branches = w.store.branches()?;
    let ids: BTreeSet<_> = branches.iter().map(|b| b.id.as_str()).collect();
    // Fast-forward inactive branches first so a local staged edit doesn't
    // prevent another branch from receiving its correct fork point.
    let mut order: Vec<_> = tips.iter().collect();
    order.sort_by_key(|(id, _)| id.as_str() == active);
    for (id, tip) in order {
        ensure!(
            ids.contains(id.as_str()),
            "Waiting for the shared draft to arrive."
        );
        let known = names.contains_key(id);
        let mut name = names.get(id).unwrap_or(&tip.name).clone();
        if !known {
            // Even a same-tip branch may belong to a different local task.
            // Reserve a distinct name before advancing this new live ID.
            let local_names = local(
                &w.root,
                &["for-each-ref", "--format=%(refname:strip=2)", "refs/heads/"],
            )?;
            let taken = |n: &str| {
                names.values().any(|other| conflicts(n, other))
                    || local_names.lines().any(|other| conflicts(n, other))
            };
            if taken(&name) {
                name = format!("coset-{}", if id.is_empty() { "main" } else { id });
                ensure!(
                    !taken(&name),
                    "Rename the private Git branch {name} before receiving this draft."
                );
            }
        }
        ensure!(
            crate::branches::valid_name(&name)
                && !names.iter().any(|(i, n)| i != id && conflicts(&name, n)),
            "Two live branches use the same local Git name."
        );
        advance(
            w,
            Update {
                id,
                name: &name,
                next: &tip.oid,
                active: active == id,
            },
            known,
            None,
        )?;
        if names.get(id) != Some(&name) {
            names.insert(id.clone(), name);
            w.store.set("live_git_names", &names)?;
        }
    }
    w.store.set("live_git_names", &names)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn paper(base: &Path, name: &str) -> Result<Workspace> {
        let root = base.join(name);
        fs::create_dir(&root)?;
        Workspace::open(&root, &base.join(format!("{name}-state")))
    }

    fn revision(w: &Workspace, text: &str) -> Result<Tips> {
        fs::write(w.root.join("main.tex"), text)?;
        local(&w.root, &["add", "--", "main.tex"])?;
        local(
            &w.root,
            &[
                "-c",
                "user.name=Writer",
                "-c",
                "user.email=writer@example.invalid",
                "commit",
                "-m",
                "Chapter",
            ],
        )?;
        current(w)
    }

    #[test]
    fn fast_forward_preserves_working_text_and_private_staging() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let a = paper(temp.path(), "One")?;
        // The real service canonicalizes its private state root before
        // opening the workspace. On Windows this adds a verbatim prefix.
        let b = paper(&temp.path().canonicalize()?, "Other writer λ")?;
        let verify = temp.path().join("accepted");
        let first = Tip {
            name: "trunk".into(),
            oid: "0".repeat(40),
        };
        objects::init(&a.root, &first, false)?;
        let send = |prior: &Tips, next: &Tips| -> Result<()> {
            let pack = objects::pack(&a.root, prior, next)?;
            let verified = objects::verify(&verify, prior, next, &pack)?;
            begin(&b, next, prior.is_empty())?;
            objects::import(&b.root, "fixture", next, &verified)
        };
        let old = revision(&a, "A")?;
        let path = b.root.join("main.tex");
        fs::write(&path, "A newer live draft")?;
        let before = Stamp::read(&path)?;
        send(&Tips::new(), &old)?;
        follow(&b, &old)?;
        assert_eq!(before, Stamp::read(&path)?);
        assert_eq!(current(&b)?, old);
        local(&b.root, &["add", "--", "main.tex"])?;
        let next = revision(&a, "B")?;
        send(&old, &next)?;
        assert!(follow(&b, &next).unwrap_err().is::<Pending>());
        assert_eq!(current(&b)?, old);
        assert_eq!(
            local(&b.root, &["show", ":main.tex"])?,
            "A newer live draft"
        );
        local(&b.root, &["restore", "--staged", "--", "main.tex"])?;
        follow(&b, &next)?;
        assert_eq!(current(&b)?, next);
        assert_eq!(local(&b.root, &["show", ":main.tex"])?, "B");
        assert_eq!(before, Stamp::read(&path)?);
        assert_eq!(fs::read_to_string(path)?, "A newer live draft");
        assert!(!b.root.join(".git/index.lock").try_exists()?);
        Ok(())
    }
}
