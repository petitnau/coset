//! Working tree changes require an explicit switch, merge or pull. Encrypted
//! commit sync uses local plumbing only and cannot choose a remote URL.
use super::{file_type, Workspace, MAX_ASSET, TEXT_LIMIT};
use crate::branches::{valid_name, Branch};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{digest, path_key};
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(super) struct Checkout {
    pub start: String,
    pub end: String,
    initial: String,
    destination: String,
    create: bool,
}

/// Never search the current project or PATH for git.exe. Prefer the
/// application companion, then standard Git for Windows installations.
#[cfg(windows)]
fn git_program(root: &Path) -> Result<PathBuf> {
    let mut candidates = Vec::new();
    #[cfg(any(test, feature = "loopback-tests"))]
    if let Some(git) = std::env::var_os("COSET_TEST_GIT") {
        ensure!(
            Path::new(&git).is_absolute(),
            "Specify the absolute Git test program."
        );
        candidates.push(PathBuf::from(git));
    }
    let exe = std::env::current_exe()?;
    if let Some(app) = exe.parent() {
        candidates.push(app.join("Git/cmd/git.exe"));
    }
    for (base, relative) in [
        ("ProgramFiles", "Git/cmd/git.exe"),
        ("LOCALAPPDATA", "Programs/Git/cmd/git.exe"),
    ] {
        if let Some(base) = std::env::var_os(base) {
            candidates.push(PathBuf::from(base).join(relative));
        }
    }
    let project = root.canonicalize()?;
    for path in candidates {
        if !path.is_absolute() || !path.is_file() {
            continue;
        }
        let program = path.canonicalize()?;
        coset_files::require_local(&program)?;
        ensure!(
            !program.starts_with(&project),
            "Cannot run Git from inside a project."
        );
        return Ok(PathBuf::from(coset_files::public_path(&program)?));
    }
    bail!("Install Git for Windows to use local Git operations.")
}

pub(crate) fn command(root: &Path) -> Result<Command> {
    #[cfg(unix)]
    let mut cmd = Command::new("/usr/bin/git");
    #[cfg(windows)]
    let mut cmd = {
        use std::os::windows::process::CommandExt;
        let mut cmd = Command::new(git_program(root)?);
        cmd.creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
        // Branch recovery compares the checkout to the exact staged blobs,
        // independently of the installer's automatic line-ending preference.
        cmd.args(["-c", "core.autocrlf=false", "-c", "core.eol=lf"]);
        cmd
    };
    for (name, _) in std::env::vars_os() {
        if name
            .as_encoded_bytes()
            .get(..4)
            .is_some_and(|s| s.eq_ignore_ascii_case(b"GIT_"))
        {
            cmd.env_remove(name);
        }
    }
    cmd.current_dir(coset_files::public_path(root)?)
        .stdin(Stdio::null())
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_NO_REPLACE_OBJECTS", "1")
        .env("LC_ALL", "C")
        .args([
            "--no-pager",
            "--literal-pathspecs",
            "-c",
            "core.fsmonitor=false",
            "-c",
            "core.hooksPath=/dev/null",
            "-c",
            "submodule.recurse=false",
        ]);
    Ok(cmd)
}

/// Keep native paths for file I/O, but give Git for Windows a drive path
/// rather than Rust's verbatim prefix when Git creates its own index.lock.
pub(crate) fn set_index(cmd: &mut Command, path: &Path) -> Result<()> {
    #[cfg(windows)]
    let path = coset_files::public_path(path)?;
    cmd.env("GIT_INDEX_FILE", path);
    Ok(())
}

