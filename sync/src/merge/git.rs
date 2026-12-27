//! Git is an optional, local layer. The only operands are two pinned local
//! commits, never the working tree or a snapshot of the live document. Use
//! a private bare repository with read-only alternates for merge-tree, so
//! previews don't run project merge drivers or leave markers in the index.
use super::plan::{Choices, Item};
use crate::{
    branches::valid_name,
    disk::{
        local_git::{command, reference},
        Workspace,
    },
    store::{Store, MAX_ASSET},
};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{
    digest,
    merge::Document,
    paths::{file_type, Policy},
};
use coset_files::PrivateTempDir;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

const MOVED: &str = "The local Git branches changed. Refresh the merge before continuing.";

fn run(mut cmd: Command, args: &[&str], data: Option<&[u8]>) -> Result<Output> {
    cmd.args(args);
    let Some(input) = data else {
        return cmd.output().context("Git is unavailable on this computer.");
    };
    let mut child = cmd
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()?;
    let mut stdin = child.stdin.take().context("Git input is unavailable.")?;
    // Drain both outputs while writing (a large pack can fill a pipe).
    std::thread::scope(|s| -> Result<_> {
        let writer = s.spawn(move || stdin.write_all(input));
        let out = child.wait_with_output()?;
        let sent = writer
            .join()
            .map_err(|_| anyhow::anyhow!("Git input stopped."))?;
        if out.status.success() {
            sent?
        }
        Ok(out)
    })
}

fn checked(out: Output) -> Result<Vec<u8>> {
    ensure!(
        out.status.success(),
        "Git could not finish this merge. {}",
        String::from_utf8_lossy(&out.stderr)
            .trim()
            .chars()
            .take(500)
            .collect::<String>()
    );
    Ok(out.stdout)
}
fn local(root: &Path, args: &[&str]) -> Result<String> {
    Ok(
        String::from_utf8(checked(run(command(root)?, args, None)?)?)?
            .trim_end()
            .to_owned(),
    )
}
fn object_id(s: &str) -> Result<String> {
    ensure!(
        matches!(s.len(), 40 | 64) && s.bytes().all(|c| c.is_ascii_hexdigit()),
        "Invalid Git object."
    );
    Ok(s.to_owned())
}
fn private(dir: &Path) -> Result<Command> {
    let mut cmd = command(dir)?;
    cmd.env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_ATTR_NOSYSTEM", "1")
        .env("GIT_CEILING_DIRECTORIES", dir);
    Ok(cmd)
}
fn read(dir: &Path, args: &[&str], data: Option<&[u8]>) -> Result<Vec<u8>> {
    checked(run(private(dir)?, args, data)?)
}
fn oid(dir: &Path, args: &[&str], data: Option<&[u8]>) -> Result<String> {
    object_id(std::str::from_utf8(&read(dir, args, data)?)?.trim())
}

