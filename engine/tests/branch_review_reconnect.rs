//! A branch passage can be proposed independently on two offline Macs.
use anyhow::Result;
use coset_core::{editor::handle, Replica};
use serde_json::{json, Value};

fn threads(doc: &mut Replica, id: &str) -> Result<Vec<Value>> {
    let v = handle(doc, &json!({"op":"suggestions", "id":id}))?;
    Ok(v["items"].as_array().unwrap().clone())
}

fn review(doc: &mut Replica, id: &str, question: &str, accept: bool) -> Result<()> {
    let rows = threads(doc, id)?;
    assert_eq!(rows.len(), 1);
    let row = &rows[0];
    handle(
        doc,
        &json!({
            "op":"replySuggestion", "id":id, "thread":row["id"], "version":row["version"],
            "round":row["round"], "comment":question, "time":3000
        }),
    )?;
    if accept {
        handle(
            doc,
            &json!({
                "op":"acceptSuggestion", "id":id, "thread":row["id"], "version":row["version"],
                "round":row["round"], "time":4000
            }),
        )?;
    }
    Ok(())
}

fn reconnect(
    shared: bool,
    accept: bool,
    original: &str,
    replacement: &str,
    shift: &str,
) -> Result<()> {
    let mut left = Replica::new();
    let prefix = "A lemma.\n\n";
    let id = left.new_text("proof.tex", &format!("{prefix}{original}.\n"))?;
    let fork = left.version();
    let mut child = left.fork();
    child.set_writer(Some("carla"))?;
    child.splice(
        &id,
        prefix.len(),
        original.encode_utf16().count(),
        replacement,
    )?;
    let mut right = left.fork();
    left.set_writer(Some("ada"))?;
    right.set_writer(Some("bruno"))?;
    if !shift.is_empty() {
        left.splice(&id, 0, 0, shift)?;
    }
    let edit = left.compare_passages(&mut child, &fork, "proof", &id)?;
    let delta = left.suggest_passage(&edit[0], false, 1000)?;
    if shared {
        right.receive(&delta)?;
    } else {
        // Both Macs downloaded the branch. Neither has received the other's proposal.
        let other = right.compare_passages(&mut child, &fork, "proof", &id)?;
        right.suggest_passage(&other[0], false, 2000)?;
        assert_eq!(
            threads(&mut right, &id)?[0]["proposal"]["note"]["author"],
            "bruno"
        );
    }
    assert_eq!(
        threads(&mut left, &id)?[0]["version"],
        threads(&mut right, &id)?[0]["version"]
    );
    review(&mut left, &id, "Why injective?", accept)?;
    review(&mut right, &id, "Why surjective?", accept)?;
    let body = if accept { replacement } else { original };
    let expected = format!("{shift}{prefix}{body}.\n");
    assert_eq!(left.text(&id)?, expected);
    assert_eq!(right.text(&id)?, format!("{prefix}{body}.\n"));

    // Reconnect, exchange both offline journals and verify after reopening.
    let a = left.delta(&fork)?;
    let b = right.delta(&fork)?;
    left.receive(&b)?;
    right.receive(&a)?;
    left.receive(&b)?;
    right.receive(&a)?;
    assert_eq!(left.version(), right.version());
    for peer in [&mut left, &mut right] {
        let mut saved = Replica::load(&peer.snapshot())?;
        assert_eq!(
            saved.text(&id)?,
            expected,
            "one logical change must apply once"
        );
        let rows = threads(&mut saved, &id)?;
        let mut replies = rows
            .iter()
            .flat_map(|row| row["replies"].as_array().unwrap())
            .map(|r| r["text"].as_str().unwrap())
            .collect::<Vec<_>>();
        replies.sort_unstable();
        assert_eq!(
            replies,
            ["Why injective?", "Why surjective?"],
            "both writers' questions must remain visible"
        );
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["proposal"]["note"]["author"], "ada");
        assert_eq!(rows[0]["proposal"]["note"]["time"], 1000);
        assert_eq!(rows[0]["diverged"], false);
        if accept {
            let mut authors = rows[0]["reviewers"]
                .as_array()
                .unwrap()
                .iter()
                .map(|r| r["author"].as_str().unwrap())
                .collect::<Vec<_>>();
            authors.sort_unstable();
            assert_eq!(authors, ["ada", "bruno"]);
        }
        assert_eq!(rows[0]["state"], if accept { "accepted" } else { "open" });
    }
    assert_eq!(child.text(&id)?, format!("{prefix}{replacement}.\n"));
    Ok(())
}

#[test]
fn shared_proposal_accepted_on_two_macs() -> Result<()> {
    reconnect(true, true, "Old text", "New proof", "")
}

#[test]
fn independent_proposals_accepted_offline_apply_once() -> Result<()> {
    for (old, new) in [
        ("Old text", "New proof"),
        ("", "New proof"),
        ("Old text", ""),
        ("🌿 proof", "🌱 proof"),
    ] {
        reconnect(false, true, old, new, "")?;
        reconnect(false, true, old, new, "An unrelated introduction.\n\n")?;
    }
    Ok(())
}

#[test]
fn independent_proposals_keep_both_discussions() -> Result<()> {
    reconnect(false, false, "Old text", "New proof", "")
}

#[test]
fn changes_to_the_same_word_need_review() -> Result<()> {
    let mut main = Replica::new();
    let prefix = "The group is ";
    let id = main.new_text("proof.tex", "The group is finite.")?;
    let fork = main.version();
    let mut child = main.fork();
    main.splice(&id, prefix.len(), 6, "abelian")?;
    child.splice(&id, prefix.len(), 0, "in")?;
    let edits = main.compare_passages(&mut child, &fork, "proof", &id)?;
    assert_eq!(edits.len(), 1);
    let p = &edits[0];
    assert!(p.conflict && p.blocked.is_none(), "{p:?}");
    assert!(main.suggest_passage(p, false, 1234).is_err());
    main.suggest_passage(p, true, 1234)?;
    review(&mut main, &id, "Use the child’s description.", true)?;
    assert_eq!(main.text(&id)?, "The group is infinite.");
    Ok(())
}

