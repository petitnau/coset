//! Plain, portable paper archives. Neither direction runs the toolchain or
//! copies service state. A failed import never merges with an existing folder.
use anyhow::{bail, ensure, Context, Result};
use coset_core::path_key;
use coset_files::{
    check_path, create_new, executable, open_regular as regular, plain, relative_path,
    PrivateTempDir, Stamp,
};
use std::collections::{BTreeMap, HashMap};
use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
#[cfg(all(test, unix))]
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use zip::{write::SimpleFileOptions, ZipArchive, ZipWriter};

const LIMIT: u64 = 1024 * 1024 * 1024;
const MAX_ENTRIES: usize = 10_000;
// ZIP comments are standard, don't add files, and let a round trip
// distinguish a nested source tree from a Finder-created wrapper.
const ROOT_MARKER: &str = "Coset Paper";

// The ZIP reader normalizes exact duplicates into one map entry. Check the
// count before parsing so two entries can't silently win the same filename.
// We accept ordinary single-volume paper ZIPs, not split archives or Zip64.
fn entry_count(file: &mut File) -> Result<usize> {
    let n = file.metadata()?.len();
    ensure!(n <= LIMIT, "Choose a ZIP smaller than 1 GiB.");
    let mut tail = vec![0; n.min(65535 + 22) as usize];
    file.seek(SeekFrom::End(-(tail.len() as i64)))?;
    file.read_exact(&mut tail)?;
    file.rewind()?;
    for (i, header) in tail.windows(22).enumerate().rev() {
        let field = |at| u16::from_le_bytes([header[at], header[at + 1]]) as usize;
        if header.starts_with(b"PK\x05\x06") && i + 22 + field(20) == tail.len() {
            ensure!(
                field(4) == 0 && field(6) == 0 && field(8) == field(10),
                "Choose a single ZIP file."
            );
            ensure!(
                (1..=MAX_ENTRIES).contains(&field(10)),
                "Choose a ZIP with 1 to 10,000 entries."
            );
            return Ok(field(10));
        }
    }
    bail!("This ZIP is incomplete.")
}

#[derive(Default)]
struct Names(HashMap<String, (String, bool, bool)>);
impl Names {
    fn insert(&mut self, name: &str, dir: bool) -> Result<()> {
        // Preserve selected ordinary project dotfiles locally. Never accept
        // a Git control directory, executable metadata or a relative escape.
        let mut path = String::new();
        let mut parts = name.split('/').peekable();
        while let Some(p) = parts.next() {
            let last = parts.peek().is_none();
            if !path.is_empty() {
                path.push('/');
            }
            path.push_str(p);
            if !(last && !dir && matches!(p, ".cosetignore" | ".gitignore" | ".latexmkrc")) {
                check_path(p)?;
            }
            ensure!(
                path.len() <= 1024 && path.split('/').count() <= 32,
                "A filename in the ZIP is too long."
            );
            let is_dir = !last || dir;
            let (prior, was_dir, explicit) = self
                .0
                .entry(path_key(&path))
                .or_insert_with(|| (path.clone(), is_dir, false));
            ensure!(
                *prior == path && *was_dir == is_dir && !(last && *explicit),
                "Two entries conflict at {path}."
            );
            *explicit |= last;
        }
        Ok(())
    }
}

fn install(staging: PrivateTempDir, destination: &Path) -> Result<()> {
    rename_new(staging.path(), destination)?;
    let _ = staging.keep();
    Ok(())
}

#[cfg(windows)]
pub(crate) use coset_files::rename_new;

