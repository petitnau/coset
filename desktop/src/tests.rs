use super::*;
use coset_core::encode;
use std::fs;
use tempfile::tempdir;

fn seed(home: &Path) -> Result<(Value, String)> {
    let mut doc = Replica::new();
    let id = doc.new_text("main.tex", "A😀e\u{301}\r\nB")?;
    let hello = json!({"type":"hello","version":1,"state":home,
        "status":{"sync":{"mode":"local"},"live":{"id":""}},"data":encode(&doc.snapshot())});
    Ok((hello, id))
}
fn load(hello: &Value) -> Result<(Session, Value)> {
    let mut s = Session::default();
    let reply = s.handle(&json!({"op":"open","hello":hello}))?;
    Ok((s, reply))
}
fn receipt(s: &mut Session, edit: &Value) -> Result<Value> {
    s.handle(&json!({"op":"ack","branchID":"","token":edit["token"]}))
}
fn add(s: &mut Session, id: &str, start: usize, text: &str) -> Result<Value> {
    s.handle(&json!({"op":"edit","id":id,"start":start,"before":"","text":text,"group":1}))
}

#[test]
fn crash_replays_in_order_and_ack_loss_cannot_duplicate_text() -> Result<()> {
    let home = tempdir()?;
    let (mut hello, id) = seed(home.path())?;
    let (mut s, _) = load(&hello)?;
    let first = add(&mut s, &id, 3, "μ")?;
    let second = add(&mut s, &id, 4, " Ω")?;
    let expected = s.doc.text(&id)?;
    // The first edit reached the agent but neither receipt made it back.
    let mut agent = Replica::load(&decode(field(&hello, "data")?)?)?;
    agent.receive(&decode(field(&first, "data")?)?)?;
    hello["data"] = json!(encode(&agent.snapshot()));
    drop(s);
    let (mut s, r) = load(&hello)?;
    assert_eq!(r["pending"][0]["token"], first["token"]);
    assert_eq!(r["pending"][1]["token"], second["token"]);
    assert_eq!(s.doc.text(&id)?, expected);
    assert!(s
        .handle(&json!({"op":"ack","branchID":"other","token":first["token"]}))
        .is_err());
    assert_eq!(load(&hello)?.1["pending"].as_array().unwrap().len(), 2);
    receipt(&mut s, &first)?;
    agent.receive(&decode(field(&second, "data")?)?)?;
    receipt(&mut s, &second)?;
    hello["data"] = json!(encode(&agent.snapshot()));
    let (s, r) = load(&hello)?;
    assert_eq!(r["pending"], json!([]));
    assert_eq!(s.doc.text(&id)?, "A😀μ Ωe\u{301}\r\nB");
    Ok(())
}

#[test]
fn undo_only_local_typing_after_an_incoming_change() -> Result<()> {
    let home = tempdir()?;
    let (hello, id) = seed(home.path())?;
    let (mut s, _) = load(&hello)?;
    add(&mut s, &id, 3, "α")?;
    add(&mut s, &id, 4, "β")?;
    let mut other = s.doc.fork();
    let remote = editor::handle(
        &mut other,
        &json!({"op":"edit","id":id,"start":0,"delete":0,"text":"Other "}),
    )?;
    s.handle(&json!({"op":"receive","data":remote["data"]}))?;
    s.handle(&json!({"op":"undo","id":id}))?;
    assert_eq!(s.doc.text(&id)?, "Other A😀e\u{301}\r\nB");
    s.handle(&json!({"op":"redo","id":id}))?;
    assert_eq!(s.doc.text(&id)?, "Other A😀αβe\u{301}\r\nB");
    Ok(())
}

#[test]
fn overlapping_incoming_text_prevents_a_destructive_undo() -> Result<()> {
    let home = tempdir()?;
    let (hello, id) = seed(home.path())?;
    let (mut s, _) = load(&hello)?;
    add(&mut s, &id, 0, "ours")?;
    let mut other = s.doc.fork();
    let remote = editor::handle(
        &mut other,
        &json!({"op":"edit","id":id,"start":2,"delete":0,"text":"theirs"}),
    )?;
    s.handle(&json!({"op":"receive","data":remote["data"]}))?;
    assert!(s.handle(&json!({"op":"undo","id":id})).is_err());
    assert!(s.doc.text(&id)?.starts_with("outheirsrs"));
    Ok(())
}

