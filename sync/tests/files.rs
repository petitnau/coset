use anyhow::Result;
use coset::disk::Workspace;
use coset::store::CHANGE;
use coset_core::{digest, Replica};
use serde_json::{json, Value};
use std::fs;
#[cfg(unix)]
use std::os::unix::fs::symlink;

fn tempdir() -> Result<coset_files::PrivateTempDir> {
    coset_files::PrivateTempDir::new(&std::env::temp_dir(), "coset-test-")
}

#[cfg(windows)]
fn symlink(dest: &std::path::Path, link: impl AsRef<std::path::Path>) -> Result<()> {
    // Creating a normal directory junction doesn't require Developer Mode.
    // Only the generated ASCII test folder names are passed to cmd.
    let link = link.as_ref();
    let parent = std::env::temp_dir().canonicalize()?;
    let target = dest.canonicalize()?;
    let link = link
        .parent()
        .unwrap()
        .canonicalize()?
        .join(link.file_name().unwrap());
    if std::os::windows::fs::symlink_dir(dest, &link).is_ok()
        && link
            .symlink_metadata()
            .is_ok_and(|m| !coset_files::plain(&m))
    {
        return Ok(());
    }
    let names = [link.strip_prefix(&parent)?, target.strip_prefix(&parent)?];
    for name in names {
        anyhow::ensure!(
            name.to_str()
                .unwrap()
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"-.\\".contains(&c)),
            "Unexpected test path."
        );
    }
    // cmd interprets even a /c in its own command line as a command switch.
    let exe =
        std::path::PathBuf::from(std::env::var_os("SystemRoot").unwrap()).join(r"System32\cmd.exe");
    let result = std::process::Command::new(exe)
        .current_dir(coset_files::public_path(&parent)?.replace('/', "\\"))
        .args(["/d", "/c", "mklink", "/J"])
        .args(names)
        .output()?;
    anyhow::ensure!(
        result.status.success() && !coset_files::plain(&link.symlink_metadata()?),
        "Could not create a test junction. {}",
        String::from_utf8_lossy(&result.stderr)
    );
    Ok(())
}

