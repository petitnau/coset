#!/usr/bin/env python3
"""Exercise the tagged 0.9.0 coauthor against both relay generations.

Run from the repository root after scripts/check.sh. Everything uses the
loopback test binaries. No installed copy, account or project is used.
"""
from contextlib import contextmanager
import json
from pathlib import Path
import subprocess as sp
from tempfile import TemporaryDirectory
from unittest.mock import patch

import devices
import external
import replicas as r
from branches import Writer
from history import connect, edit, isolated, merged, utf16


CURRENT_CLIENT = r.Client


def build_release():
    build = Path(".build/mixed-0.9").resolve()
    build.mkdir(parents=True, exist_ok=True)
    tag = "v0.9.0"
    with TemporaryDirectory(dir=build) as source:
        archive = sp.check_output(
            ["git", "archive", tag, "--", "Cargo.toml", "Cargo.lock", "engine", "sync"])
        sp.run(["tar", "-xf", "-", "-C", source], input=archive, check=True)
        sp.run(["cargo", "build", "--release", "--offline", "--locked", "--features",
                "loopback-tests", "--target-dir", build], cwd=source, check=True)
    return build / "release/coset"


@contextmanager
def pair(release, server, coauthor):
    """Select the actual executable at launch. All messages and storage are real."""
    launches = []

    class WriterClient(CURRENT_CLIENT):
        def __init__(self, path):
            if path.name == coauthor:
                with patch.object(r, "EXE", release):
                    super().__init__(path)
                launches.append(path)
            else:
                super().__init__(path)

    def serve(operation):
        def run(*args, **kwargs):
            with patch.object(r, "EXE", server):
                return operation(*args, **kwargs)
        return run

    with patch.object(r, "Client", WriterClient), patch.object(r, "relay", serve(r.relay)), \
            patch.object(r, "fixture", serve(r.fixture)):
        yield
    assert launches, "The test did not launch its 0.9 coauthor"


def reviewed(writer, point):
    return writer.request("reviewPoint", version=point["version"], generation=point["generation"])


def text_at(writer, point, key):
    return writer.request("versionFile", id=key, version=point["version"])["text"]


def branches_and_review(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    a_path, b_path = tmp / "a", tmp / "b"
    a_path.mkdir()
    b_path.mkdir()
    database = tmp / "relay.sqlite"
    r.relay(database)
    _, access = r.fixture(database)
    a = Writer(connect(a_path, access["a"]))
    b = Writer(connect(b_path, access["b"]))
    assert a.request("status")["diskVersion"] >= 13 and b.request("status")["diskVersion"] == 9
    start = "The field is quiet."
    merged([a, b], start)
    pid = b.request("status")["pid"]
    b.request("background", enabled=True)
    assert b.request("status")["sync"]["background"]
    sp.run([r.EXE, "retire-legacy"], env=r.ENV, check=True, timeout=10)
    same = b.request("status")
    assert same["pid"] == pid and not same["sync"]["background"] and not same["sync"]["paused"]
    print("ok  Retired old background option with an active writer still connected", flush=True)
    key = a.request("files")["files"][0]["id"]
    # A real main-document setting must not become an extra file (or
    # interfere with branch creation) on the older coauthor's replica.
    snapshot = a.request("snapshot")["data"]
    patch_data = json.loads(sp.check_output([".build/DirectorySmoke", "--settings"],
                                            input=snapshot + "\n", text=True))
    a.request("change", **patch_data)
    merged([a, b], start)
    assert [file["id"] for file in b.request("files")["files"]] == [key]
    print("ok  Main document and bibliography settings travel past a 0.9 coauthor", flush=True)
    marker = a.request("reviewPoint")
    assert text_at(a, marker, key) == start

    b.request("createBranch", name="proof")
    r.wait_for(lambda: "proof" in a.branches())
    prefix = "Lemma.\n"
    edit(b, key, 0, prefix)
    merged([b], prefix + start)
    b.request("presence", value=dict(file=key, session="v09-author", a="abc", b="def", seq=3))
    who = a.client.read(lambda m: m["type"] == "branchPresence")
    assert who == dict(type="branchPresence", branchID=b.active, session="v09-author",
                       seq=3, name="bruno", leave=False)
    assert r.public_file(a.path) == start and not a.client.events
    assert reviewed(a, marker)["files"] == []

    b.choose("main")
    merged([a, b], start)
    suffix = "\nA proof from the second writer."
    edit(b, key, utf16(start), suffix)
    merged([a, b], start + suffix)
    frozen = reviewed(a, marker)
    assert len(frozen["files"]) == 1 and text_at(a, frozen, key) == start + suffix
    edit(b, key, 0, "Later. ")
    changed = "Later. " + start + suffix
    merged([a, b], changed)
    assert text_at(a, frozen, key) == start + suffix
    latest = reviewed(a, frozen)
    assert len(latest["files"]) == 1 and text_at(a, latest, key) == changed
    a.choose("proof")
    merged([a], prefix + start)
    assert r.public_file(b.path) == changed
    a.choose("main")
    merged([a, b], changed)
    assert reviewed(a, latest)["files"] == []
    print("ok  0.9 presence across branches, isolated cursor and late edits on the next review", flush=True)

    b.client.close()
    # The next process opens the public writer's existing directory with the
    # current helper. Keep the fixture's old client selector out of this step.
    with patch.object(r, "Client", CURRENT_CLIENT):
        upgraded = Writer(connect(b_path))
    merged([a, upgraded], changed)
    assert upgraded.request("status")["diskVersion"] >= 13
    assert "proof" in upgraded.branches()
    assert not external.pending(upgraded)
    assert upgraded.request("text", id=key)["text"] == changed
    print("ok  Coauthor upgraded 0.9 in place, keeping both live branches and the shared source", flush=True)


if __name__ == "__main__":
    current = Path(".build/check-service/release/coset").resolve(strict=True)
    assert r.EXE == current and Path(".build/DirectorySmoke").is_file() and Path(".build/DeviceSmoke").is_file()
    public = build_release()
    for server in [public, current]:
        print("0.9 coauthor using the", "0.9" if server == public else "current", "relay", flush=True)
        for scenario in [branches_and_review, external.shared]:
            with pair(public, server, "b"):
                isolated(scenario)
    print("0.9 coauthor during a separate account’s migration, replacement and suspension", flush=True)
    with pair(public, current, "Guest"):
        isolated(devices.exercise)
    print("PASS  0.9 compatibility", flush=True)
