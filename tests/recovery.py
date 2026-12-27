#!/usr/bin/env python3
"""Exercise encrypted backups and rollback in an isolated Coset deployment."""
from contextlib import closing, contextmanager
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess as sp
import time
from tempfile import TemporaryDirectory

from history import connect, edit, isolated, merged
import replicas as r


def fixture_key(tmp):
    # This test owns an isolated GnuPG home, including its temporary agent.
    sp.run(["gpg", "--no-options", "--batch", "--pinentry-mode", "loopback", "--passphrase", "",
            "--quick-generate-key", "Coset backup fixture", "rsa2048", "encr", "1d"], check=True)
    public = tmp / "recipient.gpg"
    public.write_bytes(sp.check_output(["gpg", "--no-options", "--export", "Coset backup fixture"]))
    assert public.stat().st_size
    return public


def command(*args, denied=False):
    result = sp.run(["deploy/coset-backup", *args], stdout=sp.PIPE, stderr=sp.PIPE, text=True)
    if denied:
        assert result.returncode, "An invalid restore request was accepted"
        return
    assert result.returncode == 0, result.stderr
    return json.loads(result.stdout)


def frame_info(db):
    with closing(sqlite3.connect(db)) as conn:
        return conn.execute("SELECT COUNT(*),max(seq) FROM frames").fetchone()


def epoch(db):
    with closing(sqlite3.connect(db)) as conn:
        return conn.execute("SELECT epoch FROM rooms").fetchone()[0]


def check_permissions(tmp, archive, source, room):
    """Content can predate an ownership change, new reviewer or deleted room."""
    current = tmp / "updated-access.sqlite"
    with closing(sqlite3.connect(archive)) as before, closing(sqlite3.connect(current)) as after:
        before.backup(after)
        with after:
            after.execute("PRAGMA foreign_keys=ON")
            after.execute("UPDATE projects SET owner='bruno' WHERE room=?", (room,))
            after.execute("UPDATE members SET sealed='reissued-'||username WHERE room=?", (room,))
            after.execute("DELETE FROM members WHERE username='ada' AND room=?", (room,))
            after.execute("INSERT INTO review_rooms VALUES(?)", (room,))
            after.execute("INSERT INTO member_options VALUES(?,'celine',1,1)", (room,))
    candidate = tmp / "roles.sqlite"
    approved = tmp / "roles.json"
    approved.write_text(json.dumps({room: ["bruno", "celine"]}))
    options = [*source[:-1], current, "--approved", approved]
    command("prepare", *options, "--output", candidate)
    with closing(sqlite3.connect(candidate)) as db:
        assert db.execute("SELECT owner FROM projects").fetchone()[0] == "bruno"
        assert db.execute("SELECT username,sealed FROM members ORDER BY username").fetchall() == [
            ("bruno", "reissued-bruno"), ("celine", "reissued-celine")]
        assert db.execute("SELECT username,archived,reviewer FROM member_options").fetchall() == [("celine", 1, 1)]
        assert db.execute("SELECT count(*) FROM owner_offers").fetchone()[0] == 0
    with closing(sqlite3.connect(current)) as db, db:
        db.execute("PRAGMA foreign_keys=ON")
        for table in ["frame_info", "frames", "members", "projects", "rooms"]:
            db.execute("DELETE FROM " + table)
    clean = tmp / "deleted.sqlite"
    command("prepare", *options, "--output", clean, denied=True)
    assert not clean.exists()
    approved.write_text(json.dumps({room: []}))
    counts = command("prepare", *options, "--output", clean)
    assert counts["projects"] == counts["frames"] == counts["members"] == 0
    print("ok  Current owner and reviewer retained, deleted project cannot silently return", flush=True)


