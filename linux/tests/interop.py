#!/usr/bin/env python3
"""Exercise two real folder services across a local Mac and a Qt guest.

Run in the Mac checkout with an SSH wrapper for the development guest.
The wrapper must pass SSH options through and pin the guest host key.
Both peers require test-only binaries compiled with loopback-tests.
COSET_LEGACY_MAC=1 selects the 0.9 test helper and relay built by tests/compatibility.py.
"""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile

sys.path.insert(0, "tests")
import replicas as r
from branches import Writer
from history import edit, utf16
from external import compare, pending, reply

ORIGINAL = "The field is quiet."
PREFIX = "Mac α. "
SUFFIX = " Linux 🐧."
FINAL = PREFIX + ORIGINAL + SUFFIX
COAUTHOR = "Proof by Ada. 🖊️\n"
MERGED = COAUTHOR + FINAL.replace("quiet", "complete")
CHAPTER = "An old section.\n"
LOCAL = "Only on Linux.\n"


def test_binary(path):
    if b"COSET_TEST_PORT" not in path.read_bytes():
        raise SystemExit(f"Use a test-only loopback build of {path}")


def qa_tool(name):
    if os.name == "nt":
        name = "coset-service.exe" if name == "coset" else name + ".exe"
    return (Path(".build/qa") / name).resolve(strict=True)


def qt_environment(temp):
    port = os.environ.get("COSET_TEST_PORT", "")
    if not port.isdecimal() or not (1024 < int(port) < 65536):
        raise SystemExit("Expected the temporary test relay")
    test_binary(qa_tool("coset"))
    env = dict(COSET_TEST_PORT=port, HOME=str(temp), COSET_HOME=str(temp / "state"),
               QT_QPA_PLATFORM="offscreen")
    if os.name == "nt":
        return dict(os.environ, **env)
    return dict(env, PATH="/usr/bin:/bin", LANG="C.UTF-8", XDG_RUNTIME_DIR=str(temp),
                XDG_CONFIG_HOME=str(temp / "settings"), DBUS_SESSION_BUS_ADDRESS=f"unix:path={temp}/no-session")


def qt_peer(temp):
    r.EXE = qa_tool("coset")
    r.ENV.update(qt_environment(temp))
    project = temp / "Linux"
    project.mkdir()
    client = r.Client(project)
    client.request(**json.loads(input()))
    r.wait_for(client.synced, timeout=20)
    figure = project / "figures/cosets.pdf"
    r.wait_for(lambda: r.public_file(project) == ORIGINAL and figure.exists())
    assert figure.read_bytes() == Path("demo/figures/cosets.pdf").read_bytes()
    key = main_id(client)
    print("joined", flush=True)
    event = cursor_from(client, "Mac-test")
    assert event["name"] == "ada"
    cursor(client, "Linux-test", key)
    client.request("pause")
    edit(client, key, utf16(ORIGINAL), SUFFIX)
    assert r.public_file(project) == ORIGINAL + SUFFIX
    client.close()
    print("offline", flush=True)
    if input() != "resume":
        raise RuntimeError("Unexpected test phase")
    client = r.Client(project)
    client.request("resume")
    r.wait_for(client.synced, timeout=20)
    r.wait_for(lambda: r.public_file(project) == FINAL)
    assert not client.request("status")["reviews"]
    print("converged", flush=True)
    writer = Writer(client)
    writer.request("createBranch", name="alternate")
    edit(writer, key, 0, "Only here. ")
    r.wait_for(client.synced, timeout=20)
    assert r.public_file(project) == "Only here. " + FINAL
    print("branched", flush=True)
    if input() != "finish":
        raise RuntimeError("Unexpected test phase")
    writer.choose("main")
    r.wait_for(lambda: r.public_file(project) == FINAL)
    print("complete", flush=True)
    linux_outside(client, project)


