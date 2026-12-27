#!/usr/bin/env python3
"""Use the real Mac, Ubuntu and Windows folder clients in one private project.

The host runs two trusted guest launchers. Each takes the local QA relay port
as its sole argument and forwards stdin/stdout to this script with --qt-peer.
Never put the contents of those pipes in arguments or logs.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from interop import ORIGINAL, Writer, edit, main_id, qa_tool, qt_environment, r, test_binary, utf16, wait

FIRST = "Une preuve λ.\n"
LAST = "\nA second proof. 📐"
SHARED = FIRST + ORIGINAL.replace("quiet", "still quiet") + LAST
DRAFT = "A different argument.\n" + SHARED
REVISED = DRAFT + "\nQ.E.D."
MAIN = SHARED + "\nAppendix."


def expect(client, text):
    def ready():
        return r.public_file(client.path) == text and client.synced()

    r.wait_for(ready, timeout=30, msg="the expected paper and upload receipts")
    assert client.request("text", id=main_id(client))["text"] == text


def authors(client):
    key = main_id(client)
    blame = client.request("blame", id=key)
    assert blame["stamp"] == client.request("text", id=key)["stamp"]
    by_id = {v["seq"]: v["author"] for v in blame["revisions"]}
    assert [{by_id[n] for n in line} for line in blame["lines"]] == [
        {"bruno"}, {"ada"}, {"celine"}]


def qt_peer(root):
    r.EXE = qa_tool("coset")
    r.ENV.update(qt_environment(root))
    project = root / "Notes λ"
    project.mkdir()
    access = json.loads(input())
    windows = os.name == "nt"
    assert access["username"] == ("celine" if windows else "bruno")
    client = r.Client(project)
    client.request(**access)
    expect(client, ORIGINAL)
    client.request("pause")
    r.wait_for(lambda: not client.request("status")["sync"]["online"])
    edit(client, main_id(client), utf16(ORIGINAL) if windows else 0, LAST if windows else FIRST)
    assert r.public_file(project) == (ORIGINAL + LAST if windows else FIRST + ORIGINAL)
    client.close()
    print("offline", flush=True)

    assert input() == "resume"
    client = r.Client(project)
    client.request("resume")
    expect(client, SHARED)
    authors(client)
    print("agreed", flush=True)

    writer = Writer(client)
    if windows:
        assert input() == "draft"
        writer.request("createBranch", name="alternate")
        edit(writer, main_id(writer), 0, "A different argument.\n")
        expect(writer, DRAFT)
        print("drafted", flush=True)
    else:
        assert input() == "join"
        r.wait_for(lambda: "alternate" in writer.branches(), timeout=20)
        writer.choose("alternate")
        expect(writer, DRAFT)
        edit(writer, main_id(writer), utf16(DRAFT), "\nQ.E.D.")
    expect(writer, REVISED)
    print("revised", flush=True)
    assert input() == "return"
    assert r.public_file(project) == REVISED
    writer.choose("main")
    expect(writer, MAIN)
    client.close()
    reopened = r.Client(project)
    expect(reopened, MAIN)
    assert not reopened.request("status")["reviews"]
    print("saved", flush=True)


def mac(root, launchers):
    r.EXE = Path(".build/check-service/release/coset").resolve(strict=True)
    test_binary(r.EXE)
    test_binary(Path(".build/DirectorySmoke"))
    r.ENV.update(HOME=str(root), COSET_HOME=str(root / "state"))
    port = int(os.environ.get("COSET_TEST_PORT", "0"))
    assert port == 0 or 1024 < port < 65536
    store = root / "test.sqlite"
    _, port = r.relay(store, port)
    _, access = r.fixture(store)
    project = root / "Mac"
    project.mkdir()
    client = r.Client(project)
    client.request(**access["a"])
    expect(client, ORIGINAL)
    peers = []
    for launcher, member in zip(launchers, ("b", "c"), strict=True):
        peer = subprocess.Popen([launcher, port], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        r.processes.append(peer)
        peers.append(peer)
        peer.stdin.write(json.dumps(access[member]).encode() + b"\n")
    linux, windows = peers
    for peer in peers:
        wait(peer, "offline")
    assert r.public_file(project) == ORIGINAL
    edit(client, main_id(client), utf16("The field is "), "still ")
    expect(client, ORIGINAL.replace("quiet", "still quiet"))
    for peer in peers:
        peer.stdin.write(b"resume\n")
    for peer in peers:
        wait(peer, "agreed")
    expect(client, SHARED)
    authors(client)
    print("PASS  Three desktops agreed on offline edits, Unicode and line authors after restart", flush=True)

    windows.stdin.write(b"draft\n")
    wait(windows, "drafted")
    linux.stdin.write(b"join\n")
    for peer in peers:
        wait(peer, "revised")
    expect(client, SHARED)
    edit(client, main_id(client), utf16(SHARED), "\nAppendix.")
    expect(client, MAIN)
    for peer in peers:
        peer.stdin.write(b"return\n")
    for peer in peers:
        wait(peer, "saved")
        peer.stdin.close()
        assert peer.wait(timeout=20) == 0
    expect(client, MAIN)
    print("PASS  Windows and Ubuntu edited a separate branch, then reopened the latest Mac main", flush=True)


if __name__ == "__main__":
    guest = sys.argv[1:] == ["--qt-peer"]
    if not __debug__ or (not guest and len(sys.argv) != 3):
        raise SystemExit("Run python3 -B linux/tests/coauthors.py UBUNTU_LAUNCHER WINDOWS_LAUNCHER")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="coset-three-") as tmp:
        try:
            if guest:
                qt_peer(Path(tmp))
            else:
                mac(Path(tmp), [Path(arg).resolve(strict=True) for arg in sys.argv[1:]])
        finally:
            for existing in r.clients.copy():
                existing.close()
            for running in reversed(r.processes):
                r.stop(running)
