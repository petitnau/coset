//! Carry the private index over a shared commit without consulting a single
//! working file. Equal blobs are already committed. Different edits to the
//! same file and separate histories need an explicit, tip-bound review.
use super::objects::{git, local, run};
use crate::{
    disk::{
        local_git::{blob, set_index, tree},
        Workspace,
    },
    merge::text::{split, Part},
};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{digest, paths::file_type};
use coset_files::{PrivateTempDir, Stamp};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Read;
use std::path::Path;
use std::process::Stdio;

#[derive(Clone, Debug)]
pub(super) struct Pending {
    pub id: String,
    pub name: String,
    pub diverged: bool,
}
impl std::fmt::Display for Pending {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if self.diverged {
            write!(f, "{} has separate local and shared commits.", self.name)
        } else {
            write!(
                f,
                "A shared commit also changes files you staged on {}.",
                self.name
            )
        }
    }
}
impl std::error::Error for Pending {}

pub(super) struct Update<'a> {
    pub id: &'a str,
    pub name: &'a str,
    pub next: &'a str,
    pub active: bool,
}

pub(super) struct Review<'a> {
    pub room: &'a str,
    pub tag: &'a str,
    pub token: Option<&'a str>,
}

#[derive(Default)]
pub(super) struct Plan {
    pub index: Option<Vec<u8>>,
    pub preview: Option<Value>,
    pub backup: Option<(String, String)>,
}

// The lock on the real index is held throughout. write-tree may refresh
// cache entries, so even this read uses a dedicated copy of the index.
fn at(root: &Path, path: &Path, args: &[&str], data: Option<&[u8]>) -> Result<String> {
    let mut c = git(root)?;
    set_index(&mut c, path)?;
    run(c, args, data)
}

fn matches(root: &Path, oid: Option<&str>) -> Result<bool> {
    let mut cmd = git(root)?;
    cmd.args([
        "diff",
        "--cached",
        "--quiet",
        "--no-ext-diff",
        "--no-textconv",
        "--ita-visible-in-index",
        "--ignore-submodules=none",
    ]);
    if let Some(hash) = oid {
        cmd.arg(hash);
    }
    match cmd.arg("--").output()?.status.code() {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => bail!("Git could not check the staged files."),
    }
}

fn ordinary_index(root: &Path) -> Result<()> {
    // A snapshot of a tree cannot represent these private index features.
    // Leave them exactly as they are until the user finishes in Git.
    let flags = local(root, &["ls-files", "-v", "-z"])?;
    ensure!(
        flags
            .split_terminator('\0')
            .all(|line| line.starts_with("H "))
            && local(root, &["rev-parse", "--shared-index-path"])?.is_empty(),
        "Finish conflicts or special index operations in Git, then retry sync."
    );
    Ok(())
}

type Tree = BTreeMap<String, String>;

// Compare ordinary UTF-8 sources only. A binary, mode change or overlapping
// line is saved on the local branch, never spliced or written with markers.
fn combine(root: &Path, path: &str, a: &str, b: &str, c: &str) -> Result<Option<String>> {
    if file_type(path) != Some(false) || ![a, b, c].iter().all(|i| i.starts_with("100644 blob ")) {
        return Ok(None);
    }
    let read = |info: &str| -> Option<String> {
        let bytes = blob(root, Some(&info.to_owned()), 2 * 1024 * 1024).ok()??;
        if bytes.contains(&0) {
            return None;
        }
        String::from_utf8(bytes).ok()
    };
    let (Some(base), Some(ours), Some(theirs)) = (read(a), read(b), read(c)) else {
        return Ok(None);
    };
    let mut joined = String::new();
    for part in split(path, &base, &ours, &theirs)? {
        match part {
            Part::Plain { text } => joined.push_str(&text),
            Part::Conflict { .. } => return Ok(None),
        }
    }
    let hash = run(
        git(root)?,
        &["hash-object", "-w", "--stdin"],
        Some(joined.as_bytes()),
    )?;
    Ok(Some(format!("100644 blob {hash}")))
}