#[derive(Serialize, Deserialize, PartialEq, Eq)]
struct Tips {
    source: String,
    target: String,
    from: String,
    to: String,
    here: bool,
    dir: PathBuf,
}
impl Tips {
    fn get(root: &Path, store: &Store, active: &str, from: &str, to: &str) -> Result<Self> {
        let refs = store
            .get::<BTreeMap<String, String>>("live_git_names")?
            .unwrap_or_default();
        let name = |id: &str| {
            refs.get(id)
                .filter(|n| valid_name(n))
                .cloned()
                .context("Open both branches in Coset once to connect their local Git branches.")
        };
        let source = name(from)?;
        let target = name(to)?;
        ensure!(
            !source.eq_ignore_ascii_case(&target),
            "The branches share a Git reference."
        );
        let here = active == to;
        let head = local(root, &["symbolic-ref", "-q", "HEAD"])?;
        ensure!(
            head == format!("refs/heads/{}", if here { &target } else { &source }),
            MOVED
        );
        let dir = PathBuf::from(local(root, &["rev-parse", "--absolute-git-dir"])?);
        ensure!(
            PathBuf::from(local(root, &["rev-parse", "--show-toplevel"])?).canonicalize()? == root,
            "Open the project at the root of its Git repository."
        );
        for marker in [
            "MERGE_HEAD",
            "CHERRY_PICK_HEAD",
            "REVERT_HEAD",
            "rebase-apply",
            "rebase-merge",
            "sequencer",
            "BISECT_LOG",
            "HEAD.lock",
            "info/sparse-checkout",
        ] {
            ensure!(
                !dir.join(marker).try_exists()?,
                "Finish the current Git operation or sparse checkout before merging commits."
            );
        }
        let worktrees = local(root, &["worktree", "list", "--porcelain", "-z"])?;
        let target_ref = format!("branch refs/heads/{target}");
        ensure!(
            worktrees
                .split('\0')
                .filter(|line| *line == target_ref)
                .count()
                == usize::from(here),
            "The destination Git branch is open in another worktree."
        );
        ensure!(
            run(
                command(root)?,
                &[
                    "diff",
                    "--cached",
                    "--quiet",
                    "--no-ext-diff",
                    "--no-textconv",
                    "--"
                ],
                None
            )?
            .status
            .success(),
            "Commit or unstage staged changes before merging Git branches."
        );
        let lookup = |name: &str| -> Result<String> {
            let full = format!("refs/heads/{name}");
            let value =
                reference(root, &full)?.context("The matching local Git branch is missing.")?;
            ensure!(
                run(command(root)?, &["symbolic-ref", "-q", &full], None)?
                    .status
                    .code()
                    == Some(1),
                "Git branch aliases aren’t supported."
            );
            Ok(value)
        };
        Ok(Self {
            from: lookup(&source)?,
            to: lookup(&target)?,
            source,
            target,
            here,
            dir,
        })
    }
}

#[derive(Clone, PartialEq, Eq)]
struct Entry {
    mode: String,
    hash: String,
}
type Tree = BTreeMap<String, Entry>;
type Stages = BTreeMap<String, [Option<Entry>; 3]>;

fn tree(dir: &Path, hash: &str) -> Result<Tree> {
    let mut result = Tree::new();
    let data = read(dir, &["ls-tree", "-r", "-z", "--full-tree", hash], None)?;
    for line in std::str::from_utf8(&data)?.split_terminator('\0') {
        let (info, path) = line.split_once('\t').context("Invalid Git path.")?;
        let mut info = info.split(' ');
        let mode = info.next().context("Missing mode.")?.to_owned();
        let hash = object_id(info.nth(1).context("Missing Git object.")?)?;
        result.insert(path.to_owned(), Entry { mode, hash });
    }
    Ok(result)
}
fn document(dir: &Path, path: &str, entry: Option<&Entry>) -> Result<Option<Document>> {
    let Some(e) = entry else { return Ok(None) };
    ensure!(
        e.mode == "100644" || e.mode == "100755",
        "Git changes a link or submodule at {path}. Merge it in Git separately."
    );
    let size: usize = std::str::from_utf8(&read(dir, &["cat-file", "-s", &e.hash], None)?)?
        .trim()
        .parse()?;
    let mut result = Document {
        path: path.to_owned(),
        text: None,
        blob: None,
    };
    if file_type(path) == Some(true) {
        ensure!(
            size <= MAX_ASSET,
            "The committed figure {path} is too large."
        );
        result.blob = Some(e.hash.clone());
    } else {
        ensure!(
            size <= 4 * 1024 * 1024,
            "The committed source {path} is too large."
        );
        let s = String::from_utf8(read(dir, &["cat-file", "blob", &e.hash], None)?)?;
        ensure!(
            s.len() == size && !s.contains('\0'),
            "Check the encoding of {path} in Git."
        );
        result.text = Some(s);
    }
    Ok(Some(result))
}
fn merge_tree(dir: &Path, tips: &Tips) -> Result<(String, Stages)> {
    let out = run(
        private(dir)?,
        &[
            "merge-tree",
            "--write-tree",
            "--messages",
            "-z",
            &tips.to,
            &tips.from,
        ],
        None,
    )?;
    let conflict = out.status.code() == Some(1);
    if !conflict && !out.status.success() {
        checked(out)?;
        unreachable!()
    }
    let mut rows = std::str::from_utf8(&out.stdout)?.split_terminator('\0');
    let tree = object_id(rows.next().context("Missing Git merge tree.")?)?;
    let mut stages = Stages::new();
    for row in rows.by_ref().take_while(|r| !r.is_empty()) {
        let (info, path) = row.split_once('\t').context("Malformed Git conflict.")?;
        let mut info = info.split(' ');
        let mode = info.next().context("Missing Git mode.")?.to_owned();
        let hash = object_id(info.next().context("Missing Git object.")?)?;
        let stage: usize = info.next().context("Missing Git stage.")?.parse()?;
        ensure!(
            (1..=3).contains(&stage),
            "Git returned an unknown conflict stage."
        );
        stages.entry(path.into()).or_default()[stage - 1] = Some(Entry { mode, hash });
    }
    while let Some(count) = rows.next() {
        let count: usize = count.parse()?;
        let paths = rows.by_ref().take(count).collect::<Vec<_>>();
        let kind = rows.next().context("Missing Git conflict type.")?;
        rows.next().context("Missing Git message.")?;
        ensure!(
            kind == "Auto-merging"
                || (matches!(
                    kind,
                    "CONFLICT (contents)"
                        | "CONFLICT (add/add)"
                        | "CONFLICT (modify/delete)"
                        | "CONFLICT (binary)"
                ) && paths.len() == 1
                    && stages.contains_key(paths[0])),
            "Git needs separate review for {}. Merge the live paper now and finish Git separately.",
            paths.join(", ")
        );
    }
    ensure!(
        conflict != stages.is_empty(),
        "This Git conflict needs separate review."
    );
    Ok((tree, stages))
}