fn sync(a: &Workspace, b: &mut Workspace) -> Result<()> {
    let mut at = 0;
    while let Some(record) = a.store.next(at, "")? {
        b.receive(record.kind, &record.bytes, None)?;
        at = record.seq;
    }
    b.reconcile()
}
fn decide(w: &mut Workspace, path: &str, decision: &str, edits: Value) -> Result<()> {
    let rows = w.reviews()?;
    assert_eq!(rows.len(), 1);
    let row = &rows[0];
    assert_eq!(row["path"], path);
    assert_eq!(row["external"], true);
    let mut request =
        json!({"id":row["id"],"review":row["token"],"decision":decision,"edits":edits});
    let comparison = w.external_comparison(&request)?;
    request["version"] = comparison["version"].clone();
    w.resolve_external(&request)?;
    w.reconcile()?;
    assert!(w.reviews()?.is_empty());
    Ok(())
}
#[test]
fn recycled_directory_id_is_not_a_paper_move() -> Result<()> {
    let root = tempdir()?;
    let db = tempdir()?;
    let paper = root.path().join("main.tex");
    fs::write(&paper, "Keep this text.")?;
    let mut w = Workspace::open(root.path(), db.path())?;
    w.reconcile()?;
    // Simulate a pre-upgrade folder record with only the device/inode pair.
    w.store.delete("root_created")?;
    drop(w);
    let mut w = Workspace::open(root.path(), db.path())?;
    fs::write(root.path().join("chapter.tex"), "New chapter.")?;
    w.reconcile()?;
    let birth = w.store.get::<(u64, u32)>("root_created")?;
    // Keep the inode number unchanged but give the stored folder a different
    // creation time. This also covers a missing timestamp on a later mount.
    w.store
        .set("root_created", &(birth.map_or(1, |b| b.0 + 1), 0u32))?;
    drop(w);
    assert!(Workspace::open(root.path(), db.path()).is_err());
    assert_eq!(fs::read_to_string(paper)?, "Keep this text.");
    Ok(())
}
#[test]
fn crash_replay_and_external_save_on_stale_file() -> Result<()> {
    let root = tempdir()?;
    let db = tempdir()?;
    let file = root.path().join("main.tex");
    fs::write(&file, "A green field.")?;
    let mut w = Workspace::open(root.path(), db.path())?;
    w.reconcile()?;
    let mut other = Replica::load(&w.doc.snapshot())?;
    let id = other.entries()?[0].id.clone();
    let base = other.version();
    other.splice(&id, 2, 0, "bright ")?;
    w.receive(CHANGE, &other.delta(&base)?, None)?;
    drop(w); // committed to SQLite, still waiting for projection
    fs::write(&file, "A green field nearby.")?;
    let mut w = Workspace::open(root.path(), db.path())?;
    w.reconcile()?;
    assert_eq!(fs::read_to_string(&file)?, "A green field nearby.");
    assert_eq!(w.doc.text(&id)?, "A bright green field.");
    decide(
        &mut w,
        "main.tex",
        "apply",
        json!([{"start":"A bright green field".len(),"delete":0,"text":" nearby"}]),
    )?;
    assert_eq!(fs::read_to_string(&file)?, "A bright green field nearby.");
    w.store.checkpoint(&mut w.doc)?;
    let count = w.store.latest()?;
    drop(w);
    let mut w = Workspace::open(root.path(), db.path())?;
    for _ in 0..4 {
        w.reconcile()?
    }
    assert_eq!(w.store.latest()?, count);
    assert_eq!(w.doc.text(&id)?, "A bright green field nearby.");
    Ok(())
}
#[test]
fn two_folders_binary_rename_delete_offline_and_recovery() -> Result<()> {
    let dirs = [tempdir()?, tempdir()?, tempdir()?, tempdir()?];
    let (a, b) = (dirs[0].path(), dirs[1].path());
    fs::write(a.join("main.tex"), "Text")?;
    fs::write(a.join("plot.png"), [0, 255, 1, 2])?;
    fs::write(a.join("main.pdf"), "generated pdf")?;
    fs::write(a.join("skip.txt"), "unshared")?;
    fs::write(a.join(".cosetignore"), "skip.txt\n*.py")?;
    let mut alice = Workspace::open(a, dirs[2].path())?;
    let mut bob = Workspace::open(b, dirs[3].path())?;
    alice.reconcile()?;
    sync(&alice, &mut bob)?;
    assert_eq!(fs::read(b.join("plot.png"))?, vec![0, 255, 1, 2]);
    assert!(!b.join("main.pdf").exists() && !b.join("skip.txt").exists());
    fs::write(a.join("main.tex"), "One Text")?;
    fs::rename(b.join("main.tex"), b.join("new.tex"))?;
    bob.reconcile()?;
    fs::write(b.join("new.tex"), "Text Two")?;
    alice.reconcile()?;
    bob.reconcile()?;
    assert_eq!(alice.doc.entries()?, bob.doc.entries()?);
    decide(
        &mut alice,
        "main.tex",
        "apply",
        json!([{"start":0,"delete":0,"text":"One "}]),
    )?;
    decide(&mut bob, "new.tex", "file", json!([]))?;
    sync(&bob, &mut alice)?;
    sync(&alice, &mut bob)?;
    for folder in [a, b] {
        assert_eq!(fs::read_to_string(folder.join("new.tex"))?, "One Text Two");
        assert!(!folder.join("main.tex").exists());
    }
    fs::remove_file(b.join("plot.png"))?;
    bob.reconcile()?;
    assert!(a.join("plot.png").is_file());
    decide(&mut bob, "plot.png", "file", json!([]))?;
    sync(&bob, &mut alice)?;
    assert!(!a.join("plot.png").exists());
    assert_eq!(fs::read_dir(dirs[2].path().join("Recovered"))?.count(), 2);
    Ok(())
}
#[test]
fn unsafe_links_and_checkout_are_never_followed() -> Result<()> {
    let dir = tempdir()?;
    let other = tempdir()?;
    let root = dir.path();
    fs::create_dir(root.join(".git"))?;
    fs::write(root.join(".git/HEAD"), "ref: refs/heads/main\n")?;
    symlink(other.path(), root.join("evil"))?;
    let db = tempdir()?;
    let mut w = Workspace::open(root, db.path())?;
    w.reconcile()?;
    let mut edit = Replica::new();
    edit.new_text("evil/danger.tex", "Example")?;
    w.receive(CHANGE, &edit.snapshot(), None)?;
    assert!(w.reconcile().is_err());
    assert!(!other.path().join("danger.tex").exists());
    fs::write(root.join(".git/HEAD"), "ref: refs/heads/topic\n")?;
    assert!(w.check_branch().is_err());
    Ok(())
}
#[test]
fn asset_conflict_recovers_alternative() -> Result<()> {
    let dirs = [tempdir()?, tempdir()?, tempdir()?, tempdir()?];
    let mut a = Workspace::open(dirs[0].path(), dirs[1].path())?;
    let mut b = Workspace::open(dirs[2].path(), dirs[3].path())?;
    fs::write(a.root.join("plot.pdf"), "Original")?;
    a.reconcile()?;
    sync(&a, &mut b)?;
    fs::write(a.root.join("plot.pdf"), "Left")?;
    fs::write(b.root.join("plot.pdf"), "Right")?;
    a.reconcile()?;
    b.reconcile()?;
    assert_eq!(a.doc.entries()?, b.doc.entries()?);
    decide(&mut a, "plot.pdf", "file", json!([]))?;
    decide(&mut b, "plot.pdf", "file", json!([]))?;
    sync(&a, &mut b)?;
    sync(&b, &mut a)?;
    let winner = fs::read(a.root.join("plot.pdf"))?;
    assert_eq!(winner, fs::read(b.root.join("plot.pdf"))?);
    let other = if winner == b"Left" {
        b"Right".as_slice()
    } else {
        b"Left".as_slice()
    };
    for w in [a, b] {
        assert_eq!(
            other,
            fs::read(
                w.home
                    .join("Recovered")
                    .join(format!("{}-plot.pdf", &digest(other)[..12]))
            )?
        );
    }
    Ok(())
}