def linux_outside(client, project):
    """Review only the changed word while the Mac writer adds a proof elsewhere."""
    if input() != "outside":
        raise RuntimeError("Unexpected test phase")
    section = project / "appendix.tex"
    kept = project / "lemma.tex"
    private = project / "private-notes.tex"
    source = project / "main.tex"
    r.wait_for(lambda: section.read_text() == kept.read_text() == CHAPTER)
    private.write_text(LOCAL)
    section.unlink()
    kept.unlink()
    source.write_text(FINAL.replace("quiet", "complete"))
    rows = {item["path"]: compare(client, item) for item in pending(client)}
    assert set(rows) == {private.name, section.name, kept.name, source.name}
    assert rows[kept.name]["deleted"] and rows[section.name]["deleted"]
    assert rows[source.name]["live"] == FINAL
    print("outside-held", flush=True)
    if input() != "recheck":
        raise RuntimeError("Unexpected test phase")
    r.wait_for(lambda: section.name not in {row["path"] for row in pending(client)})
    stale = rows[kept.name]
    file_id = stale["file"]["id"]
    r.wait_for(lambda: client.request("text", id=file_id)["text"] == COAUTHOR + CHAPTER)
    r.wait_for(lambda: client.request("text", id=main_id(client))["text"] == COAUTHOR + FINAL)
    assert not section.exists() and not kept.exists()
    assert source.read_text() == FINAL.replace("quiet", "complete")
    # A click on a deletion from the old comparison must not remove new work.
    r.denied(client, "resolveExternal", id=stale["id"], review=stale["token"],
             version=stale["version"], confirmedFile=file_id, decision="file")
    fresh = {row["path"]: row for row in pending(client)}
    assert set(fresh) == {source.name, private.name, kept.name}
    reply(client, compare(client, fresh[kept.name]), "keep")
    assert kept.read_text() == COAUTHOR + CHAPTER
    edit_word = dict(start=utf16(FINAL.split("quiet")[0]), delete=utf16("quiet"), text="complete")
    reply(client, rows[source.name], "apply", [edit_word])
    r.wait_for(lambda: source.read_text() == MERGED and client.synced())
    assert [row["path"] for row in pending(client)] == [private.name]
    assert private.read_text() == LOCAL and not section.exists()
    client.close()
    # The unreviewed private addition must stay private across a restart.
    reopened = r.Client(project)
    r.wait_for(reopened.synced)
    assert [row["path"] for row in pending(reopened)] == [private.name]
    assert private.read_text() == LOCAL and not section.exists()
    assert kept.read_text() == COAUTHOR + CHAPTER and source.read_text() == MERGED
    print("reviewed", flush=True)


def mac_outside(client, project, peer):
    ids = {}
    for name in ("appendix.tex", "lemma.tex"):
        ids[name] = client.request("create", path=name, text=CHAPTER, seq=client.request("files")["seq"])["id"]
    r.wait_for(client.synced)
    peer.stdin.write(b"outside\n")
    wait(peer, "outside-held")
    assert r.public_file(project) == FINAL
    assert (project / "lemma.tex").read_text() == (project / "appendix.tex").read_text() == CHAPTER
    assert not (project / "private-notes.tex").exists()
    client.request("delete", id=ids["appendix.tex"], seq=client.request("files")["seq"])
    edit(client, ids["lemma.tex"], 0, COAUTHOR)
    edit(client, main_id(client), 0, COAUTHOR)
    r.wait_for(client.synced)
    peer.stdin.write(b"recheck\n")
    wait(peer, "reviewed")
    r.wait_for(lambda: r.public_file(project) == MERGED and client.synced())
    assert (project / "lemma.tex").read_text() == COAUTHOR + CHAPTER
    assert not (project / "appendix.tex").exists()
    assert not (project / "private-notes.tex").exists()
    assert not pending(client)
    print("PASS  Matching deletions settled, stale deletion rejected and Mac proof survived Linux review")
    print("PASS  Linux private notes stayed off the Mac through a reconnect")


def main_id(client):
    return next(f["id"] for f in client.request("files")["files"] if f["path"] == "main.tex")


def cursor(client, session, key):
    client.request("presence", value=dict(file=key, session=session, name="Untrusted", a="a", b="b", seq=1))


def cursor_from(client, session):
    return client.read(lambda m: m["type"] == "presence" and m["value"].get("session") == session)["value"]


