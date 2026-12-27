#!/usr/bin/env python3
"""The public folder must never authorize its own publication."""
import sqlite3

import replicas as r
from history import connect, edit, isolated, merged, utf16
from checkout import git


def pending(client):
    return [s for s in client.request("flush")["reviews"] if s.get("external")]


def compare(client, row):
    return client.request("compareExternal", id=row["id"], review=row["token"])


def reply(client, view, decision="file", edits=None):
    value = client.request("resolveExternal", id=view["id"], review=view["token"],
                           version=view["version"], decision=decision, edits=edits or [])
    assert not value["warning"], value["warning"]


def approve(client, name, decision="file"):
    items = pending(client)
    item, = [s for s in items if s["path"] == name]
    reply(client, compare(client, item), decision)


def shared(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    a_path, b_path = [tmp / key for key in "ab"]
    a_path.mkdir()
    b_path.mkdir()
    db = tmp / "relay.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    a = connect(a_path, access["a"])
    b = connect(b_path, access["b"])
    original = "The field is quiet."
    merged([a, b], original)
    key = a.request("files")["files"][0]["id"]
    source = a_path / "main.tex"
    proof = "\nA coauthor's proof.\n"
    edit(b, key, utf16(original), proof)
    merged([a, b], original + proof)
    stamp = a.request("status")["seq"]
    source.write_text("New intro")
    first = compare(a, pending(a)[0])
    source.write_text("A 🌲 grows.")
    second = compare(a, pending(a)[0])
    assert second["token"] != first["token"]
    assert second["live"] == original + proof and second["externalText"] == "A 🌲 grows."
    assert a.request("status")["seq"] == stamp
    r.denied(a, "resolveExternal", id=key, review=first["token"], version=first["version"], decision="file")
    assert r.public_file(b_path) == original + proof
    a.close()
    a = connect(a_path)
    assert pending(a)[0]["token"] == second["token"]
    assert source.read_text() == "A 🌲 grows."
    edit(b, key, 0, "Opening.\n")
    r.wait_for(lambda: a.request("text", id=key)["text"].startswith("Opening."), msg="live edits during review")
    assert source.read_text() == "A 🌲 grows."
    r.denied(a, "resolveExternal", id=key, review=second["token"], version=second["version"], decision="file")
    reply(a, second, "apply", [dict(start=0, delete=utf16(original), text="A 🌲 grows.")])
    expected = "Opening.\nA 🌲 grows." + proof
    merged([a, b], expected)
    assert not pending(a)
    print("ok  Consecutive saves, stale approval, restart and late coauthor text outside the selection", flush=True)

    source.write_text(expected.replace("grows", "grew"))
    view = compare(a, pending(a)[0])
    change = dict(start=utf16("Opening.\nA 🌲 "), delete=5, text="grew")
    edit(b, key, change["start"] + 1, "X")
    r.wait_for(lambda: "gXrows" in a.request("text", id=key)["text"])
    r.denied(a, "resolveExternal", id=key, review=view["token"], version=view["version"],
             decision="apply", edits=[change])
    reply(a, view, "keep")
    expected = expected.replace("grows", "gXrows")
    merged([a, b], expected)
    assert any(p.read_text() == view["externalText"] for p in (a_path.parent / "private").glob("Projects/*/Recovered/*"))
    source.write_text(expected.replace("gXrows", "grew"))
    view = compare(a, pending(a)[0])
    reply(a, view, "suggest", [dict(change, delete=6)])
    merged([a, b], expected)
    r.wait_for(lambda: b.request("timeline", expanded=True)["versions"][0]["kind"] == "suggest",
               msg="a real pending suggestion")
    print("ok  Overlapping passages stop, keep-live recovery and normal suggestions without changing the source", flush=True)

    stamp = a.request("status")["seq"]
    chapter, asset = a_path / "other.tex", a_path / "plot.pdf"
    chapter.write_text("Local notes")
    asset.write_bytes(b"PRIVATE PLOT")
    assert len(pending(a)) == 2
    assert a.request("status")["seq"] == stamp
    assert not (b_path / "plot.pdf").exists() and not (b_path / "other.tex").exists()
    r.denied(a, "createBranch", name="unsafe")
    approve(a, "plot.pdf")
    approve(a, "other.tex")
    r.wait_for(lambda: (b_path / "plot.pdf").read_bytes() == asset.read_bytes()
               and (b_path / "other.tex").read_text() == "Local notes")
    asset.write_bytes(b"UNSEEN FIGURE")
    chapter.rename(a_path / "renamed.tex")
    assert len(pending(a)) == 2
    assert (b_path / "other.tex").exists() and (b_path / "plot.pdf").read_bytes() == b"PRIVATE PLOT"
    approve(a, "plot.pdf", "keep")
    approve(a, "renamed.tex")
    r.wait_for(lambda: (b_path / "renamed.tex").read_text() == "Local notes")
    assert asset.read_bytes() == b"PRIVATE PLOT"
    asset.unlink()
    assert pending(a)[0]["deleted"] and asset.exists() is False
    approve(a, "plot.pdf", "keep")
    assert asset.read_bytes() == b"PRIVATE PLOT"
    asset.unlink()
    approve(a, "plot.pdf")
    r.wait_for(lambda: not (b_path / "plot.pdf").exists())
    assert not pending(a)
    print("ok  Private additions, figures, renames and deletions. Only reviewed bytes enter the journal.", flush=True)

    # Reaching the same state on both sides is a local bookkeeping event.
    # An unreviewed save in another file must remain private throughout.
    same, held = a_path / "chapter.tex", a_path / "private.tex"
    same.write_text("A chapter")
    held.write_text("A private note")
    assert len(pending(a)) == 2
    chapter_id = b.request("create", path=same.name, text="A chapter", seq=b.request("files")["seq"])["id"]
    r.wait_for(lambda: [item["path"] for item in pending(a)] == [held.name], msg="matching additions")
    # The author can publish before their next filesystem write. The
    # matching live addition on A alone does not mean B has written it.
    r.wait_for(lambda: (b_path / same.name).read_text() == "A chapter",
               msg="matching chapter on the author's disk")
    assert not (b_path / held.name).exists()
    same.unlink()
    view = compare(a, next(item for item in pending(a) if item["path"] == same.name))
    assert view["file"]["id"] == chapter_id and view["deleted"]
    before = a.request("status")["seq"]
    b.request("delete", id=chapter_id, seq=b.request("files")["seq"])
    r.wait_for(lambda: not any(item["path"] == same.name for item in pending(a)), msg="matching deletions")
    assert a.request("status")["seq"] == before + 1 and not same.exists()
    assert held.read_text() == "A private note" and not (b_path / held.name).exists()
    a.close()
    a = connect(a_path)
    assert [item["path"] for item in pending(a)] == [held.name]
    b.request("create", path=same.name, text="A new paper", seq=b.request("files")["seq"])
    r.wait_for(lambda: same.read_text() == "A new paper")
    r.denied(a, "resolveExternal", id=view["id"], review=view["token"], version=view["version"],
             confirmedFile=chapter_id, decision="file")
    assert same.read_text() == "A new paper"
    approve(a, held.name, "keep")
    assert not held.exists() and not pending(a)
    print("ok  Identical additions and deletions retire only private notices, including after a restart", flush=True)

    # A pending deletion followed by a live rename still needs a decision.
    same.unlink()
    view = compare(a, pending(a)[0])
    new_id = view["file"]["id"]
    b.request("rename", id=new_id, path="moved.tex", seq=b.request("files")["seq"])
    r.wait_for(lambda: any(f["path"] == "moved.tex" for f in a.request("files")["files"]))
    r.denied(a, "resolveExternal", id=view["id"], review=view["token"], version=view["version"],
             confirmedFile=new_id, decision="file")
    moved = compare(a, pending(a)[0])
    assert moved["file"]["path"] == "moved.tex" and moved["live"] == "A new paper"
    r.denied(a, "resolveExternal", id=moved["id"], review=moved["token"], version=moved["version"],
             decision="file")
    reply(a, moved, "keep")
    same = a_path / "moved.tex"
    assert same.read_text() == "A new paper"
    same.unlink()
    view = compare(a, pending(a)[0])
    edit(b, new_id, 0, "Fresh text. ")
    r.wait_for(lambda: a.request("text", id=new_id)["text"].startswith("Fresh text. "))
    r.denied(a, "resolveExternal", id=view["id"], review=view["token"], version=view["version"],
             confirmedFile=new_id, decision="file")
    checked = compare(a, pending(a)[0])
    assert checked["live"] == "Fresh text. A new paper"
    reply(a, checked)
    r.wait_for(lambda: not (b_path / same.name).exists())
    assert not pending(a) and not same.exists()
    print("ok  A real deletion checks the exact reviewed file, including live renames and newer text", flush=True)

    git(a_path, "init", "-b", "trunk")
    git(a_path, "add", ".")
    git(a_path, "commit", "-m", "Live")
    a.request("flush")
    edit(b, key, 0, "Late text\n")
    merged([a, b], "Late text\n" + expected)
    git(a_path, "reset", "--hard", "HEAD")
    assert pending(a)[0]["path"] == "main.tex"
    assert b.request("text", id=key)["text"] == "Late text\n" + expected
    approve(a, "main.tex", "keep")
    merged([a, b], "Late text\n" + expected)
    print("ok  A reset without a HEAD change cannot roll back a shared paper", flush=True)


if __name__ == "__main__":
    isolated(shared)