pub(crate) fn plumbing(mut cmd: Command, args: &[&str], data: Option<&[u8]>) -> Result<Output> {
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

fn run(root: &Path, args: &[&str]) -> Result<Vec<u8>> {
    let out = command(root)?
        .args(args)
        .output()
        .context("Git is unavailable on this computer.")?;
    if !out.status.success() {
        let detail = String::from_utf8_lossy(&out.stderr);
        bail!(
            "Git could not finish the operation. {}",
            detail.trim().chars().take(1000).collect::<String>()
        );
    }
    Ok(out.stdout)
}

pub(crate) fn check_operation(root: &Path) -> Result<()> {
    let git_dir = PathBuf::from(
        std::str::from_utf8(&run(root, &["rev-parse", "--absolute-git-dir"])?)?.trim_end(),
    );
    for marker in [
        "MERGE_HEAD",
        "CHERRY_PICK_HEAD",
        "REVERT_HEAD",
        "rebase-apply",
        "rebase-merge",
        "sequencer",
        "BISECT_LOG",
    ] {
        ensure!(
            !git_dir.join(marker).try_exists()?,
            "Finish the current Git operation first."
        );
    }
    Ok(())
}

pub(crate) fn reference(root: &Path, name: &str) -> Result<Option<String>> {
    let out = command(root)?
        .args(["rev-parse", "--verify", "--quiet", name])
        .output()?;
    if out.status.code() == Some(1) {
        return Ok(None);
    }
    let hash = std::str::from_utf8(&out.stdout)?.trim();
    ensure!(
        out.status.success()
            && matches!(hash.len(), 40 | 64)
            && hash.bytes().all(|c| c.is_ascii_hexdigit()),
        "Cannot verify the local Git branch."
    );
    Ok(Some(hash.to_string()))
}

pub(crate) fn tree(root: &Path, hash: &str) -> Result<BTreeMap<String, String>> {
    let data = run(root, &["ls-tree", "-r", "-z", "--full-tree", hash])?;
    let mut files = BTreeMap::new();
    for row in data.split(|b| *b == 0).filter(|r| !r.is_empty()) {
        let Some((info, path)) = std::str::from_utf8(row)?.split_once('\t') else {
            bail!("Invalid path from Git");
        };
        files.insert(path.to_owned(), info.to_owned());
    }
    Ok(files)
}

pub(crate) fn blob(root: &Path, info: Option<&String>, limit: usize) -> Result<Option<Vec<u8>>> {
    let Some(info) = info else { return Ok(None) };
    let hash = info
        .strip_prefix("100644 blob ")
        .or_else(|| info.strip_prefix("100755 blob "))
        .context("A project file on the selected branch is a link or submodule.")?;
    let size: usize = std::str::from_utf8(&run(root, &["cat-file", "-s", hash])?)?
        .trim()
        .parse()?;
    ensure!(size <= limit, "A Git file exceeds Coset’s file size limit.");
    let bytes = run(root, &["cat-file", "blob", hash])?;
    ensure!(bytes.len() == size, "Git returned an incomplete file.");
    Ok(Some(bytes))
}

pub(crate) fn local_name(head: &str) -> Result<&str> {
    head.strip_prefix("ref: refs/heads/")
        .filter(|s| valid_name(s))
        .context("Check out a named Git branch with a supported name before switching in Coset.")
}

pub(crate) fn conflicts(a: &str, b: &str) -> bool {
    let a = a.to_ascii_lowercase();
    let b = b.to_ascii_lowercase();
    a == b || a.starts_with(&format!("{b}/")) || b.starts_with(&format!("{a}/"))
}

impl Checkout {
    pub fn plan(folder: &Workspace, to: &Branch, creating: bool) -> Result<Option<Self>> {
        let root = &folder.root;
        let Some(start) = folder.git_head()? else {
            return Ok(None);
        };
        let current = local_name(&start)?;
        ensure!(root.join(".git").try_exists()?,
            "This project is inside a larger Git checkout. Open the Coset project in its own folder to switch drafts.");
        check_operation(root)?;
        let mut refs = folder
            .store
            .get::<BTreeMap<String, String>>("live_git_names")?
            .unwrap_or_default();
        refs.insert(folder.store.branch_id().to_owned(), current.to_owned());
        ensure!(refs.contains_key(""), "This folder first opened Git on another live branch. Return to the original Git setup.");
        // Two offline writers can choose the same name. The draft ID remains
        // authoritative. Never point two drafts at the same local Git ref.
        let duplicate = folder
            .store
            .branches()?
            .iter()
            .any(|b| b.id != to.id && b.name.eq_ignore_ascii_case(&to.name));
        let name = if let Some(existing) = refs.get(&to.id) {
            existing.clone()
        } else if duplicate
            || refs
                .values()
                .any(|reference| conflicts(reference, &to.name))
        {
            format!("coset-{}", to.id)
        } else {
            to.name.clone()
        };
        ensure!(
            valid_name(&name)
                && !refs
                    .iter()
                    .any(|(id, reference)| *id != to.id && conflicts(reference, &name)),
            "The local Git branch is already in use by another draft."
        );
        let initial = reference(root, "HEAD")?
            .context("Make the first local Git commit before creating a live branch.")?;
        let end = format!("ref: refs/heads/{name}");
        let target = reference(root, &format!("refs/heads/{name}"))?;
        let create = target.is_none();
        ensure!(
            !create || !to.id.is_empty(),
            "The original local Git branch is missing."
        );
        ensure!(!creating || create || target.as_ref()==Some(&initial),
            "A different local Git branch already uses this name. Choose a new name to fork the live draft.");
        let destination = target.unwrap_or_else(|| initial.clone());
        let plan = Self {
            start,
            end,
            initial,
            destination,
            create,
        };
        plan.verify_index(root)?;
        Ok(Some(plan))
    }

    fn verify_index(&self, root: &Path) -> Result<()> {
        let result = command(root)?
            .args([
                "diff",
                "--cached",
                "--quiet",
                "--no-ext-diff",
                "--no-textconv",
                "--",
            ])
            .output()?;
        ensure!(result.status.success(),"Commit or unstage your staged Git changes and resolve any conflicts before switching branches.");
        Ok(())
    }

    pub fn original(&self) -> Result<&str> {
        local_name(&self.start)
    }
    pub fn selected(&self) -> Result<&str> {
        local_name(&self.end)
    }

    /// Only paths whose Git blobs differ need the clean checkout underneath
    /// the live text. Unrelated paths are left to Git's ordinary protections.
    pub fn changes(
        &self,
        folder: &Workspace,
        mut add: impl FnMut(&str, Option<Vec<u8>>, Option<Vec<u8>>) -> Result<()>,
    ) -> Result<()> {
        if self.initial == self.destination {
            return Ok(());
        }
        let before = tree(&folder.root, &self.initial)?;
        let after = tree(&folder.root, &self.destination)?;
        for path in before.keys().chain(after.keys()).collect::<BTreeSet<_>>() {
            if before.get(path) == after.get(path) {
                continue;
            }
            ensure!(path!=".cosetignore", "The local branches have different .cosetignore rules. Match the rules before switching.");
            if !folder.file_is_allowed(path) {
                continue;
            }
            coset_files::check_path(path)?;
            let limit = if file_type(path) == Some(true) {
                MAX_ASSET
            } else {
                TEXT_LIMIT
            };
            add(
                path,
                blob(&folder.root, before.get(path), limit)?,
                blob(&folder.root, after.get(path), limit)?,
            )?;
        }
        Ok(())
    }

    pub fn verify(&self, folder: &Workspace, switched: bool) -> Result<()> {
        let (head, commit) = if switched {
            (&self.end, &self.destination)
        } else {
            (&self.start, &self.initial)
        };
        ensure!(
            folder.git_head()?.as_ref() == Some(head)
                && reference(&folder.root, "HEAD")?.as_ref() == Some(commit),
            "Git moved during the switch. Keep your work and check the local checkout."
        );
        self.verify_index(&folder.root)?;
        Ok(())
    }

    pub fn switch(&self, folder: &Workspace) -> Result<()> {
        self.verify(folder, false)?;
        let name = local_name(&self.end)?;
        let target = reference(&folder.root, &format!("refs/heads/{name}"))?;
        ensure!(
            if self.create {
                target.is_none()
            } else {
                target.as_ref() == Some(&self.destination)
            },
            "The destination Git branch changed. Open the branch list again."
        );
        let mut args = vec![
            "switch",
            "--no-guess",
            "--no-overwrite-ignore",
            "--no-recurse-submodules",
        ];
        if self.create {
            args.extend(["--no-track", "-c"]);
        } else {
            args.push("--");
        }
        args.push(name);
        run(&folder.root, &args)?;
        self.verify(folder, true)
    }
}

/// A local approval names an exact pair of commits. Fetch runs in the editor
/// before review. The folder writer never contacts a Git remote.
#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Pull {
    branch: String,
    head: String,
    remote: String,
    address: String,
    remote_branch: String,
    tip: String,
}