#[test]
fn concurrent_same_name_additions_preserve_both_on_both_disks() -> Result<()> {
    let dirs = [tempdir()?, tempdir()?, tempdir()?, tempdir()?];
    let mut a = Workspace::open(dirs[0].path(), dirs[1].path())?;
    let mut b = Workspace::open(dirs[2].path(), dirs[3].path())?;
    for (w, word) in [(&mut a, "first writer"), (&mut b, "second writer")] {
        fs::write(w.root.join("main.tex"), word)?;
        w.reconcile()?;
    }
    sync(&a, &mut b)?;
    sync(&b, &mut a)?;
    assert_eq!(a.doc.entries()?, b.doc.entries()?);
    for w in [&mut a, &mut b] {
        let at = w.store.latest()?;
        w.reconcile()?;
        assert_eq!(
            w.store.latest()?,
            at,
            "moving a conflict must not generate edits"
        );
        let mut versions = vec![];
        for f in w.doc.entries()? {
            let bytes = fs::read_to_string(w.root.join(&f.path))?;
            assert_eq!(bytes, w.doc.text(&f.id)?);
            versions.push(bytes)
        }
        versions.sort();
        assert_eq!(versions, ["first writer", "second writer"]);
    }
    Ok(())
}

#[test]
fn directory_collides_with_a_file_and_tracked_parent_becomes_link() -> Result<()> {
    let dirs = [tempdir()?, tempdir()?, tempdir()?, tempdir()?, tempdir()?];
    let mut a = Workspace::open(dirs[0].path(), dirs[1].path())?;
    let mut b = Workspace::open(dirs[2].path(), dirs[3].path())?;
    let folder = b.root.join("caption.tex");
    fs::write(a.root.join("caption.tex"), "file")?;
    fs::create_dir(&folder)?;
    fs::write(folder.join("body.tex"), "in folder")?;
    a.reconcile()?;
    b.reconcile()?;
    sync(&a, &mut b)?;
    sync(&b, &mut a)?;
    assert_eq!(a.doc.entries()?, b.doc.entries()?);
    for w in [&mut a, &mut b] {
        assert_eq!(
            fs::read_to_string(w.root.join("caption.tex/body.tex"))?,
            "in folder"
        );
        assert_eq!(w.doc.entries()?.len(), 2);
    }
    let at = b.store.latest()?;
    fs::rename(&folder, b.root.join(".moved"))?;
    symlink(dirs[4].path(), &folder)?;
    assert!(b.reconcile().is_err());
    assert_eq!(b.store.latest()?, at);
    assert_eq!(b.doc.entries()?.len(), 2);
    Ok(())
}