#[test]
fn reject_invalid_offsets_untrusted_pending_and_blocked_checkouts() -> Result<()> {
    let home = tempdir()?;
    let (mut hello, id) = seed(home.path())?;
    let (mut s, _) = load(&hello)?;
    assert!(add(&mut s, &id, 2, "bad split").is_err());
    assert!(s
        .handle(&json!({"op":"edit","id":id,"start":0,"before":"stale","text":"?"}))
        .is_err());
    hello["status"]["checkoutBlocked"] = json!(true);
    s.handle(&json!({"op":"status","status":hello["status"]}))?;
    assert!(add(&mut s, &id, 0, "bad checkout").is_err());
    fs::write(home.path().join("Outbox").join("unknown.pending"), "bm8")?;
    assert!(load(&hello).is_err());
    Ok(())
}

#[test]
fn separate_branch_directories_and_failed_write_never_acknowledge() -> Result<()> {
    let home = tempdir()?;
    let (mut hello, id) = seed(home.path())?;
    let (mut s, _) = load(&hello)?;
    add(&mut s, &id, 0, "local")?;
    hello["state"] = json!(home.path().join("Drafts/other"));
    hello["status"]["live"]["id"] = json!("other");
    let (mut other, reply) = load(&hello)?;
    assert_eq!(reply["pending"], json!([]));
    assert!(!other.doc.text(&id)?.contains("local"));
    fs::remove_dir(home.path().join("Drafts/other/Outbox"))?;
    assert!(add(&mut other, &id, 0, "x").is_err());
    assert!(add(&mut other, &id, 0, "y").is_err());
    assert!(s.doc.text(&id)?.starts_with("local"));
    Ok(())
}

#[test]
fn shared_reviewer_can_only_propose_and_comment_even_after_replay() -> Result<()> {
    let home = tempdir()?;
    let (mut hello, id) = seed(home.path())?;
    hello["status"]["sync"] = json!({"mode":"project","username":"alice","reviewer":true});
    let (mut s, _) = load(&hello)?;
    assert!(add(&mut s, &id, 0, "oops").is_err());
    let a = s.doc.mark(&id, 0)?;
    let b = s.doc.mark(&id, 1)?;
    let delta = s.handle(
        &json!({"op":"apply","command":{"op":"propose","id":id,"original":"A","replacement":"B",
                "a":a,"b":b,"comment":"Rename?","time":1234}}),
    )?;
    let (mut fresh, pending) = load(&hello)?;
    assert_eq!(pending["pending"][0]["token"], delta["token"]);
    let row = fresh.handle(&json!({"op":"listSuggestions","files":[id],"ranges":true}))?["items"]
        [0]
    .clone();
    assert_eq!(row["start"], 0);
    assert_eq!(row["end"], 1);
    assert_eq!(row["proposal"]["note"]["author"], "alice");
    let accept = json!({"op":"apply","command":{"op":"acceptSuggestion","id":id,
                "thread":row["id"],"round":row["round"],"version":row["version"],"time":2345}});
    assert!(fresh.handle(&accept).is_err());
    assert!(fresh.doc.text(&id)?.starts_with("A"));
    let mut status = hello["status"].clone();
    status["sync"] = json!({"mode":"project","username":"bruno","reviewer":false});
    fresh.handle(&json!({"op":"status","status":status}))?;
    assert_eq!(fresh.doc.writer(), Some("bruno"));
    let accepted = fresh.handle(&accept)?;
    assert!(fresh.doc.text(&id)?.starts_with("B"));
    receipt(&mut fresh, &accepted)?;
    Ok(())
}