#[cfg(unix)]
pub(crate) fn rename_new(source: &Path, destination: &Path) -> Result<()> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    let from = CString::new(source.as_os_str().as_bytes())?;
    let to = CString::new(destination.as_os_str().as_bytes())?;
    #[cfg(target_os = "macos")]
    let status = unsafe { libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL) };
    #[cfg(target_os = "linux")]
    let status = unsafe {
        // The static musl target has the kernel operation without the
        // optional C library wrapper. Keep the same no-overwrite semantics.
        libc::syscall(
            libc::SYS_renameat2,
            libc::AT_FDCWD,
            from.as_ptr(),
            libc::AT_FDCWD,
            to.as_ptr(),
            libc::RENAME_NOREPLACE,
        )
    };
    if status != 0 {
        return Err(io::Error::last_os_error()).context("Choose a new folder name.");
    }
    Ok(())
}

pub fn import(source: &Path, destination: &Path) -> Result<()> {
    ensure!(
        destination.is_absolute()
            && destination.file_name().is_some()
            && !destination.try_exists()?,
        "Choose a new folder name."
    );
    let mut file = regular(source)?;
    let count = entry_count(&mut file)?;
    let mut zip = ZipArchive::new(file).context("Cannot open this ZIP.")?;
    ensure!(
        zip.len() == count,
        "The archive contains duplicate filenames."
    );
    ensure!(
        zip.decompressed_size().is_some_and(|s| s <= LIMIT as u128),
        "The expanded ZIP exceeds 1 GiB."
    );
    let mut names = Names::default();
    let mut files = Vec::new();
    let mut ranges = Vec::new();
    let end = zip.central_directory_start();
    for index in 0..zip.len() {
        let f = zip.by_index_raw(index)?;
        let name = f.name();
        let dir = f.is_dir();
        ensure!(
            !f.encrypted() && !f.is_symlink() && !name.contains('\u{fffd}'),
            "Use an unencrypted ZIP with regular files and readable names."
        );
        let mode = f.unix_mode().unwrap_or_default();
        let kind = mode & 0o170000;
        ensure!(
            kind == 0 || kind == if dir { 0o040000 } else { 0o100000 },
            "Only files and folders can be imported."
        );
        ensure!(
            f.data_start()
                .checked_add(f.compressed_size())
                .is_some_and(|s| s <= end),
            "Truncated ZIP entry."
        );
        ranges.push((f.header_start(), f.data_start() + f.compressed_size()));
        let path = name.strip_suffix('/').unwrap_or(name);
        if path == "__MACOSX"
            || path.starts_with("__MACOSX/")
            || path.split('/').next_back() == Some(".DS_Store")
        {
            continue;
        }
        names.insert(path, dir)?;
        if !dir {
            files.push((index, path.to_owned(), f.size(), mode & 0o100 != 0));
        }
    }
    ranges.sort_unstable();
    ensure!(
        ranges.windows(2).all(|p| p[0].1 <= p[1].0),
        "Overlapping ZIP entries."
    );
    ensure!(
        files
            .iter()
            .any(|(_, p, _, _)| p.rsplit_once('.').is_some_and(|(_, ext)| {
                ext.eq_ignore_ascii_case("tex") || ext.eq_ignore_ascii_case("ltx")
            })),
        "This ZIP contains no .tex or .ltx file."
    );
    let prefix = files[0]
        .1
        .split_once('/')
        .filter(|_| zip.comment() != ROOT_MARKER.as_bytes())
        .map(|(p, _)| format!("{p}/"))
        .filter(|p| files.iter().all(|(_, path, _, _)| path.starts_with(p)))
        .unwrap_or_default();
    let staging = PrivateTempDir::new(
        destination.parent().context("Choose a destination.")?,
        ".coset-import-",
    )?;
    for (index, path, length, executable) in files {
        let output = staging.path().join(path.strip_prefix(&prefix).unwrap());
        fs::create_dir_all(output.parent().unwrap())?;
        let mut out = create_new(&output, executable)?;
        let copied = io::copy(&mut zip.by_index(index)?.take(length + 1), &mut out)?;
        ensure!(copied == length, "Incomplete ZIP entry {path}.");
        out.sync_all()?;
    }
    install(staging, destination)
}