def check_partial_upload(tmp, public, owners, room, folder, port, expected_frames, text):
    """Resume an owner's first upload from zero records and a partial history."""
    assert expected_frames > 1 and frame_info(owners)[0] == 1
    for received in (0, 1):
        staged = tmp / f"upload-{received}"
        staged.mkdir()
        original = staged / "before.sqlite"
        with closing(sqlite3.connect(owners)) as before, closing(sqlite3.connect(original)) as db:
            before.backup(db)
            with db:
                db.execute("PRAGMA foreign_keys=ON")
                if not received:
                    for table in ("frame_info", "frames", "project_usage"):
                        db.execute("DELETE FROM " + table)
                db.execute("INSERT INTO initial_upload VALUES(?,?)", (room, expected_frames))
        archive, authority = staged / "paper.gpg", staged / "access.gpg"
        save = ["save", "--store", original, "--recipient", public, "--output"]
        content = command(*save, archive)
        rights = command(*save, authority, "--access-only")
        assert content["frames"] == received and rights["members"] == 1
        restored = staged / "restore.sqlite"
        command("prepare", "--archive", archive, "--sha256", content["sha256"],
                "--current-access-archive", authority, "--access-sha256", rights["sha256"],
                "--owners-only", "--output", restored)
        assert epoch(original) != epoch(restored)
        server, _ = r.relay(restored, port)
        with closing(sqlite3.connect(restored)) as db:
            assert db.execute("SELECT room,expected FROM initial_upload").fetchall() == [(room, expected_frames)]
            assert db.execute("SELECT username FROM members").fetchall() == [("ada",)]
        a = connect(folder)
        merged([a], text)
        r.wait_for(lambda: frame_info(restored)[0] == expected_frames, msg="resume interrupted upload")
        with closing(sqlite3.connect(restored)) as db:
            assert db.execute("SELECT COUNT(*) FROM initial_upload").fetchone()[0] == 0
            assert db.execute("SELECT entries FROM project_usage").fetchall() == [(expected_frames,)]
        a.close()
        r.stop(server)
    print("ok  Interrupted initial uploads stayed private and resumed from zero or one record", flush=True)


def vault_roundtrip(tmp, public, store, expected, *, access_only=False):
    """The receiver never gets the secret key. Only verify needs it."""
    vault, receipts = tmp / "vault", tmp / "receipts"
    vault.mkdir(mode=0o700)
    receipts.mkdir(mode=0o700)
    config = ["--vault", vault, "--records", receipts]
    blank = tmp / "no-private-keys"
    blank.mkdir(mode=0o700)

    def transfer(mode, *args, data=b"", denied=False, authority=access_only):
        flags = ["--access-only"] if authority else []
        env = os.environ if mode == "verify" else dict(os.environ, GNUPGHOME=str(blank))
        reply = sp.run(["deploy/coset-vault", mode, *args, *flags], input=data, capture_output=True,
                       env=env, timeout=30)
        if denied:
            assert reply.returncode and not reply.stdout and b"Traceback" not in reply.stderr, mode
        else:
            assert not reply.returncode, reply.stderr
            return reply.stdout if mode == "send" else json.loads(reply.stdout)

    send = ["--store", store, "--recipient", public, "--recipient-sha256"]
    transfer("send", *send, "0" * 64, denied=True)
    packet = transfer("send", *send, hashlib.sha256(public.read_bytes()).hexdigest())
    meta, encrypted = packet.split(b"\n", 1)
    assert b"SQLite format" not in encrypted and b"The field is quiet" not in packet
    info = json.loads(meta)
    assert info["bytes"] == len(encrypted) and info["sha256"] == hashlib.sha256(encrypted).hexdigest()
    transfer("check", *config, denied=True)
    transfer("receive", *config, data=packet, denied=True, authority=not access_only)
    stale = json.dumps({**info, "captured": int(time.time()) - 4000}).encode() + b"\n" + encrypted
    for invalid in [b"", b"{}\n", packet[:-1], packet + b"x", packet[:-1] + bytes([packet[-1] ^ 1]), stale]:
        transfer("receive", *config, data=invalid, denied=True)
        assert not list(vault.iterdir()) and not list(receipts.iterdir())
    transfer("receive", "--vault", vault, "--records", vault, data=packet, denied=True)
    # An intact earlier receipt must still alert when a scheduled copy is missed.
    late = json.dumps({**info, "captured": int(time.time()) - 1200}).encode() + b"\n" + encrypted
    old = transfer("receive", *config, data=late)["receipt"]
    transfer("check", *config, "--max-age-minutes", "10", denied=True)
    assert transfer("check", *config, "--max-age-minutes", "30")["receipt"] == old
    name = transfer("receive", *config, data=packet)["receipt"]
    archive = vault / (name + ".gpg")
    record = receipts / (name + ".json")
    assert all(p.stat().st_mode & 0o077 == 0 for p in (archive, record))
    assert json.loads(record.read_bytes()) == info and archive.read_bytes() == encrypted
    transfer("receive", *config, data=packet, denied=True)
    assert transfer("check", *config)["receipt"] == name
    assert transfer("retention", *config) == {"retain": [name, old], "review": []}
    verified = transfer("verify", *config, "--receipt", name)
    if expected is not None:
        assert verified == expected
    if access_only:
        assert set(verified) == {"devices", "accounts", "members", "projects"}
    transfer("verify", *config, "--receipt", name, denied=True, authority=not access_only)
    # A missing or damaged file must page the operator even with a fresh receipt.
    archive.write_bytes(bytes([encrypted[0] ^ 1]) + encrypted[1:])
    transfer("check", *config, denied=True)
    archive.write_bytes(encrypted)
    record.write_text(json.dumps({**info, "bytes": len(encrypted) + 1}))
    transfer("check", *config, denied=True)
    record.write_text(json.dumps(info))
    assert transfer("check", *config)["ok"]
    print("ok  Encrypted transfer, pinned recipient, receipts, failed copies, freshness and offline decrypt", flush=True)
    return ["--archive", archive, "--sha256", info["sha256"]]