#[test]
fn changing_ignore_does_not_break_other_edits_or_send_private_changes() -> Result<()> {
    let dir = tempdir()?;
    let db = tempdir()?;
    let root = dir.path();
    let mut w = Workspace::open(root, db.path())?;
    fs::write(root.join("private.tex"), "old")?;
    fs::write(root.join("paper.tex"), "draft")?;
    w.reconcile()?;
    fs::write(root.join(".cosetignore"), "private.tex\nsecrets/\n*.xyz\n")?;
    fs::write(root.join("private.tex"), "private changes")?;
    fs::write(root.join("paper.tex"), "updated")?;
    w.reconcile()?;
    assert!(w.ensure_shareable().is_err());
    decide(&mut w, "paper.tex", "file", json!([]))?;
    for f in w.doc.entries()? {
        let text = w.doc.text(&f.id)?;
        if f.path == "paper.tex" {
            assert_eq!(text, "updated")
        } else {
            assert_eq!(text, "old")
        }
    }
    assert_eq!(
        fs::read_to_string(root.join("private.tex"))?,
        "private changes"
    );
    Ok(())
}

#[test]
fn upgrade_with_two_queued_edits_external_save_and_peer_on_later_pages() -> Result<()> {
    let folders = [tempdir()?, tempdir()?, tempdir()?, tempdir()?];
    let (a, b) = (folders[0].path(), folders[1].path());
    let (db_a, db_b) = (folders[2].path(), folders[3].path());
    let path = a.join("main.tex");
    let mut body = String::new();
    for i in 0..1800 {
        body.push_str(&format!(
            "Line {i}: Let H be a subgroup of G. The class of x is given by $xH$. See Lemma {i}.\n"
        ));
    }
    let initial = format!("Introduction.\nNotation.\n{body}Proof.\n");
    fs::write(&path, &initial)?;
    fs::write(a.join("references.bib"), "@book{example, year={2026}}")?;
    let mut first = Workspace::open(a, db_a)?;
    let mut second = Workspace::open(b, db_b)?;
    first.reconcile()?;
    sync(&first, &mut second)?;
    let id = first
        .doc
        .entries()?
        .into_iter()
        .find(|f| f.path == "main.tex")
        .unwrap()
        .id;
    let mut editor = Replica::load(&first.doc.snapshot())?;
    let v = editor.version();
    editor.splice(&id, 0, 0, "I")?;
    let one = editor.delta(&v)?;
    let v = editor.version();
    editor.splice(&id, 1, 0, ". ")?;
    let two = editor.delta(&v)?;
    first.store.checkpoint(&mut first.doc)?;
    drop(first);
    // The disk change and both journal records predate the next launch.
    let edited = initial.replace("Notation.", "Notation and conventions (α, β).");
    fs::write(&path, &edited)?;
    let mut peer = Replica::load(&second.doc.snapshot())?;
    let v = peer.version();
    peer.splice(&id, peer.length(&id)? - 2, 0, " of the theorem")?;
    let later = peer.delta(&v)?;
    second.receive(CHANGE, &later, None)?;
    second.reconcile()?;
    let mut first = Workspace::open(a, db_a)?;
    // Remote first, then the out-of-order local journal and the external save.
    first.receive(CHANGE, &later, Some("server"))?;
    first.receive(CHANGE, &two, None)?;
    first.receive(CHANGE, &one, None)?;
    assert!(!first.doc.missing_dependencies());
    first.reconcile()?;
    assert_eq!(fs::read_to_string(&path)?, edited);
    assert_eq!(
        first.doc.text(&id)?,
        format!("I. {}", initial.replace("Proof.", "Proof of the theorem."))
    );
    decide(
        &mut first,
        "main.tex",
        "apply",
        json!([{"start":"I. Introduction.\nNotation".len(),
        "delete":0,"text":" and conventions (α, β)"}]),
    )?;
    let expected = format!("I. {}", edited.replace("Proof.", "Proof of the theorem."));
    assert!(fs::read_to_string(&path)? == expected);
    sync(&first, &mut second)?;
    assert!(fs::read_to_string(b.join("main.tex"))? == expected);
    assert_eq!(first.doc.version(), second.doc.version());
    let seq = first.store.latest()?;
    first.store.checkpoint(&mut first.doc)?;
    drop(first);
    let mut first = Workspace::open(a, db_a)?;
    assert!(!first.receive(CHANGE, &one, None)?);
    assert!(!first.receive(CHANGE, &two, None)?);
    first.reconcile()?;
    assert_eq!(first.store.latest()?, seq);
    assert!(first.doc.text(&id)? == expected);
    Ok(())
}

