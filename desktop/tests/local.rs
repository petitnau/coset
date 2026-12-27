#![cfg(feature = "local-folder")]

use anyhow::Result;
use coset_core::decode;
use coset_desktop::Session;
use serde_json::{json, Value};
use std::fs;
use std::path::PathBuf;
use tempfile::{tempdir, TempDir};

struct Project {
    _tmp: TempDir,
    root: PathBuf,
    state: PathBuf,
}

const ORIGINAL: &str = "A😀\r\nB";

impl Project {
    fn new() -> Result<Self> {
        let tmp = tempdir()?;
        let root = tmp.path().join("Étude 1");
        let state = tmp.path().join("private");
        fs::create_dir(&root)?;
        fs::write(root.join("main.tex"), ORIGINAL)?;
        Ok(Self {
            _tmp: tmp,
            root,
            state,
        })
    }
    fn open(&self) -> Result<(Session, Value)> {
        let mut session = Session::default();
        let reply =
            session.handle(&json!({"op":"openLocal", "root":self.root, "state":self.state}))?;
        Ok((session, reply))
    }
    fn read(&self) -> Result<String> {
        Ok(fs::read_to_string(self.root.join("main.tex"))?)
    }
}

fn insert(s: &mut Session, id: &Value, start: usize, text: &str) -> Result<Value> {
    s.handle(&json!({"op":"edit","id":id,"start":start,"before":"","text":text,"group":1}))
}

fn text(s: &mut Session, id: &Value) -> Result<Value> {
    Ok(s.handle(&json!({"op":"text","id":id}))?["text"].take())
}

#[test]
fn offline_session_preserves_utf16_crlf_and_undo_across_save() -> Result<()> {
    let p = Project::new()?;
    let (mut s, hello) = p.open()?;
    let id = &hello["files"][0]["id"];
    assert_eq!(hello["dirty"], false);
    assert!(p.open().is_err());
    assert!(insert(&mut s, id, 2, "bad split").is_err());
    assert!(insert(&mut s, id, 0, "\0").is_err());
    let edit = insert(&mut s, id, 5, "µ")?;
    assert_eq!(edit["caret"], 6);
    assert_eq!(edit["dirty"], true);
    assert_eq!(text(&mut s, id)?, "A😀\r\nµB");
    assert_eq!(p.read()?, ORIGINAL);
    assert_eq!(s.handle(&json!({"op":"undo","id":id}))?["dirty"], false);
    assert_eq!(s.handle(&json!({"op":"redo","id":id}))?["dirty"], true);
    assert_eq!(s.handle(&json!({"op":"saveLocal"}))?["dirty"], false);
    assert_eq!(p.read()?, "A😀\r\nµB");
    assert_eq!(s.handle(&json!({"op":"undo","id":id}))?["dirty"], true);
    assert_eq!(text(&mut s, id)?, ORIGINAL);
    s.handle(&json!({"op":"discardLocal"}))?;
    let (mut fresh, hello) = p.open()?;
    assert_eq!(hello["dirty"], false);
    assert_eq!(text(&mut fresh, &hello["files"][0]["id"])?, "A😀\r\nµB");
    Ok(())
}

#[test]
fn recovered_batch_keeps_outside_copy_and_retries_partial_save() -> Result<()> {
    let p = Project::new()?;
    let other = p.root.join("part.tex");
    fs::write(&other, "Part")?;
    let (mut s, hello) = p.open()?;
    let first = &hello["files"][0]["id"];
    let second = &hello["files"][1]["id"];
    insert(&mut s, first, 0, "new ")?;
    insert(&mut s, first, 4, "a ")?;
    insert(&mut s, second, 0, "new ")?;
    drop(s);
    fs::write(&other, "outside")?;
    let (mut s, recovered) = p.open()?;
    assert_eq!(recovered["dirty"], true);
    assert_eq!(text(&mut s, first)?, format!("new a {ORIGINAL}"));
    assert_eq!(text(&mut s, second)?, "new Part");
    assert!(s.handle(&json!({"op":"saveLocal"})).is_err());
    assert_eq!(fs::read_to_string(&other)?, "outside");
    assert_eq!(p.read()?, ORIGINAL);
    // Simulate interruption after one successful atomic replacement.
    fs::write(p.root.join("main.tex"), format!("new a {ORIGINAL}"))?;
    drop(s);
    let (mut s, _) = p.open()?;
    assert!(s.handle(&json!({"op":"saveLocal"})).is_err());
    assert_eq!(text(&mut s, second)?, "new Part");
    fs::write(&other, "Part")?;
    s.handle(&json!({"op":"saveLocal"}))?;
    assert_eq!(fs::read_to_string(&other)?, "new Part");
    assert_eq!(p.read()?, format!("new a {ORIGINAL}"));
    drop(s);
    assert_eq!(p.open()?.1["dirty"], false);
    Ok(())
}