#[test]
fn track_preserves_accepted_text_across_grouped_undo_and_redo() -> Result<()> {
    let home = tempdir()?;
    let (mut hello, id) = seed(home.path())?;
    hello["status"]["sync"] = json!({"mode":"project","username":"alice","reviewer":true});
    let (mut s, _) = load(&hello)?;
    let a = s.doc.mark(&id, 0)?;
    let b = s.doc.mark(&id, 1)?;
    let mut edit = json!({"original":"A","replacement":"B","a":a,"b":b});
    let list = json!({"op":"listSuggestions","files":[id],"ranges":true});
    for (group, text) in [(1, "B"), (1, "BC"), (2, "BC!")] {
        edit["replacement"] = json!(text);
        s.handle(&json!({"op":"apply","command":{"op":"track","group":group,"id":id,"edits":[edit],"time":23}}))?;
        let row = &s.handle(&list)?["items"][0];
        edit["thread"] = row["id"].clone();
        edit["version"] = row["version"].clone();
        assert_eq!(row["start"], 0);
        assert_eq!(row["end"], 1);
    }
    for (op, expected) in [
        ("undo", "BC"),
        ("undo", ""),
        ("redo", "BC"),
        ("redo", "BC!"),
    ] {
        s.handle(&json!({"op":op,"id":id}))?;
        let rows = s.handle(&list)?;
        if expected.is_empty() {
            assert_eq!(rows["items"], json!([]));
        } else {
            assert_eq!(rows["items"][0]["proposal"]["replacement"], expected);
        }
        assert!(s.doc.text(&id)?.starts_with("A😀"));
    }
    Ok(())
}

#[test]
fn paired_replacement_keeps_concurrent_body_through_undo() -> Result<()> {
    let dir = tempdir()?;
    let (hello, id) = seed(dir.path())?;
    let (mut s, _) = load(&hello)?;
    let input = json!({"op":"apply","command":{"op":"batchEdit","id":id,
        "edits":[{"start":0,"delete":1,"before":"A","text":"begin"},{"start":7,"delete":1,"before":"B","text":"end"}]}});
    let mut other = s.doc.fork();
    s.handle(&input)?;
    let remote = editor::handle(
        &mut other,
        &json!({"op":"edit","id":id,"start":3,"delete":0,"text":"peer"}),
    )?;
    s.handle(&json!({"op":"receive","data":remote["data"]}))?;
    assert_eq!(s.doc.text(&id)?, "begin😀peere\u{301}\r\nend");
    s.handle(&json!({"op":"undo","id":id}))?;
    assert_eq!(s.doc.text(&id)?, "A😀peere\u{301}\r\nB");
    s.handle(&json!({"op":"redo","id":id}))?;
    assert_eq!(s.doc.text(&id)?, "begin😀peere\u{301}\r\nend");
    Ok(())
}

#[test]
fn command_undo_preserves_between_and_refuses_within() -> Result<()> {
    for inside in [false, true] {
        let home = tempdir()?;
        let (hello, id) = seed(home.path())?;
        let (mut s, _) = load(&hello)?;
        s.handle(&json!({"op":"beginCommand","id":id}))?;
        add(&mut s, &id, 0, "XYZ")?;
        s.handle(&json!({"op":"edit","id":id,"start":1,"before":"Y","text":"xy"}))?;
        add(&mut s, &id, 7, "more")?;
        s.handle(&json!({"op":"endCommand","id":id}))?;
        assert_eq!(s.histories[&id].undo.len(), 1);
        let mut other = s.doc.fork();
        let remote = editor::handle(
            &mut other,
            &json!({"op":"edit","id":id,"start":if inside{8}else{5},"delete":0,"text":"peer"}),
        )?;
        s.handle(&json!({"op":"receive","data":remote["data"]}))?;
        let edited = s.doc.text(&id)?;
        let result = s.handle(&json!({"op":"undo","id":id}));
        if inside {
            assert!(result.is_err());
            assert_eq!(s.doc.text(&id)?, edited);
        } else {
            result?;
            assert_eq!(s.doc.text(&id)?, "Apeer😀e\u{301}\r\nB");
            s.handle(&json!({"op":"redo","id":id}))?;
            assert_eq!(s.doc.text(&id)?, edited);
        }
    }
    Ok(())
}

