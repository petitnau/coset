#!/usr/bin/env python3
"""Real Git and two independent writers. No external repositories or accounts."""
from contextlib import closing
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
from unittest.mock import patch

from branches import Writer, repository
from checkout import git
from history import isolated, connect, edit, merged
import replicas as r
import merges
import pull


def state(w):
    return w.request("status")["sharedGit"]


def wait(w, tip=None, ref="HEAD", timeout=18):
    def done():
        s = state(w)
        if s["error"].startswith("Waiting for the shared draft"):
            return False
        if s["error"]:
            raise AssertionError((w.path.name, s))
        if not (s["enabled"] and s["tag"] and not s["queued"] and not s["busy"] and not s["following"]):
            return False
        try:
            return not tip or git(w.path, "rev-parse", "--verify", ref) == tip
        except subprocess.CalledProcessError:
            # The live fork can arrive before its separate Git record.
            if ref.startswith("refs/heads/"):
                return False
            raise
    r.wait_for(done, timeout=timeout, msg="shared Git at " + w.path.name + " " + ref)


def setup(tmp, *, members=None):
    r.ENV.update(COSET_HOME=str(tmp/"private"), GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1",
                 HOME=str(tmp))
    paths = [tmp/"Paper", tmp/"Other writer"]
    for path in paths:
        path.mkdir()
    db = tmp/"relay.sqlite"
    server, port = r.relay(db)
    _, access = r.fixture(db)
    if members is not None:
        members.update(access)
    a, b = [Writer(connect(path, access[key])) for path, key in zip(paths, ("a", "b"))]
    text = "The field is quiet."
    merged([a,b], text)
    key = a.request("files")["files"][0]["id"]
    tip = repository(a, "trunk")
    assert state(a)["canShare"] and not state(a)["enabled"]
    assert not (b.path/".git").exists()
    git(a.path, "branch", "my-notes")
    plan = a.request("previewGitShare")
    assert plan["branches"] == [{"id":"", "name":"trunk", "commit":tip}]
    a.request("shareGit", token=plan["token"])
    wait(a,tip)
    wait(b,tip)
    assert git(b.path, "branch", "--show-current") == "trunk"
    assert git(b.path, "branch", "--list", "my-notes") == ""
    assert git(b.path, "remote") == ""
    assert git(b.path, "status", "--porcelain") == ""
    return a,b,key,text,tip,server,port,db


def staged(w,name):
    return dict(branch=git(w.path, "branch", "--show-current"), head=git(w.path, "rev-parse", "HEAD"),
                author=name, email=name.lower()+"@example.invalid", message="Chapter by " + name,
                index=git(w.path, "diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-renames",
                          "--ignore-submodules=none", "--raw", "--no-abbrev", "-z", "--"))


def commit(w,name):
    git(w.path, "add", "main.tex")
    return w.request("commitGit", **staged(w,name))["commit"]


def mark(w):
    p = w.path/"main.tex"
    s = w.request("flush")
    assert not s["reviews"] and not s["error"],s.get("error")
    return p.stat().st_ino,p.stat().st_mtime_ns,p.read_bytes(),s["seq"]


def reserve_project(directory, seed):
    directory.stdin.write("publish\n" + json.dumps(seed) + "\n")
    directory.stdin.flush()
    packet = json.loads(directory.stdout.readline())
    assert packet["gitReview"] == seed["gitReview"]
    return packet


def invite_editor(directory):
    directory.stdin.write("invite\n")
    directory.stdin.flush()
    return json.loads(directory.stdout.readline())