pub(super) struct Review {
    repo: PrivateTempDir,
    tips: Tips,
    mode: &'static str,
    files: Vec<Item>,
    tree: String,
    stages: Stages,
}

impl Review {
    pub(super) fn open(
        root: &Path,
        store: &Store,
        active: &str,
        from: &str,
        to: &str,
        policy: &Policy,
    ) -> Result<Option<Self>> {
        if !root.join(".git").try_exists()? {
            return Ok(None);
        }
        let tips = Tips::get(root, store, active, from, to)?;
        ensure!(
            !tips.dir.join("index.lock").try_exists()?,
            "Git is busy. Try again in a moment."
        );
        let repo = PrivateTempDir::new(&std::env::temp_dir(), "coset-git-")?;
        let dir = repo.path();
        let fmt = if tips.to.len() == 64 {
            "--object-format=sha256"
        } else {
            "--object-format=sha1"
        };
        read(dir, &["init", "--bare", "--template=", fmt], None)?;
        let objects = local(
            root,
            &[
                "rev-parse",
                "--path-format=absolute",
                "--git-path",
                "objects",
            ],
        )?;
        ensure!(
            !objects.contains(['\r', '\n']) && Path::new(&objects).is_absolute(),
            "Unsupported Git object path."
        );
        fs::write(dir.join("objects/info/alternates"), format!("{objects}\n"))?;
        let ancestor = |a: &str, b: &str| -> Result<bool> {
            let out = run(private(dir)?, &["merge-base", "--is-ancestor", a, b], None)?;
            ensure!(
                matches!(out.status.code(), Some(0 | 1)),
                "Git couldn’t read both commits. Fetch missing history first."
            );
            Ok(out.status.success())
        };
        let (mode, result, stages) = if ancestor(&tips.from, &tips.to)? {
            ("current", tips.to.clone(), Stages::new())
        } else if ancestor(&tips.to, &tips.from)? {
            ("fastForward", tips.from.clone(), Stages::new())
        } else {
            let (result, stages) = merge_tree(dir, &tips)?;
            ("merge", result, stages)
        };
        let mut files = vec![];
        if mode != "current" {
            let old = tree(dir, &tips.to)?;
            let merged = tree(dir, &result)?;
            for path in old
                .keys()
                .chain(merged.keys())
                .chain(stages.keys())
                .collect::<BTreeSet<_>>()
            {
                let a = old.get(path);
                let b = merged.get(path);
                if a == b && !stages.contains_key(path) {
                    continue;
                }
                coset_files::check_path(path)?;
                ensure!(policy.allowed(path), "Git also changes {path}, outside the live paper. Merge those commits separately.");
                ensure!(a.is_none_or(|e|e.mode=="100644") && b.is_none_or(|e|e.mode=="100644"),
                    "Git changes file permissions or a link at {path}. Review those commits separately.");
                if let Some([base, ours, theirs]) = stages.get(path) {
                    ensure!(ours.as_ref()==a && [base,ours,theirs].into_iter().flatten().all(|e|e.mode=="100644"),
                        "Git moved or changed permissions on {path}. Review this conflict separately.");
                    files.push(Item::three(
                        path.clone(),
                        document(dir, path, base.as_ref())?,
                        document(dir, path, ours.as_ref())?,
                        document(dir, path, theirs.as_ref())?,
                        true,
                    )?);
                } else {
                    files.push(Item::simple(
                        path.clone(),
                        document(dir, path, a)?,
                        document(dir, path, b)?,
                    ));
                }
            }
        }
        Ok(Some(Self {
            repo,
            tips,
            mode,
            files,
            tree: result,
            stages,
        }))
    }

