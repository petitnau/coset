#!/usr/bin/env python3
"""Real recovery files, Swift accounts and closed folders on a private relay."""
from contextlib import closing
import json
from pathlib import Path
import runpy
import shutil
import sqlite3
import subprocess as sp
from types import SimpleNamespace

from history import connect, edit, isolated, merged
import replicas as r


def snapshot(source, path, *, old=False):
    with closing(sqlite3.connect(source)) as live, closing(sqlite3.connect(path)) as copy:
        live.backup(copy)
        if old:
            for table in ("temporary_devices", "password_accounts", "password_setup",
                          "device_operations", "device_grants", "devices", "device_accounts",
                          "device_approvals", "account_holds"):
                copy.execute("DROP TABLE " + table)
        copy.commit()


def status(client):
    return client.request("status")["sync"]


def stopped(client):
    r.wait_for(lambda: status(client).get("removed"), msg="access removed")
    sync = status(client)
    assert not sync["online"] and not sync["synced"] and not sync["links"]
    r.denied(client, "resume")


def exercise(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private")
    store = tmp / "directory.sqlite"
    server, port = r.relay(store)
    process = sp.Popen([".build/DeviceSmoke"], stdin=sp.PIPE, stdout=sp.PIPE,
                       text=True, env=r.ENV)
    r.processes.append(process)

    def send(value):
        process.stdin.write(value + "\n")
        process.stdin.flush()

    def reply():
        message = process.stdout.readline()
        assert message, "Device client failed"
        return json.loads(message)

    def join(name, credentials):
        path = tmp / name
        path.mkdir()
        return connect(path, credentials)

    for _ in range(2):
        send(sp.check_output([r.EXE, "issue-activation", "--store", store], text=True, env=r.ENV).strip())
    initial = reply()
    old = join("Old", initial["old"])
    other = join("Guest", initial["guest"])
    merged([old, other], "Our proof.")
    key = old.request("files")["files"][0]["id"]
    saved = tmp / "before migration.sqlite"
    snapshot(store, saved, old=True)
    old.request("pause")
    r.wait_for(lambda: not status(old)["online"])
    edit(old, key, 0, "Opening. ")
    assert status(old)["pending"] == 1
    sp.run([r.EXE, "approve-device", "--store", store, "--username", "ada", "--code", initial["code"]],
           check=True, stdout=sp.DEVNULL, env=r.ENV)
    send("enable")
    access = reply()
    with closing(sqlite3.connect(store)) as db:
        assert db.execute("SELECT COUNT(*) FROM device_approvals").fetchone()[0] == 0
        assert db.execute("SELECT COUNT(*) FROM devices WHERE removed IS NULL").fetchone()[0] == 2
    old.request("resume")
    stopped(old)
    r.denied(old, **access["lost"])
    old.request(**access["first"])
    travel = join("Travel", access["lost"])
    offline = join("Offline", access["lost"])
    background = join("Background", access["lost"])
    merged([old, travel, offline, other, background], "Opening. Our proof.")
    print("ok  Approved one-time migration, independent tickets, old file denied, pending edits preserved", flush=True)
    old.request("presence", value=dict(file=key, session="writer-a", a="abc", b="def", seq=1))
    assert travel.read(lambda m: m["type"] == "presence")["value"]["name"] == "ada"
    offline.request("pause")
    r.wait_for(lambda: not status(offline)["online"])
    edit(offline, key, 0, "Unsent. ")
    assert status(offline)["pending"] == 1
    pid = background.request("status")["pid"]
    background.proc.stdin.close()
    r.stop(background.proc)
    r.clients.remove(background)
    r.time.sleep(1.2)
    send("replace")
    fresh = reply()["fresh"]
    stopped(travel)
    background = r.Client(background.path)
    assert background.request("status")["pid"] != pid
    stopped(background)
    offline.request("resume")
    stopped(offline)
    assert status(offline)["pending"] == 1
    assert r.public_file(offline.path) == "Unsent. Opening. Our proof."
    exported = offline.request("exportLocalCopy")
    assert r.public_file(Path(exported["folder"])) == "Unsent. Opening. Our proof."
    r.denied(offline, **fresh)
    r.denied(offline, **access["lost"])
    new = join("Replacement", fresh)
    edit(other, key, 0, "Joint. ")
    expected = "Joint. Opening. Our proof."
    merged([old, other, new], expected)
    assert r.public_file(travel.path) == "Opening. Our proof."
    travel.request("presence", value=dict(file=key, session="blocked", a="abc", b="def", seq=2))
    edit(travel, key, 0, "Private. ")
    offline.close()
    offline = r.Client(offline.path)
    stopped(offline)
    assert status(offline)["pending"] == 1 and not any(
        item["value"]["session"] == "blocked" for item in other.events)
    assert r.public_file(new.path) == expected
    print("ok  Atomic replacement ends live, closed and offline access. Private work survives restart", flush=True)
    before_removal = tmp / "older devices.sqlite"
    snapshot(store, before_removal)
    send("remove")
    reply()
    stopped(old)
    edit(new, key, 0, "New. ")
    expected = "New. " + expected
    merged([new, other], expected)
    r.stop(server)
    server, _ = r.relay(store, port)
    merged([new, other], expected)
    for former in (initial["old"], access["lost"], access["first"]):
        folder = tmp / ("blocked " + str(len(r.clients)))
        folder.mkdir()
        denied = r.Client(folder)
        denied.request(**former)
        stopped(denied)
        assert not (folder / "main.tex").exists()
    mixed = dict(fresh, ticket=access["lost"]["ticket"])
    folder = tmp / "Mixed"
    folder.mkdir()
    denied = r.Client(folder)
    denied.request(**mixed)
    r.wait_for(lambda: "access" in status(denied)["links"][0]["note"])
    assert not (folder / "main.tex").exists()
    r.stop(server)
    print("ok  A removed computer and an old ticket cannot reconnect after a restart", flush=True)
    restore = runpy.run_path("deploy/coset-backup")
    reviewed = tmp / "members.json"
    with closing(sqlite3.connect(saved)) as db:
        restore["inspect"](db)
        with closing(sqlite3.connect(store)) as latest:
            current = restore["approved_members"](latest)
        reviewed.write_text(json.dumps({
            room: [name for name in users if name in current[room]]
            for room, users in restore["approved_members"](db).items()
        }))
        from_vault = None
        if shutil.which("gpg") and shutil.which("gpgconf"):
            from recovery import encrypted_authority
            from_vault = encrypted_authority(tmp, saved, store, reviewed)
        restore["reconcile"](db, SimpleNamespace(owners_only=False, approved=reviewed, current_access=store))
        restore["inspect"](db)
        assert db.execute("SELECT COUNT(*) FROM devices WHERE removed IS NOT NULL").fetchone()[0] == 2
        try:
            restore["reconcile"](db, SimpleNamespace(owners_only=False, approved=reviewed,
                                                     current_access=before_removal))
        except ValueError:
            pass
        else:
            raise AssertionError("A known older device list was accepted")
    if from_vault:
        saved = from_vault
    server, _ = r.relay(saved, port)
    merged([new, other], expected)
    for index, former in enumerate((access["lost"], access["first"])):
        folder = tmp / f"Removed after recovery {index}"
        folder.mkdir()
        denied = r.Client(folder)
        denied.request(**former)
        stopped(denied)
        assert not (folder / "main.tex").exists()
        denied.close()
    send("check")
    reply()
    print("ok  Pre-device backup retains later removals, fresh identity and coauthor access", flush=True)
    sp.run([r.EXE, "suspend-account", "--store", saved, "--username", "ada"], check=True,
           stdout=sp.DEVNULL, env=r.ENV)
    send("suspend")
    assert process.wait(12) == 0
    stopped(new)
    assert other.synced()
    print("ok  Emergency suspension blocks both account and recovery without affecting another writer", flush=True)


if __name__ == "__main__":
    isolated(exercise)
