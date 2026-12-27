use anyhow::{ensure, Result};
use std::fs::{self, File, Metadata, OpenOptions};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;
use tempfile::NamedTempFile;

pub fn plain(meta: &Metadata) -> bool {
    !meta.is_symlink()
}

pub fn require_local(path: &Path) -> Result<()> {
    ensure!(path.is_absolute(), "Choose an absolute path.");
    Ok(())
}

pub fn folder_id(path: &Path) -> Result<(u64, u64)> {
    let m = path.symlink_metadata()?;
    ensure!(m.is_dir(), "Expected an ordinary directory.");
    Ok((m.dev(), m.ino()))
}

pub fn private_directory(path: &Path) -> Result<()> {
    fs::DirBuilder::new()
        .mode(0o700)
        .recursive(true)
        .create(path)?;
    let m = path.symlink_metadata()?;
    ensure!(
        m.is_dir() && m.uid() == unsafe { libc::geteuid() } && m.mode() & 0o077 == 0,
        "Expected a private recovery directory owned by this user."
    );
    Ok(())
}

pub fn open_regular(path: &Path) -> Result<File> {
    let f = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    let m = f.metadata()?;
    ensure!(
        m.is_file() && m.nlink() == 1,
        "Expected a regular, unlinked file"
    );
    Ok(f)
}

pub(super) fn replace(tmp: NamedTempFile, old: &File, dest: &Path) -> Result<()> {
    tmp.as_file()
        .set_permissions(fs::Permissions::from_mode(old.metadata()?.mode() & 0o777))?;
    tmp.persist(dest)?;
    File::open(dest.parent().unwrap())?.sync_all()?;
    Ok(())
}

impl super::Stamp {
    pub fn inspect(path: &Path) -> Result<Option<Self>> {
        let m = path.symlink_metadata()?;
        Ok((m.is_file() && m.nlink() == 1).then(|| Self {
            device: m.dev(),
            inode: m.ino(),
            nanoseconds: m.ctime_nsec(),
            seconds: m.ctime(),
            size: m.len(),
        }))
    }
}