    fn token(&self) -> Result<String> {
        Ok(digest(&serde_json::to_vec(&(
            &self.mode,
            &self.tips,
            &self.files,
        ))?))
    }
    pub(super) fn describe(&self) -> Result<Value> {
        Ok(
            json!({"mode":self.mode,"source":self.tips.source,"target":self.tips.target,
            "from":self.tips.from,"to":self.tips.to,"files":self.files,"token":self.token()?}),
        )
    }

    pub(super) fn asset(&self, request: &Value) -> Result<Value> {
        ensure!(request["gitToken"] == self.token()?, MOVED);
        let hash = request["hash"].as_str().context("Missing figure.")?;
        ensure!(
            self.files
                .iter()
                .any(|file| [&file.ours, &file.theirs, &file.result]
                    .into_iter()
                    .flatten()
                    .any(|d| d.blob.as_deref() == Some(hash))),
            "The figure isn't part of this Git review."
        );
        let bytes = read(self.repo.path(), &["cat-file", "blob", hash], None)?;
        ensure!(
            bytes.len() <= MAX_ASSET,
            "The committed figure is too large."
        );
        Ok(json!({"data":coset_core::encode(&bytes),"digest":digest(&bytes)}))
    }

    pub(super) fn prepare(self, expected: &str, mut choices: Choices) -> Result<Value> {
        ensure!(self.token()? == expected, MOVED);
        ensure!(
            self.mode != "current",
            "The local Git branch is already up to date."
        );
        let dir = self.repo.path();
        let mut tree = self.tree.clone();
        if !self.stages.is_empty() {
            read(dir, &["read-tree", &tree], None)?;
            let mut updates = vec![];
            for file in &self.files {
                let Some(stages) = self.stages.get(&file.id) else {
                    continue;
                };
                let entry = file.resolve(&mut choices)?;
                let (mode, hash) = match entry {
                    None => ("0", "0".repeat(self.tips.to.len())),
                    Some(file) => {
                        let hash = if let Some(text) = file.text {
                            oid(
                                dir,
                                &["hash-object", "-w", "--stdin", "--no-filters"],
                                Some(text.as_bytes()),
                            )?
                        } else {
                            let hash = file.blob.context("Missing Git figure.")?;
                            ensure!(
                                stages[1..].iter().flatten().any(|e| e.hash == hash),
                                "Unknown committed figure."
                            );
                            hash
                        };
                        ("100644", hash)
                    }
                };
                updates.extend_from_slice(format!("{mode} {hash}\t{}\0", file.id).as_bytes());
            }
            read(dir, &["update-index", "-z", "--index-info"], Some(&updates))?;
            tree = oid(dir, &["write-tree"], None)?;
        }
        ensure!(
            choices.is_empty(),
            "A Git resolution no longer matches the review."
        );
        let mut prepared =
            json!({"tips":self.tips,"tree":tree,"fastForward":self.mode=="fastForward"});
        if self.mode == "merge" {
            // Transfer only the resolved tree's missing objects. There is
            // still no commit, ref update or index change. In particular,
            // the temporary tree with Git conflict markers is unreachable.
            let heads = format!("{}\n^{}\n^{}\n", tree, self.tips.to, self.tips.from);
            let pack = read(
                dir,
                &["pack-objects", "--revs", "--stdout", "--quiet"],
                Some(heads.as_bytes()),
            )?;
            ensure!(
                pack.len() <= crate::agent::LINE_LIMIT,
                "This Git merge is too large to apply in Coset."
            );
            prepared["pack"] = json!(coset_core::encode(&pack));
        }
        Ok(prepared)
    }
}