#[test]
fn matching_live_bytes_end_review_without_events_and_never_erase_a_later_edit() -> Result<()> {
    let dir = tempdir()?;
    let db = tempdir()?;
    let path = dir.path().join("proof.tex");
    fs::write(&path, "Old proof")?;
    let mut w = Workspace::open(dir.path(), db.path())?;
    w.reconcile()?;
    let id = w.doc.entries()?[0].id.clone();
    let initial = w.store.latest()?;
    fs::write(&path, "Outside")?;
    w.reconcile()?;
    assert_eq!(w.reviews()?.len(), 1);
    fs::write(&path, "Old proof")?;
    w.reconcile()?;
    assert!(w.reviews()?.is_empty());
    assert_eq!(w.store.latest()?, initial);
    fs::write(&path, "Outside")?;
    w.reconcile()?;
    let mut other = Replica::load(&w.doc.snapshot())?;
    let before = other.version();
    other.update(&id, "A new proof")?;
    w.receive(CHANGE, &other.delta(&before)?, Some("relay"))?;
    w.reconcile()?;
    fs::write(&path, "Old proof")?;
    w.reconcile()?;
    // Equal to the old disk projection is not equal to today's live paper.
    assert_eq!(w.reviews()?.len(), 1);
    assert_eq!(w.doc.text(&id)?, "A new proof");
    fs::write(&path, "Outside")?;
    w.reconcile()?;
    let before = other.version();
    other.update(&id, "Outside")?;
    w.receive(CHANGE, &other.delta(&before)?, Some("relay"))?;
    let after = w.store.latest()?;
    w.reconcile()?;
    assert!(w.reviews()?.is_empty());
    drop(w);
    let mut w = Workspace::open(dir.path(), db.path())?;
    w.reconcile()?;
    assert!(w.reviews()?.is_empty());
    assert_eq!(w.store.latest()?, after);
    assert_eq!(fs::read_to_string(path)?, "Outside");
    Ok(())
}