fn install_tree(root: &Path, index: &Path, base: &Tree, result: &Tree, width: usize) -> Result<()> {
    if base == result {
        return Ok(());
    }
    // Remove before adding so a staged file can become a directory.
    let mut rows = String::new();
    for path in base.keys().filter(|p| !result.contains_key(*p)) {
        rows.push_str(&format!("0 {}\t{path}\0", "0".repeat(width)));
    }
    for (path, info) in result {
        if base.get(path) != Some(info) {
            rows.push_str(&format!("{info}\t{path}\0"));
        }
    }
    at(
        root,
        index,
        &["update-index", "-z", "--index-info"],
        Some(rows.as_bytes()),
    )?;
    let actual = at(root, index, &["write-tree"], None)?;
    ensure!(
        tree(root, &actual)? == *result,
        "A file and folder overlap. Review staging in Git first."
    );
    Ok(())
}

fn patch(root: &Path, old: &str, new: &str) -> Result<String> {
    const LIMIT: u64 = 96 * 1024;
    let mut cmd = git(root)?;
    let mut child = cmd
        .args([
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--no-renames",
            "--no-color",
            "--ignore-submodules=none",
            "--no-relative",
            old,
            new,
            "--",
        ])
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut bytes = vec![];
    let result = child
        .stdout
        .take()
        .context("Git comparison unavailable.")?
        .take(LIMIT + 1)
        .read_to_end(&mut bytes);
    let truncated = bytes.len() > LIMIT as usize;
    if truncated || result.is_err() {
        let _ = child.kill();
    }
    let status = child.wait()?;
    result?;
    ensure!(
        status.success() || truncated,
        "Could not compare these Git versions."
    );
    let mut out = String::from_utf8_lossy(&bytes).into_owned();
    if truncated {
        out.push_str("\n… Diff truncated. Inspect the complete changes in Git.");
    }
    Ok(out)
}

fn save_staging(root: &Path, head: &str, staged: &str) -> Result<String> {
    let mut c = git(root)?;
    for role in ["AUTHOR", "COMMITTER"] {
        c.env(format!("GIT_{role}_NAME"), "Coset")
            .env(format!("GIT_{role}_EMAIL"), "local@coset.invalid");
    }
    run(
        c,
        &[
            "commit-tree",
            staged,
            "-p",
            head,
            "-m",
            "Local staging before a shared Git update",
        ],
        None,
    )
}

struct Carry {
    overlap: bool,
    saved: Vec<String>,
    kept: Option<String>,
}