impl Pull {
    fn check(&self, folder: &Workspace) -> Result<()> {
        let root = &folder.root;
        folder.check_branch()?;
        ensure!(
            root.join(".git").try_exists()?
                && Path::new(
                    std::str::from_utf8(&run(root, &["rev-parse", "--show-toplevel"])?)?.trim_end()
                )
                .canonicalize()?
                    == *root,
            "Open the project at the Git repository root."
        );
        check_operation(root)?;
        ensure!(
            !self.remote.is_empty()
                && !self.remote.starts_with('-')
                && !self.remote.contains('/')
                && self.remote_branch != "HEAD"
                && !self.remote_branch.starts_with('-'),
            "Invalid Git remote or branch."
        );
        let tracking = format!("refs/remotes/{}/{}", self.remote, self.remote_branch);
        run(root, &["check-ref-format", &tracking])?;
        ensure!(
            folder.git_head()? == Some(format!("ref: refs/heads/{}", self.branch))
                && reference(root, "HEAD")?.as_ref() == Some(&self.head)
                && reference(root, &tracking)?.as_ref() == Some(&self.tip)
                && run(root, &["remote", "get-url", "--all", &self.remote])?
                    == format!("{}\n", self.address).as_bytes(),
            "Git changed during review. Fetch and review the incoming commits again."
        );
        ensure!(
            run(
                root,
                &[
                    "status",
                    "--porcelain=v1",
                    "-z",
                    "--untracked-files=all",
                    "--ignore-submodules=none"
                ]
            )?
            .is_empty(),
            "Commit or move local changes before pulling."
        );
        // A clean porcelain status can hide modified files in sparse checkouts
        // or with assume-unchanged. Never overwrite such a path on approval.
        ensure!(
            run(root, &["ls-files", "-v", "-z"])?
                .split(|b| *b == 0)
                .all(|s| s.is_empty() || s.starts_with(b"H ")),
            "Check hidden or sparse Git paths before pulling."
        );
        Ok(())
    }