#[test]
fn external_review_is_private_durable_and_specific_to_the_affected_file() -> Result<()> {
    let dir = tempdir()?;
    let db = tempdir()?;
    let path = dir.path().join("proof.tex");
    let other = dir.path().join("intro.tex");
    let original = "First section.\nA lemma about the quotient group.\nIts next consequence follows immediately.\nLast section.\n";
    let incoming = original.replace("Its next", "Here is the complete proof.\nIts next");
    let outside = original
        .replace("First", "My first")
        .replace("Last", "My last");
    fs::write(&path, original)?;
    fs::write(&other, "Introduction.")?;
    let mut w = Workspace::open(dir.path(), db.path())?;
    w.reconcile()?;
    let mut peer = Replica::load(&w.doc.snapshot())?;
    let id = peer
        .entries()?
        .into_iter()
        .find(|f| f.path == "proof.tex")
        .unwrap()
        .id;
    let intro = peer
        .entries()?
        .into_iter()
        .find(|f| f.path == "intro.tex")
        .unwrap()
        .id;
    let base = peer.version();
    peer.update(&id, &incoming)?;
    w.receive(CHANGE, &peer.delta(&base)?, Some("relay"))?;
    w.reconcile()?;
    assert_eq!(fs::read_to_string(&path)?, incoming);

    // An ordinary outside save also needs a decision. A writer can
    // explicitly revert an edit made just after the coauthor's update.
    let mut local = Replica::load(&w.doc.snapshot())?;
    let base = local.version();
    local.update(&intro, "Better introduction.")?;
    w.receive(CHANGE, &local.delta(&base)?, None)?;
    w.reconcile()?;
    fs::write(&other, "Introduction.")?;
    w.reconcile()?;
    assert_eq!(w.doc.text(&intro)?, "Better introduction.");
    decide(&mut w, "intro.tex", "file", json!([]))?;
    assert_eq!(w.doc.text(&intro)?, "Introduction.");
    assert!(w.reviews()?.is_empty());

    let seq = w.store.latest()?;
    for _ in 0..3 {
        fs::write(&path, &outside)?;
        w.reconcile()?;
        assert_eq!(fs::read_to_string(&path)?, outside);
        assert_eq!(w.doc.text(&id)?, incoming);
        assert_eq!(w.reviews()?.len(), 1);
        assert_eq!(w.store.latest()?, seq);
    }
    let pending = w.reviews()?[0].clone();
    let token = pending["token"].as_str().unwrap();
    assert!(w
        .external_comparison(&json!({"id":intro,"review":token}))
        .is_err());
    let old = json!({"id":id,"review":token});
    assert_eq!(w.external_comparison(&old)?["externalText"], outside);
    drop(w);
    let mut w = Workspace::open(dir.path(), db.path())?;
    w.reconcile()?;
    assert_eq!(w.reviews()?[0], pending);
    assert_eq!(w.external_comparison(&old)?["live"], incoming);
    let refreshed = incoming
        .replace("First", "My first")
        .replace("Last", "My last");
    fs::write(&path, &refreshed)?;
    w.reconcile()?;
    assert!(w.external_comparison(&old).is_err());
    assert_eq!(w.doc.text(&id)?, incoming);
    assert_eq!(w.reviews()?.len(), 1);
    // Repeated autosave of an already held draft cannot sneak onto the wire.
    let latest = w.store.latest()?;
    fs::write(&path, &outside)?;
    w.reconcile()?;
    assert_eq!(w.store.latest()?, latest);
    assert_eq!(w.doc.text(&id)?, incoming);
    assert!(w.external_comparison(&old).is_err());
    decide(&mut w, "proof.tex", "keep", json!([]))?;
    assert_eq!(fs::read_to_string(&path)?, incoming);
    assert!(w.reviews()?.is_empty());
    assert_eq!(w.store.latest()?, latest);
    assert!(w.dismiss(&id, token).is_err());
    assert_eq!(
        fs::read_to_string(
            db.path()
                .join("Recovered")
                .join(format!("{}-proof.tex", &digest(outside.as_bytes())[..12]))
        )?,
        outside
    );
    Ok(())
}

#[test]
fn linked_worktree_pins_its_own_head_and_skips_partial_checkouts() -> Result<()> {
    let dir = tempdir()?;
    let db = tempdir()?;
    let repo = dir.path().canonicalize()?;
    let tree = repo.join("writing");
    let paper = tree.join("chapter");
    let meta = repo.join("archive/.git/worktrees/writing");
    fs::create_dir_all(&paper)?;
    fs::create_dir_all(&meta)?;
    fs::write(
        tree.join(".git"),
        "gitdir: ../archive/.git/worktrees/writing\n",
    )?;
    fs::write(
        meta.join("gitdir"),
        format!("{}/.git\n", coset_files::public_path(&tree)?),
    )?;
    fs::write(meta.join("HEAD"), "ref: refs/heads/draft\n")?;
    fs::write(repo.join("archive/.git/HEAD"), "ref: refs/heads/main\n")?;
    let file = paper.join("main.tex");
    fs::write(&file, "Shared proof")?;
    let mut w = Workspace::open(&paper, db.path())?;
    w.reconcile()?;
    let first = w.store.latest()?;
    let id = w.doc.entries()?.remove(0).id;
    fs::write(meta.join("index.lock"), "")?;
    fs::write(&file, "Files halfway through a checkout")?;
    assert!(w.reconcile().is_err());
    fs::write(meta.join("HEAD"), "ref: refs/heads/experiments\n")?;
    fs::remove_file(meta.join("index.lock"))?;
    assert!(w
        .reconcile()
        .unwrap_err()
        .to_string()
        .contains("Return to draft"));
    drop(w);
    let mut w = Workspace::open(&paper, db.path())?;
    assert!(w.reconcile().is_err());
    assert_eq!(w.doc.text(&id)?, "Shared proof");
    assert_eq!(w.store.latest()?, first);
    assert_eq!(
        fs::read_to_string(&file)?,
        "Files halfway through a checkout"
    );
    fs::write(
        meta.join("gitdir"),
        format!(
            "{}/.git\n",
            coset_files::public_path(&repo.join("archive"))?
        ),
    )?;
    assert!(w.check_branch().unwrap_err().to_string().contains("verify"));
    fs::remove_file(tree.join(".git"))?;
    assert!(w.reconcile().is_err());
    fs::write(
        tree.join(".git"),
        "gitdir: ../archive/.git/worktrees/writing\n",
    )?;
    fs::write(meta.join("gitdir"), "../../../../writing/.git\n")?;
    fs::write(meta.join("HEAD"), "ref: refs/heads/draft\n")?;
    fs::write(&file, "Shared proof")?;
    w.reconcile()?;
    assert_eq!(w.store.latest()?, first);
    Ok(())
}