fn collect(root: &Path, folder: &Path, entries: &mut BTreeMap<String, PathBuf>) -> Result<()> {
    for entry in fs::read_dir(folder)? {
        let entry = entry?;
        let path = entry.path();
        let relative =
            relative_path(path.strip_prefix(root)?).context("Cannot read a filename.")?;
        ensure!(
            plain(&entry.metadata()?),
            "Only ordinary files and folders can be exported."
        );
        let ty = entry.file_type()?;
        if relative == ".DS_Store" {
            continue;
        }
        if relative != ".latexmkrc" || !ty.is_file() {
            check_path(&relative)?;
        }
        if ty.is_dir() {
            collect(root, &path, entries)?;
        } else {
            ensure!(
                ty.is_file() && entries.len() < MAX_ENTRIES,
                "Use up to 10,000 regular files."
            );
            entries.insert(relative, path);
        }
    }
    Ok(())
}

/// Input is a private snapshot materialized from one journal position. The
/// caller moves the ZIP to the user-selected URL only after this succeeds.
pub fn pack(snapshot: &Path, destination: &Path) -> Result<()> {
    let mut entries = BTreeMap::new();
    collect(snapshot, snapshot, &mut entries)?;
    ensure!(!entries.is_empty(), "No project files to export.");
    let mut out =
        tempfile::NamedTempFile::new_in(destination.parent().context("Choose a destination.")?)?;
    let mut writer = ZipWriter::new(out.as_file_mut());
    writer.set_comment(ROOT_MARKER);
    let mut names = Names::default();
    let mut remaining = LIMIT;
    for (name, path) in entries {
        names.insert(&name, false)?;
        let file = regular(&path)?;
        let meta = file.metadata()?;
        let perm = if executable(&meta) { 0o755 } else { 0o644 };
        let options = SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Deflated)
            .unix_permissions(perm);
        writer.start_file(name, options)?;
        let size = io::copy(&mut file.take(remaining + 1), &mut writer)?;
        ensure!(
            size <= remaining && size == meta.len(),
            "This export exceeds 1 GiB or a file changed."
        );
        remaining -= size;
    }
    writer.finish()?.flush()?;
    ensure!(
        out.as_file().metadata()?.len() <= LIMIT,
        "The ZIP exceeds 1 GiB."
    );
    out.as_file().sync_all()?;
    out.persist_noclobber(destination)?;
    Ok(())
}

/// Unversioned files (e.g. Makefiles) are offered separately. Active TeX
/// sources, figures and held external saves can only come from the journal.
pub(crate) fn extras(root: &Path, policy: &coset_core::paths::Policy) -> Result<Vec<String>> {
    fn visit(
        root: &Path,
        dir: &Path,
        policy: &coset_core::paths::Policy,
        out: &mut Vec<String>,
    ) -> Result<()> {
        for entry in fs::read_dir(dir)? {
            let item = entry?;
            let path = item.path();
            let Some(name) = relative_path(path.strip_prefix(root)?) else {
                continue;
            };
            if !plain(&item.metadata()?) {
                continue;
            }
            let name = name.as_str();
            let ty = item.file_type()?;
            if name == ".latexmkrc" && ty.is_file() && !policy.ignored(name, false) {
                if Stamp::inspect(&path)?.is_some() {
                    out.push(name.to_owned());
                }
                continue;
            }
            if policy.skip(name, ty.is_dir()) || check_path(name).is_err() {
                continue;
            }
            if ty.is_dir() {
                visit(root, &path, policy, out)?;
            } else if ty.is_file()
                && coset_core::paths::file_type(name).is_none()
                && Stamp::inspect(&path)?.is_some()
            {
                ensure!(out.len() < MAX_ENTRIES, "Choose a smaller project folder.");
                out.push(name.to_owned());
            }
        }
        Ok(())
    }
    let mut list = Vec::new();
    visit(root, root, policy, &mut list)?;
    list.sort();
    Ok(list)
}

