//! Filesystem boundary shared by the folder service and the offline desktop host.
//! Project paths always use forward slashes, whatever the native path syntax.
mod checkout;
#[cfg(unix)]
mod unix;
#[cfg(windows)]
mod windows;
#[cfg(unix)]
use unix as host;
#[cfg(windows)]
use windows as host;

use anyhow::{ensure, Context, Result};
pub use checkout::git_head;
use coset_core::{paths::Policy, records::MAX_ASSET};
use std::fs::{self, File};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use tempfile::NamedTempFile;

pub const TEXT_LIMIT: usize = 4 * 1024 * 1024;

pub fn read_policy(root: &Path) -> Result<Policy> {
    let f = root.join(".cosetignore");
    let rules = match fs::symlink_metadata(&f) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(e) => return Err(e.into()),
        Ok(meta) => {
            ensure!(
                meta.is_file() && meta.len() <= 65_536,
                "Use a regular .cosetignore file of at most 64 KiB"
            );
            String::from_utf8(read_checked(&f, false)?)?
        }
    };
    Policy::parse(&rules).context("Check .cosetignore")
}

pub fn read_checked(path: &Path, asset: bool) -> Result<Vec<u8>> {
    let f = host::open_regular(path)?;
    read_bounded(&f, asset)
}

fn read_bounded(f: &File, asset: bool) -> Result<Vec<u8>> {
    let m = f.metadata()?;
    let limit = if asset { MAX_ASSET } else { TEXT_LIMIT };
    let mut bytes = Vec::new();
    ensure!(
        m.len() <= limit as u64,
        "File exceeds the {} MiB limit",
        limit >> 20
    );
    f.take((limit + 1) as u64).read_to_end(&mut bytes)?;
    ensure!(
        bytes.len() <= limit,
        "File exceeds the {} MiB limit",
        limit >> 20
    );
    if !asset {
        ensure!(
            std::str::from_utf8(&bytes).is_ok() && !bytes.contains(&0),
            "Expected UTF-8 source"
        )
    }
    Ok(bytes)
}

/// Validate names *before* committing a record, importing a ZIP, or opening
/// a native path. Replication itself continues to use portable names.
pub fn check_path(path: &str) -> Result<()> {
    coset_core::check_path(path)?;
    #[cfg(windows)]
    check_windows_path(path)?;
    Ok(())
}

pub fn relative_path(path: &Path) -> Option<String> {
    let name = path.to_str()?;
    #[cfg(windows)]
    return Some(name.replace('\\', "/"));
    #[cfg(unix)]
    Some(name.to_owned())
}

/// Canonical Windows paths use a verbatim prefix internally. Qt and Git
/// expect a normal absolute path with forward slashes at the boundary.
pub fn public_path(path: &Path) -> Result<String> {
    let name = path.to_str().context("Expected a UTF-8 path.")?;
    #[cfg(windows)]
    return Ok(name
        .strip_prefix(r"\\?\")
        .unwrap_or(name)
        .replace('\\', "/"));
    #[cfg(unix)]
    Ok(name.to_owned())
}

pub fn target(root: &Path, path: &str, create: bool) -> Result<PathBuf> {
    check_path(path)?;
    let mut parent = root.to_path_buf();
    let mut parts = path.split('/').peekable();
    while let Some(p) = parts.next() {
        parent.push(p);
        if parts.peek().is_none() {
            break;
        }
        if create && !parent.try_exists()? {
            fs::create_dir(&parent)?
        }
        let meta = fs::symlink_metadata(&parent)?;
        ensure!(
            plain(&meta) && meta.is_dir(),
            "Cannot traverse non-directory or symlink: {path}"
        );
    }
    Ok(parent)
}

pub use host::{folder_id, open_regular, plain, private_directory, require_local};

/// Keep the serialized projection format readable by prior helpers.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize, PartialEq, Eq)]
pub struct Stamp {
    pub device: u64,
    pub inode: u64,
    nanoseconds: i64,
    seconds: i64,
    size: u64,
}
impl Stamp {
    pub fn read(path: &Path) -> Result<Self> {
        Self::inspect(path)?.context("Expected a regular file without links.")
    }
}

pub fn create_new(path: &Path, executable: bool) -> Result<File> {
    let mut options = File::options();
    options.create_new(true).write(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options
            .mode(if executable { 0o700 } else { 0o600 })
            .custom_flags(libc::O_NOFOLLOW);
    }
    #[cfg(windows)]
    let _ = executable;
    Ok(options.open(path)?)
}

pub fn executable(meta: &fs::Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        meta.mode() & 0o100 != 0
    }
    #[cfg(windows)]
    {
        // Windows file attributes carry no Unix execute bit. Never infer
        // permission to execute a script from its name.
        let _ = meta;
        false
    }
}