#[test]
fn deletion_notice_cannot_remove_a_replacement_with_the_same_path() -> Result<()> {
    let root = tempdir()?;
    let db = tempdir()?;
    let file = root.path().join("chapter.tex");
    fs::write(&file, "Old proof")?;
    let mut w = Workspace::open(root.path(), db.path())?;
    w.reconcile()?;
    let mut other = Replica::load(&w.doc.snapshot())?;
    let old = other.entries()?[0].id.clone();
    let base = other.version();
    fs::remove_file(&file)?;
    w.reconcile()?;
    let row = &w.reviews()?[0];
    let mut request = json!({"id":old,"review":row["token"],"decision":"file","confirmedFile":old});
    let view = w.external_comparison(&request)?;
    request["version"] = view["version"].clone();

    other.remove(&old)?;
    let new_id = other.new_text("chapter.tex", "A different proof")?;
    w.receive(CHANGE, &other.delta(&base)?, None)?;
    w.reconcile()?;
    assert!(!file.exists());
    assert!(w.resolve_external(&request).is_err());
    let latest = w.external_comparison(&request)?;
    assert_eq!(latest["file"]["id"], new_id);
    assert_eq!(latest["live"], "A different proof");
    request["version"] = latest["version"].clone();
    assert!(w.resolve_external(&request).is_err());
    assert_eq!(w.doc.text(&new_id)?, "A different proof");
    request["confirmedFile"] = json!(new_id);
    request["decision"] = json!("keep");
    let seq = w.store.latest()?;
    assert!(w.resolve_external(&request)?.is_empty());
    w.reconcile()?;
    assert_eq!(fs::read_to_string(&file)?, "A different proof");
    assert_eq!(w.store.latest()?, seq);
    assert!(w.reviews()?.is_empty());
    Ok(())
}

#[test]
fn agreeing_deletions_clear_after_restart_without_public_changes() -> Result<()> {
    let root = tempdir()?;
    let db = tempdir()?;
    for name in ["chapter.tex", "notes.tex", "plot.pdf"] {
        fs::write(root.path().join(name), name)?;
    }
    let mut w = Workspace::open(root.path(), db.path())?;
    w.reconcile()?;
    let mut other = Replica::load(&w.doc.snapshot())?;
    let base = other.version();
    for file in other.entries()? {
        fs::remove_file(root.path().join(&file.path))?;
        other.remove(&file.id)?;
    }
    w.reconcile()?;
    assert_eq!(w.reviews()?.len(), 3);
    w.receive(CHANGE, &other.delta(&base)?, None)?;
    let count = w.store.latest()?;
    drop(w);
    let mut w = Workspace::open(root.path(), db.path())?;
    w.reconcile()?;
    assert!(w.reviews()?.is_empty());
    assert_eq!(w.store.latest()?, count);
    assert_eq!(fs::read_dir(root.path())?.count(), 0);
    drop(w);
    let mut w = Workspace::open(root.path(), db.path())?;
    w.reconcile()?;
    assert!(w.reviews()?.is_empty());
    assert_eq!(w.store.latest()?, count);
    fs::write(root.path().join("notes.tex"), "Private notes")?;
    w.reconcile()?;
    assert_eq!(w.reviews()?.len(), 1);
    assert_eq!(w.reviews()?[0]["original"], Value::Null);
    assert!(w.doc.entries()?.is_empty());
    Ok(())
}
