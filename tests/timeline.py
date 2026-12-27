#!/usr/bin/env python3
"""The same shared history on Macs with different journals and after an upgrade."""
import base64
from contextlib import closing
import os
from pathlib import Path
import sqlite3
import subprocess
import zipfile

from history import connect, edit, isolated, merged, utf16
import replicas as r


def rows(client, **options):
    page = client.request("timeline", **options)
    result = page["versions"]
    while page["more"]:
        page = client.request("timeline", **options, before=result[-1]["first"], generation=page["generation"])
        result.extend(page["versions"])
    assert len({item["seq"] for item in result}) == len(result)
    return result


def text(client, version, key):
    return client.request("versionFile", version=version, id=key)["text"]


def current(client):
    return {f["path"]: f for f in client.request("files")["files"]}


def restore(client, key, version):
    state = client.request("files")
    target = next((f for f in state["files"] if f["id"] == key), None)
    client.request("restoreFile", seq=state["seq"], id=key, version=version,
                   stamp=target["revision"] if target else "")
    client.request("flush")


def paper_archives(tmp):
    """Export a saved version while a different disk save is awaiting review."""
    r.ENV["COSET_HOME"] = str(tmp / "private")
    root = tmp / "manuscript"
    (root / "figures").mkdir(parents=True)
    (root / "helpers").mkdir()
    initial = b"% Do not strip this comment.\r\nA paper\r\n"
    outside = b"% A pending external editor save\r\n"
    unread = b"\x00\x80\x00\xff"
    recipe = b"#!/bin/sh\nexit 1\n"
    (root / "paper.tex").write_bytes(initial)
    (root / "figures/spare.png").write_bytes(unread)
    (root / "helpers/rebuild.sh").write_bytes(recipe)
    (root / "helpers/rebuild.sh").chmod(0o700)
    (root / ".cosetignore").write_text("private.tex\n")
    (root / "private.tex").write_text("private")
    c = r.Client(root)
    key = current(c)["paper.tex"]["id"]
    before = rows(c)[0]["version"]
    edit(c, key, 0, "Live. ")
    c.request("flush")
    (root / "paper.tex").write_bytes(outside)
    held = c.request("flush")
    assert len(held["reviews"]) == 1
    r.denied(c, "stagePaper", version=before, extras=["helpers/rebuild.sh"])
    r.denied(c, "stagePaper", extras=["private.tex"])
    for label, params, content in [
            ("Earlier", dict(version=before), initial),
            ("Current", dict(extras=["helpers/rebuild.sh"]), b"Live. " + initial)]:
        snapshot = Path(c.request("stagePaper", **params)["folder"])
        package, copy = tmp / (label + ".zip"), tmp / label
        subprocess.run([r.EXE, "pack-paper", snapshot, package], check=True, env=r.ENV)
        expected = {"paper.tex": content, "figures/spare.png": unread}
        if label == "Current":
            expected["helpers/rebuild.sh"] = recipe
        with zipfile.ZipFile(package) as archive:
            assert {file: archive.read(file) for file in archive.namelist()} == expected
        subprocess.run([r.EXE, "import-paper", package, copy], check=True, env=r.ENV)
        assert {file: (copy/file).read_bytes() for file in expected} == expected
        if label == "Current":
            assert os.access(copy / "helpers/rebuild.sh", os.X_OK)
    assert (root / "paper.tex").read_bytes() == outside
    assert c.request("flush")["reviews"] == held["reviews"]
    print("ok  Current and earlier ZIPs preserve bytes, unused figures, local scripts and private outside saves", flush=True)