    fn preflight(&self, folder: &Workspace) -> Result<BTreeMap<String, String>> {
        let root = &folder.root;
        let before = tree(root, &self.head)?;
        let after = tree(root, &self.tip)?;
        let mut paths = BTreeSet::new();
        let mut approved = BTreeMap::new();
        for path in after.keys() {
            ensure!(
                paths.insert(path_key(path)),
                "The incoming Git tree has colliding paths."
            );
        }
        for path in before.keys().chain(after.keys()).collect::<BTreeSet<_>>() {
            if before.get(path) == after.get(path) {
                continue;
            }
            ensure!(
                path != ".cosetignore",
                "Review changes to .cosetignore outside Coset before pulling."
            );
            if !before.contains_key(path) {
                // In particular, keep ignored local files that Git could
                // otherwise replace with an incoming tracked file.
                ensure!(
                    matches!(std::fs::symlink_metadata(root.join(path)), Err(e) if e.kind() == std::io::ErrorKind::NotFound),
                    "A local file already exists at {path}. Move it before pulling."
                );
            }
            let Some(info) = after.get(path) else {
                if folder.file_is_allowed(path) {
                    // A missing file differs from an empty file's digest.
                    approved.insert(path.clone(), String::new());
                }
                continue;
            };
            ensure!(
                info.starts_with("100644 blob ") || info.starts_with("100755 blob "),
                "Pull contains a symbolic link or submodule at {path}."
            );
            if !folder.file_is_allowed(path) {
                continue;
            }
            coset_files::check_path(path)?;
            let asset = file_type(path) == Some(true);
            let bytes = blob(root, Some(info), if asset { MAX_ASSET } else { TEXT_LIMIT })?
                .context("Git returned an incomplete file.")?;
            if !asset {
                ensure!(
                    std::str::from_utf8(&bytes).is_ok() && !bytes.contains(&0),
                    "Incoming source is not UTF-8: {path}"
                );
            }
            approved.insert(path.clone(), digest(&bytes));
        }
        Ok(approved)
    }

    pub(crate) fn apply(&self, folder: &Workspace) -> Result<BTreeMap<String, String>> {
        self.check(folder)?;
        let root = &folder.root;
        ensure!(
            self.head != self.tip
                && command(root)?
                    .args(["merge-base", "--is-ancestor", &self.head, &self.tip])
                    .output()?
                    .status
                    .success(),
            "Only a fast-forward is possible in Coset. Review divergent history in Git."
        );
        let approved = self.preflight(folder)?;
        self.check(folder)?;
        run(
            root,
            &[
                "merge",
                "--ff-only",
                "--no-edit",
                "--no-squash",
                "--no-autostash",
                "--no-overwrite-ignore",
                "--no-stat",
                &self.tip,
            ],
        )?;
        ensure!(
            folder.git_head()? == Some(format!("ref: refs/heads/{}", self.branch))
                && reference(root, "HEAD")?.as_ref() == Some(&self.tip),
            "Git moved during Pull. Check the checkout before continuing."
        );
        Ok(approved)
    }
}
