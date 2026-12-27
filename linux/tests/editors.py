#!/usr/bin/env python3
"""A real AppKit owner and a Qt writer on one temporary loopback project."""
import json
import os
from pathlib import Path
import select
import sqlite3
import subprocess as sp
import sys
import tempfile
from threading import Timer

sys.path.insert(0, "tests")
import replicas as r
from interop import qa_tool, qt_environment, test_binary


def qt_peer(root):
    env = qt_environment(root)
    bridge = sp.Popen([qa_tool("coset-bridge")], stdin=sp.PIPE, stdout=sp.PIPE, env=env, encoding="utf-8")
    r.processes.append(bridge)

    def call(op, **fields):
        bridge.stdin.write(json.dumps(dict(feature="account", op=op, **fields)) + "\n")
        bridge.stdin.flush()
        # Windows select() cannot wait on a child process pipe.
        timeout = Timer(30, bridge.kill)
        timeout.start()
        try:
            line = bridge.stdout.readline()
            if not line:
                raise RuntimeError(f"No response to {op} from the test bridge")
            reply = json.loads(line)
        finally:
            timeout.cancel()
        if "error" in reply:
            raise RuntimeError(f"Qt {op} failed: {reply['error']}")
        return reply

    # Only the single-use test key goes to the guest. The Qt client gets
    # its own project access from the relay and passes it through a local pipe.
    assert not call("local")["active"]
    account = call("activate", name="noether", key=input().strip())
    assert account["active"] and account["name"] == "noether"
    print("READY  Linux registered", flush=True)
    if input() != "join":
        raise RuntimeError("Missing Mac invitation")
    pending, = call("list")["projects"]
    assert pending["pending"] and pending["owner"] == "hilbert"
    call("accept", room=pending["id"])
    packet = call("access", room=pending["id"])["packet"]
    assert packet["op"] == "attach" and packet["username"] == "noether"
    bridge.stdin.close()
    assert bridge.wait(timeout=10) == 0
    sp.run([qa_tool("coset-library-check"), "--coauthor"], env=env, check=True,
           input=json.dumps(packet) + "\n", encoding="utf-8", timeout=90)


def ready(proc, marker):
    if not select.select([proc.stdout], [], [], 45)[0]:
        raise TimeoutError(marker)
    line = proc.stdout.readline()
    if line.strip() != marker:
        raise RuntimeError(f"Expected {marker}, got {line[:160]}")
    print(marker, flush=True)


def mac(root, wrapper):
    legacy = os.environ.get("COSET_LEGACY_MAC") == "1"
    r.EXE = Path(".build", "mixed-0.9" if legacy else "check-service", "release/coset").resolve(strict=True)
    bundle = Path(".build/Checks/Coset.app/Contents")
    test_binary(r.EXE)
    test_binary(bundle / "Helpers/coset")
    store = root / "relay.sqlite"
    _, port = r.relay(store)
    assert port.isdecimal() and 1024 < int(port) < 65536
    print("Using", "tagged 0.9" if legacy else "1.0", "relay", flush=True)

    def issue():
        return sp.check_output([r.EXE, "issue-activation", "--store", store], env=r.ENV, text=True)

    command = (f"cd ~/src/coset && COSET_TEST_PORT={port} "
               "python3 -B linux/tests/editors.py --linux")
    peer = sp.Popen([wrapper, "-o", "ExitOnForwardFailure=yes",
                     "-R", f"127.0.0.1:{port}:127.0.0.1:{port}", command],
                    stdin=sp.PIPE, stdout=sp.PIPE, text=True)
    r.processes.append(peer)
    peer.stdin.write(issue())
    peer.stdin.flush()
    ready(peer, "READY  Linux registered")
    app = sp.Popen([bundle / "MacOS/Coset", "--integration", "--desktop-pair"],
                   env=r.ENV, stdin=sp.PIPE, stdout=sp.PIPE, text=True)
    r.processes.append(app)
    app.stdin.write(issue())
    app.stdin.close()
    ready(app, "READY  Linux invitation")
    peer.stdin.write("join\n")
    peer.stdin.close()
    try:
        for proc in (app, peer):
            proc.wait(timeout=90)
    finally:
        for proc in (app, peer):
            r.stop(proc)
            for line in proc.stdout:
                print(line.rstrip(), flush=True)
    assert app.returncode == peer.returncode == 0
    with sqlite3.connect(store) as db:
        assert db.execute("SELECT COUNT(*) FROM activations").fetchone()[0] == 0
    print("PASS  Mac and Linux editors agreed on the accepted text. Both activation keys consumed.")


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        raise SystemExit("Usage: python3 -B linux/tests/editors.py PATH_TO_VM_SSH_WRAPPER")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="coset-editors-") as work:
        root = Path(work)
        r.ENV.update(COSET_HOME=str(root / "state"))
        try:
            if sys.argv[1] in ("--linux", "--qt-peer"):
                qt_peer(root)
            else:
                mac(root, Path(sys.argv[1]).resolve(strict=True))
        finally:
            for proc in reversed(r.processes):
                r.stop(proc)