def initial_publication(tmp):
    """Reserve a real room, cut the connection, restart and invite a reader."""
    r.ENV.update(COSET_HOME=str(tmp/"private"), HOME=str(tmp))
    db = tmp/"relay.sqlite"
    server,port = r.relay(db)
    directory,_ = r.fixture(db)
    folder,peer = tmp/"Existing",tmp/"Reader"
    folder.mkdir()
    peer.mkdir()
    original = "A live chapter."
    (folder/"main.tex").write_text(original)
    a = Writer(r.Client(folder))
    def preview():
        return a.request("previewProjectShare", username="ada")
    def prepare(plan):
        return a.request("prepareShare", username="ada", name="Notes", gitReview=plan["token"])
    empty = preview()
    assert empty["commits"] == 0 and not empty["branches"] and not empty["enclosing"]
    git(folder,"init","-b","trunk")
    assert preview()["commits"] == 0
    git(folder,"add","main.tex")
    git(folder,"commit","-m","Start")
    r.denied(a,"prepareShare",username="ada",name="Notes",gitReview=empty["token"])
    r.denied(a,"prepareShare",username="bruno",name="Notes",gitReview=preview()["token"])
    # A private ref with a unique, otherwise unreachable object.
    tree = git(folder,"rev-parse","HEAD^{tree}")
    private = git(folder,"commit-tree",tree,"-m","Only on this computer")
    git(folder,"branch","private-notes",private)
    git(folder,"remote","add","origin",str(tmp/"not-shared"))
    plan = preview()
    assert plan["commits"] == 1 and [b["name"] for b in plan["branches"]] == ["trunk"]
    assert a.request("status")["sync"]["mode"] == "local"
    seed = prepare(plan)
    packet = reserve_project(directory, seed)
    without_review = {k:v for k,v in packet.items() if k != "gitReview"}
    r.denied(a,**without_review)
    git(folder,"commit","--allow-empty","-m","Another program committed")
    r.denied(a,**packet)
    assert a.request("status")["sync"]["mode"] == "local"
    updated = preview()
    assert updated["commits"] == 2 and updated["token"] != plan["token"]
    retry = prepare(updated)
    assert retry["room"] == packet["room"] and retry["through"] == packet["through"]
    r.denied(a,**packet)
    packet["gitReview"] = updated["token"]
    approved = git(folder,"rev-parse","HEAD")
    r.stop(server)
    a.request(**packet)
    assert state(a)["enabled"] and state(a)["queued"]
    a.client.close()
    # A new terminal commit after approval is not in the queue.
    git(folder,"commit","--allow-empty","-m","Later local work")
    newest = git(folder,"rev-parse","HEAD")
    a = Writer(r.Client(folder))
    assert state(a)["queued"]
    r.relay(db,port)
    r.wait_for(lambda: a.synced() and state(a)["tag"] and not state(a)["queued"], timeout=25)
    b = Writer(connect(peer, invite_editor(directory)))
    wait(b, approved)
    merged([a,b], original)
    assert git(folder,"rev-parse","HEAD") == newest
    assert git(peer,"branch","--list","private-notes") == "" and not git(peer,"remote")
    for oid in [private,newest]:
        try:
            git(peer,"cat-file","-t",oid)
        except subprocess.CalledProcessError:
            continue
        raise AssertionError("Unapproved commits reached the other repository")
    r.denied(a,"previewProjectShare", username="ada")
    print("ok  One project review, stale approval, offline restart, exact tips and private refs",flush=True)


def project_limits(tmp):
    r.ENV.update(COSET_HOME=str(tmp/"private"), HOME=str(tmp))
    parent = tmp/"Larger"
    paper = parent/"Paper"
    paper.mkdir(parents=True)
    git(parent,"init","-b","main")
    git(parent,"commit","--allow-empty","-m","Unrelated")
    (paper/"main.tex").write_text("Local paper")
    a = Writer(r.Client(paper))
    plan = a.request("previewProjectShare",username="ada")
    assert plan["enclosing"] and plan["commits"] == 0 and not plan["branches"]
    fresh = tmp/"Empty"
    fresh.mkdir()
    (fresh/"main.tex").write_text("Local paper")
    b = Writer(r.Client(fresh))
    tip = repository(b)
    shallow = fresh/".git/shallow"
    shallow.write_text(tip+"\n")
    r.denied(b,"previewProjectShare",username="ada")
    shallow.unlink()
    # Excluded from the live paper, but part of the actual Git transfer.
    (fresh/"large.bin").write_bytes(os.urandom(24 * 1024 * 1024 + 1))
    git(fresh,"add","large.bin")
    git(fresh,"commit","-m","Large object")
    r.denied(b,"previewProjectShare",username="ada")
    assert b.request("status")["sync"]["mode"] == "local"
    print("ok  No parent-repository disclosure, shallow or oversized initial transfer",flush=True)


