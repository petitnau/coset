//! Only explicitly selected commit objects and their ancestors cross the
//! network. Never run fetch, push, a checkout or a remote-supplied command.
use super::{Tip, Tips};
use crate::{
    disk::{
        local_git::{command, plumbing},
        mkdir_private,
    },
    store::MAX_ASSET,
};
use anyhow::{bail, ensure, Context, Result};
use std::io::{Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};

pub(super) fn git(dir: &Path) -> Result<Command> {
    let mut c = command(dir)?;
    c.env("GIT_CONFIG_NOSYSTEM", "1")
        .env(
            "GIT_CONFIG_GLOBAL",
            if cfg!(windows) { "NUL" } else { "/dev/null" },
        )
        .env("GIT_ALLOW_PROTOCOL", "")
        .env("GIT_ATTR_NOSYSTEM", "1")
        .env("GIT_NO_LAZY_FETCH", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .args([
            "-c",
            "gc.auto=0",
            "-c",
            "maintenance.auto=false",
            "-c",
            "core.splitIndex=false",
            "-c",
            "commit.gpgSign=false",
            "-c",
            "protocol.allow=never",
        ]);
    Ok(c)
}
pub(super) fn run(c: Command, args: &[&str], data: Option<&[u8]>) -> Result<String> {
    let out = plumbing(c, args, data)?;
    ensure!(
        out.status.success(),
        "Could not {}. {}",
        args[0],
        String::from_utf8_lossy(&out.stderr)
            .trim()
            .chars()
            .take(240)
            .collect::<String>()
    );
    Ok(String::from_utf8(out.stdout)?.trim_end().to_owned())
}
pub(super) fn local(dir: &Path, args: &[&str]) -> Result<String> {
    run(git(dir)?, args, None)
}
pub(super) fn descends(dir: &Path, from: &str, to: &str) -> Result<bool> {
    let result = git(dir)?
        .args(["merge-base", "--is-ancestor", from, to])
        .output()?;
    match result.status.code() {
        Some(0) => Ok(true),
        Some(1) => Ok(false),
        _ => bail!("Cannot verify Git ancestry. Check the local history."),
    }
}

pub(super) fn format(tip: &Tip) -> &'static str {
    if tip.oid.len() == 40 {
        "sha1"
    } else {
        "sha256"
    }
}

pub(super) fn init(dir: &Path, tip: &Tip, bare: bool) -> Result<()> {
    #[cfg(target_os = "macos")]
    {
        let path = Command::new("/usr/bin/xcode-select").arg("-p").output()?;
        ensure!(
            path.status.success()
                && Path::new(std::str::from_utf8(&path.stdout)?.trim())
                    .join("usr/bin/git")
                    .is_file(),
            "Install Apple’s Command Line Tools to receive Git history."
        );
    }
    let kind = format!("--object-format={}", format(tip));
    let branch = format!("--initial-branch={}", tip.name);
    let mut args = vec!["init", "--quiet", "--template=", &kind, &branch];
    if bare {
        args.push("--bare");
    }
    local(dir, &args)?;
    Ok(())
}

pub(super) fn pack(root: &Path, prior: &Tips, changes: &Tips) -> Result<Vec<u8>> {
    super::validate(changes)?;
    // No --all, tags, reflogs, private branches, staging area or config.
    let mut lines = String::new();
    for tip in changes.values() {
        lines.push_str(&tip.oid);
        lines.push('\n');
    }
    for previous in prior.values() {
        lines.push('^');
        lines.push_str(&previous.oid);
        lines.push('\n');
    }
    let mut child = git(root)?
        .args([
            "pack-objects",
            "--stdout",
            "--revs",
            "--quiet",
            "--threads=1",
            "--no-reuse-delta",
            "--no-reuse-object",
            "--window-memory=32m",
        ])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut input = child.stdin.take().context("Git input unavailable.")?;
    let mut output = child.stdout.take().context("Git output unavailable.")?;
    let mut bytes = Vec::new();
    let ok = std::thread::scope(|s| -> Result<bool> {
        let writer = s.spawn(move || input.write_all(lines.as_bytes()));
        let read = (&mut output)
            .take(MAX_ASSET as u64 + 1)
            .read_to_end(&mut bytes);
        if bytes.len() > MAX_ASSET || read.is_err() {
            let _ = child.kill();
        }
        let status = child.wait()?;
        read?;
        ensure!(
            bytes.len() <= MAX_ASSET,
            "One Git transfer can be at most 24 MiB compressed."
        );
        Ok(status.success() && writer.join().is_ok_and(|r| r.is_ok()))
    })?;
    ensure!(
        ok && bytes.starts_with(b"PACK"),
        "Git could not package the approved commits. Check the repository."
    );
    Ok(bytes)
}

pub(super) fn check_pack(pack: &[u8]) -> Result<()> {
    ensure!(
        pack.len() >= 12
            && pack.len() <= MAX_ASSET
            && pack.starts_with(b"PACK")
            && u32::from_be_bytes(pack[8..12].try_into()?) <= 500_000,
        "Invalid or oversized Git pack."
    );
    Ok(())
}

fn index(dir: &Path, pack: &[u8]) -> Result<()> {
    check_pack(pack)?;
    run(
        git(dir)?,
        &[
            "index-pack",
            "--stdin",
            "--strict",
            "--threads=1",
            "--max-input-size=25165824",
        ],
        Some(pack),
    )
    .context("Git could not verify the shared objects.")?;
    Ok(())
}

// The verification repository has no access to the user's other objects.
// A peer cannot address a local-only commit by guessing its ID. Only a
// pack rebuilt from the accepted tips goes into the working repository.
pub(super) fn verify(
    cache: &Path,
    prior: &Tips,
    changes: &Tips,
    pack_bytes: &[u8],
) -> Result<Vec<u8>> {
    let first = changes
        .values()
        .next()
        .context("Missing shared Git branch.")?;
    let mut next = prior.clone();
    next.extend(changes.clone());
    super::validate(&next)?;
    mkdir_private(cache)?;
    if !cache.join("HEAD").try_exists()? {
        init(cache, first, true)?;
    }
    index(cache, pack_bytes)?;
    let mut refs = String::new();
    for (id, new) in changes {
        ensure!(
            local(cache, &["cat-file", "-t", &new.oid])? == "commit",
            "Expected a Git commit."
        );
        if let Some(old) = prior.get(id) {
            ensure!(
                old.name == new.name && descends(cache, &old.oid, &new.oid)?,
                "The proposed Git history does not extend the shared branch."
            );
        }
        let key = if id.is_empty() { "main" } else { id };
        refs.push_str(&format!("update refs/coset/accepted/{key} {}\n", new.oid));
    }
    run(
        git(cache)?,
        &["update-ref", "--no-deref", "--stdin"],
        Some(refs.as_bytes()),
    )?;
    pack(cache, prior, changes)
}

pub(super) fn import(root: &Path, room: &str, changes: &Tips, data: &[u8]) -> Result<()> {
    index(root, data)?;
    let mut refs = String::new();
    for (id, tip) in changes {
        let key = if id.is_empty() { "main" } else { id };
        refs.push_str(&format!("update refs/coset/{room}/{key} {}\n", tip.oid));
    }
    run(
        git(root)?,
        &["update-ref", "--no-deref", "--stdin"],
        Some(refs.as_bytes()),
    )?;
    Ok(())
}