pub(crate) fn supplement(
    root: &Path,
    folder: &Path,
    names: &[String],
    policy: &coset_core::paths::Policy,
) -> Result<()> {
    ensure!(names.len() <= MAX_ENTRIES, "Too many extra files.");
    let mut left = LIMIT;
    for name in names {
        let config = name == ".latexmkrc" && !policy.ignored(name, false);
        ensure!(
            config || (!policy.skip(name, false) && coset_core::paths::file_type(name).is_none()),
            "Unavailable local file."
        );
        let input = regular(&if config {
            root.join(name)
        } else {
            crate::disk::target(root, name, false)?
        })?;
        let meta = input.metadata()?;
        ensure!(meta.len() <= left, "Additional files exceed 1 GiB.");
        let dest = if config {
            folder.join(name)
        } else {
            crate::disk::target(folder, name, true)?
        };
        let mut output = create_new(&dest, executable(&meta))?;
        let n = io::copy(&mut (&input).take(meta.len() + 1), &mut output)?;
        ensure!(
            n == meta.len() && input.metadata()?.modified()? == meta.modified()?,
            "A local file changed during export. Try again."
        );
        left -= n;
        output.sync_all()?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn supplement_respects_exclusions_and_symlinks() -> Result<()> {
        use coset_core::paths::Policy;
        let home = tempfile::tempdir()?;
        let root = home.path().join("Source");
        let snap = home.path().join("Snapshot");
        fs::create_dir(&root)?;
        fs::create_dir(&snap)?;
        for path in [
            ".latexmkrc",
            "main.tex",
            "code.sh",
            "skip.sh",
            ".secret",
            "Makefile",
            "graph.pdf",
        ] {
            fs::write(root.join(path), path)?;
        }
        #[cfg(unix)]
        std::os::unix::fs::symlink(root.join(".secret"), root.join("unsafe.sh"))?;
        #[cfg(windows)]
        fs::hard_link(root.join(".secret"), root.join("unsafe.sh"))?;
        let policy = Policy::parse("skip.sh")?;
        let files = extras(&root, &policy)?;
        assert_eq!(files, [".latexmkrc", "Makefile", "code.sh"]);
        for bad in [
            "skip.sh",
            "main.tex",
            ".secret",
            "unsafe.sh",
            "graph.pdf",
            "../outside",
        ] {
            assert!(supplement(&root, &snap, &[bad.to_owned()], &policy).is_err());
        }
        assert_eq!(
            extras(&root, &Policy::parse("skip.sh\n.latexmkrc")?)?,
            ["Makefile", "code.sh"]
        );
        supplement(&root, &snap, &files, &policy)?;
        fs::write(snap.join("main.tex"), "text")?;
        let zip = home.path().join("copy.zip");
        let copy = home.path().join("Export");
        pack(&snap, &zip)?;
        import(&zip, &copy)?;
        for name in files {
            assert_eq!(fs::read_to_string(copy.join(&name))?, name);
        }
        Ok(())
    }
    #[test]
    fn zip_round_trip_preserves_unreferenced_material() -> Result<()> {
        let home = tempfile::tempdir()?;
        let root = home.path().join("Original");
        fs::create_dir_all(root.join("scripts"))?;
        fs::create_dir_all(root.join("assets"))?;
        let files = [
            ("main.tex", b"% keep me\r\nHello!".as_slice()),
            ("scripts/do.sh", b"#!/bin/sh\nexit 1"),
            ("assets/spare.png", b"\x89PNG\x00\xff"),
            ("Stück.bib", b"@book{a}"),
        ];
        for (name, data) in files {
            fs::write(root.join(name), data)?;
        }
        #[cfg(unix)]
        fs::set_permissions(
            root.join("scripts/do.sh"),
            fs::Permissions::from_mode(0o700),
        )?;
        let dest = home.path().join("Copy");
        let archive = home.path().join("Export.zip");
        pack(&root, &archive)?;
        assert!(pack(&root, &archive).is_err());
        import(&archive, &dest)?;
        for (name, data) in files {
            assert_eq!(fs::read(dest.join(name))?, data)
        }
        #[cfg(unix)]
        assert_ne!(fs::metadata(dest.join("scripts/do.sh"))?.mode() & 0o100, 0);
        fs::write(dest.join("main.tex"), "my changes")?;
        assert!(import(&archive, &dest).is_err());
        assert_eq!(fs::read(dest.join("main.tex"))?, b"my changes");
        Ok(())
    }

    #[test]
    fn round_trip_keeps_a_sole_subdirectory_with_a_latex_source() -> Result<()> {
        let home = tempfile::tempdir()?;
        let root = home.path().join("Full project");
        fs::create_dir_all(root.join("src"))?;
        fs::write(root.join("src/Article.ltx"), b"body")?;
        let archive = home.path().join("Export.zip");
        let dest = home.path().join("Copy");
        pack(&root, &archive)?;
        import(&archive, &dest)?;
        assert_eq!(fs::read(dest.join("src/Article.ltx"))?, b"body");
        Ok(())
    }

    #[test]
    fn invalid_archives_are_never_partially_installed() -> Result<()> {
        let home = tempfile::tempdir()?;
        let archive = home.path().join("test.zip");
        let dest = home.path().join("Imported");
        for bad in [
            "../escaped.tex",
            "chapters/../../outside",
            "/absolute",
            "C:\\evil.tex",
            ".git/hooks/a",
            "docs/.coset/db",
            "a/b/../../../one",
            "MAIN.tex",
            "main.tex/part",
            "link",
            "bad-CRC",
            "oversized",
        ] {
            let mut writer = ZipWriter::new(File::create(&archive)?);
            let options =
                SimpleFileOptions::default().compression_method(zip::CompressionMethod::Stored);
            writer.start_file("main.tex", options)?;
            writer.write_all(b"SECRET")?;
            if bad == "link" {
                writer.add_symlink("danger", "../", options)?;
            } else {
                writer.start_file(bad, options)?;
                writer.write_all(b"external")?;
            }
            writer.finish()?;
            if matches!(bad, "bad-CRC" | "oversized") {
                let mut bytes = fs::read(&archive)?;
                if bad == "bad-CRC" {
                    let pos = bytes.windows(6).position(|w| w == b"SECRET").unwrap();
                    bytes[pos] ^= 7;
                } else {
                    let pos = bytes.windows(4).position(|w| w == b"PK\x01\x02").unwrap() + 24;
                    bytes[pos..pos + 4].copy_from_slice(&0x70000000_u32.to_le_bytes());
                }
                fs::write(&archive, bytes)?;
            }
            assert!(import(&archive, &dest).is_err(), "{bad}");
            assert_eq!(home.path().read_dir()?.count(), 1, "{bad}");
        }
        Ok(())
    }

    #[test]
    fn unwraps_single_finder_directory_and_rejects_duplicate_entries() -> Result<()> {
        let home = tempfile::tempdir()?;
        let archive = home.path().join("test.zip");
        let mut writer = ZipWriter::new(File::create(&archive)?);
        for name in [
            "Paper/main.tex",
            "Paper/abcd.tex",
            "__MACOSX/Paper/._main.tex",
            "Paper/.DS_Store",
        ] {
            writer.start_file(name, SimpleFileOptions::default())?;
            writer.write_all(name.as_bytes())?;
        }
        writer.finish()?;
        let dest = home.path().join("Installed");
        import(&archive, &dest)?;
        assert!(dest.join("main.tex").exists());
        assert_eq!(dest.read_dir()?.count(), 2);
        let mut bytes = fs::read(&archive)?;
        for start in 0..bytes.len() - 4 {
            if bytes[start..start + 4] == *b"abcd" {
                bytes[start..start + 4].copy_from_slice(b"main");
            }
        }
        fs::write(&archive, bytes)?;
        assert!(import(&archive, &home.path().join("Bad")).is_err());
        Ok(())
    }
}