def live(tmp):
    a,b,key,text,tip,server,port,db = setup(tmp)
    print("ok  Fresh writer receives only approved branches with the original commit IDs",flush=True)
    edit(b,key,0,"Theorem. ")
    stage = "Theorem. "+text
    merged([a,b],stage)
    git(a.path,"add","main.tex")
    plan = staged(a,"Ada")
    edit(b,key,0,"Proof. ")
    work = "Proof. "+stage
    merged([a,b],work)
    before = mark(a),mark(b)
    first = a.request("commitGit",**plan)["commit"]
    wait(a,first)
    wait(b,first)
    assert before==(mark(a),mark(b))
    assert git(b.path,"show","HEAD:main.tex")==stage
    assert git(a.path,"diff")==git(b.path,"diff") and git(a.path,"diff")
    assert not git(a.path,"diff","--cached")
    second = commit(b,"Bruno")
    wait(b,second)
    wait(a,second)
    assert before==(mark(a),mark(b))
    assert git(a.path,"rev-parse","HEAD^")==first
    assert git(b.path,"rev-parse","HEAD^^")==tip
    assert git(a.path,"log","-2","--format=%an")=="Bruno\nAda"
    print("ok  Commit while the other writer edits the same line. Shared parents, authors and no disk rewrite",flush=True)
    peer=pull.remote(tmp,a)
    assert git(peer,"rev-parse","HEAD")==second and git(b.path,"remote")==""
    incoming = "New from an external remote."
    plan = pull.publish(a,peer,incoming)
    a.request("pullGit",**plan)
    merged([a,b],incoming)
    wait(a,plan["tip"])
    wait(b,plan["tip"])
    assert git(b.path,"status","--porcelain")==""
    print("ok  External push publishes both writers. Reviewed pull shares the exact remote commit and live text",flush=True)
    a.request("createBranch",name="proof")
    r.wait_for(lambda:"proof" in b.branches())
    wait(a,plan["tip"])
    wait(b,plan["tip"],"refs/heads/proof")
    edit(a,key,0,"Lemma. ")
    child=commit(a,"Ada")
    wait(a,child)
    wait(b,child,"refs/heads/proof")
    assert git(b.path,"rev-parse","HEAD")==plan["tip"] and r.public_file(b.path)==incoming
    b.choose("proof")
    merged([a,b],"Lemma. "+incoming)
    assert git(b.path,"status","--porcelain")==""
    print("ok  An inactive Git branch advances without switching the coauthor",flush=True)
    b.client.close()
    r.stop(server)
    r.wait_for(lambda:not a.request("status")["sync"]["online"])
    edit(a,key,0,"Offline. ")
    offline=commit(a,"Ada")
    assert state(a)["queued"]
    a.client.close()
    r.relay(db,port)
    a,b=[Writer(connect(w.path)) for w in (a,b)]
    wait(a,offline)
    wait(b,offline)
    merged([a,b],"Offline. Lemma. "+incoming)
    assert git(b.path,"rev-parse","HEAD^")==child
    with closing(sqlite3.connect(db)) as sql:
        packs=sql.execute("SELECT data FROM git_history").fetchall()
        assert len(packs)==7,len(packs)
        for packet, in packs:
            assert all(value not in packet for value in (b"Chapter by",b"main.tex",b"trunk",b"proof",child.encode()))
    print("ok  Offline proposal survives both restarts. Relay has opaque history separated from paper edits",flush=True)


def existing(tmp):
    """Joining a paper with one's own Git checkout requires explicit consent."""
    r.ENV.update(COSET_HOME=str(tmp/"private"), GIT_CONFIG_GLOBAL=os.devnull,
                 GIT_CONFIG_NOSYSTEM="1", HOME=str(tmp))
    db = tmp/"relay.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    paths = [tmp/name for name in ("Owner", "Local stage", "Private commit")]
    for path in paths:
        path.mkdir()
    a, b, c = [Writer(connect(path, access[name])) for path, name in zip(paths, "abc")]
    text = "The field is quiet."
    merged([a, b, c], text)
    key = a.request("files")["files"][0]["id"]
    root = repository(a, "trunk")
    for w in (b, c):
        git(w.path, "init", "-b", "local-title")
        git(w.path, "remote", "add", "just-here", str(a.path))
        git(w.path, "fetch", "just-here", "trunk")
        git(w.path, "update-ref", "refs/heads/local-title", root)
        git(w.path, "read-tree", root)
        w.request("flush")
        assert not git(w.path, "status", "--porcelain")
    git(c.path, "commit", "--allow-empty", "-m", "Private")
    private = git(c.path, "rev-parse", "HEAD")
    edit(a, key, 0, "Work. ")
    merged([a, b, c], "Work. " + text)
    git(b.path, "add", "main.tex")
    index = git(b.path, "write-tree")
    git(a.path, "commit", "-am", "Chapter")
    tip = git(a.path, "rev-parse", "HEAD")
    edit(b, key, 0, "Newer. ")
    merged([a, b, c], "Newer. Work. " + text)
    before = mark(b), mark(c)
    a.request("shareGit", token=a.request("previewGitShare")["token"])
    wait(a, tip)
    for w, head in ((b, root), (c, private)):
        r.wait_for(lambda: state(w)["available"])
        assert not state(w)["enabled"] and git(w.path, "rev-parse", "HEAD") == head
        w.request("followGit")
    wait(b, tip)
    r.wait_for(lambda: state(c)["review"], timeout=15)
    assert git(b.path, "write-tree") == index and before == (mark(b), mark(c))
    plan = c.request("previewGitUpdate")
    assert plan["diverged"] and plan["shared"] == tip and plan["local"] == private
    assert "Chapter" in plan["sharedTitle"] and "Private" in plan["localTitle"]
    assert git(c.path, "rev-parse", "HEAD") == private and not git(c.path, "branch", "--list", plan["backup"])
    assert not git(b.path, "diff", "--cached") and git(b.path, "diff")
    latest = commit(b, "Bruno")
    wait(a, latest)
    wait(b, latest)
    assert git(a.path, "rev-parse", "HEAD^") == tip and not git(a.path, "remote")
    assert git(b.path, "branch", "--show-current") == "local-title"
    assert git(b.path, "remote") == "just-here" and before == (mark(b), mark(c))
    edit(a, key, 0, "Later. ")
    merged([a, b, c], "Later. Newer. Work. " + text)
    assert git(c.path, "rev-parse", "HEAD") == private
    r.wait_for(lambda: state(c)["head"] == latest and state(c)["review"], timeout=18)
    r.denied(c, "applyGitUpdate", token=plan["token"])
    newer = c.request("previewGitUpdate")
    assert newer["shared"] == latest and newer["token"] != plan["token"]
    git(c.path, "add", "main.tex")
    r.denied(c, "applyGitUpdate", token=newer["token"])
    updated = c.request("previewGitUpdate")
    assert updated["stagedDiff"] and updated["backup"] and updated["token"] != newer["token"]
    assert not git(c.path, "branch", "--list", "coset-saved-*")
    stamp = mark(c)
    result = c.request("applyGitUpdate", token=updated["token"])
    assert result["backup"] == updated["backup"]
    wait(c, latest)
    assert mark(c) == stamp and git(c.path, "remote") == "just-here"
    assert git(c.path, "rev-parse", result["backup"] + "^") == private
    assert git(c.path, "show", result["backup"] + ":main.tex") == "Later. Newer. Work. " + text
    assert git(c.path, "branch", "--show-current") == "local-title"
    assert not git(c.path, "diff", "--cached") and git(c.path, "diff")
    assert not git(a.path, "branch", "--list", "coset-saved-*")
    print("ok  Existing clones opt in, reject stale reviews and keep separate commits and staging on a local branch", flush=True)