/// Check the requested drive before opening a network path, then check
/// the resolved location independently in case the input was an alias.
pub fn project_root(path: &Path) -> Result<PathBuf> {
    #[cfg(windows)]
    require_local(&std::path::absolute(path)?)?;
    let root = path.canonicalize()?;
    require_local(&root)?;
    ensure!(
        root.is_dir() && root.parent().is_some(),
        "Choose a project folder."
    );
    Ok(root)
}

/// Resolve local app storage separately from the project. Reject a
/// project that could contain its own database or recovery files.
pub fn state_base(state: &Path, root: &Path) -> Result<PathBuf> {
    require_local(state)?;
    // Resolve aliases before creating any missing private directories.
    for ancestor in state.ancestors() {
        if ancestor.try_exists()? {
            let existing = ancestor.canonicalize()?;
            require_local(&existing)?;
            ensure!(
                !existing.starts_with(root),
                "Keep recovery files outside the project."
            );
            break;
        }
    }
    fs::create_dir_all(state)?;
    let state = state.canonicalize()?;
    require_local(&state)?;
    ensure!(
        !state.starts_with(root) && !root.starts_with(&state),
        "Keep recovery files outside the project."
    );
    Ok(state)
}

/// Coordinate the full service with the offline desktop host on physical
/// folder identity, including when a Windows path has another spelling.
pub fn lock_folder(state: &Path, identity: (u64, u64)) -> Result<(PathBuf, File)> {
    let private = state.join("LocalSessions");
    private_directory(&private)?;
    // One lock per physical folder, even when Windows path casing differs.
    let home = private.join(format!("{:x}-{:x}", identity.0, identity.1));
    private_directory(&home)?;
    let lock = lock_exclusive(&home.join("session.lock"))
        .context("This folder is already open or its recovery files are unavailable.")?;
    Ok((home, lock))
}

/// Keep the same canonical folder-to-state mapping as the service.
pub fn project_state(base: &Path, root: &Path) -> PathBuf {
    let id = coset_core::digest(root.as_os_str().as_encoded_bytes());
    base.join("Projects").join(&id[..24])
}

pub fn lock_exclusive(path: &Path) -> Result<File> {
    let handle = match File::options()
        .create_new(true)
        .read(true)
        .write(true)
        .open(path)
    {
        Ok(handle) => handle,
        Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => host::open_regular(path)?,
        Err(e) => return Err(e.into()),
    };
    handle.try_lock()?;
    Ok(handle)
}

/// Device names apply even with an extension and inside a nested folder.
/// Keep this constraint at the host boundary so legacy replicas stay readable.
#[cfg(any(test, windows))]
fn check_windows_path(path: &str) -> Result<()> {
    for name in path.split('/') {
        let stem = name
            .split('.')
            .next()
            .unwrap()
            .trim_end()
            .to_ascii_uppercase();
        let port = stem
            .strip_prefix("COM")
            .or_else(|| stem.strip_prefix("LPT"));
        ensure!(
            !name.ends_with('.')
                && !name.contains(['<', '>', '"', '|', '?', '*'])
                && !matches!(
                    stem.as_str(),
                    "CON" | "NUL" | "AUX" | "PRN" | "CONIN$" | "CONOUT$"
                )
                && !port.is_some_and(|p| p.chars().count() == 1 && "0123456789¹²³".contains(p)),
            "{path} can't be opened as an ordinary Windows file."
        );
    }
    Ok(())
}

#[cfg(windows)]
pub use host::{rename_new, verify_pipe_server, with_private_pipe_security};

/// Private from the first instruction, including when staged in a public
/// parent. Never adopt an existing entry and remove it during cleanup.
pub struct PrivateTempDir(PathBuf);

