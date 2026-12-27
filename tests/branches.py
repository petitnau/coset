#!/usr/bin/env python3
"""Live drafts share one encrypted project, never a working tree or HEAD."""
import os
import shutil
import sqlite3
import subprocess
from base64 import urlsafe_b64decode
from contextlib import closing
from pathlib import Path

from checkout import git
from history import connect, edit, isolated, merged, utf16, versions
import replicas as r


class Writer:
    def __init__(self, client):
        self.client = client
        self.path = client.path
        self.active = client.hello["status"]["live"]["id"]

    def request(self, op, **args):
        result = self.client.request(op, branchID=self.active, **args)
        if op in ("createBranch", "switchBranch", "retryBranch"):
            assert result["type"] == "hello" and result["data"]
            self.active = result["status"]["live"]["id"]
        return result

    def synced(self):
        return self.client.synced()

    def branches(self):
        value = self.request("status")["live"]
        assert value["id"] == self.active
        return {b["name"]: b for b in value["branches"]}

    def choose(self, name):
        target = self.branches()[name]["id"]
        hello = self.request("switchBranch", to=target)
        assert self.active == target
        # A long-lived helper can switch back before either editor closes.
        # The target should already have the exact snapshot the editor saw.
        path = Path(hello["projectState"]) / "replica.sqlite"
        with closing(sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)) as db:
            if target:
                cached = db.execute("SELECT seq,data FROM live_snapshots WHERE branch=?", (target,))
            else:
                cached = db.execute("SELECT seq,data FROM snapshot WHERE id=1")
            assert cached.fetchone() == (hello["status"]["seq"], urlsafe_b64decode(hello["data"] + "=="))


def repository(a, initial="main"):
    git(a.path, "init", "-b", initial)
    git(a.path, "add", "main.tex")
    git(a.path, "commit", "-m", "Initial")
    a.request("flush")
    return git(a.path, "rev-parse", "HEAD")


def moved_while_paused(tmp):
    """Rebind only the actual directory, preserving both sides of an outside save."""
    r.ENV["COSET_HOME"] = str(tmp / "private")
    old, peer, moved, duplicate = (tmp / name for name in ("Old", "Peer", "Moved", "Copy"))
    old.mkdir()
    peer.mkdir()
    db = tmp / "relay.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    a = Writer(connect(old, access["a"]))
    b = Writer(connect(peer, access["b"]))
    original = "The field is quiet."
    merged([a, b], original)
    key = a.request("files")["files"][0]["id"]
    a.request("createBranch", name="proof")
    r.wait_for(lambda: "proof" in b.branches())
    b.choose("proof")
    merged([a, b], original)
    a.request("pause")
    edit(a, key, 0, "Offline. ")
    assert a.request("status")["sync"]["pending"] > 0
    outside = "A private replacement."
    (old / "main.tex").write_text(outside)
    pending = a.request("flush")["reviews"][0]
    a.client.close()
    old.rename(moved)
    shutil.copytree(moved, duplicate)
    edit(b, key, utf16(original), " Later.")
    assert r.public_file(peer) == original + " Later."
    def relink(to):
        return subprocess.run([r.EXE, "relink", old, to], env=r.ENV, capture_output=True, timeout=10)
    assert relink(duplicate).returncode != 0
    for _ in range(2):  # Retrying after a lost response must be safe too.
        completed = relink(moved)
        assert completed.returncode == 0, completed.stderr
    assert not old.exists()
    fresh = Writer(r.Client(moved))
    state = fresh.request("flush")
    assert fresh.active == a.active and state["sync"]["paused"] and not state["sync"]["online"]
    assert state["reviews"][0]["token"] == pending["token"]
    assert fresh.request("text", id=key)["text"] == "Offline. " + original
    assert r.public_file(moved) == outside
    fresh.request("resume")
    final = "Offline. " + original + " Later."
    merged([b], final)
    r.wait_for(lambda: fresh.request("text", id=key)["text"] == final)
    assert r.public_file(moved) == r.public_file(duplicate) == outside
    view = fresh.request("compareExternal", id=key, review=pending["token"])
    assert view["live"] == final and view["externalText"] == outside
    fresh.request("resolveExternal", id=key, review=pending["token"], version=view["version"], decision="keep")
    merged([fresh, b], final)
    fresh.choose("main")
    assert r.public_file(moved) == original
    print("ok  Moved, paused project retained its live draft, unsent work and private save while the coauthor continued", flush=True)