def exercise(tmp):
    r.ENV["COSET_HOME"] = str(tmp / "private-state")
    public = fixture_key(tmp)
    paths = {name: tmp / name for name in ("A", "B", "C", "Return", "Denied")}
    for path in paths.values():
        path.mkdir()
    original = tmp / "original.sqlite"
    server, port = r.relay(original)
    directory, access = r.fixture(original)
    room = access["a"]["room"]
    a = connect(paths["A"], access["a"])
    b = connect(paths["B"], access["b"], legacy=True)
    merged([a, b], "The field is quiet.")
    # An unredeemed key and an outstanding invitation at the backup boundary.
    sp.run([r.EXE, "issue-activation", "--store", original], env=r.ENV, stdout=sp.DEVNULL, check=True)
    with closing(sqlite3.connect(original)) as db, db:
        db.execute("INSERT INTO accounts VALUES('pending','fake','public',1)")
        db.execute("INSERT INTO members VALUES(?,'pending','unused',NULL,1)", (room,))
    archive = tmp / "relay.gpg"
    counts = command("save", "--store", original, "--recipient", public, "--output", archive)
    assert counts["activations"] == 1 and counts["members"] == 4 and counts["frames"] == 1
    assert archive.stat().st_mode & 0o077 == 0 and b"SQLite format" not in archive.read_bytes()
    assert counts["sha256"] == hashlib.sha256(archive.read_bytes()).hexdigest()
    source = ["--archive", archive, "--sha256", counts.pop("sha256")]
    assert command("verify", *source) == counts
    # Restore the actual payload the separate receiver recorded.
    source = vault_roundtrip(tmp, public, original, counts)
    membership = command("verify", *source, "--list-members")
    assert membership == {room: ["ada", "bruno", "celine"]}
    old_epoch = epoch(original)
    assert old_epoch
    approved = tmp / "approved.json"
    copy = tmp / "candidate.sqlite"
    command("verify", *source[:-1], "0" * 64, denied=True)
    command("prepare", *source, "--owners-only", "--output", original, denied=True)
    stale = tmp / "stale.sqlite"
    sidecar = tmp / "stale.sqlite-wal"
    sidecar.write_bytes(b"belongs to an earlier database")
    command("prepare", *source, "--owners-only", "--output", copy, denied=True)
    assert not copy.exists(), "A content backup alone must never reactivate access"
    source.extend(["--current-access",original])
    command("prepare", *source, "--owners-only", "--output", stale, denied=True)
    assert not stale.exists() and sidecar.read_bytes() == b"belongs to an earlier database"
    broken = tmp / "truncated.gpg"
    broken.write_bytes(archive.read_bytes()[:64])
    command("prepare", "--archive", broken, "--sha256", hashlib.sha256(broken.read_bytes()).hexdigest(),
            "--current-access", original, "--owners-only", "--output", copy, denied=True)
    assert not copy.exists()
    command("prepare", *source, "--output", copy, denied=True)
    for invalid in (["ada", "pending"], ["bruno"], ["ada", "unknown"]):
        approved.write_text(json.dumps({room: invalid}))
        command("prepare", *source, "--approved", approved, "--output", copy, denied=True)
        assert not copy.exists()
    assert epoch(original) == old_epoch
    approved.write_text(json.dumps(membership))
    result = command("prepare", *source, "--approved", approved, "--output", copy)
    assert result["activations"] == 0 and result["members"] == 3
    assert old_epoch != epoch(copy) and copy.stat().st_mode & 0o077 == 0
    check_permissions(tmp, copy, source, room)
    print("ok  Encrypted online snapshot, trusted digest, new generations, no overwrite or revived codes", flush=True)

    # After the snapshot, A makes changes that reach B and then goes offline.
    key = next(x["id"] for x in a.request("files")["files"] if x["path"] == "main.tex")
    edit(a, key, 4, "blue ")
    merged([a, b], "The blue field is quiet.")
    figure = bytes(range(256)) * 300
    (paths["A"] / "figure.png").write_bytes(figure)
    r.import_reviewed(a, "figure.png")
    r.wait_for(lambda: (paths["B"] / "figure.png").read_bytes() == figure and b.synced())
    before = frame_info(original)
    # The other writer may still be running 0.4. They can carry an encrypted
    # name through a server recovery even without a history UI.
    name = "Approved before the service interruption"
    bookmark = a.request("nameVersion", name=name)
    r.wait_for(lambda: b.request("files")["seq"] >= bookmark["seq"] and a.synced() and b.synced(),
               msg="old peer retained name")
    b.close()
    # The old service acknowledges one more change while only A is connected.
    # This is absent from both the backup and B's otherwise up-to-date cache.
    unique = "Field notes. "
    edit(a, key, 0, unique)
    merged([a], unique + "The blue field is quiet.")
    assert frame_info(original)[0] == before[0] + 2
    a.close()
    r.stop(server)

    # C adds a different ending and figure before B returns. Force the restored
    # relay to reuse positions at least as high as B's acknowledged cursor.
    server, _ = r.relay(copy, port)
    c = connect(paths["C"], access["c"])
    merged([c], "The field is quiet.")
    edit(c, key, len("The field is quiet."), " End.")
    (paths["C"] / "second.png").write_bytes(b"second")
    r.import_reviewed(c, "second.png")
    r.wait_for(lambda: c.synced() and frame_info(copy)[1] >= before[1])
    b = connect(paths["B"], legacy=True)
    expected = "The blue field is quiet. End."
    merged([b, c], expected)
    fresh = connect(paths["Return"], access["a"])
    merged([fresh, b, c], expected)
    for writer in (fresh, b, c):
        r.wait_for(lambda: (writer.path / "figure.png").read_bytes() == figure
                   and (writer.path / "second.png").read_bytes() == b"second")
    complete = frame_info(copy)
    assert complete[0] == 8, complete
    for client in (fresh, c):
        r.wait_for(lambda: client.request("timeline", named=True)["versions"], msg="name after recovery")
        named = client.request("timeline", named=True)["versions"]
        assert len(named) == 1 and named[0]["name"] == name and named[0]["version"] == bookmark["version"]
        assert named[0]["uploader"] == "bruno", "the recovering account is the uploader"
        assert named[0]["author"] == "ada", "credit must stay with the original writer"
        recovered = client.request("history", id=key, expanded=True)["revisions"]
        assert any(v["author"] == "ada" and v["uploader"] == "bruno" for v in recovered)
        current = client.request("blame", id=key)["revisions"]
        assert {v["author"] for v in current} == {"ada", "celine"}
        assert any(v["author"] == "ada" and v["uploader"] == "bruno" for v in current)
        folder = Path(client.request("exportVersion", version=named[0]["version"])["folder"])
        assert (folder / "main.tex").read_text() == "The blue field is quiet."
        assert (folder / "figure.png").read_bytes() == figure and not (folder / "second.png").exists()
    print("ok  A returning peer recovered the encrypted name and exact pre-outage folder", flush=True)
    for client in (fresh, b, c):
        client.close()
    r.stop(server)
    server, _ = r.relay(copy, port)
    b, c = connect(paths["B"]), connect(paths["C"])
    merged([b, c], expected)
    assert frame_info(copy) == complete
    print("ok  Surviving peer restored text and assets without the author, late join and second restart", flush=True)
    a = connect(paths["A"])
    merged([a, b, c], unique + expected)
    assert frame_info(copy)[0] == complete[0] + 1
    for client in (a, b, c):
        r.wait_for(lambda: client.request("timeline", named=True)["versions"], msg="reindexed named version")
        mark = client.request("timeline", named=True)["versions"]
        assert len(mark) == 1 and mark[0]["version"] == bookmark["version"] and mark[0]["uploader"] == "bruno"
    c.close()
    print("ok  A change missing on every returning Mac appeared exactly once when its original Mac rejoined",
          flush=True)

    directory.stdin.write("remove\n")
    directory.stdin.flush()
    assert directory.stdout.readline().strip() == "removed"
    for client in (a, b):
        client.close()
    r.stop(server)
    # The operator's independently reviewed list excludes the later removal.
    source[-1] = copy
    command("prepare", *source, "--approved", approved, "--output", tmp / "forbidden.sqlite", denied=True)
    approved.write_text(json.dumps({room: ["ada", "bruno"]}))
    restricted = tmp / "restricted.sqlite"
    command("prepare", *source, "--approved", approved, "--output", restricted)
    assert epoch(restricted) not in [old_epoch, epoch(copy)]
    server, _ = r.relay(restricted, port)
    blocked = r.Client(paths["Denied"])
    blocked.request(**access["c"])
    r.wait_for(lambda: "access" in blocked.request("status")["sync"]["links"][0]["note"])
    assert not (blocked.path / "main.tex").exists()
    owners = tmp / "owners.sqlite"
    assert command("prepare", *source, "--owners-only", "--output", owners)["members"] == 1
    print("ok  Reviewed access, removed member denied on reconnect, owners-only recovery", flush=True)
    blocked.close()
    r.stop(server)
    check_partial_upload(tmp, public, owners, room, paths["A"], port, frame_info(copy)[0], unique + expected)