def local(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    paper = tmp / "manuscript"
    paper.mkdir()
    (paper / "main.tex").write_text("The first draft.\n")
    (paper / "secret.tex").write_text("Now excluded.")
    (paper / "figure.pdf").write_bytes(b"first")
    c = r.Client(paper)
    assert c.request("timeline")["shared"] is False
    key = current(c)["main.tex"]["id"]
    secret = current(c)["secret.tex"]["id"]
    fig = current(c)["figure.pdf"]["id"]
    v = rows(c)[0]["version"]
    for title in [" ", "bad\nname", "a" * 81]:
        r.denied(c, "nameVersion", version=v, name=title)
    r.denied(c, "nameVersion", version=["00"*32], name="Absent")
    c.request("nameVersion", version=v, name="First ∑")
    assert len(c.request("history", id=key)["revisions"]) == 1
    assert rows(c, named=True)[0]["name"] == "First ∑"
    (paper / ".cosetignore").write_text("secret.tex\n")
    c.request("flush")
    r.denied(c, "versionFile", id=secret, version=v)
    r.denied(c, "versionFiles", version=["00"*32])
    r.denied(c, "restoreFile", id=secret, version=v, stamp="", seq=c.request("files")["seq"])
    r.denied(c, "timeline", generation="wrong")
    assert "secret.tex" not in str(rows(c))
    for _ in range(125):
        c.request("edit", id=key, seq=c.request("files")["seq"], start=0, delete=0, text="x")
    c.request("flush")
    assert len(rows(c, expanded=True)) == 127
    assert len(rows(c)) < 10
    assert sum(i["count"] for i in rows(c)) == 127
    initial = c.request("text", id=key)
    c.request("rename", id=key, seq=initial["seq"], path="chapter.tex")
    c.request("flush")
    assert rows(c)[0]["kind"] == "rename" and rows(c)[0]["count"] == 1
    r.denied(c, "restoreFile", seq=initial["seq"], stamp=initial["stamp"], id=key, version=v)
    restore(c, key, v)
    assert (paper / "chapter.tex").read_text() == "The first draft.\n"
    assert not (paper / "main.tex").exists()
    assert rows(c)[0]["kind"] == "restore"
    marker = dict(version=v, generation="local")
    overview = c.request("reviewPoint", **marker)
    assert len(overview["files"]) == 1
    change = overview["files"][0]
    assert (change["before"]["path"], change["after"]["path"], change["content"]) == (
        "main.tex", "chapter.tex", False)
    r.denied(c, "reviewPoint", generation="prior", version=v)
    r.denied(c, "reviewPoint", version=v)
    r.denied(c, "reviewPoint", generation="local", version=["00"*32])
    frozen = dict(version=overview["version"], generation=overview["generation"])
    seq = c.request("files")["seq"]
    c.request("edit", id=key, seq=seq, start=0, delete=0, text="aa")
    c.request("edit", id=key, seq=c.request("files")["seq"], start=0, delete=2, text="")
    assert c.request("reviewPoint", **frozen)["files"] == []
    assert c.request("files")["seq"] == seq + 2
    print("ok  Reviewed versions follow renames and cancel out transient typing without changing history")
    (paper / "figure.pdf").write_bytes(b"second")
    r.import_reviewed(c, "figure.pdf")
    old_hash = c.request("versionFile", id=fig, version=v)["file"]["blob"]
    latest_hash = current(c)["figure.pdf"]["blob"]
    assert base64.urlsafe_b64decode(c.request("versionAsset", version=v, id=fig, hash=old_hash)["data"] + "==") == b"first"
    assert base64.urlsafe_b64decode(c.request("versionAsset", id=fig, hash=latest_hash)["data"] + "==") == b"second"
    r.denied(c, "versionAsset", id=fig, hash=old_hash)
    r.denied(c, "versionAsset", version=v, id=fig, hash=latest_hash)
    r.denied(c, "versionAsset", version=v, id=key, hash=old_hash)
    restore(c, fig, v)
    assert (paper / "figure.pdf").read_bytes() == b"first"
    c.request("delete", id=key, seq=c.request("files")["seq"])
    c.request("flush")
    occupied = c.request("create", path="main.tex", seq=c.request("files")["seq"], text="Taken")["id"]
    c.request("flush")
    assert [row["kind"] for row in rows(c)[:2]] == ["create", "delete"]
    r.denied(c, "restoreFile", id=key, version=v, seq=c.request("files")["seq"], stamp="")
    assert (paper / "main.tex").read_text() == "Taken"
    c.request("delete", id=occupied, seq=c.request("files")["seq"])
    c.request("flush")
    restore(c, key, v)
    assert current(c)["main.tex"]["id"] == key
    assert (paper / "main.tex").read_text() == "The first draft.\n"
    before = c.request("files")
    folder = Path(c.request("exportVersion", version=v)["folder"])
    assert folder.parent == Path(c.hello["state"]) / "Recovered"
    assert set(f.name for f in folder.iterdir()) == {"main.tex", "figure.pdf"}
    assert (folder / "figure.pdf").stat().st_mode & 0o077 == 0
    assert folder.stat().st_mode & 0o077 == 0
    assert c.request("files") == before
    assert Path(c.request("exportVersion", version=v)["folder"]) != folder
    c.close()
    c = r.Client(paper)
    assert rows(c, named=True)[0]["version"] == v
    print("ok  Local timeline, pagination, grouping, ignored paths, rename, path reuse, deletion and asset restore", flush=True)


def shared(tmp, old_server=False):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    a_path, b_path, c_path = [tmp / letter for letter in "abc"]
    for path in (a_path, b_path, c_path):
        path.mkdir()
    db = tmp / "server.sqlite"
    binary = r.EXE
    if old_server:
        r.EXE = Path(os.environ["COSET_TEST_OLD_HELPER"])
    try:
        server, port = r.relay(db)
        helper, access = r.fixture(db)
    finally:
        r.EXE = binary
    a = connect(a_path, access["a"])
    b = connect(b_path, access["b"], legacy=not old_server)
    first = "The field is quiet."
    merged([a, b], first)
    key = current(a)["main.tex"]["id"]
    initial = rows(a, expanded=True)
    assert len(initial) == 1 and initial[0]["kind"] == "start"
    assert initial[0]["author"] == "ada"
    assert initial[0]["uploader"] == (None if old_server else "ada")
    assert (initial[0]["received"] is None) == old_server
    a.request("pause")
    r.wait_for(lambda: not a.request("status")["sync"]["online"])
    edit(a, key, 0, "Intro. ")
    assert rows(a, expanded=True) == initial, "private offline edit appeared as confirmed"
    point = a.request("reviewPoint")
    assert text(a, point["version"], key) == first
    proof = "\nA coauthor's proof.\n"
    edit(b, key, utf16(first), proof)
    merged([b], first + proof)
    a.request("resume")
    full = "Intro. " + first + proof
    merged([a, b], full)
    r.wait_for(lambda: len(rows(a, expanded=True)) == 3, msg="self echo entered timeline")
    after = rows(a, expanded=True)
    assert text(a, after[1]["version"], key) == first + proof
    assert text(a, after[0]["version"], key) == full
    legacy_writer = not old_server and bool(os.environ.get("COSET_TEST_OLD_HELPER"))
    assert [x["author"] for x in after] == ["ada", None if legacy_writer else "bruno", "ada"]
    assert bool(after[1]["session"]) == legacy_writer
    if not old_server:
        assert [x["uploader"] for x in after] == ["ada", "bruno", "ada"]
    else:
        assert all(x["received"] is None and x["uploader"] is None for x in after)
    # First, tag the exact version before the offline writer rejoined.
    label = "Before ∫ · confidential milestone"
    a.request("nameVersion", name=label, version=after[1]["version"])
    r.wait_for(lambda: a.synced() and len(rows(a, named=True)) == 1)
    assert r.public_file(b_path) == full and b.synced()
    overview = a.request("reviewPoint", version=point["version"], generation=point["generation"])
    assert text(a, overview["version"], key) == full
    assert overview["version"] != rows(a, named=True)[0]["version"]
    assert len(overview["files"]) == 1 and overview["files"][0]["content"]
    print("ok  Offline edits wait for confirmation and naming an older version never rewinds the reviewed text")
    # If B is still running 0.4, it should carry metadata through a checkpoint
    # without creating a source file. Upgrade it on the very same Mac.
    b.close()
    b = connect(b_path)
    assert rows(a, expanded=True) == rows(b, expanded=True)
    assert rows(b, named=True)[0]["author"] == "ada"
    for client in (a, b):
        attribution = client.request("blame", id=key)
        contributions = {v["seq"]: v for v in attribution["revisions"]}
        assert len(attribution["lines"][1]) == 1
        credit = contributions[attribution["lines"][1][0]]
        for field in ("author", "session", "uploader"):
            assert credit[field] == after[1][field]
    assert text(b, rows(b, named=True)[0]["version"], key) == first + proof
    asset = b"synthetic-image-" * 300
    (a_path / "art").mkdir()
    (a_path / "art" / "plot.png").write_bytes(asset)
    (a_path / "bibliography.bib").write_text("@book{test}\n")
    r.import_reviewed(a, "bibliography.bib", "art/plot.png")
    r.wait_for(lambda: (b_path / "art" / "plot.png").read_bytes() == asset and a.synced() and b.synced())
    a.request("nameVersion", name="Complete paper")
    r.wait_for(lambda: len(rows(b, named=True)) == 2)
    complete = rows(b, named=True)[0]["version"]
    assert text(b, complete, key) == full
    assert set(x["path"] for x in b.request("versionFiles", version=complete)["files"]) == {
        "main.tex", "art/plot.png", "bibliography.bib"}
    (b_path / "art" / "plot.png").write_bytes(b"new")
    (b_path / "bibliography.bib").write_text("@book{second}\n")
    r.import_reviewed(b, "bibliography.bib", "art/plot.png")
    r.wait_for(lambda: (a_path / "art" / "plot.png").read_bytes() == b"new" and b.synced())
    stale = a.request("text", id=key)
    edit(b, key, 0, "Note. ")
    merged([a, b], "Note. " + full)
    r.denied(a, "restoreFile", id=key, seq=stale["seq"], stamp=stale["stamp"], version=complete)
    c = connect(c_path, access["c"])
    merged([a, b, c], "Note. " + full)
    r.wait_for(lambda: rows(a, expanded=True) == rows(b, expanded=True) == rows(c, expanded=True))
    assert len(rows(c, named=True)) == 2
    assert any(step["kind"] == "external" for step in rows(c, expanded=True))
    prior = c.request("files")
    export = Path(c.request("exportVersion", version=complete)["folder"])
    assert (export / "main.tex").read_text() == full
    assert (export / "bibliography.bib").read_text() == "@book{test}\n"
    assert (export / "art" / "plot.png").read_bytes() == asset
    assert c.request("files") == prior and r.public_file(c_path) == "Note. " + full
    with closing(sqlite3.connect(db)) as sql:
        for data, in sql.execute("SELECT data FROM frames"):
            assert label.encode() not in data and b"Complete paper" not in data
            assert b"bibliography.bib" not in data and b"coauthor" not in data
        if not old_server:
            receipts = sql.execute("SELECT count(*) FROM frame_info").fetchone()[0]
            assert receipts == sql.execute("SELECT count(*) FROM frames").fetchone()[0]
    c.close()
    a.close()
    b.close()
    r.stop(server)
    # Upgrade a legacy relay. Old receipts remain unknown, new ones appear.
    r.relay(db,port)
    a = connect(a_path)
    b = connect(b_path)
    edit(a, key, 0, "New. ")
    merged([a, b], "New. Note. " + full)
    r.wait_for(lambda: rows(b, expanded=True)[0]["uploader"] == "ada")
    assert rows(b, expanded=True)[-1]["uploader"] == (None if old_server else "ada")
    assert rows(b, named=True)[0]["version"] == complete
    print("ok  Consistent relay order, authenticated uploaders, encrypted version names, late join, full export",
          "and legacy relay upgrade" if old_server else "and restart", flush=True)


if __name__ == "__main__":
    isolated(paper_archives)
    isolated(local)
    isolated(shared)
    if os.environ.get("COSET_TEST_OLD_HELPER"):
        isolated(lambda folder: shared(folder, old_server=True))
