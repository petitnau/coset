#!/usr/bin/env python3
"""Exercise fresh password accounts with the real relay and a disposable keychain."""
from contextlib import closing
import json
import runpy
from types import SimpleNamespace
import sqlite3
import subprocess as sp

from history import isolated, connect, edit, merged
import replicas as r


def exercise(tmp):
    store = tmp / "directory.sqlite"
    r.ENV["COSET_HOME"] = str(tmp / "private")
    server, port = r.relay(store)
    client = sp.Popen([".build/PasswordSmoke"], stdin=sp.PIPE, stdout=sp.PIPE, env=r.ENV, text=True)
    r.processes.append(client)

    def send(text):
        client.stdin.write(text + "\n")
        client.stdin.flush()

    def reply():
        result = client.stdout.readline()
        assert result, "The password check stopped"
        return json.loads(result)

    def join(name, packet):
        path = tmp / name
        path.mkdir()
        return connect(path, packet)

    def status(c):
        return c.request("status")["sync"]

    backup = runpy.run_path("deploy/coset-backup")
    old, stale, current = (tmp / name for name in ("old.sqlite", "stale.sqlite", "current.sqlite"))
    accepted = tmp / "accepted.json"

    def snapshot(destination, *, access=False):
        with closing(sqlite3.connect(store)) as live, closing(sqlite3.connect(destination)) as out:
            if access:
                backup["copy_access"](live, out)
                assert out.execute("SELECT version FROM coset_authority").fetchone() == (2,)
                assert not out.execute("SELECT 1 FROM sqlite_schema WHERE name IN ('frames','password_attempts')").fetchone()
            else:
                live.backup(out)
                backup["inspect"](out)
                accepted.write_text(json.dumps(backup["approved_members"](out)))

    def restore(candidate, authority):
        options = SimpleNamespace(approved=accepted, owners_only=False, current_access=authority)
        with closing(sqlite3.connect(candidate)) as db:
            backup["inspect"](db)
            backup["reconcile"](db, options)
            backup["inspect"](db)

    for _ in range(2):
        send(sp.check_output([r.EXE, "issue-activation", "--store", store], text=True, env=r.ENV).strip())
    first = reply()
    with closing(sqlite3.connect(store)) as db:
        assert db.execute("SELECT COUNT(*) FROM activations").fetchone()[0] == 0
        assert db.execute("SELECT COUNT(*) FROM password_accounts").fetchone()[0] == 1
        assert db.execute("SELECT COUNT(*) FROM temporary_devices").fetchone()[0] == 1
        assert db.execute("SELECT COUNT(*) FROM devices WHERE removed IS NULL").fetchone()[0] == 2
        assert not db.execute("SELECT 1 FROM sqlite_schema WHERE name='password_attempts'").fetchone()
        db.execute("PRAGMA wal_checkpoint(PASSIVE)")
    for file in tmp.glob(store.name + "*"):
        data = file.read_bytes()
        for packet in first.values():
            assert packet["key"].encode() not in data and packet["ticket"].encode() not in data
        assert b"manuscript in winter" not in data and b"A private theorem." not in data
    office, travel, guest = (join(name, first[name]) for name in ("office", "travel", "other"))
    merged([office, travel, guest], "A private theorem.")
    print("ok  OPAQUE registration, independent device sign-in, legacy invitation and project keys", flush=True)
    snapshot(old)
    snapshot(stale, access=True)
    # A fresh helper has local history but cannot reconnect using a saved room ticket.
    office.close()
    office = r.Client(office.path)
    assert status(office)["signInRequired"] and not status(office)["links"]
    for file in (tmp / "private").rglob("*"):
        if file.is_file() and not file.is_symlink() and file.stat().st_size < 4 * 1024 * 1024:
            assert first["office"]["ticket"].encode() not in file.read_bytes()
    office.request(**first["office"])
    r.wait_for(office.synced, msg="remembered sign-in after restart")
    # Simulate a verified local write whose relay confirmation was lost.
    with closing(sqlite3.connect(store)) as db, db:
        db.execute("INSERT INTO temporary_devices VALUES('emmy',?)", (first["office"]["device"],))
    send("remove")
    assert reply()["removed"]
    with closing(sqlite3.connect(store)) as db:
        assert db.execute("SELECT COUNT(*) FROM temporary_devices").fetchone()[0] == 0
    r.wait_for(lambda: status(travel)["removed"], msg="remote sign-out")
    assert r.public_file(travel.path) == "A private theorem."
    edit(travel, travel.request("files")["files"][0]["id"], 0, "Held. ")
    travel.close()
    r.stop(server)
    server, _ = r.relay(store, port)
    send("restart")
    assert reply()["ready"]
    print("ok  Restart, locked vault fallback, trusted computer reset and recovery code rotation", flush=True)
    r.wait_for(guest.synced)
    send("recover")
    replacement = reply()["new"]
    recovered = join("replacement", replacement)
    r.wait_for(lambda: status(office)["removed"], msg="old login retired on recovery")
    item = guest.request("files")["files"][0]["id"]
    edit(guest, item, 0, "Still working. ")
    merged([guest, recovered], "Still working. A private theorem.")
    assert r.public_file(office.path) == "A private theorem."
    travel = r.Client(travel.path)
    assert status(travel)["removed"] and status(travel)["pending"] == 1
    r.denied(travel, **replacement)
    prior = first["travel"]["device"]
    seq = travel.request("status")["seq"]
    r.denied(travel, **replacement, confirmReconnect=prior, confirmThrough=seq - 1)
    assert status(travel)["removed"] and status(travel)["pending"] == 1
    assert guest.synced() and r.public_file(guest.path) == "Still working. A private theorem."
    print("ok  A folder needs a fresh grant after restart and never silently sends a previous session’s queue", flush=True)
    r.stop(server)
    snapshot(current, access=True)
    snapshot(tmp / "latest.sqlite")
    try:
        restore(tmp / "latest.sqlite", stale)
        raise AssertionError("Accepted superseded password authority")
    except ValueError as error:
        assert "Password authorization is older" in str(error)
    restore(old, current)
    store = old
    with closing(sqlite3.connect(store)) as db:
        assert db.execute("SELECT count(*) FROM temporary_devices").fetchone() == (2,)
    server, _ = r.relay(store, port)
    send("restored")
    assert reply()["restored"]
    merged([guest, recovered], "Still working. A private theorem.")
    print("ok  Older content restores with current password, current device status and no revival of retired credentials", flush=True)
    send("finish")
    assert reply()["done"]
    assert client.wait(10) == 0
    r.wait_for(lambda: status(recovered)["removed"], msg="sign out this computer")
    assert guest.synced()
    with closing(sqlite3.connect(store)) as db:
        assert db.execute("SELECT revision FROM password_accounts").fetchone()[0] == 3
        assert db.execute("PRAGMA foreign_key_check").fetchall() == []
    print("ok  One-use recovery, previous credentials retired, sign-out and coauthor continuity", flush=True)


if __name__ == "__main__":
    isolated(exercise)