def parallel_branches(tmp):
    a, b, key, _, tip, _, _, db = setup(tmp)
    a.request("createBranch", name="alternate")
    r.wait_for(lambda: "alternate" in b.branches())
    wait(a, tip)
    wait(b, tip, "refs/heads/alternate")
    for first, second in ((a, b), (b, a)):
        a.request("pause")
        b.request("pause")
        edit(a, key, 0, "Proof. ")
        edit(b, key, 0, "Lemma. ")
        commits = {a: commit(a, "Ada"), b: commit(b, "Bruno")}
        edit(a, key, 0, "Later A. ")
        edit(b, key, 0, "Later B. ")
        before = mark(a)[:3], mark(b)[:3]
        assert state(a)["queued"] and state(b)["queued"]
        first.request("resume")
        wait(first, commits[first])
        second.request("resume")
        for writer in (a, b):
            wait(writer, commits[a], "refs/heads/alternate")
            wait(writer, commits[b], "refs/heads/trunk")
            assert git(writer.path, "rev-parse", "HEAD") == commits[writer]
            assert not git(writer.path, "diff", "--cached") and git(writer.path, "diff")
        assert before == (mark(a)[:3], mark(b)[:3])
    with closing(sqlite3.connect(db)) as sql:
        # One initial share, one fork and four independent commits.
        assert sql.execute("SELECT COUNT(*) FROM git_history").fetchone() == (6,)
    print("ok  Offline commits on different branches preserve both tips and both newer drafts", flush=True)


def race(tmp):
    a,b,key,text,tip,_,_,db=setup(tmp)
    edit(a,key,0,"Working. ")
    merged([a,b],"Working. "+text)
    a.request("pause")
    b.request("pause")
    first = commit(a,"Ada")
    losing = commit(b,"Bruno")
    assert first!=losing
    a.request("resume")
    wait(a,first)
    b.request("resume")
    wait(b,first)
    assert git(b.path,"rev-parse","HEAD^")==tip and not git(b.path,"diff","--cached")
    assert not state(b)["draft"]
    assert git(b.path,"rev-parse", "refs/coset/"+b.request("status")["sync"]["room"]+"/pending")==losing
    edit(a,key,0,"More. ")
    merged([a,b],"More. Working. "+text)
    assert git(b.path,"diff") and not git(b.path,"diff","--cached")
    with closing(sqlite3.connect(db)) as sql:
        assert sql.execute("SELECT count(*) FROM git_history").fetchone()==(2,)
    print("ok  Identical concurrent stages produce one shared commit and no duplicate or restaging",flush=True)


def extra(w, path):
    # A Git-only path staged directly in the index. No file in the paper
    # folder can be read to reconstruct this private choice.
    blob = git(w.path, "hash-object", "-w", "main.tex")
    git(w.path, "update-index", "--add", "--cacheinfo", "100755", blob, path)
    return blob