impl Update<'_> {
    // Limit expensive per-file diffs on the folder writer. Additional
    // overlapping files are preserved whole in the saved local branch.
    fn carry(
        &self,
        root: &Path,
        index: &Path,
        old: &str,
        oid: &str,
        reviewing: bool,
    ) -> Result<Carry> {
        let mut overlap = 0;
        let mut kept = None;
        let mut saved = Vec::new();
        let original = tree(root, old)?;
        let private = tree(root, oid)?;
        let incoming = tree(root, self.next)?;
        let mut result = incoming.clone();
        let paths = original
            .keys()
            .chain(private.keys())
            .collect::<BTreeSet<_>>();
        for path in paths {
            let a = original.get(path);
            let b = private.get(path);
            let c = incoming.get(path);
            if a == b || b == c {
                continue;
            }
            if a == c {
                if let Some(info) = b {
                    result.insert(path.clone(), info.clone());
                } else {
                    result.remove(path);
                }
                continue;
            }
            if !reviewing {
                return Err(self.pending(false).into());
            }
            overlap += 1;
            let combined = match (a, b, c) {
                (Some(a), Some(b), Some(c)) if overlap <= 16 => combine(root, path, a, b, c)?,
                _ => None,
            };
            if let Some(info) = combined {
                result.insert(path.clone(), info);
            } else {
                saved.push(path.clone());
            }
        }
        // A file at "figures" and a file at "figures/a" are different
        // paths, but Git cannot represent both. Never allow update-index to
        // evict an incoming entry as a side effect of replaying the other.
        let mut blocked = BTreeSet::new();
        for path in result.keys() {
            for (end, _) in path.match_indices('/') {
                let prefix = &path[..end];
                if result.contains_key(prefix) {
                    if !reviewing {
                        return Err(self.pending(false).into());
                    }
                    let local = if incoming.contains_key(path) {
                        prefix
                    } else {
                        path
                    };
                    blocked.insert(local.to_owned());
                }
            }
        }
        for path in blocked {
            overlap += 1;
            result.remove(&path);
            saved.push(path);
        }
        install_tree(root, index, &incoming, &result, self.next.len())?;
        if result != incoming {
            kept = Some(at(root, index, &["write-tree"], None)?);
        }
        Ok(Carry {
            overlap: overlap > 0,
            saved,
            kept,
        })
    }

    fn pending(&self, diverged: bool) -> Pending {
        Pending {
            id: self.id.to_owned(),
            name: self.name.to_owned(),
            diverged,
        }
    }

    pub(super) fn plan(
        &self,
        w: &Workspace,
        before: Option<&str>,
        diverged: bool,
        review: Option<&Review<'_>>,
    ) -> Result<Plan> {
        if diverged && review.is_none() {
            return Err(self.pending(true).into());
        }
        let root = &w.root;
        let mut plan = Plan::default();
        if !diverged && (!self.active || matches(root, Some(self.next))?) {
            return Ok(plan);
        }
        let temp = PrivateTempDir::new(&w.home, "shared-index-")?;
        let index = temp.path().join("next");
        let mut staged = None;
        let mut kept = None;
        let mut overlap = false;
        let mut saved = Vec::new();
        if self.active {
            ordinary_index(root)?;
            at(root, &index, &["read-tree", self.next], None)?;
            if !matches(root, before)? {
                let old = before.context(
                    "Commit or unstage your files before receiving the first shared commit.",
                )?;
                let src = root.join(".git/index");
                let copy = temp.path().join("staged");
                Stamp::read(&src)?;
                fs::copy(src, &copy)?;
                let oid = at(root, &copy, &["write-tree"], None)?;
                ensure!(
                    matches(root, Some(&oid))?,
                    "Finish intent-to-add files in Git, then retry sync."
                );
                if !diverged {
                    let carry = self.carry(root, &index, old, &oid, review.is_some())?;
                    overlap = carry.overlap;
                    saved = carry.saved;
                    kept = carry.kept;
                }
                staged = Some(oid);
            }
            plan.index = Some(fs::read(&index)?);
        }
        if !diverged && !overlap {
            ensure!(
                review.and_then(|r| r.token).is_none(),
                "Staging changed. Review the incoming commit again."
            );
            return Ok(plan);
        }

        let review = review.context("Review this update in Git.")?;
        let old = before.context("Missing the local Git commit.")?;
        let fingerprint = digest(&serde_json::to_vec(&(
            review.room,
            review.tag,
            w.store.branch_id(),
            self.id,
            self.name,
            self.active,
            old,
            self.next,
            &staged,
            &kept,
            &saved,
            diverged,
        ))?);
        let backup = if diverged || !saved.is_empty() {
            let prefix = format!("coset-saved-{}", &fingerprint[..12]);
            let branches = local(
                root,
                &["for-each-ref", "--format=%(refname:strip=2)", "refs/heads/"],
            )?;
            let name = std::iter::once(prefix.clone())
                .chain((2..=100).map(|i| format!("{prefix}-{i}")))
                .find(|name| {
                    !branches
                        .lines()
                        .any(|b| crate::disk::local_git::conflicts(name, b))
                })
                .context("Choose a free branch name in Git first.")?;
            Some(name)
        } else {
            None
        };
        let token = digest(&serde_json::to_vec(&(fingerprint, &backup))?);
        if let Some(approval) = review.token {
            ensure!(
                token == approval,
                "Git changed during review. Check the incoming commit again."
            );
            if let Some(branch) = backup {
                let saved_head = match &staged {
                    None => old.to_string(),
                    Some(tree) => save_staging(root, old, tree)?,
                };
                plan.backup = Some((branch, saved_head));
            }
        } else {
            let describe = |id: &str| {
                local(
                    root,
                    &[
                        "log",
                        "-1",
                        "--no-show-signature",
                        "--format=%an · %s",
                        id,
                        "--",
                    ],
                )
                .map(|s| {
                    s.chars()
                        .filter(|c| !c.is_control())
                        .take(160)
                        .collect::<String>()
                })
            };
            plan.preview = Some(json!({
                "token":token, "tag":review.tag, "branch":self.name, "active":self.active,
                "local":old, "shared":self.next, "diverged":diverged,
                "localTitle":describe(old)?, "sharedTitle":describe(self.next)?,
                "backup":backup, "saved":saved.iter().take(6).collect::<Vec<_>>(), "savedCount":saved.len(),
                "incomingDiff":patch(root,old,self.next)?,
                "stagedDiff":staged.as_deref().map(|s| patch(root,old,s)).transpose()?,
                "keptDiff":kept.as_deref().map(|s| patch(root,self.next,s)).transpose()?,
            }));
        }
        Ok(plan)
    }
}
