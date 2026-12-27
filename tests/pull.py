#!/usr/bin/env python3
"""A local Git fast-forward enters the currently reviewed live branch once."""
import os
from branches import Writer, repository
from checkout import git
from history import connect, edit, isolated, merged
import replicas as r


def remote(tmp, writer):
    server = tmp / "test remote.git"
    peer = tmp / "Other checkout"
    git(tmp, "init", "--bare", "-b", "trunk", server)
    git(writer.path, "remote", "add", "origin", server)
    git(writer.path, "push", "-u", "origin", "trunk")
    git(tmp, "clone", server, peer)
    return peer


def publish(writer, peer, text):
    (peer / "main.tex").write_text(text)
    git(peer, "add", "-A")
    git(peer, "commit", "-m", "New draft")
    git(peer, "push")
    git(writer.path, "fetch", "origin")
    return approval(writer)


def approval(writer):
    git_dir = writer.path
    return dict(seq=writer.request("flush")["seq"], branch="trunk", head=git(git_dir, "rev-parse", "HEAD"),
                remote="origin", address=git(git_dir, "remote", "get-url", "origin"), remoteBranch="trunk",
                tip=git(git_dir, "rev-parse", "refs/remotes/origin/trunk"))


def refuse(w, plan, reason):
    before = (git(w.path, "rev-parse", "HEAD"), git(w.path, "ls-files", "-s"), r.public_file(w.path))
    try:
        w.request("pullGit", **plan)
    except AssertionError as error:
        assert reason in str(error), error
    else:
        raise AssertionError(f"Expected pull to refuse {reason}")
    assert (git(w.path, "rev-parse", "HEAD"), git(w.path, "ls-files", "-s"), r.public_file(w.path)) == before