#[test]
fn source_and_pdf_listing_respects_policy_and_rejects_unscanned_paths() -> Result<()> {
    let p = Project::new()?;
    fs::create_dir(p.root.join("chapters"))?;
    fs::create_dir(p.root.join("build"))?;
    fs::write(p.root.join("chapters/α.tex"), "one")?;
    fs::write(p.root.join("chapters/part.pdf"), b"%PDF-x\x00")?;
    fs::write(p.root.join("build/output.tex"), "skip")?;
    fs::write(p.root.join(".cosetignore"), "secret.*\n")?;
    fs::write(p.root.join("secret.pdf"), "ignored")?;
    fs::write(p.root.join("secret.tex"), "ignored")?;
    let (mut s, hello) = p.open()?;
    assert_eq!(hello["files"].as_array().unwrap().len(), 2);
    assert_eq!(hello["files"][0]["path"], "chapters/α.tex");
    assert_eq!(hello["pdfs"], json!(["chapters/part.pdf"]));
    let bytes = s.handle(&json!({"op":"readLocalPDF","path":"chapters/part.pdf"}))?;
    assert_eq!(decode(bytes["data"].as_str().unwrap())?, b"%PDF-x\x00");
    for path in [
        "../other.pdf",
        "secret.pdf",
        "main.tex",
        "chapters\\part.pdf",
    ] {
        assert!(s.handle(&json!({"op":"readLocalPDF","path":path})).is_err());
    }
    for op in ["open", "openLocal", "apply", "status", "ack", "receive"] {
        assert!(s.handle(&json!({"op":op})).is_err());
    }
    Ok(())
}

#[test]
fn registration_checkout_and_policy_changes_block_writes() -> Result<()> {
    let p = Project::new()?;
    let git = p.root.join(".git");
    fs::create_dir(&git)?;
    fs::write(git.join("HEAD"), "ref: refs/heads/main")?;
    let (mut s, hello) = p.open()?;
    insert(&mut s, &hello["files"][0]["id"], 0, "local")?;
    fs::write(git.join("HEAD"), "ref: refs/heads/other")?;
    assert!(s.handle(&json!({"op":"saveLocal"})).is_err());
    fs::write(git.join("HEAD"), "ref: refs/heads/main")?;
    fs::write(p.root.join(".cosetignore"), "main.tex")?;
    assert!(s.handle(&json!({"op":"saveLocal"})).is_err());
    fs::remove_file(p.root.join(".cosetignore"))?;
    let registration = coset_files::project_state(&p.state, &p.root.canonicalize()?);
    fs::create_dir_all(&registration)?;
    fs::write(registration.join("replica.sqlite"), "agent")?;
    assert!(s.handle(&json!({"op":"saveLocal"})).is_err());
    drop(s);
    assert!(p.open().is_err());
    assert_eq!(p.read()?, ORIGINAL);
    Ok(())
}

#[test]
fn missing_recovery_base_cannot_seed_a_different_replica() -> Result<()> {
    let p = Project::new()?;
    let (mut s, hello) = p.open()?;
    insert(&mut s, &hello["files"][0]["id"], 0, "local")?;
    drop(s);
    let home = fs::read_dir(p.state.join("LocalSessions"))?
        .next()
        .unwrap()?
        .path();
    fs::remove_file(home.join("Outbox/base.json"))?;
    assert!(p.open().is_err());
    assert_eq!(fs::read_dir(home.join("Outbox"))?.count(), 1);
    assert_eq!(p.read()?, ORIGINAL);
    Ok(())
}

