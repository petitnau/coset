#!/usr/bin/env python3
"""Commit across macOS and a Qt guest while both clients edit a single line."""
import json
import os
from pathlib import Path
import subprocess
import sys

from interop import ORIGINAL, Writer, edit, main_id, qa_tool, qt_environment, r, test_binary, wait
from history import connect, isolated, merged
from shared_git import commit, git, invite_editor, repository, reserve_project, staged, wait as received

STAGED = "Prova α. " + ORIGINAL
LIVE = "Lemma β. " + STAGED


def qt_peer(temp):
    r.EXE = qa_tool("coset")
    r.ENV.update(qt_environment(temp))
    path = temp / ("Windows prova λ" if os.name == "nt" else "Linux")
    path.mkdir()
    member, initial = json.loads(input())
    writer = Writer(connect(path, member))
    seconds = 180 if os.environ.get("COSET_TEST_EMULATED") == "1" else 18
    received(writer, initial, timeout=seconds)
    merged([writer], STAGED)
    assert git(path, "branch", "--show-current") == "trunk"
    assert not git(path, "diff", "--cached")
    key = main_id(writer)
    edit(writer, key, 0, "Lemma β. ")
    merged([writer], LIVE)
    git(path, "add", "main.tex")
    original = git(path, "write-tree")
    print("editing", flush=True)
    first = input()
    r.wait_for(lambda: writer.request("status")["sharedGit"].get("review"), timeout=seconds)
    review = writer.request("previewGitUpdate")
    assert review["shared"] == first and review["saved"] == ["main.tex"]
    assert git(path, "rev-parse", "HEAD") == initial and git(path, "write-tree") == original
    writer.request("applyGitUpdate", token=review["token"])
    received(writer, first, timeout=seconds)
    assert git(path, "rev-parse", review["backup"] + "^{tree}") == original
    assert git(path, "show", "HEAD:main.tex") == STAGED
    assert git(path, "rev-parse", "HEAD^") == initial
    assert r.public_file(path) == LIVE
    second = commit(writer, "Bruno")
    received(writer, second, timeout=seconds)
    print("committed", flush=True)
    assert input() == second
    writer.request("createBranch", name="alternate")
    received(writer, second, timeout=seconds)
    edit(writer, key, 0, "Proof. ")
    child = commit(writer, "Bruno")
    received(writer, child, timeout=seconds)
    print("branched", flush=True)
    assert input() == child
    print("complete", flush=True)


def mac(temp, wrapper, windows=False):
    r.EXE = Path(".build/check-service/release/coset").resolve(strict=True)
    test_binary(r.EXE)
    test_binary(Path(".build/DirectorySmoke"))
    store = temp / "relay.sqlite"
    requested = int(os.environ.get("COSET_TEST_PORT", "0")) if windows else 0
    assert requested == 0 or 1024 < requested < 65536
    _, port = r.relay(store, requested)
    assert port.isdecimal() and 1024 < int(port) < 65536
    directory, _ = r.fixture(store)
    path = temp / "Mac"
    path.mkdir()
    (path / "main.tex").write_text(ORIGINAL)
    owner = Writer(r.Client(path))
    initial = repository(owner, "trunk")
    plan = owner.request("previewProjectShare", username="ada")
    assert plan["commits"] == 1 and [b["name"] for b in plan["branches"]] == ["trunk"]
    seed = owner.request("prepareShare", username="ada", name="Field", gitReview=plan["token"])
    owner.request(**reserve_project(directory, seed))
    merged([owner], ORIGINAL)
    received(owner, initial)
    member = invite_editor(directory)
    edit(owner, main_id(owner), 0, "Prova α. ")
    merged([owner], STAGED)
    git(path, "add", "main.tex")
    reviewed = staged(owner, "Ada")
    if windows:
        # Same private stdin/stdout launcher contract as coauthors.py.
        launch = [wrapper, port]
    else:
        command = f"cd ~/src/coset && COSET_TEST_PORT={port} python3 -B linux/tests/commits.py --qt-peer"
        launch = [wrapper, "-o", "ExitOnForwardFailure=yes", "-R", f"127.0.0.1:{port}:127.0.0.1:{port}", command]
    peer = subprocess.Popen(launch, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    seconds = 345 if os.environ.get("COSET_TEST_EMULATED") == "1" else 30
    try:
        # Send only ephemeral fixture access, over the private channel.
        peer.stdin.write(json.dumps([member, initial]).encode() + b"\n")
        wait(peer, "editing", seconds)
        merged([owner], LIVE)
        first = owner.request("commitGit", **reviewed)["commit"]
        received(owner, first)
        peer.stdin.write(first.encode() + b"\n")
        wait(peer, "committed", seconds)
        r.wait_for(lambda: git(path, "rev-parse", "HEAD") != first, timeout=20)
        second = git(path, "rev-parse", "HEAD")
        received(owner, second)
        assert git(path, "rev-parse", "HEAD^") == first
        assert git(path, "log", "-2", "--format=%an") == "Bruno\nAda"
        assert not git(path, "branch", "--list", "coset-saved-*")
        assert r.public_file(path) == LIVE and not git(path, "status", "--porcelain")
        peer.stdin.write(second.encode() + b"\n")
        wait(peer, "branched", seconds)
        r.wait_for(lambda: "alternate" in owner.branches()
                   and git(path, "branch", "--list", "alternate")
                   and git(path, "rev-parse", "alternate") != second, timeout=20)
        child = git(path, "rev-parse", "alternate")
        received(owner, child, "refs/heads/alternate")
        assert git(path, "rev-parse", "HEAD") == second
        assert git(path, "rev-parse", "alternate^") == second
        assert r.public_file(path) == LIVE
        peer.stdin.write(child.encode() + b"\n")
        wait(peer, "complete", seconds)
        assert peer.wait(15) == 0
        guest = "Windows" if windows else "Ubuntu"
        print(f"PASS  Mac and {guest} shared the paper with Git, reviewed an overlap and exchanged exact commits")
    finally:
        if peer.poll() is None:
            peer.stdin.close()
            try:
                peer.wait(12)
            except subprocess.TimeoutExpired:
                r.stop(peer)


if __name__ == "__main__":
    windows = len(sys.argv) == 3 and sys.argv[1] == "--windows"
    if not __debug__ or (len(sys.argv) != 2 and not windows):
        raise SystemExit("Run python3 -B linux/tests/commits.py [--windows] PATH_TO_GUEST_LAUNCHER")
    r.ENV.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    if sys.argv[1] in ("--qt-peer", "--linux-peer"):
        isolated(qt_peer)
    else:
        def owner_test(path):
            r.ENV.update(COSET_HOME=str(path / "state"), HOME=str(path))
            mac(path, Path(sys.argv[-1]).resolve(strict=True), windows)

        isolated(owner_test)