def distinct(tmp):
    a, b, key, text, tip, _, _, db = setup(tmp)
    edit(a, key, 0, "Lemma. ")
    merged([a, b], "Lemma. " + text)
    a.request("pause")
    b.request("pause")
    first = commit(a, "Ada")
    path = "Notes λ/author's draft"
    original = extra(b, path)
    proposal = staged(b, "Bruno")
    second = b.request("commitGit", **proposal)["commit"]
    a.request("resume")
    wait(a, first)
    b.request("resume")
    wait(b, first)
    assert git(b.path, "rev-parse", "HEAD^") == tip
    assert git(b.path, "rev-parse", ":" + path) == original
    assert git(b.path, "ls-files", "-s", path).startswith("100755 ")
    assert git(b.path, "rev-parse", second + ":" + path) == original
    assert state(b)["draft"]["message"] == proposal["message"]
    assert staged(b, "Bruno")["index"] == proposal["index"]
    assert not git(a.path, "ls-files", path)
    # Reopen while a second review is due. New live edits remain unstaged.
    b.client.close()
    b = Writer(connect(b.path))
    wait(b, first)
    assert state(b)["draft"]["message"] == proposal["message"]
    edit(a, key, 0, "Later. ")
    merged([a, b], "Later. Lemma. " + text)
    stamps = mark(a), mark(b)
    r.denied(b, "commitGit", **proposal)
    approved = b.request("commitGit", **staged(b, "Bruno"))["commit"]
    wait(b, approved)
    wait(a, approved)
    assert not state(b)["draft"] and stamps == (mark(a), mark(b))
    assert git(a.path, "rev-parse", "HEAD^") == first
    assert git(a.path, "show", "HEAD:main.tex") == "Lemma. " + text
    assert git(a.path, "rev-parse", "HEAD:" + path) == original
    assert not (a.path / path).exists() and not (b.path / path).exists()
    with closing(sqlite3.connect(db)) as sql:
        assert sql.execute("SELECT COUNT(*) FROM git_history").fetchone() == (3,)
    print("ok  Independent concurrent stages survive restart, preserving the message and exact executable blob", flush=True)


def outside_history(tmp):
    a, b, _, text, tip, _, _, _ = setup(tmp)
    git(b.path, "commit", "--amend", "--allow-empty", "-m", "Different local parent")
    local = git(b.path, "rev-parse", "HEAD")
    assert local != tip
    before = mark(b)
    plan = b.request("previewGitShare")
    assert plan["diverged"] and plan["shared"] == tip and plan["local"] == local
    assert not plan["stagedDiff"] and not plan["incomingDiff"]
    assert not state(b)["queued"] and state(b)["review"]
    # A branch with the proposed name may have appeared since review.
    # Neither the local head nor the competing name may be overwritten.
    git(b.path, "branch", plan["backup"], tip)
    r.denied(b, "applyGitUpdate", token=plan["token"])
    assert git(b.path, "rev-parse", plan["backup"]) == tip
    assert git(b.path, "rev-parse", "HEAD") == local and not (b.path/".git/index.lock").exists()
    approved = b.request("previewGitUpdate")
    assert approved["backup"] != plan["backup"] and approved["token"] != plan["token"]
    b.request("applyGitUpdate", token=approved["token"])
    wait(b, tip)
    assert git(b.path, "rev-parse", approved["backup"]) == local
    assert git(b.path, "rev-parse", plan["backup"]) == tip
    assert before == mark(b) and r.public_file(b.path) == text
    assert not git(a.path, "branch", "--list", "coset-saved-*")
    print("ok  A private amend opens comparison before sharing. A newly occupied backup name stops the entire update", flush=True)


def special_index(tmp):
    a, b, key, text, tip, _, _, _ = setup(tmp)
    path = b.path / "empty.bin"
    path.write_bytes(b"")
    git(b.path, "add", "-N", "--", path.name)
    original = (b.path / ".git/index").read_bytes()
    edit(a, key, 0, "Lemma. ")
    merged([a, b], "Lemma. " + text)
    shared = commit(a, "Ada")
    wait(a, shared)
    r.wait_for(lambda: state(b)["error"], timeout=18)
    assert "intent-to-add" in state(b)["error"], state(b)
    assert (b.path / ".git/index").read_bytes() == original
    assert git(b.path, "rev-parse", "HEAD") == tip
    git(b.path, "restore", "--staged", "--", path.name)
    # Staged deletion concurrent with an edit, with no working file removal.
    git(b.path, "update-index", "--force-remove", "--", "main.tex")
    r.denied(b, "retryGit")
    assert state(b)["review"]
    plan = b.request("previewGitUpdate")
    assert plan["saved"] == ["main.tex"] and plan["backup"]
    stamp = mark(b)
    b.request("applyGitUpdate", token=plan["token"])
    wait(b, shared)
    assert stamp == mark(b) and path.exists() and not git(b.path, "diff", "--cached")
    assert not git(b.path, "ls-tree", plan["backup"], "--", "main.tex")
    print("ok  Intent-to-add stays intact and a conflicting staged deletion is recoverable without deleting the paper", flush=True)
    extra(a, "one")
    extra(a, "two/nested")
    extra(b, "one/nested")
    extra(b, "two")
    old = git(b.path, "write-tree")
    shared = a.request("commitGit", **staged(a, "Ada"))["commit"]
    wait(a, shared)
    r.wait_for(lambda: state(b)["review"], timeout=18)
    plan = b.request("previewGitUpdate")
    assert sorted(plan["saved"]) == ["one/nested", "two"] and not plan["keptDiff"]
    b.request("applyGitUpdate", token=plan["token"])
    wait(b, shared)
    assert git(b.path, "rev-parse", plan["backup"]+"^{tree}") == old
    assert git(b.path, "write-tree") == git(a.path, "write-tree")
    assert mark(b) == stamp and not (b.path/"one").exists() and not (b.path/"two").exists()
    print("ok  File and directory collisions in both directions keep the original private tree", flush=True)