def local(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    path = tmp / "Paper"
    path.mkdir()
    (path / "main.tex").write_text("First")
    w = Writer(r.Client(path))
    w.request("flush")
    repository(w, "trunk")
    peer = remote(tmp, w)
    stale = publish(w, peer, "Second")
    plan = publish(w, peer, "Third")
    refuse(w, stale, "changed during review")
    for changed in [dict(address="/elsewhere"), dict(branch="wrong"), dict(head="HEAD"), dict(tip="HEAD")]:
        refuse(w, {**plan, **changed}, "changed during review")
    refuse(w, {**plan, "seq": plan["seq"] - 1}, "live draft changed")
    (path / "draft.dat").write_text("Untracked")
    plan = approval(w)
    refuse(w, plan, "Review external")
    git(path, "add", "draft.dat")
    refuse(w, plan, "Review external")
    git(path, "restore", "--staged", "--", "draft.dat")
    (path / "draft.dat").unlink()
    plan = approval(w)
    git(path, "rm", "--cached", "main.tex")
    refuse(w, plan, "local changes")
    git(path, "restore", "--staged", "--", "main.tex")
    git(path, "update-index", "--assume-unchanged", "main.tex")
    refuse(w, plan, "hidden")
    git(path, "update-index", "--no-assume-unchanged", "main.tex")
    (path / ".git" / "MERGE_HEAD").write_text(plan["head"] + "\n")
    refuse(w, plan, "current Git operation")
    (path / ".git" / "MERGE_HEAD").unlink()
    # Ignore rules must not let Pull overwrite a local, ignored copy.
    (path / ".git" / "info" / "exclude").write_text("private.md\n")
    (path / "private.md").write_text("Private")
    (peer / "private.md").write_text("Different")
    plan = publish(w, peer, "Fourth")
    refuse(w, plan, "Review external")
    assert (path / "private.md").read_text() == "Private"
    (path / "private.md").unlink()
    (peer / "bad.tex").write_bytes(b"bad\0text")
    plan = publish(w, peer, "Fifth")
    refuse(w, plan, "UTF-8")
    (peer / "bad.tex").unlink()
    (peer / "link.tex").symlink_to("main.tex")
    plan = publish(w, peer, "Sixth")
    refuse(w, plan, "symbolic link")
    (peer / "link.tex").unlink()
    (peer / "refs.bib").write_text("@book{coset}\n")
    plan = publish(w, peer, "Seventh")
    started = plan["seq"]
    result = w.request("pullGit", **plan)
    assert not result.get("warning"), result
    assert git(path, "rev-parse", "HEAD") == plan["tip"] and r.public_file(path) == "Seventh"
    assert git(path, "status", "--porcelain") == ""
    assert {file["path"] for file in w.request("files")["files"]} == {"main.tex", "private.md", "refs.bib"}
    assert w.request("flush")["seq"] == result["status"]["seq"] > started
    refuse(w, plan, "live draft changed")
    (path / "main.tex").write_text("Local history")
    r.import_reviewed(w, "main.tex")
    git(path, "commit", "-am", "Diverge")
    plan = publish(w, peer, "Eighth")
    refuse(w, plan, "fast-forward")
    print("ok  Pull checks the reviewed tips, dirty index, ignored files, paths and ancestry", flush=True)


def collaboration(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    a_path, b_path = [tmp / letter for letter in "ab"]
    a_path.mkdir()
    b_path.mkdir()
    db = tmp / "relay.sqlite"
    r.relay(db)
    _, access = r.fixture(db)
    a = Writer(connect(a_path, access["a"]))
    b = Writer(connect(b_path, access["b"]))
    first = "The field is quiet."
    merged([a, b], first)
    repository(a, "trunk")
    peer = remote(tmp, a)
    plan = publish(a, peer, "Incoming text")
    a.request("pause")
    r.wait_for(lambda: not a.request("status")["sync"]["online"])
    refuse(a, plan, "finish syncing")
    a.request("resume")
    merged([a, b], first)
    key = b.request("files")["files"][0]["id"]
    edit(b, key, 0, "Coauthor.\n")
    merged([a, b], "Coauthor.\n" + first)
    refuse(a, plan, "live draft changed")
    assert not (b.path / ".git").exists()
    git(a.path, "commit", "-am", "Coauthor edit")
    # Bring the remote forward without losing the live passage.
    git(peer, "fetch", a.path, "trunk")
    git(peer, "merge", "--no-edit", "-s", "ours", "FETCH_HEAD")
    plan = publish(a, peer, "Coauthor.\n" + first + "\nReviewed proof.")
    merged([a, b], "Coauthor.\n" + first)
    result = a.request("pullGit", **plan)
    assert not result.get("warning"), result
    merged([a, b], "Coauthor.\n" + first + "\nReviewed proof.")
    assert not (b.path / ".git").exists() and a.active == b.active == ""
    assert git(a.path, "rev-parse", "HEAD") == plan["tip"] and git(a.path, "status", "--porcelain") == ""
    print("ok  Pull waits for sync, refuses a stale approval and delivers the reviewed paper to a coauthor", flush=True)

    committed = plan["tip"]
    paper = r.public_file(b.path)
    a.request("createBranch", name="proof")
    r.wait_for(lambda: "proof" in b.branches() and a.synced() and b.synced(), msg="live proof fork")
    private = paper + "\nFor the proof branch only."
    proposal = {**publish(a, peer, private), "branch": "proof"}
    # A stale main-window approval cannot follow a branch switch, even when
    # both branches started at the same local Git commit.
    r.denied(a.client, "pullGit", branchID="", **proposal)
    assert r.public_file(a.path) == paper and git(a.path, "rev-parse", "HEAD") == committed
    result = a.request("pullGit", **proposal)
    assert not result.get("warning"), result
    merged([a], private)
    merged([b], paper)
    assert a.active and not b.active and not (b.path / ".git").exists()
    assert git(a.path, "rev-parse", "refs/heads/trunk") == committed
    assert git(a.path, "rev-parse", "refs/heads/proof") == proposal["tip"]
    b.choose("proof")
    merged([a, b], private)
    a.choose("main")
    merged([a], paper)
    assert git(a.path, "branch", "--show-current") == "trunk"
    assert git(a.path, "status", "--porcelain") == ""
    print("ok  Pull follows the selected live draft and leaves the other checkout and Git branch alone", flush=True)

    # A Git revert can deliberately restore an old projection. Its approval
    # must expire immediately after importing the exact bytes in the pull.
    b.choose("main")
    merged([a, b], paper)
    review = publish(a, peer, first)
    result = a.request("pullGit", **review)
    assert not result.get("warning"), result
    merged([a, b], first)
    edit(b, key, 0, "A new proof.\n")
    merged([a, b], "A new proof.\n" + first)
    (a.path / "main.tex").write_text(first)
    status = a.request("flush")
    assert len(status["reviews"]) == 1, "The reviewed pull trusted a later stale external save"
    assert r.public_file(a.path) == first
    row = status["reviews"][0]
    pair = a.request("compareExternal", id=key, review=row["token"])
    a.request("resolveExternal", id=key, review=row["token"], version=pair["version"], decision="keep")
    merged([a, b], "A new proof.\n" + first)
    print("ok  An approved Git revert does not authorize later stale saves of the same text", flush=True)


if __name__ == "__main__":
    isolated(local)
    isolated(collaboration)