#[test]
fn structural_edits_obey_exclusions_and_preserve_file_kind() -> Result<()> {
    let dir = tempdir()?;
    let (mut hello, main) = seed(dir.path())?;
    hello["status"]["rules"] = json!("private/");
    let (mut s, _) = load(&hello)?;
    for invalid in [
        json!({"op":"create","path":"private/notes.tex"}),
        json!({"op":"create","path":"figure.png"}),
        json!({"op":"create","path":"text.tex","text":"a\0b"}),
        json!({"op":"rename","id":main,"path":"../paper.tex"}),
        json!({"op":"rename","id":main,"path":"paper.pdf"}),
        json!({"op":"rename","id":main,"path":"private/paper.tex"}),
    ] {
        assert!(s.handle(&json!({"op":"apply","command":invalid})).is_err());
    }
    assert_eq!(s.journal.as_ref().unwrap().count(), 0);
    assert_eq!(s.doc.entries()?.len(), 1);
    assert_eq!(s.doc.entries()?[0].path, "main.tex");
    let edit = s.handle(
        &json!({"op":"apply","command":{"op":"rename","id":main,"path":"chapters/a.tex"}}),
    )?;
    assert_eq!(s.doc.entries()?[0].path, "chapters/a.tex");
    receipt(&mut s, &edit)?;
    Ok(())
}

