#!/usr/bin/env python3
"""Exercise the local history API with separate writers and disposable folders."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import os
from pathlib import Path
import sqlite3
from tempfile import TemporaryDirectory
import time

import replicas as r


def connect(path, access=None, legacy=False):
    current = r.EXE
    try:
        if legacy and os.environ.get("COSET_TEST_OLD_HELPER"):
            r.EXE = Path(os.environ["COSET_TEST_OLD_HELPER"]).resolve(strict=True)
        client = r.Client(path)
    finally:
        r.EXE = current
    if access:
        client.request(**access)
    r.wait_for(client.synced, msg="member connected")
    return client


def edit(client, key, start, text):
    seq = client.request("text", id=key)["seq"]
    client.request("edit", id=key, seq=seq, start=start, delete=0, text=text)
    client.request("flush")


def merged(clients, expected):
    def ready():
        return all(r.public_file(m.path) == expected and m.synced() for m in clients)
    r.wait_for(ready, msg="identical source and acknowledgements")


def utf16(text):
    return len(text.encode("utf-16-le")) // 2


def versions(a, key):
    summary = a.request("history", id=key, expanded=True)
    records = summary["revisions"]
    assert records and not summary["more"]
    assert [v["seq"] for v in records] == sorted({v["seq"] for v in records}, reverse=True)
    return [(v, a.request("revision", id=key, revision=v["seq"])["text"]) for v in records]


def authors(tmp):
    """Two active accounts, a fresh download and a restarted service."""
    r.ENV["COSET_HOME"] = str(tmp / "db")
    paths = [tmp / name for name in ("A", "B", "C")]
    for path in paths:
        path.mkdir()
    db = tmp / "relay.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    a = connect(paths[0], access["a"])
    b = connect(paths[1], access["b"])
    original = "The field is quiet."
    merged([a, b], original)
    key = a.request("files")["files"][0]["id"]
    first = a.request("history", id=key)["revisions"][0]
    assert first["author"] == "ada" and first["session"] is None
    r.denied(a, "setWriter", username="bruno")
    b.request("pause")
    r.wait_for(lambda: not b.request("status")["sync"]["online"])
    prefix = "A lemma. 🌐\n"
    edit(b, key, 0, prefix)
    pending = b.request("history", id=key)["revisions"][0]
    assert pending["author"] == "bruno" and pending["uploader"] is None
    assert pending["local"] and pending["session"] is None
    # Locally ordered and server-ordered sequences differ on B.
    edit(a, key, utf16(original), "\n" + prefix)
    merged([a], original + "\n" + prefix)
    b.request("resume")
    expected = prefix + original + "\n" + prefix
    merged([a, b], expected)
    r.wait_for(lambda: any(v["seq"] == pending["seq"] and v["uploader"] == "bruno"
                           for v in b.request("history", id=key)["revisions"]),
               msg="offline edit receipt")
    for letter in "now ":
        source = b.request("text", id=key)
        pos = source["text"].index("quiet")
        b.request("edit", id=key, seq=source["seq"], start=utf16(source["text"][:pos]), delete=0,
                  text=letter, username="ada")
    b.request("flush")
    expected = expected.replace("quiet", "now quiet")
    merged([a, b], expected)
    c = connect(paths[2], access["c"])
    merged([a, b, c], expected)
    for client in (a, b, c):
        body = client.request("text", id=key)
        result = client.request("blame", id=key)
        assert result["stamp"] == body["stamp"]
        rows = {v["seq"]: v for v in result["revisions"]}
        assert [[rows[n]["author"] for n in line] for line in result["lines"]] == [
            ["bruno"], ["bruno", "ada"], ["ada"], []]
        for n, row in rows.items():
            saved = client.request("revision", id=key, revision=n)
            assert saved["author"] == row["author"] == row["uploader"]
            assert saved["local"] == row["local"] == (access[client.path.name.lower()]["username"] == row["author"]
                                                       and n != first["seq"])
        grouped = client.request("history", id=key, members=True)["revisions"]
        assert grouped[0]["author"] == "bruno" and grouped[0]["count"] in (4, 5)
        assert all(m["author"] == "bruno" for m in grouped[0]["members"])
        assert grouped[0]["seq"] == result["lines"][1][0] + 1  # final space isn't a new word
        timeline = client.request("timeline", expanded=True)["versions"]
        assert [v["author"] for v in timeline] == ["bruno"]*5 + ["ada"]*2
        assert client.request("text", id=key) == body
    # Whole-file imports and restores must be attributed to their initiator.
    external = "External save.\n"
    (a.path / "main.tex").write_text(expected + external)
    r.import_reviewed(a, "main.tex")
    merged([a, b, c], expected + external)
    row = b.request("history", id=key)["revisions"][0]
    assert row["author"] == "ada" and row["operation"] == "external" and row["origin"] == "remote"
    current = c.request("text", id=key)
    c.request("restore", id=key, seq=current["seq"], stamp=current["stamp"],
              edits=[dict(start=utf16(expected), delete=utf16(external), text="")])
    c.request("flush")
    merged([a, b, c], expected)
    a.close()
    a = connect(paths[0])
    deleted = a.request("history", id=key)["revisions"][0]
    assert deleted["author"] == "celine" and not deleted["local"] and deleted["operation"] == "restore"
    assert all(v["author"] != "celine" for v in a.request("blame", id=key)["revisions"])
    print("ok  File and project authors, offline edits, receipts, multi-writer lines, restore and restart", flush=True)


def save_cases(tmp, case):
    r.ENV["COSET_HOME"] = str(tmp / "db")
    paths = [tmp / name for name in ("A", "B", "C")]
    for path in paths:
        path.mkdir()
    db = tmp / "relay.sqlite"
    r.relay(db)
    control, access = r.fixture(db)
    a = connect(paths[0], access["a"])
    b = connect(paths[1], access["b"], legacy=True)
    merged([a, b], "The field is quiet.")
    original = "Section 1. We consider a group 🌐.\n\nSection 2. A lemma follows.\n"
    proof = "The last proof is complete.\n"
    revised = original.replace("a group", "a finite group")
    paper = a.path / "main.tex"
    paper.write_text(original)
    r.import_reviewed(a, "main.tex")
    merged([a, b], original)
    assert a.request("status")["sync"]["lastUpload"] is not None
    key = next(x["id"] for x in a.request("files")["files"] if x["path"] == "main.tex")
    if case == "offline":
        a.request("pause")
        r.wait_for(lambda: not a.request("status")["sync"]["online"])
    edit(b, key, utf16(original), proof)
    merged([b] if case == "offline" else [a, b], original + proof)
    saved = tmp / "outside.tex"
    saved.write_text(revised + proof if case == "reloaded" else revised)
    saved.replace(paper)
    a.request("flush")
    if case != "stale":
        assert a.request("status")["sync"]["pending"] == 0
        r.import_reviewed(a, "main.tex")
    if case == "offline":
        queued = a.request("status")["sync"]
        assert queued["pending"] == 1 and not queued["synced"]
        a.request("resume")
    if case != "stale":
        merged([a, b], revised + proof)
        assert a.request("status")["sync"]["pending"] == 0
        assert not a.request("status")["reviews"]
        print("ok  Ordinary external save preserved both sections:", case, flush=True)
        return

    # Stale replacement must stay private, even across a service restart.
    status = a.request("status")
    assert len(status["reviews"]) == 1, "an older buffer removed a coauthor's proof"
    token = status["reviews"][0]["token"]
    assert status["reviews"][0]["id"] == key
    assert paper.read_text() == revised and r.public_file(b.path) == original + proof
    a.close()
    a = connect(paths[0])
    assert a.request("status")["reviews"][0]["token"] == token
    candidate = a.request("compareExternal", id=key, review=token)
    assert candidate["externalText"] == revised and candidate["live"] == original + proof
    reviewed = a.request("text", id=key)
    before = reviewed["seq"]
    rows = versions(a, key)
    assert rows[0][1] == original + proof and rows[0][0]["origin"] == "remote"
    assert (original, "external") in [(body, v["origin"]) for v, body in rows]
    assert all(body != revised for _, body in rows), "private draft entered journal"
    assert a.request("files")["seq"] == before
    # Another writer keeps typing while A compares. No blind retry on a new basis.
    further = "A new observation.\n"
    edit(b, key, 0, further)
    r.wait_for(lambda: a.request("text", id=key)["text"] == further + original + proof)
    assert paper.read_text() == revised
    start = original.index("group")
    proposal = dict(op="restore", id=key, seq=before, review=token, stamp=reviewed["stamp"],
                    edits=[dict(start=start, delete=0, text="finite ")])
    r.denied(a, **proposal)
    assert a.request("compareExternal", id=key, review=token)["externalText"] == revised
    refreshed = a.request("text", id=key)
    proposal = dict(op="resolveExternal", id=key, review=token, version=candidate["version"],
                    decision="apply", edits=proposal["edits"])
    edit_other = b.request("create", path="chapter.tex", text="Chapter two.",
                           seq=b.request("files")["seq"])
    r.wait_for(lambda: (a.path / "chapter.tex").exists(), msg="different file changed")
    assert a.request("files")["seq"] > refreshed["seq"]
    a.request(**proposal)
    a.request("flush")
    r.denied(a, **proposal)
    assert not a.request("status")["reviews"]
    c = connect(paths[2], access["c"])
    merged([a, b, c], further + revised + proof)
    r.wait_for(lambda: (c.path / "chapter.tex").read_text() == "Chapter two.")
    assert c.request("text", id=edit_other["id"])["text"] == "Chapter two."
    assert versions(a, key)[0][0]["origin"] == "external"
    assert not c.request("status")["reviews"]
    assert not any(body == revised for _, body in versions(c, key))
    print("ok  Stale buffer held privately, restart, peer race, selective restore and late join", flush=True)


def local_history(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "db")
    path = tmp / "private"
    path.mkdir()
    paper = path / "paper.tex"
    paper.write_text("Old proof. 🦋\r\n")
    (path / "diagram.pdf").write_bytes(b"synthetic asset")
    client = r.Client(path)
    client.request("flush")
    ids = {x["path"]: x["id"] for x in client.request("files")["files"]}
    key = ids["paper.tex"]
    db = Path(client.hello["state"]) / "replica.sqlite"
    client.close()
    # Model the v0.4 database, which has no recording metadata.
    with closing(sqlite3.connect(db)) as conn, conn:
        conn.execute("DROP TABLE IF EXISTS event_info")
    client = r.Client(path)
    prior = versions(client, key)
    assert len(prior) == 1 and prior[0][0]["recorded"] is None
    assert prior[0][0]["origin"] == "legacy"
    assert prior[0][0]["local"] and prior[0][0]["author"] is None and prior[0][0]["session"]
    r.denied(client, "history", id=ids["diagram.pdf"])
    r.denied(client, "blame", id=ids["diagram.pdf"])
    r.denied(client, "revision", id=key, revision=1000)
    for letter in "abc":
        edit(client, key, 0, letter)
    client.request("rename", id=key, path="new.tex", seq=client.request("files")["seq"])
    client.request("flush")
    history = client.request("history", id=key)
    assert [v["count"] for v in history["revisions"]] == [1, 3, 1]
    assert history["revisions"][0]["path"] == "new.tex"
    assert versions(client, key)[-1][1] == "Old proof. 🦋\r\n"
    text = client.request("text", id=key)
    r.denied(client, "restore", id=key, seq=text["seq"],
             edits=[dict(start=utf16(text["text"].split("🦋")[0]) + 1, delete=1, text="")])
    assert client.request("text", id=key) == text
    (path / ".cosetignore").write_text("paper.tex\n")
    client.request("flush")
    # A renamed file can still contain text from the now excluded path.
    assert client.request("blame", id=key)["revisions"] == []
    (path / ".cosetignore").write_text("new.tex\n")
    client.request("flush")
    r.denied(client, "history", id=key)
    r.denied(client, "blame", id=key)
    r.denied(client, "revision", id=key, revision=prior[0][0]["seq"])
    print("ok  Legacy history, grouping, renames, UTF-16 boundaries and file exclusions", flush=True)


def grouped_edits(tmp):
    """A replacement and a run of undo/redo must stay recoverable on older Macs."""
    r.ENV["COSET_HOME"] = str(tmp / "db")
    path = tmp / "paper"
    path.mkdir()
    paper = path / "paper.tex"
    prefix = "A coauthor's proof. 🌐\n"
    passage = "A left coset.\n"
    original = prefix + passage
    paper.write_text(original)
    client = r.Client(path)
    key = client.request("files")["files"][0]["id"]
    db = Path(client.hello["state"]) / "replica.sqlite"
    initial = client.request("text", id=key)["seq"]
    seq = initial
    states = {seq: original}
    old = passage

    def replace(new):
        nonlocal seq, old
        seq = client.request("edit", id=key, seq=seq, start=utf16(prefix), delete=utf16(old), text="")["seq"]
        states[seq] = prefix
        seq = client.request("edit", id=key, seq=seq, start=utf16(prefix), delete=0, text=new)["seq"]
        states[seq] = prefix + new
        old = new

    for _ in range(4):
        replace("An alternative argument for this proof. 🦋\n")
        replace(passage)
    last = seq
    client.request("flush")
    assert paper.read_text() == original
    timed = client.request("history", id=key, members=True)["revisions"]
    assert len(timed) == 2 and timed[0]["unchangedSince"] == initial
    assert len(timed[0]["members"]) == 16
    # Equal edit lengths are not evidence of equal content.
    replace("A good coset.\n")
    assert len(old) == len(passage)
    client.request("flush")
    client.close()
    with closing(sqlite3.connect(db)) as conn, conn:
        conn.execute("DELETE FROM event_info")
    client = r.Client(path)
    rows = client.request("history", id=key, members=True)["revisions"]
    assert [(v["seq"], v["count"]) for v in rows] == [(seq, 2), (last, 16), (initial, 1)]
    assert "unchangedSince" not in rows[0] and rows[1]["unchangedSince"] == initial
    assert "members" not in rows[2]
    assert all(v["origin"] == "legacy" and v["recorded"] is None for v in rows)
    flat = [v["seq"] for group in rows for v in group.get("members", [group])]
    assert flat == list(reversed(states))
    sessions = client.request("history", id=key, members=True, sessions=True)["revisions"]
    assert [v["count"] for v in sessions] == [18, 1]
    assert [v["seq"] for v in sessions[0]["members"]] == flat[:-1]
    assert sessions[0]["started"] is None and "unchangedSince" not in sessions[0]
    for group in rows:
        preceding = client.request("history", id=key, before=group["first"], expanded=True)["revisions"]
        expected = [n for n in reversed(states) if n < group["first"]]
        assert [v["seq"] for v in preceding] == expected
    for row, text in versions(client, key):
        assert row["count"] == 1 and text == states[row["seq"]]
        assert "members" not in row and "unchangedSince" not in row
    assert client.request("text", id=key)["seq"] == seq and paper.read_text() == states[seq]
    print("ok  Timed and undated undo cycles, equal-size replacements, 16 exact intermediate drafts", flush=True)


def editing_sessions(tmp):
    """Idle gaps, named checkpoints and expanded pages on the same saved bytes."""
    r.ENV["COSET_HOME"] = str(tmp / "private")
    folder = tmp / "draft"
    folder.mkdir()
    original = "A lemma.\n"
    (folder / "main.tex").write_text(original)
    c = r.Client(folder)
    key = c.request("files")["files"][0]["id"]
    db = Path(c.hello["state"]) / "replica.sqlite"
    first = seq = c.request("text", id=key)["seq"]
    ids = []
    for i in range(232):
        seq = c.request("edit", id=key, seq=seq, start=0, delete=0, text="x")["seq"]
        ids.append(seq)
        if i == 6:
            version = c.request("timeline", expanded=True)["versions"][0]["version"]
            c.request("nameVersion", version=version, name="Before a rewrite")
            seq = c.request("text", id=key)["seq"]
    c.request("flush")
    c.close()
    # Control the observation times in this disposable journal only.
    epoch = 1_700_000_000_000
    with closing(sqlite3.connect(db)) as conn, conn:
        stamps = []
        when = epoch
        for i, index in enumerate(ids):
            when += {2: 600_000, 4: 600_001, 12: 45_000, 109: 120_000}.get(i, 2000)
            stamps.append((when, index))
        conn.executemany("UPDATE event_info SET recorded=? WHERE seq=?", stamps)
    c = r.Client(folder)
    query = dict(id=key, sessions=True)
    file = c.request("history", members=True, **query)["revisions"]
    assert [v["count"] for v in file] == [225, 3, 4, 1], [(v["seq"], v["count"]) for v in file]
    assert file[0]["started"] == stamps[7][0] and file[0]["recorded"] == stamps[-1][0]
    assert file[0]["first"] == ids[7] and file[1]["seq"] == ids[6] and file[-1]["seq"] == first
    members = file[0]["members"]
    assert len(members) == 100
    while len(members) < file[0]["count"]:
        step = c.request("history", expanded=True, before=members[-1]["seq"], **query)
        older = [v for v in step["revisions"] if v["seq"] >= file[0]["first"]]
        assert older
        members += older
    assert [m["seq"] for m in members] == list(reversed(ids[7:]))
    for i in (0, 98, 99, 100, 177, 224):
        text = c.request("revision", id=key, revision=members[i]["seq"])["text"]
        assert text == "x" * (232-i) + original
    project = c.request("timeline", sessions=True)["versions"]
    assert [v["count"] for v in project] == [225, 1, 3, 4, 1]
    assert project[1]["kind"] == "named" and project[0]["started"] == stamps[7][0]
    # The named milestone has its own metadata event. Its target and the
    # following session's baseline must reconstruct the same paper.
    for version in (project[0]["prior"], project[1]["version"]):
        assert c.request("versionFile", id=key, version=version)["text"] == "x" * 7 + original
    assert c.request("versionFile", id=key, version=project[0]["version"])["text"] == "x" * 232 + original
    assert c.request("history", id=key)["revisions"][0]["count"] <= 100
    assert c.request("history", **query)["revisions"][0]["count"] == 225
    c.close()
    with closing(sqlite3.connect(db)) as conn, conn:
        conn.execute("DELETE FROM event_info")
    c = r.Client(folder)
    undated = c.request("history", **query)["revisions"]
    assert [v["count"] for v in undated] == [225, 7, 1]
    assert all(v["recorded"] is None and v["started"] is None for v in undated)
    assert c.request("history", id=key)["revisions"][0]["count"] <= 100
    c.close()
    print("ok  Editing sessions, ten-minute boundary, named versions, cumulative comparison and 225 exact steps", flush=True)


def history_during_typing(tmp):
    """Cold history and edits share an agent, with separate client sockets."""
    r.ENV["COSET_HOME"] = str(tmp / "db")
    path = tmp / "paper"
    path.mkdir()
    original = "".join(f"Section {i}. The stabilizer of the coset $aH$ is a conjugate of $H$.\n"
                       for i in range(1200))
    paper = path / "paper.tex"
    paper.write_text(original)
    writer = r.Client(path)
    key = writer.request("files")["files"][0]["id"]
    initial = seq = writer.request("text", id=key)["seq"]
    count = 2500
    for _ in range(count):
        seq = writer.request("edit", id=key, seq=seq, start=0, delete=0, text="x")["seq"]
    writer.request("flush")
    writer.close()

    reader = r.Client(path)
    writer = r.Client(path)
    started = time.monotonic()
    with ThreadPoolExecutor(max_workers=1) as pool:
        future = pool.submit(reader.request, "history", id=key)
        typed = 0
        while not future.done() and typed < 200:
            seq = writer.request("edit", id=key, seq=seq, start=0, delete=0, text="y")["seq"]
            typed += 1
            time.sleep(.002)
        page = future.result()
    elapsed = time.monotonic() - started
    assert initial + count <= page["seq"] <= seq
    assert page["revisions"][0]["seq"] == page["seq"]
    assert reader.request("revision", id=key, revision=initial)["text"] == original
    for n in (1, 511, 512, 513, 1575, count):
        assert reader.request("revision", id=key, revision=initial + n)["text"] == "x" * n + original
    writer.request("flush")
    expected = "y" * typed + "x" * count + original
    assert paper.read_text() == expected
    assert reader.request("revision", id=key, revision=seq)["text"] == expected
    started = time.monotonic()
    project = reader.request("timeline")
    duration = time.monotonic() - started
    assert project["through"] == seq and project["versions"][-1]["seq"] == initial
    first = project["versions"][-1]["version"]
    assert reader.request("versionFile", id=key, version=first)["text"] == original
    newest = reader.request("timeline", expanded=True)["versions"][0]
    assert reader.request("versionFile", id=key, version=newest["version"])["text"] == expected
    print(f"ok  Cold project timeline of {seq} events in {duration:.3f} s, first and last versions exact", flush=True)
    print(f"ok  Cold history of {count} edits in {elapsed:.3f} s, {typed} further edits, exact replay", flush=True)
    started = time.monotonic()
    blame = reader.request("blame", id=key)
    assert len(blame["lines"]) == 1201 and blame["lines"][1] == [initial]
    assert blame["lines"][0][0] == seq and blame["lines"][-1] == []
    print(f"ok  Line authors of 1,200 lines in {time.monotonic() - started:.3f} s", flush=True)


def damaged_history(tmp):
    """Never present a damaged journal entry as restorable text."""
    r.ENV["COSET_HOME"] = str(tmp / "db")
    path = tmp / "paper"
    path.mkdir()
    paper = path / "source.tex"
    paper.write_text("A lemma.")
    client = r.Client(path)
    key = client.request("files")["files"][0]["id"]
    db = Path(client.hello["state"]) / "replica.sqlite"
    # Only modify a disposable journal. Keep the live replica untouched.
    with closing(sqlite3.connect(db)) as conn, conn:
        conn.execute("UPDATE events SET hash='corrupt' WHERE kind=1")
    r.denied(client, "history", id=key)
    r.denied(client, "blame", id=key)
    r.denied(client, "timeline")
    assert client.request("text", id=key)["text"] == paper.read_text() == "A lemma."
    print("ok  Damaged journal rejected without changing the open file", flush=True)


def upgrade_from_release(tmp):
    """Optional real 0.4 test helper. The old process exits before opening 0.5."""
    r.ENV["COSET_HOME"] = str(tmp / "db")
    path = tmp / "old-project"
    path.mkdir()
    paper = path / "paper.tex"
    old = "Consider a finite group G.\nThe last proof is complete.\n"
    now = "Consider a finite group H.\n"
    paper.write_text(old)
    current = r.EXE
    try:
        r.EXE = Path(os.environ["COSET_TEST_OLD_HELPER"]).resolve(strict=True)
        client = r.Client(path)
        assert client.request("status")["diskVersion"] == 2
        key = client.request("files")["files"][0]["id"]
        paper.write_text(now)
        client.request("flush")
        client.close()
    finally:
        r.EXE = current
    client = r.Client(path)
    rows = versions(client, key)
    assert [s for _, s in rows] == [now, old]
    assert all(v["origin"] == "legacy" and v["recorded"] is None for v, _ in rows)
    assert all(v["author"] is None and v["local"] and v["session"] for v, _ in rows)
    assert all(v["author"] is None for v in client.request("blame", id=key)["revisions"])
    text = client.request("text", id=key)
    proof = rows[-1][1].splitlines(keepends=True)[-1]
    client.request("restore", id=key, seq=text["seq"], stamp=text["stamp"],
                   edits=[dict(start=utf16(now), delete=0, text=proof)])
    client.request("flush")
    client.close()
    client = r.Client(path)
    assert client.request("text", id=key)["text"] == paper.read_text() == now + proof
    assert versions(client, key)[0][0]["origin"] == "restore"
    print("ok  Actual 0.4 journal after an overwrite, selective recovery and next restart", flush=True)


def isolated(action):
    with TemporaryDirectory(prefix="coset-history-") as directory:
        try:
            action(Path(directory))
        finally:
            for client in r.clients.copy():
                try:
                    client.close()
                except Exception:
                    pass
            for proc in r.processes:
                r.stop(proc)


if __name__ == "__main__":
    isolated(authors)
    isolated(local_history)
    isolated(grouped_edits)
    isolated(editing_sessions)
    isolated(history_during_typing)
    isolated(damaged_history)
    if os.environ.get("COSET_TEST_OLD_HELPER"):
        isolated(upgrade_from_release)
    for scenario in ("offline", "reloaded", "stale"):
        isolated(lambda folder: save_cases(folder, scenario))