// Hold the same lock Git uses while staging. A clean checked-out destination
// needs a new index to match its new commit. No checkout or staging of the
// actual working files is involved. An inactive destination needs only a ref.
pub(crate) struct Lock {
    root: PathBuf,
    tips: Tips,
    path: PathBuf,
    commit: String,
}
impl Drop for Lock {
    fn drop(&mut self) {
        if !self.path.as_os_str().is_empty() {
            let _ = fs::remove_file(&self.path);
        }
    }
}
impl Lock {
    pub(super) fn acquire(folder: &Workspace, plan: &Value) -> Result<Self> {
        let git = &plan["git"];
        let tips: Tips = serde_json::from_value(git["tips"].clone())?;
        let root = &folder.root;
        let active = folder.store.branch_id();
        let from = plan["from"].as_str().context(MOVED)?;
        let to = plan["to"].as_str().context(MOVED)?;
        let path = tips.dir.join("index.lock");
        let mut index = coset_files::create_new(&path, false)
            .context("Git is updating the index. Try again when it finishes.")?;
        let mut lock = Self {
            root: root.clone(),
            tips,
            path,
            commit: String::new(),
        };
        let t = &lock.tips;
        ensure!(
            *t == Tips::get(root, &folder.store, active, from, to)?,
            MOVED
        );
        let tree = object_id(git["tree"].as_str().context(MOVED)?)?;
        lock.commit = if git["fastForward"] == true {
            ensure!(tree == t.from, MOVED);
            tree
        } else {
            let pack = coset_core::decode(git["pack"].as_str().context(MOVED)?)?;
            checked(run(command(root)?, &["unpack-objects", "-q"], Some(&pack))?)?;
            ensure!(
                local(root, &["cat-file", "-t", &tree])? == "tree",
                "Git could not verify the resolved tree."
            );
            let message = format!("Merge branch '{}' into '{}'", t.source, t.target);
            object_id(&local(
                root,
                &[
                    "commit-tree",
                    &tree,
                    "-p",
                    &t.to,
                    "-p",
                    &t.from,
                    "-m",
                    &message,
                ],
            )?)?
        };
        if t.here {
            let temp = PrivateTempDir::new(&std::env::temp_dir(), "coset-git-")?;
            let next = temp.path().join("index");
            let mut cmd = command(root)?;
            cmd.env("GIT_INDEX_FILE", &next);
            checked(run(
                cmd,
                &["-c", "core.splitIndex=false", "read-tree", &lock.commit],
                None,
            )?)?;
            std::io::copy(&mut fs::File::open(next)?, &mut index)?;
            index.sync_all()?;
        }
        Ok(lock)
    }

    pub(crate) fn finish(mut self) -> Result<String> {
        let t = &self.tips;
        let action = format!("merge {} into {} (Coset)", t.source, t.target);
        let input = format!(
            "start\nverify refs/heads/{} {}\nupdate refs/heads/{} {} {}\nprepare\ncommit\n",
            t.source, t.from, t.target, self.commit, t.to
        );
        checked(run(
            command(&self.root)?,
            &["update-ref", "--no-deref", "-m", &action, "--stdin"],
            Some(input.as_bytes()),
        )?)
        .context(MOVED)?;
        if t.here {
            if let Err(e) = fs::rename(&self.path, t.dir.join("index")) {
                let undo = local(
                    &self.root,
                    &[
                        "update-ref",
                        "--no-deref",
                        &format!("refs/heads/{}", t.target),
                        &t.to,
                        &self.commit,
                    ],
                );
                ensure!(undo.is_ok(),"The Git reference moved, but the index could not be updated. Check Git status.");
                bail!("Git restored the old reference because the index could not be saved. {e}");
            }
            self.path.clear();
        }
        Ok(self.commit.clone())
    }
}