#[cfg(unix)]
#[test]
fn linked_parents_are_never_followed_after_open() -> Result<()> {
    let p = Project::new()?;
    let outside = tempdir()?;
    let dir = p.root.join("chapter");
    fs::create_dir(&dir)?;
    fs::write(dir.join("part.tex"), "hello")?;
    fs::write(outside.path().join("part.tex"), "hello")?;
    let (mut s, hello) = p.open()?;
    insert(&mut s, &hello["files"][0]["id"], 0, "local")?;
    fs::rename(&dir, p.root.join("original"))?;
    std::os::unix::fs::symlink(outside.path(), &dir)?;
    assert!(s.handle(&json!({"op":"saveLocal"})).is_err());
    assert_eq!(
        fs::read_to_string(outside.path().join("part.tex"))?,
        "hello"
    );
    Ok(())
}

#[test]
fn more_typing_after_a_partial_save_survives_another_restart() -> Result<()> {
    let p = Project::new()?;
    fs::write(p.root.join("part.tex"), ORIGINAL)?;
    let (mut s, hello) = p.open()?;
    let mut files = hello["files"].as_array().unwrap().clone();
    files.sort_by_key(|row| row["id"].as_str().unwrap().to_owned());
    let first = &files[0]["id"];
    let second = &files[1]["id"];
    let written = p.root.join(files[0]["path"].as_str().unwrap());
    let blocked = p.root.join(files[1]["path"].as_str().unwrap());
    insert(&mut s, first, 0, "a")?;
    insert(&mut s, second, 0, "b")?;
    let perms = fs::metadata(&blocked)?.permissions();
    let mut locked = perms.clone();
    locked.set_readonly(true);
    fs::set_permissions(&blocked, locked)?;
    let result = s.handle(&json!({"op":"saveLocal"}));
    fs::set_permissions(&blocked, perms)?;
    assert!(result.is_err());
    assert_eq!(fs::read_to_string(&written)?, format!("a{ORIGINAL}"));
    assert_eq!(fs::read_to_string(&blocked)?, ORIGINAL);
    insert(&mut s, first, 1, "+")?;
    drop(s);
    let (mut s, recovered) = p.open()?;
    assert_eq!(recovered["dirty"], true);
    assert_eq!(text(&mut s, first)?, format!("a+{ORIGINAL}"));
    s.handle(&json!({"op":"saveLocal"}))?;
    assert_eq!(fs::read_to_string(&written)?, format!("a+{ORIGINAL}"));
    assert_eq!(fs::read_to_string(&blocked)?, format!("b{ORIGINAL}"));
    Ok(())
}

#[test]
fn crash_after_last_replacement_retires_matching_edits_without_rewriting() -> Result<()> {
    let p = Project::new()?;
    let (mut s, hello) = p.open()?;
    insert(&mut s, &hello["files"][0]["id"], 0, "done")?;
    drop(s);
    let path = p.root.join("main.tex");
    fs::write(&path, format!("done{ORIGINAL}"))?;
    let stamp = fs::metadata(&path)?.modified()?;
    let (s, hello) = p.open()?;
    assert_eq!(hello["dirty"], false);
    assert_eq!(fs::metadata(&path)?.modified()?, stamp);
    drop(s);
    fs::write(&path, "later outside edit")?;
    let (mut s, hello) = p.open()?;
    assert_eq!(
        text(&mut s, &hello["files"][0]["id"])?,
        "later outside edit"
    );
    Ok(())
}

#[test]
fn replaced_recovery_directory_cannot_receive_an_edit() -> Result<()> {
    let p = Project::new()?;
    let (mut s, hello) = p.open()?;
    let home = fs::read_dir(p.state.join("LocalSessions"))?
        .next()
        .unwrap()?
        .path();
    let queue = home.join("Outbox");
    fs::remove_dir(&queue)?;
    // Even beneath a private parent, a newly inherited Windows DACL can
    // change later. On Unix explicitly model a directory readable by others.
    fs::create_dir(&queue)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&queue, fs::Permissions::from_mode(0o755))?;
    }
    assert!(insert(&mut s, &hello["files"][0]["id"], 0, "private").is_err());
    assert_eq!(fs::read_dir(&queue)?.count(), 0);
    assert_eq!(p.read()?, ORIGINAL);
    drop(s);
    assert!(p.open().is_err());
    Ok(())
}