def wait(peer, expected, timeout=30):
    if not select.select([peer.stdout], [], [], timeout)[0]:
        raise TimeoutError("Guest timed out waiting for " + expected)
    if peer.stdout.readline().strip() != expected.encode():
        raise RuntimeError("Guest did not reach " + expected)


def mac(temp, wrapper):
    legacy = os.environ.get("COSET_LEGACY_MAC") == "1"
    directory = "mixed-0.9" if legacy else "check-service"
    r.EXE = (Path(".build") / directory / "release/coset").resolve(strict=True)
    test_binary(r.EXE)
    test_binary(Path(".build/DirectorySmoke"))
    store = temp / "relay.sqlite"
    _, port = r.relay(store)
    if not port.isdecimal() or int(port) < 1024:
        raise RuntimeError("Expected an ephemeral loopback port")
    _, access = r.fixture(store)
    project = temp / "Mac"
    project.mkdir()
    client = r.Client(project)
    client.request(**access["a"])
    r.wait_for(client.synced)
    version = client.request("status")["diskVersion"]
    if legacy:
        assert version == 9
        print("Using the 0.9 Mac folder service and 0.9 relay", flush=True)
    else:
        assert version >= 13
    r.wait_for(lambda: r.public_file(project) == ORIGINAL)
    (project / "figures").mkdir()
    (project / "figures/cosets.pdf").write_bytes(Path("demo/figures/cosets.pdf").read_bytes())
    r.import_reviewed(client, "figures/cosets.pdf")
    r.wait_for(client.synced)
    checkout = "parity" if os.environ.get("COSET_DEV_CHECKOUT") else "coset"
    command = (f"cd ~/src/{checkout} && COSET_TEST_PORT={port} "
               "python3 -B linux/tests/interop.py --linux-peer")
    peer = subprocess.Popen(
        [wrapper, "-o", "ExitOnForwardFailure=yes", "-R", f"127.0.0.1:{port}:127.0.0.1:{port}", command],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
    try:
        # Keep the one-use test account credentials off the command line.
        peer.stdin.write(json.dumps(access["b"]).encode() + b"\n")
        wait(peer, "joined")
        cursor(client, "Mac-test", main_id(client))
        assert cursor_from(client, "Linux-test")["name"] == "bruno"
        wait(peer, "offline")
        print("PASS  Initial project, binary figure and authenticated cursor identities")
        edit(client, main_id(client), 0, PREFIX)
        assert r.public_file(project) == PREFIX + ORIGINAL
        r.wait_for(client.synced)
        peer.stdin.write(b"resume\n")
        wait(peer, "converged")
        r.wait_for(lambda: r.public_file(project) == FINAL and client.synced())
        print("PASS  Linux offline edit and restart, concurrent Mac edit and exact Unicode convergence")
        wait(peer, "branched")
        r.wait_for(lambda: any(b["name"] == "alternate" for b in client.request("status")["live"]["branches"]))
        assert r.public_file(project) == FINAL
        peer.stdin.write(b"finish\n")
        wait(peer, "complete")
        print("PASS  Linux branch round trip preserved the Mac working copy")
        mac_outside(client, project, peer)
        if peer.wait(12) != 0:
            raise RuntimeError("Guest cleanup failed")
    finally:
        if peer.poll() is None:
            peer.stdin.close()
            try:
                peer.wait(12)
            except subprocess.TimeoutExpired:
                r.stop(peer)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        raise SystemExit("Run python3 -B linux/tests/interop.py PATH_TO_VM_SSH_WRAPPER")
    with tempfile.TemporaryDirectory(prefix="coset-cross-") as work:
        root = Path(work)
        r.ENV["COSET_HOME"] = str(root / "state")
        try:
            if sys.argv[1] in ("--linux-peer", "--qt-peer"):
                qt_peer(root)
            else:
                mac(root, Path(sys.argv[1]).resolve(strict=True))
        finally:
            for c in r.clients.copy():
                try:
                    c.close()
                except Exception:
                    pass
            for p in r.processes:
                r.stop(p)