impl PrivateTempDir {
    pub fn new(parent: &Path, prefix: &str) -> Result<Self> {
        ensure!(
            prefix
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b" .-".contains(&c)),
            "Invalid temporary folder prefix."
        );
        let tag = coset_core::digest(coset_core::uid().as_bytes());
        let path = parent.join(format!("{prefix}{}", &tag[..24]));
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            fs::DirBuilder::new().mode(0o700).create(&path)?;
        }
        #[cfg(windows)]
        host::create_private(&path, true)?;
        Ok(Self(path))
    }

    pub fn path(&self) -> &Path {
        &self.0
    }

    pub fn keep(mut self) -> PathBuf {
        std::mem::take(&mut self.0)
    }
}
impl Drop for PrivateTempDir {
    fn drop(&mut self) {
        if !self.0.as_os_str().is_empty() {
            let _ = fs::remove_dir_all(&self.0);
        }
    }
}

/// Stage a complete file before the folder journal records its write intent.
/// Both local edits and branch transitions use the same last-moment checks.
pub struct Prepared {
    tmp: NamedTempFile,
    #[cfg(windows)]
    _stage: host::Stage,
}

impl Prepared {
    pub fn new(dest: &Path, bytes: &[u8]) -> Result<Self> {
        let parent = dest.parent().context("Missing parent folder")?;
        // Never let a temporary file inherit broader permissions than an
        // existing source in the same project.
        #[cfg(windows)]
        let stage = host::Stage::new(parent)?;
        #[cfg(windows)]
        let parent = stage.0.as_path();
        let mut tmp = NamedTempFile::new_in(parent)?;
        tmp.write_all(bytes)?;
        tmp.as_file().sync_all()?;
        Ok(Self {
            tmp,
            #[cfg(windows)]
            _stage: stage,
        })
    }

    pub fn create(self, dest: &Path) -> Result<()> {
        self.tmp.persist_noclobber(dest)?;
        Ok(())
    }

    pub fn replace(
        self,
        dest: &Path,
        expected: &str,
        asset: bool,
        validate: impl FnOnce() -> Result<()>,
    ) -> Result<()> {
        let old = open_regular(dest)?;
        ensure!(
            !old.metadata()?.permissions().readonly(),
            "{} is read-only.",
            dest.display()
        );
        ensure!(
            coset_core::digest(&read_bounded(&old, asset)?) == expected,
            "{} changed outside Coset. Keep both copies.",
            dest.display()
        );
        validate()?;
        host::replace(self.tmp, &old, dest)
    }
}

/// Only replace an existing source. Confirm the original bytes again after
/// staging on the same volume, immediately before the native replacement.
pub fn replace_source(root: &Path, path: &str, expected: &str, bytes: &[u8]) -> Result<()> {
    ensure!(
        bytes.len() <= TEXT_LIMIT && !bytes.contains(&0) && std::str::from_utf8(bytes).is_ok(),
        "Use UTF-8 source up to 4 MiB."
    );
    let dest = target(root, path, false)?;
    let tmp = Prepared::new(&dest, bytes)?;
    tmp.replace(&target(root, path, false)?, expected, false, || Ok(()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use coset_core::digest;

    #[test]
    fn device_aliases_and_forbidden_names() {
        for p in [
            "a/CoN.tex",
            "AUX.txt",
            "a/PrN .tex",
            "conin$.tex",
            "cOm4.bib",
            "Lpt¹/hello.tex",
            "LPT2",
            "main.tex.",
            "chapter./file.tex",
            "file*.tex",
            "nUl.tex",
            "notes|.tex",
            "x>file",
            "a?/doc",
            "n<.tex",
            "a\".tex",
        ] {
            assert!(check_windows_path(p).is_err(), "{p}");
        }
        for p in [
            "console.tex",
            "α/নোট.md",
            "com10.txt",
            "LaTeX.paper.pdf",
            "lpt.tex",
        ] {
            check_windows_path(p).unwrap();
        }
    }

    #[test]
    fn checked_replacement_refuses_hardlinks_and_keeps_newer_content() -> Result<()> {
        let root = tempfile::tempdir()?;
        let path = root.path().join("main.tex");
        fs::write(&path, "original")?;
        let save = || replace_source(root.path(), "main.tex", &digest(b"original"), b"new");
        let alias = root.path().join("alias.tex");
        fs::hard_link(&path, &alias)?;
        assert!(read_checked(&path, false).is_err());
        assert!(save().is_err());
        fs::remove_file(alias)?;
        save()?;
        assert_eq!(fs::read(&path)?, b"new");
        fs::write(&path, "outside")?;
        assert!(save().is_err());
        assert_eq!(fs::read(&path)?, b"outside");
        fs::remove_file(&path)?;
        assert!(save().is_err());
        assert!(!path.exists());
        Ok(())
    }
}