def drafts(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    paths = [tmp / letter for letter in "abc"]
    for path in paths:
        path.mkdir()
    db = tmp / "relay.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    a = Writer(connect(paths[0], access["a"]))
    b = Writer(connect(paths[1], access["b"]))
    c = connect(paths[2], access["c"], legacy=True)
    original = "The field is quiet."
    merged([a, b, c], original)
    key = a.request("files")["files"][0]["id"]
    initial = repository(a, "trunk")
    edit(b, key, 0, "Lemma.\n")
    common = "Lemma.\n" + original
    merged([a, b, c], common)
    a.request("createBranch", name="proof")
    assert a.active and git(a.path, "branch", "--show-current") == "proof"
    assert git(a.path, "rev-parse", "HEAD") == initial
    assert r.public_file(a.path) == common
    r.wait_for(lambda: "proof" in b.branches(), msg="shared branch description")
    assert b.branches()["proof"] == dict(name="proof", author="ada", parent="", id=a.active)
    assert b.active == ""
    # A client that hasn't consumed the new snapshot must not be able to write.
    r.denied(a.client, "edit", id=key, start=0, delete=0, text="stale", seq=a.request("status")["seq"])
    r.denied(a.client, "history", id=key)
    r.denied(a, "switchBranch")
    r.denied(a, "createBranch", name="PROOF")
    proof = "We prove this.\n" + common
    edit(a, key, 0, "We prove this.\n")
    main = common + "\nTheorem."
    edit(b, key, utf16(common), "\nTheorem.")
    merged([a], proof)
    merged([b, c], main)
    git(a.path, "commit", "-am", "Proof")
    committed = git(a.path, "rev-parse", "HEAD")
    cursor = dict(file=key, session="proof-session", name="forged", a="abc", b="def", seq=3)
    a.request("presence", value=cursor)
    roster = b.client.read(lambda m: m["type"] == "branchPresence")
    assert roster == dict(type="branchPresence", branchID=a.active, session="proof-session",
                          seq=3, name="ada", leave=False), roster
    names = a.request("status")["live"]["gitNames"]
    assert names == {"": "trunk", a.active: "proof"}, names
    edit(a, key, utf16(proof), "\nEnd.")
    proof += "\nEnd."
    merged([a], proof)
    assert "Theorem." not in a.request("text", id=key)["text"]
    assert [v["author"] for v, _ in versions(a, key)] == ["ada", "ada", "bruno", "ada"]
    assert [v["author"] for v, _ in versions(b, key)] == ["bruno", "bruno", "ada"]
    assert all("We prove" not in text for _, text in versions(b, key))
    assert len(a.request("timeline", expanded=True)["versions"]) == 4
    assert len(b.request("timeline", expanded=True)["versions"]) == 3
    assert not b.client.events
    b.choose("proof")
    merged([a, b], proof)
    assert not (b.path / ".git").exists()
    rows = b.request("blame", id=key)
    authors = {r["seq"]: r["author"] for r in rows["revisions"]}
    assert [[authors[n] for n in line] for line in rows["lines"]] == [
        ["ada"], ["bruno"], ["ada"], ["ada"]]
    cursor["seq"] += 1
    a.request("presence", value=cursor)
    assert b.client.read(lambda m: m["type"] == "presence")["value"] == dict(cursor, name="ada")
    assert r.public_file(c.path) == main
    print("ok  Independent drafts, history, blame, cursors and a coauthor without Git", flush=True)
    a.choose("main")
    merged([a, c], main)
    assert git(a.path, "branch", "--show-current") == "trunk"
    assert git(a.path, "rev-parse", "HEAD") == initial
    assert git(a.path, "show", "HEAD:main.tex") == original
    assert r.public_file(b.path) == proof
    assert len(versions(a, key)) == 3
    seq = a.request("status")["seq"]
    # An external editor was left open on proof. A late save belongs in
    # Recovery, not in the live main draft that now occupies the same path.
    (a.path / "main.tex").write_text(proof)
    held = a.request("flush")
    assert len(held["reviews"]) == 1 and held["seq"] == seq
    pending = held["reviews"][0]["token"]
    pair = a.request("compareExternal", id=key, review=pending)
    assert pair["externalText"] == proof and pair["live"] == main
    assert r.public_file(a.path) == proof and r.public_file(c.path) == main
    fail(a, "external saves", "switchBranch", to=b.active)
    a.request("resolveExternal", id=key, review=pending, version=pair["version"], decision="keep")
    assert r.public_file(a.path) == main
    assert a.request("status")["seq"] == seq
    print("ok  A stale external save from the previous draft stays private on this Mac", flush=True)
    edit(b, key, 0, "A new argument.\n")
    proof = "A new argument.\n" + proof
    merged([b], proof)
    edit(a, key, 0, "Introduction.\n")
    main = "Introduction.\n" + main
    merged([a, c], main)
    a.choose("proof")
    merged([a, b], proof)
    assert git(a.path, "rev-parse", "HEAD") == committed
    assert git(a.path, "show", "HEAD:main.tex") != proof
    a.client.close()
    a = Writer(connect(paths[0]))
    assert a.active == b.active
    merged([a, b], proof)
    assert r.public_file(c.path) == main
    print("ok  Coset switches local Git and restores newer live text over both commits, including after restart", flush=True)
    c.close()
    c = Writer(connect(paths[2]))
    assert c.active == "" and c.branches()["proof"]["id"] == a.active
    c.choose("proof")
    merged([a, b, c], proof)
    assert versions(c, key)[0][0]["author"] == "bruno"
    print("ok  An older main-only helper can upgrade and join the existing draft", flush=True)

    branch_generation = b.request("timeline")["generation"]
    b.request("pause")
    r.wait_for(lambda: not b.request("status")["sync"]["online"])
    edit(b, key, 0, "Offline.\n")
    b.choose("main")
    assert b.request("status")["sync"]["pending"] > 0
    r.denied(b, "timeline", generation=branch_generation)
    assert r.public_file(b.path) == main
    b.request("resume")
    proof = "Offline.\n" + proof
    merged([a, c], proof)
    merged([b], main)
    assert [text for _, text in versions(b, key)][0] == main
    print("ok  Offline proof changes finish uploading from main without entering its history", flush=True)

    image = b"example-binary\0"
    fig = a.path / "figure.pdf"
    extra = a.path / "details.tex"
    fig.write_bytes(image)
    extra.write_text("A second proof.")
    r.import_reviewed(a, "figure.pdf", "details.tex")
    r.wait_for(lambda: (c.path / fig.name).read_bytes() == image and
               (c.path / extra.name).read_text() == extra.read_text(), msg="branch figure and section")
    assert not (b.path / fig.name).exists() and not (b.path / extra.name).exists()
    a.request("createBranch", name="appendix")
    appendix = a.active
    assert a.branches()["appendix"]["parent"] == c.active
    a.request("nameVersion", name="Nested example")
    extra.rename(a.path / "example.tex")
    fig.unlink()
    r.import_reviewed(a, "figure.pdf", "example.tex")
    edit(a, key, 0, "Nested branch.\n")
    nested = "Nested branch.\n" + proof
    merged([a], nested)
    r.wait_for(lambda: "appendix" in b.branches())
    b.choose("appendix")
    merged([a, b], nested)
    assert b.active == appendix and not (b.path / fig.name).exists()
    assert (b.path / "example.tex").read_text() == "A second proof."
    assert r.public_file(c.path) == proof and (c.path / fig.name).read_bytes() == image
    assert b.request("timeline", named=True)["versions"][0]["name"] == "Nested example"
    assert not c.request("timeline", named=True)["versions"]
    a.choose("main")
    merged([a], main)
    assert not (a.path / "example.tex").exists() and not extra.exists() and not fig.exists()
    a.choose("proof")
    merged([a, c], proof)
    assert extra.read_text() == "A second proof." and fig.read_bytes() == image
    assert not (a.path / "example.tex").exists()
    print("ok  Nested draft preserves its exact fork, including renames, deleted figures and named versions", flush=True)


def fail(a, contains, op="createBranch", **args):
    try:
        a.request(op, **args)
    except AssertionError as error:
        assert contains in str(error), error
    else:
        raise AssertionError(f"Expected {op} to refuse an unsafe switch")


def checkout_guards(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    path = tmp / "local"
    path.mkdir()
    paper = path / "main.tex"
    paper.write_text("The first draft.")
    a = Writer(r.Client(path))
    a.request("flush")
    key = a.request("files")["files"][0]["id"]
    for name in ("", "main", "MAIN", "-c", "../outside", "a/.git", "a.lock", "HEAD", "a b", "a/b/"):
        r.denied(a, "createBranch", name=name)
    assert len(a.branches()) == 1
    home = Path(a.client.hello["state"])
    pending = home / "Outbox" / "example.pending"
    pending.parent.mkdir()
    pending.write_text("Only a test")
    fail(a, "pending edits", name="queued")
    pending.unlink()
    initial = repository(a)
    edit(a, key, 0, "On main.\n")
    main = paper.read_text()
    git(path, "add", "main.tex")
    fail(a, "staged", name="staged")
    assert git(path, "rev-parse", "HEAD") == initial and paper.read_text() == main
    assert git(path, "diff", "--cached", "--name-only") == "main.tex"
    git(path, "restore", "--staged", "main.tex")
    hook = path / ".git" / "hooks" / "post-checkout"
    hook.parent.mkdir(exist_ok=True)
    hook.write_text("#!/bin/sh\ntouch hook-ran\n")
    hook.chmod(0o700)
    a.request("createBranch", name="proof")
    assert not (path / "hook-ran").exists()
    edit(a, key, 0, "Proof.\n")
    outside = path / ".local-conflict"
    outside.write_text("A local setting.")
    git(path, "add", "main.tex", outside.name)
    git(path, "commit", "-m", "Diverged")
    edit(a, key, 0, "More proof.\n")
    proof = paper.read_text()
    a.choose("main")
    assert paper.read_text() == main and not outside.exists()
    outside.write_text("Do not overwrite.")
    fail(a, "Git could not finish", "switchBranch", to=a.branches()["proof"]["id"])
    assert not a.active and paper.read_text() == main and not a.request("status")["switchPending"]
    assert outside.read_text() == "Do not overwrite." and git(path, "branch", "--show-current") == "main"
    outside.unlink()
    a.choose("proof")
    assert outside.read_text() == "A local setting." and paper.read_text() == proof
    assert not (path / "hook-ran").exists()
    assert not list(home.glob("Switch-*"))
    assert len(versions(a, key)) == 4
    second = r.Client(path)
    assert second.hello["status"]["live"]["id"] == a.active
    assert Path(second.hello["state"]) == home / "Drafts" / a.active
    assert Path(second.hello["projectState"]) == home
    fail(a, "other editors", "switchBranch", to="")
    assert paper.read_text() == proof
    print("ok  Staged files, pending saves and multiple clients block switching. Git refusal rolls back cleanly", flush=True)


def offline_names(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    db = tmp / "relay.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    clients = []
    for who in ("a", "b"):
        folder = tmp / who
        folder.mkdir()
        clients.append(Writer(connect(folder, access[who])))
    original = "The field is quiet."
    merged(clients, original)
    a, b = clients
    key = a.request("files")["files"][0]["id"]
    for client, text in zip(clients, ["A", "B"]):
        repository(client)
        client.request("pause")
        r.wait_for(lambda: not client.request("status")["sync"]["online"])
        client.request("createBranch", name="proof")
        edit(client, key, 0, text)
    first, second = a.active, b.active
    assert first != second
    for client in clients:
        client.request("resume")
    r.wait_for(lambda: all(len(c.request("status")["live"]["branches"]) == 3 and c.synced()
                           for c in clients), msg="offline branches visible on both Macs")
    assert r.public_file(a.path) == "A" + original and r.public_file(b.path) == "B" + original
    for client, own, other, letter in ((a, first, second, "B"), (b, second, first, "A")):
        client.request("switchBranch", to=other)
        assert git(client.path, "branch", "--show-current") == "coset-" + other
        assert r.public_file(client.path) == letter + original
        client.request("switchBranch", to=own)
        assert git(client.path, "branch", "--show-current") == "proof"
        client.choose("main")
    merged(clients, original)
    print("ok  Simultaneous offline forks with the same name retain independent edits and Git refs", flush=True)


def compare_passages(tmp):
    """A revision on one Mac is not a revision on another Mac."""
    r.ENV["COSET_HOME"] = str(tmp / "private")
    db = tmp / "relay.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    writers = []
    for member in "abc":
        folder = tmp / member
        folder.mkdir()
        writers.append(Writer(connect(folder, access[member])))
    a, b, c = writers
    merged(writers, "The field is quiet.")
    original = (Path(__file__).resolve().parents[1] / "demo/sections/counting.tex").read_text()
    path = "sections/counting.tex"
    (a.path / "sections").mkdir()
    (a.path / path).write_text(original)
    (a.path / "notes.txt").write_text("A lemma.\n")
    (a.path / "plot.pdf").write_bytes(b"old figure")
    r.import_reviewed(a, path, "notes.txt", "plot.pdf")
    r.wait_for(lambda: all((w.path / path).read_text() == original and (w.path / "plot.pdf").exists()
                           and w.synced() for w in writers))
    ids = {f["path"]: f["id"] for f in a.request("files")["files"]}
    key = ids[path]
    initial = repository(b, "trunk")
    git(b.path, "add", path)  # A staged file is not a barrier to reading or suggesting.
    index = git(b.path, "ls-files", "-s")
    b.request("pause")
    r.wait_for(lambda: not b.request("status")["sync"]["online"])
    edit(b, ids["main.tex"], 0, "% offline on main\n")
    edit(a, key, 0, "% exactly at the fork\n")
    a.request("createBranch", name="proof")
    source = a.active
    proof = original.split("\\begin{proof}\n")[1].split("\n\\end{proof}")[0]
    new = "Left multiplication is bijective.\n% 🌿 e\u0301\nCount the cosets."
    question = "Prove that $aH$"

    def rewrite(w, old, text):
        value = w.request("text", id=key)
        start = utf16(value["text"][:value["text"].index(old)])
        w.request("edit", id=key, start=start, delete=utf16(old), text=text, seq=value["seq"])
        w.request("flush")

    rewrite(a, proof, new)
    rewrite(a, question, "Verify that $aH$")
    edit(a, ids["notes.txt"], 0, "Compare this too.\n")
    (a.path / "plot.pdf").write_bytes(b"new figure")
    (a.path / "added.tex").write_text("Child only")
    r.import_reviewed(a, "plot.pdf", "added.tex")
    b.request("resume")

    def compare(w):
        return w.request("compareBranch", **{"from": source})

    def passages(w):
        return next((f["passages"] for f in compare(w)["files"] if f["id"] == key), [])

    r.wait_for(lambda: all("proof" in w.branches() and len(passages(w)) == 2 and w.synced()
                           for w in (b, c)), msg="exact common fork on both readers")
    assert {f["id"] for f in compare(b)["files"]} == {key, ids["notes.txt"]}
    assert passages(b) == passages(c)
    proof_row, exercise = passages(b)
    assert not proof_row["conflict"] and not exercise["conflict"]
    assert "🌿 e\u0301" in proof_row["replacement"]
    args = {"from": source, "id": key, "token": proof_row["token"]}
    r.denied(a, "compareBranch", **{"from": source})
    r.denied(b, "compareBranch", **{"from": ""})
    b.request("pause")
    r.wait_for(lambda: not b.request("status")["sync"]["online"])
    intro = "% 🌳 On main\n% Another line\n% And another\n"
    edit(b, key, 0, intro)
    before = (b.path / path).read_bytes()
    seq = b.request("status")["seq"]
    assert passages(b)[0]["token"] == args["token"]
    assert b.request("status")["seq"] == seq and b.active == ""
    r.denied(b, "suggestBranch", **dict(args, token="invalid", explicit=True))
    # Supply bogus offsets and payload. The worker must derive the edit itself.
    proposal = b.request("suggestBranch", **args, start=0, replacement="attack", username="ada")
    assert proposal["thread"] == proof_row["thread"]
    r.denied(b, "suggestBranch", **args)
    assert "already" in passages(b)[0]["blocked"]
    assert not passages(b)[1]["blocked"]
    assert b.request("flush")["seq"] == seq + 1
    assert (b.path / path).read_bytes() == before
    assert git(b.path, "branch", "--show-current") == "trunk"
    assert git(b.path, "rev-parse", "HEAD") == initial and git(b.path, "ls-files", "-s") == index
    assert (b.path / "plot.pdf").read_bytes() == b"old figure" and not (b.path / "added.tex").exists()
    assert not (c.path / ".git").exists() and not passages(c)[0]["blocked"]
    b.request("resume")
    r.wait_for(lambda: passages(c)[0]["blocked"] and (c.path / path).read_bytes() == before,
               msg="one pending review after reconnect")
    r.denied(c, "suggestBranch", **args)
    rewrite(a, "Count the cosets.", "A different argument.")
    r.wait_for(lambda: "different" in passages(c)[0]["replacement"])
    assert "overlap" in passages(c)[0]["blocked"]
    r.denied(c, "suggestBranch", **args)
    stale = dict(args, token=exercise["token"])
    rewrite(c, question, "Decide whether $aH$")
    r.denied(c, "suggestBranch", **stale, explicit=True)
    conflict = passages(c)[1]
    assert conflict["conflict"] and not conflict["blocked"]
    conflict_args = dict(args, token=conflict["token"])
    r.denied(c, "suggestBranch", **conflict_args)
    rewrite(a, "Verify that", "Check whether")
    r.wait_for(lambda: passages(c)[1]["token"] != conflict["token"])
    r.denied(c, "suggestBranch", **conflict_args, explicit=True)
    conflict_args["token"] = passages(c)[1]["token"]
    c.request("suggestBranch", **conflict_args, explicit=True)
    r.denied(c, "suggestBranch", **conflict_args, explicit=True)
    assert "Decide whether" in (c.path / path).read_text() and "Check whether" in (a.path / path).read_text()
    print("ok  Fork-relative suggestions, stale conflicts, Unicode, staged Git, offline review and reconnect", flush=True)


if __name__ == "__main__":
    isolated(moved_while_paused)
    isolated(drafts)
    isolated(checkout_guards)
    isolated(offline_names)
    isolated(compare_passages)
