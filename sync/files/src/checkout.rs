//! Pin the current checkout without invoking Git or trusting an arbitrary .git pointer.
use super::{plain, read_checked, require_local};
use anyhow::{bail, ensure, Context, Result};
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

fn line(path: &Path) -> Result<String> {
    let value = String::from_utf8(read_checked(path, false)?)?;
    let value = value.trim_end_matches(['\r', '\n']);
    ensure!(
        !value.is_empty() && !value.contains(['\n', '\r']),
        "Invalid Git metadata"
    );
    Ok(value.to_string())
}

fn directory(root: &Path) -> Result<Option<PathBuf>> {
    for parent in root.ancestors() {
        let marker = parent.join(".git");
        let meta = match fs::symlink_metadata(&marker) {
            Ok(m) => m,
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            // A user can grant access to one folder without its ancestors.
            Err(e) if e.kind() == ErrorKind::PermissionDenied && parent != root => return Ok(None),
            Err(e) => return Err(e.into()),
        };
        if plain(&meta) && meta.is_dir() {
            return Ok(Some(marker));
        }
        ensure!(
            meta.is_file(),
            "Cannot use a symlink or special file as .git"
        );
        let description = line(&marker)?;
        let path = description
            .strip_prefix("gitdir: ")
            .context("Invalid Git directory pointer")?;
        let candidate = parent.join(path);
        require_local(&candidate)?;
        let location = candidate.canonicalize()?;
        require_local(&location)?;
        // Never consult an arbitrary HEAD named in a downloaded .git file.
        // Git records a link in both directions for each linked worktree.
        if location
            .parent()
            .and_then(Path::file_name)
            .is_some_and(|s| s == "worktrees")
        {
            let backlink = location.join(line(&location.join("gitdir"))?);
            require_local(&backlink)?;
            ensure!(
                backlink.canonicalize()? == marker,
                "Git worktree link does not match this folder"
            );
        } else {
            // A submodule normally stores its metadata under its parent repository.
            ensure!(parent.ancestors().skip(1).any(|p| location.starts_with(p.join(".git/modules"))),
                "Cannot verify the Git directory for this folder. Use a standard checkout or a linked worktree.");
        }
        return Ok(Some(location));
    }
    Ok(None)
}

pub fn git_head(root: &Path) -> Result<Option<String>> {
    let Some(git) = directory(root).context("Cannot verify the Git checkout")? else {
        return Ok(None);
    };
    // Git updates files before it moves HEAD. Check both the index and
    // the branch while a scan is in progress, including before publishing.
    for lock in ["index.lock", "HEAD.lock"] {
        match fs::symlink_metadata(git.join(lock)) {
            Err(e) if e.kind() == ErrorKind::NotFound => (),
            Err(e) => return Err(e.into()),
            Ok(_) => bail!("Git is updating the checkout. Coset will retry automatically."),
        }
    }
    let head = line(&git.join("HEAD"))
        .context("Cannot read the Git checkout. Coset will retry automatically.")?;
    Ok(Some(head))
}