def overlapping(tmp):
    a, b, key, text, tip, _, _, _ = setup(tmp)
    edit(a, key, 0, "First.\n")
    merged([a, b], "First.\n" + text)
    base = commit(a, "Ada")
    wait(a, base)
    wait(b, base)
    for same in (False, True):
        a.request("pause")
        b.request("pause")
        edit(a, key, 0, "A. ")
        edit(b, key, 0 if same else len("First.\n"), "B. ")
        first = commit(a, "Ada")
        b_stage = r.public_file(b.path)
        git(b.path, "add", "main.tex")
        extra(b, "private.txt")
        second = b.request("commitGit", **staged(b, "Bruno"))["commit"]
        private_tree = git(b.path, "write-tree")
        a.request("resume")
        wait(a, first)
        b.request("resume")
        r.wait_for(lambda: state(b)["review"], timeout=18)
        assert git(b.path, "rev-parse", "HEAD") == base
        assert git(b.path, "write-tree") == private_tree
        preview = b.request("previewGitUpdate")
        assert preview["shared"] == first and not preview["diverged"]
        assert "main.tex" in preview["incomingDiff"] and "main.tex" in preview["stagedDiff"]
        assert "private.txt" in preview["keptDiff"]
        assert (preview["saved"] == ["main.tex"]) == same
        assert bool(preview["backup"]) == same
        r.denied(b, "applyGitUpdate", token="not this review")
        assert not git(b.path, "branch", "--list", "coset-saved-*")
        assert git(b.path, "write-tree") == private_tree and git(b.path, "rev-parse", "HEAD") == base
        # A coauthor editing during the comparison must not invalidate an
        # index-only decision or be included in the eventual commit.
        r.wait_for(lambda: a.synced() and b.synced() and r.public_file(a.path)==r.public_file(b.path))
        newer = r.public_file(a.path) + " Newer."
        edit(a, key, len(r.public_file(a.path)), " Newer.")
        merged([a, b], newer)
        before = mark(a), mark(b)
        b.request("applyGitUpdate", token=preview["token"])
        wait(b, first)
        assert before == (mark(a), mark(b))
        assert git(b.path, "rev-parse", ":private.txt") == git(b.path, "rev-parse", second + ":private.txt")
        if same:
            assert git(b.path, "rev-parse", preview["backup"] + "^{tree}") == private_tree
            assert git(b.path, "rev-parse", preview["backup"] + "^") == base
            assert git(b.path, "show", ":main.tex") == git(a.path, "show", "HEAD:main.tex")
            assert not git(a.path, "branch", "--list", "coset-saved-*")
        else:
            assert git(b.path, "show", ":main.tex") == "A. " + b_stage
            assert "Newer." not in preview["keptDiff"]
        # Reset the disposable Git-only staging area between scenarios.
        git(b.path, "restore", "--staged", "--", ".")
        base = commit(b, "Bruno")
        wait(a, base)
        wait(b, base)
    print("ok  A line-level review keeps independent TeX edits, saves overlapping staging and never touches live text", flush=True)


def rejected(tmp):
    a,b,key,text,tip,_,_,db = setup(tmp)
    # Put an incompressible test object directly in the private index.
    # It never becomes a project file and must not strand the upload queue.
    env = {k:v for k,v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_GLOBAL=os.devnull,GIT_CONFIG_NOSYSTEM="1")
    blob = subprocess.check_output(["/usr/bin/git","hash-object","-w","--stdin"],
                                   input=os.urandom(25*1024*1024),cwd=a.path,env=env).decode().strip()
    git(a.path,"update-index","--add","--cacheinfo","100644",blob,"large.bin")
    a.request("commitGit",**staged(a,"Ada"))
    r.wait_for(lambda:state(a)["error"],timeout=30,msg="bounded transfer refusal")
    assert "24 MiB" in state(a)["error"] and not state(a)["queued"]
    assert git(a.path,"rev-parse","HEAD")==tip and git(a.path,"rev-parse",":large.bin")==blob
    with closing(sqlite3.connect(db)) as sql:
        assert sql.execute("SELECT COUNT(*) FROM git_history").fetchone()==(1,)
    git(a.path,"restore","--staged","--","large.bin")
    a.request("retryGit")
    edit(a,key,0,"Smaller. ")
    merged([a,b],"Smaller. "+text)
    new = commit(a,"Ada")
    wait(a,new)
    wait(b,new)
    assert git(b.path,"ls-tree","HEAD","large.bin")==""
    print("ok  An oversized Git pack stays private, preserves staged content and permits a corrected commit",flush=True)