#[test]
fn independent_reviews_of_a_rewrite_survive_other_parent_edits() -> Result<()> {
    let mut left = Replica::new();
    let id = left.new_text("proof.tex", "The group is finite.")?;
    let fork = left.version();
    let mut child = left.fork();
    child.splice(&id, 13, 0, "in")?;
    left.splice(&id, 13, 6, "abelian")?;
    let mut right = left.fork();
    left.set_writer(Some("ada"))?;
    right.set_writer(Some("bruno"))?;
    left.splice(&id, 0, 0, "Introduction.\n\n")?;
    right.splice(&id, 21, 0, "\n\nExercise.")?;
    for (doc, question) in [(&mut left, "Why?"), (&mut right, "Example?")] {
        let edits = doc.compare_passages(&mut child, &fork, "proof", &id)?;
        assert!(edits[0].conflict && edits[0].blocked.is_none());
        doc.suggest_passage(&edits[0], true, 1000)?;
        review(doc, &id, question, true)?;
    }
    let a = left.delta(&fork)?;
    let b = right.delta(&fork)?;
    left.receive(&b)?;
    right.receive(&a)?;
    for doc in [&mut left, &mut right] {
        assert_eq!(
            doc.text(&id)?,
            "Introduction.\n\nThe group is infinite.\n\nExercise."
        );
        let rows = threads(doc, &id)?;
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["replies"].as_array().unwrap().len(), 2);
        assert_eq!(rows[0]["reviewers"].as_array().unwrap().len(), 2);
    }
    Ok(())
}

#[test]
fn word_edges_are_symmetric_but_paragraphs_stay_independent() -> Result<()> {
    for (pos, insertion) in [(0, "in"), (6, "ly"), (6, "_1")] {
        let mut main = Replica::new();
        let id = main.new_text("proof.tex", "finite.")?;
        let fork = main.version();
        let mut child = main.fork();
        main.splice(&id, pos, 0, insertion)?;
        child.splice(&id, 0, 6, "abelian")?;
        let edits = main.compare_passages(&mut child, &fork, "proof", &id)?;
        assert_eq!(edits.len(), 1);
        let p = &edits[0];
        assert!(p.conflict && p.blocked.is_none(), "{p:?}");
        assert!(main.suggest_passage(p, false, 1).is_err());
        main.suggest_passage(p, true, 2)?;
        review(&mut main, &id, "Choose the child.", true)?;
        assert_eq!(main.text(&id)?, "abelian.");
    }
    let mut main = Replica::new();
    let id = main.new_text("proof.tex", "Old text.")?;
    let fork = main.version();
    let mut child = main.fork();
    main.splice(&id, 0, 0, "On main.\n\n")?;
    child.splice(&id, 0, 8, "New proof")?;
    let edits = main.compare_passages(&mut child, &fork, "proof", &id)?;
    assert_eq!(edits.len(), 1);
    assert!(!edits[0].conflict);
    main.suggest_passage(&edits[0], false, 3)?;
    review(&mut main, &id, "Preserve the intro.", true)?;
    assert_eq!(main.text(&id)?, "On main.\n\nNew proof.");
    Ok(())
}

#[test]
fn a_deleted_word_inside_a_reviewed_replacement_stays_deleted() -> Result<()> {
    let mut main = Replica::new();
    let id = main.new_text("proof.tex", "A short old proof.\n")?;
    let fork = main.version();
    let mut child = main.fork();
    child.splice(&id, 0, 17, "Another argument")?;
    main.splice(&id, 2, 6, "")?;
    let edits = main.compare_passages(&mut child, &fork, "proof", &id)?;
    let p = &edits[0];
    assert!(p.conflict && p.blocked.is_none());
    main.suggest_passage(p, true, 1)?;
    let mut peer = Replica::load(&main.snapshot())?;
    review(&mut peer, &id, "Good.", true)?;
    assert_eq!(peer.text(&id)?, "Another argument.\n");
    Ok(())
}

#[test]
fn branch_submitter_can_revise_before_acceptance() -> Result<()> {
    let mut main = Replica::new();
    let id = main.new_text("proof.tex", "Old text.")?;
    let fork = main.version();
    let mut child = main.fork();
    child.set_writer(Some("carla"))?;
    child.splice(&id, 0, 8, "Short proof")?;
    main.set_writer(Some("ada"))?;
    let edits = main.compare_passages(&mut child, &fork, "proof", &id)?;
    main.suggest_passage(&edits[0], false, 1)?;
    let row = threads(&mut main, &id)?.remove(0);
    let edit = json!({"op":"track", "id":id, "edits":[{
        "thread":row["id"], "version":row["version"], "a":main.mark(&id,0)?,
        "b":main.mark(&id,8)?, "original":"Old text", "replacement":"Even shorter proof"
    }]});
    let mut peer = main.fork();
    peer.set_writer(Some("bruno"))?;
    assert!(handle(&mut peer, &edit).is_err());
    handle(&mut main, &edit)?;
    assert_eq!(main.text(&id)?, "Old text.");
    review(&mut main, &id, "Approve the edited proposal.", true)?;
    assert_eq!(main.text(&id)?, "Even shorter proof.");
    assert_eq!(child.text(&id)?, "Short proof.");
    Ok(())
}