@contextmanager
def isolated_keyring():
    with TemporaryDirectory(prefix="coset-gpg-", dir="/tmp") as keydir:
        prior = os.environ.get("GNUPGHOME")
        os.environ["GNUPGHOME"] = keydir
        try:
            yield
        finally:
            if prior is not None:
                os.environ["GNUPGHOME"] = prior
            else:
                del os.environ["GNUPGHOME"]
            sp.run(["gpgconf", "--homedir", keydir, "--kill", "gpg-agent"], check=True)


def encrypted_authority(tmp, archive_db, current, reviewed):
    # The synthetic relay has stopped. Treat this fresh authorization
    # export as independently confirmed by the operator. During recovery
    # neither the source DB nor the live server is supplied to prepare.
    with isolated_keyring():
        public = fixture_key(tmp)
        papers = tmp / "papers"
        papers.mkdir()
        source = vault_roundtrip(papers, public, archive_db, None)
        approval = tmp / "authority"
        approval.mkdir()
        _, export, _, digest = vault_roundtrip(approval, public, current, None, access_only=True)
        command("verify", "--archive", export, "--sha256", digest, denied=True)
        restored = tmp / "restored-from-vault.sqlite"
        options = [*source, "--approved", reviewed, "--output", restored]
        command("prepare", *options, "--current-access-archive", export, denied=True)
        command("prepare", *options, "--current-access-archive", export,
                "--access-sha256", "0" * 64, denied=True)
        command("prepare", *options, "--current-access-archive", source[1],
                "--access-sha256", source[-1], denied=True)
        assert not restored.exists()
        command("prepare", *options, "--current-access-archive", export, "--access-sha256", digest)
        with closing(sqlite3.connect(restored)) as db:
            assert db.execute("SELECT COUNT(*) FROM devices WHERE removed IS NOT NULL").fetchone()[0] == 2
            assert db.execute("SELECT COUNT(*) FROM device_approvals").fetchone()[0] == 0
            assert db.execute("SELECT COUNT(*) FROM activations").fetchone()[0] == 0
        print("ok  Older paper plus independently encrypted current access, no live database for restore", flush=True)
        return restored


if __name__ == "__main__":
    with isolated_keyring():
        isolated(exercise)