def private(tmp):
    a,b,key,text,tip,_,_,db = setup(tmp)
    git(b.path,"branch","alternate")
    a.request("createBranch",name="alternate")
    branch = a.active
    r.wait_for(lambda: "alternate" in b.branches())
    wait(a,tip)
    other = "coset-"+branch
    r.wait_for(lambda: b.request("status")["live"]["gitNames"].get(branch)==other)
    wait(b,tip,"refs/heads/"+other)
    edit(a,key,0,"Another draft. ")
    git(a.path,"commit","-am","Private terminal commit")
    private = git(a.path,"rev-parse","HEAD")
    a.request("flush")
    r.denied(a,"createBranch",name="unreviewed")
    a.choose("main")
    plan = merges.preview(a,branch,"")
    assert plan["git"]["mode"]=="fastForward"
    r.denied(a,"mergeBranches",**merges.arguments(plan,commits={}))
    assert r.public_file(a.path)==text
    assert git(b.path,"rev-parse","refs/heads/"+other)==tip
    with closing(sqlite3.connect(db)) as sql:
        assert sql.execute("SELECT COUNT(*) FROM git_history").fetchone()==(2,)
    a.choose("alternate")
    review = a.request("previewGitShare")
    assert review["branches"]==[dict(id=branch,name="alternate",commit=private)]
    git(a.path,"commit","--allow-empty","-m","Updated terminal commit")
    latest = git(a.path,"rev-parse","HEAD")
    r.denied(a,"shareGit",token=review["token"])
    a.request("shareGit",token=a.request("previewGitShare")["token"])
    wait(a,latest)
    wait(b,latest,"refs/heads/"+other)
    assert git(b.path,"rev-parse","refs/heads/"+other+"^")==private
    assert git(b.path,"rev-parse","alternate")==tip
    assert git(b.path,"rev-parse","HEAD")==tip and r.public_file(b.path)==text
    b.choose("alternate")
    assert git(b.path,"branch","--show-current")==other
    merged([a,b],"Another draft. "+text)
    print("ok  A private same-name branch stays separate. Fork, merge and stale approval cannot publish terminal commits",flush=True)


def shared_merge(tmp):
    a,b,key,text,tip,_,_,_ = setup(tmp)
    git(a.path, "config", "user.name", "Reviewer")
    git(a.path, "config", "user.email", "reviewer@example.invalid")
    edit(a,key,len(text),"\nA paragraph.\nAfterword.\n")
    text += "\nA paragraph.\nAfterword.\n"
    merged([a,b],text)
    tip = commit(a,"Ada")
    wait(a,tip)
    wait(b,tip)
    a.request("createBranch",name="alternate")
    branch = a.active
    r.wait_for(lambda: "alternate" in b.branches())
    wait(a,tip)
    wait(b,tip,"refs/heads/alternate")
    edit(a,key,0,"Proof.\n")
    proof = commit(a,"Ada")
    wait(a,proof)
    wait(b,proof,"refs/heads/alternate")
    edit(b,key,len(text),"\nConclusion.")
    base = commit(b,"Bruno")
    wait(b,base)
    wait(a,base,"refs/heads/trunk")
    a.choose("main")
    merged([a,b],text+"\nConclusion.")
    plan = merges.preview(a,branch,"")
    assert plan["git"]["mode"] == "merge"
    result = merges.apply(a,plan,commits={})
    wait(a,result["commit"])
    wait(b,result["commit"])
    merged([a,b],"Proof.\n"+text+"\nConclusion.")
    for writer in (a,b):
        assert git(writer.path,"rev-parse","HEAD^1") == base
        assert git(writer.path,"rev-parse","HEAD^2") == proof
        assert not git(writer.path,"status","--porcelain")
    print("ok  A real two-parent merge reaches both histories with identical commits and a clean checkout",flush=True)