#[test]
fn paired_suggestions_undo_redo_and_refuse_to_remove_a_discussion() -> Result<()> {
    let dir = tempdir()?;
    let (mut hello, main) = seed(dir.path())?;
    let mut doc = Replica::load(&decode(field(&hello, "data")?)?)?;
    let part = doc.new_text("part.tex", "Take C.")?;
    hello["data"] = json!(encode(&doc.snapshot()));
    hello["status"]["sync"] = json!({"mode":"project","username":"alice","reviewer":true});
    let (mut s, _) = load(&hello)?;
    let mut command = json!({"op":"trackFiles","id":main,"time":560,"files":[
        {"id":main,"edits":[{"a":s.doc.mark(&main,0)?,"b":s.doc.mark(&main,1)?,"original":"A","replacement":"X"}]},
        {"id":part,"edits":[{"a":s.doc.mark(&part,5)?,"b":s.doc.mark(&part,6)?,"original":"D","replacement":"Y"}]}]});
    let list = json!({"op":"listSuggestions","files":[main,part]});
    assert!(s.handle(&json!({"op":"apply","command":command})).is_err());
    assert_eq!(s.handle(&list)?["items"], json!([]));
    command["files"][1]["edits"][0]["original"] = json!("C");
    let edit = s.handle(&json!({"op":"apply","command":command}))?;
    assert_eq!(s.journal.as_ref().unwrap().count(), 1);
    let initial = s.handle(&list)?;
    assert_eq!(initial["items"].as_array().unwrap().len(), 2);
    for row in initial["items"].as_array().unwrap() {
        assert_eq!(row["proposal"]["note"]["author"], "alice");
        assert_eq!(row["proposal"]["note"]["time"], 560);
    }
    receipt(&mut s, &edit)?;
    let undo = s.handle(&json!({"op":"undo","id":main,"time":580}))?;
    assert_eq!(s.handle(&list)?["items"], json!([]));
    receipt(&mut s, &undo)?;
    let redo = s.handle(&json!({"op":"redo","id":main,"time":600}))?;
    assert_eq!(redo["threads"], edit["threads"]);
    let active = s.handle(&list)?;
    let row = active["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["id"] == edit["threads"][1])
        .unwrap();
    s.handle(&json!({"op":"apply","command":{"op":"replySuggestion","id":part,
        "thread":row["id"],"version":row["version"],"round":row["round"],"comment":"Please keep this comment.","time":630}}))?;
    let prior = s.handle(&list)?;
    assert!(s
        .handle(&json!({"op":"undo","id":main,"time":655}))
        .is_err());
    assert_eq!(s.handle(&list)?, prior);
    assert_eq!(s.doc.text(&part)?, "Take C.");
    assert!(s.doc.text(&main)?.starts_with("A😀"));
    Ok(())
}

#[test]
fn the_two_editors_share_one_branch_scoped_queue() -> Result<()> {
    let dir = tempdir()?;
    let (hello, id) = seed(dir.path())?;
    let (mut window, _) = load(&hello)?;
    let first = add(&mut window, &id, 1, " one")?;
    let second = add(&mut window, &id, 5, " two")?;
    let expected = window.doc.text(&id)?;
    drop(window);

    let mut queue = Journal::open(dir.path(), "")?;
    let edits = queue.pending()?;
    assert_eq!(edits[0]["token"], first["token"]);
    assert_eq!(edits[1]["token"], second["token"]);
    assert!(queue.acknowledge("proof", field(&first, "token")?).is_err());
    assert!(queue.remember("proof", &first).is_err());
    assert_eq!(queue.pending()?.len(), 2);
    let mut agent = Replica::load(&decode(field(&hello, "data")?)?)?;
    agent.receive(&decode(field(&first, "data")?)?)?;
    queue.acknowledge("", field(&first, "token")?)?;
    queue.acknowledge("", field(&first, "token")?)?;
    assert_eq!(queue.pending()?.len(), 1);
    let mut updated = hello;
    updated["data"] = json!(encode(&agent.snapshot()));
    let (mut reopened, replay) = load(&updated)?;
    assert_eq!(replay["pending"][0]["token"], second["token"]);
    assert_eq!(reopened.doc.text(&id)?, expected);
    receipt(&mut reopened, &second)?;
    assert!(queue.pending()?.is_empty());
    Ok(())
}

#[test]
fn either_cursor_style_rejects_an_overlapping_undo() -> Result<()> {
    let mut doc = Replica::new();
    let id = doc.new_text("a.tex", "A😀e\u{301}")?;
    let start = doc.mark(&id, 1)?;
    let end = doc.mark(&id, 3)?;
    let commands = json!({"op":"undoRanges", "parts":[
        {"id":id,"a":start,"expected":"😀"},
        {"id":id,"a":start,"b":end,"expected":"😀"}]});
    let result = editor::handle(&mut doc, &commands)?;
    assert_eq!(
        result["ranges"],
        json!([{"start":1,"length":2},{"start":1,"length":2}])
    );
    editor::handle(
        &mut doc,
        &json!({"op":"edit","id":id,"start":0,"delete":0,"text":"New "}),
    )?;
    assert_eq!(
        editor::handle(&mut doc, &commands)?["ranges"][0]["start"],
        5
    );
    editor::handle(
        &mut doc,
        &json!({"op":"edit","id":id,"start":5,"delete":2,"text":"B"}),
    )?;
    assert!(editor::handle(&mut doc, &commands).is_err());
    assert!(editor::undo_range(
        &doc,
        &id,
        &doc.text(&id)?.encode_utf16().collect::<Vec<_>>(),
        &start,
        Some(&end),
        "😀"
    )
    .is_err());
    assert_eq!(doc.text(&id)?, "New ABe\u{301}");
    Ok(())
}

#[test]
fn reconnect_preserves_undo_but_never_carries_it_to_a_different_draft() -> Result<()> {
    let dir = tempdir()?;
    let (mut hello, id) = seed(dir.path())?;
    let (mut session, _) = load(&hello)?;
    add(&mut session, &id, 0, "X")?;
    session.handle(&json!({"op":"open","hello":hello}))?;
    add(&mut session, &id, 1, "Y")?;
    session.handle(&json!({"op":"undo","id":id}))?;
    assert_eq!(session.doc.text(&id)?, "XA😀e\u{301}\r\nB");
    session.handle(&json!({"op":"undo","id":id}))?;
    assert_eq!(session.doc.text(&id)?, "A😀e\u{301}\r\nB");
    hello["state"] = json!(dir.path().join("Drafts/other"));
    hello["status"]["live"]["id"] = json!("proof");
    session.handle(&json!({"op":"open","hello":hello}))?;
    assert!(session.handle(&json!({"op":"redo","id":id})).is_err());
    Ok(())
}