def restored(tmp):
    import recovery
    members = {}
    a,b,key,text,_,server,port,db = setup(tmp,members=members)
    edit(a,key,0,"Archived. ")
    oid = commit(a,"Ada")
    wait(a,oid)
    wait(b,oid)
    merged([a,b],"Archived. "+text)
    room = a.request("status")["sync"]["room"]
    a.client.close()
    b.client.close()
    r.stop(server)
    candidate = tmp / "restored.sqlite"
    approved = tmp / "members.json"
    approved.write_text(json.dumps({room:["ada","bruno","celine"]}))
    with recovery.isolated_keyring():
        public = recovery.fixture_key(tmp)
        archive, authority = tmp / "paper.gpg", tmp / "access.gpg"
        save = ["save", "--store", db, "--recipient", public, "--output"]
        info = recovery.command(*save,archive)
        rights = recovery.command(*save,authority,"--access-only")
        prepare = ["prepare", "--archive",archive, "--sha256",info["sha256"],
                   "--current-access-archive",authority, "--access-sha256",rights["sha256"],
                   "--approved",approved,"--output"]
        recovery.command(*prepare,candidate)
        # A project may disappear from the authority after a snapshot.
        recovery.check_permissions(tmp,db,["--archive",archive,"--sha256",info["sha256"],
                                          "--current-access",db],room)
        with closing(sqlite3.connect(tmp/"deleted.sqlite")) as conn:
            assert conn.execute("SELECT COUNT(*) FROM git_history").fetchone()==(0,)
    r.relay(candidate,port)
    fresh = tmp / "New computer"
    fresh.mkdir()
    c = Writer(connect(fresh,members["c"]))
    merged([c],"Archived. "+text)
    wait(c,oid,timeout=25)
    assert git(fresh,"log","-1","--format=%an") == "Ada"
    edit(c,key,0,"Restored. ")
    new = commit(c,"Celine")
    wait(c,new)
    assert git(fresh,"rev-parse","HEAD^") == oid
    print("ok  Encrypted recovery restores Git on a fresh machine, omits excluded projects and accepts another commit",flush=True)


def compatible(tmp):
    old = Path(os.environ["COSET_TEST_OLD_HELPER"]).resolve(strict=True)
    # 0.4 predates the loopback version label and live branches. Its own
    # helper must issue its activation keys before the schema upgrade.
    version = subprocess.check_output([old, "--version"], text=True).strip()
    assert "loopback only" in version or (version == "coset 0.4.0" and b"COSET_TEST_PORT" in old.read_bytes())
    r.ENV.update(COSET_HOME=str(tmp/"private"),GIT_CONFIG_GLOBAL=os.devnull,GIT_CONFIG_NOSYSTEM="1",
                 HOME=str(tmp))
    db = tmp / "upgrade.sqlite"
    with patch.object(r, "EXE", old):
        server, port = r.relay(db)
        _, members = r.fixture(db)
    for name in ("A","B","C"):
        (tmp/name).mkdir()
    a = Writer(connect(tmp/"A",members["a"]))
    b = connect(tmp / "B", members["b"], legacy=True)
    text = "The field is quiet."
    merged([a,b],text)
    assert not state(a)["supported"]
    key = a.request("files")["files"][0]["id"]
    tip = repository(a)
    r.denied(a,"previewGitShare")
    r.stop(server)
    server,_ = r.relay(db,port)
    r.wait_for(lambda: state(a)["canShare"] and b.synced(),timeout=20)
    a.request("shareGit",token=a.request("previewGitShare")["token"])
    wait(a,tip)
    edit(b,key,0,"From the old client. ")
    text = "From the old client. "+text
    merged([a,b],text)
    head = commit(a,"Ada")
    wait(a,head)
    edit(a,key,0,"From the new client. ")
    text = "From the new client. "+text
    merged([a,b],text)
    assert not (b.path/".git").exists()
    r.stop(server)
    with patch.object(r, "EXE", old):
        server, _ = r.relay(db, port)
    r.wait_for(lambda: not state(a)["supported"] and a.synced() and b.synced(), timeout=20)
    edit(b,key,0,"Rollback. ")
    merged([a,b],"Rollback. "+text)
    r.stop(server)
    r.relay(db,port)
    c = Writer(connect(tmp/"C",members["c"]))
    merged([a,b,c],"Rollback. "+text)
    wait(c,head)
    assert git(c.path,"rev-parse","HEAD^")==tip
    print("ok  Old server, upgrade, older and newer writers, rollback and re-upgrade retain live text and commits",flush=True)


if __name__=="__main__":
    assert __debug__ and "loopback only" in subprocess.check_output([r.EXE,"--version"],text=True)
    isolated(initial_publication)
    isolated(project_limits)
    isolated(live)
    isolated(existing)
    isolated(parallel_branches)
    isolated(race)
    isolated(distinct)
    isolated(overlapping)
    isolated(outside_history)
    isolated(special_index)
    isolated(rejected)
    isolated(private)
    isolated(shared_merge)
    if shutil.which("gpg") and shutil.which("gpgconf"):
        isolated(restored)
    if os.environ.get("COSET_TEST_OLD_HELPER"):
        isolated(compatible)
