#!/usr/bin/env python3
"""Pull both encrypted streams from a disposable Linux VM into a Mac vault.

Run after scripts/check.sh. The wrapper must use a pinned local test VM
with the same checkout at ~/src/coset. All data is generated in this test.
"""
from contextlib import closing
import hashlib
import json
from pathlib import Path
import shlex
import sqlite3
import subprocess as sp
import sys
import tempfile

import replicas as r
from history import isolated
from recovery import command, fixture_key, isolated_keyring

# The only bytes sent to the test relay are the public certificate and a
# three-member test project created inside this run's private directory.
SENDER = """
from pathlib import Path
import shutil, subprocess as sp, sys, tempfile
with tempfile.TemporaryDirectory(prefix='coset-transport-') as name:
    public, db = (Path(name) / p for p in ('recipient.gpg','fixture.sqlite'))
    public.write_bytes(sys.stdin.buffer.read(int(sys.argv[1])))
    with db.open('xb') as f:
        shutil.copyfileobj(sys.stdin.buffer, f)
    sp.run(['deploy/coset-vault', 'send', '--recipient', public, '--recipient-sha256', sys.argv[2],
            '--store', db, *sys.argv[3:]], check=True)
"""


def exercise(tmp):
    r.EXE = Path(".build/check-service/release/coset").resolve(strict=True)
    r.ENV["COSET_HOME"] = str(tmp / "state")
    db = tmp / "test.sqlite"
    server, _ = r.relay(db)
    control, _ = r.fixture(db)
    r.stop(server)
    r.stop(control)
    clean = tmp / "fixture.sqlite"
    with closing(sqlite3.connect(db)) as before, closing(sqlite3.connect(clean)) as after:
        before.backup(after)
        after.execute("PRAGMA journal_mode=DELETE")
    cert = fixture_key(tmp).read_bytes()
    record = {}

    for name in ("papers", "access"):
        flags = ["--access-only"] if name == "access" else []
        vault, receipts = tmp / (name + "-vault"), tmp / (name + "-receipts")
        vault.mkdir(mode=0o700)
        receipts.mkdir(mode=0o700)
        remote = ("set -eu; test \"$(hostname)\" = coset-linux; cd ~/src/coset; " +
                  shlex.join(["python3", "-B", "-c", SENDER, str(len(cert)), hashlib.sha256(cert).hexdigest(),
                              *flags]))
        options = [*flags, "--vault", vault, "--records", receipts]
        with tempfile.TemporaryFile() as stream:
            stream.write(cert)
            stream.write(clean.read_bytes())
            stream.seek(0)
            with sp.Popen([sys.argv[1], remote], stdin=stream, stdout=sp.PIPE) as sender:
                incoming = sp.run(["deploy/coset-vault", "receive", *options],
                                  stdin=sender.stdout, capture_output=True, timeout=90)
                sender.stdout.close()
                assert sender.wait(timeout=45) == 0
                assert incoming.returncode == 0, incoming.stderr
        receipt = json.loads(incoming.stdout)["receipt"]
        status = json.loads(sp.check_output(["deploy/coset-vault", "check", *options]))
        assert status["ok"] and status["receipt"] == receipt
        counts = json.loads(sp.check_output(["deploy/coset-vault", "verify", *options, "--receipt", receipt]))
        assert counts["projects"] == 1 and counts["members"] == 3
        digest = json.loads((receipts / (receipt + ".json")).read_bytes())["sha256"]
        record[name] = (vault / (receipt + ".gpg"), digest)
        print(f"PASS  Linux to Mac, {name}, independently stored receipt and offline decrypt", flush=True)

    papers, digest = record["papers"]
    authority, access_digest = record["access"]
    result = command("prepare", "--archive", papers, "--sha256", digest, "--owners-only",
                     "--current-access-archive", authority, "--access-sha256", access_digest,
                     "--output", tmp / "candidate.sqlite")
    assert result["projects"] == result["members"] == result["frames"] == 1
    print("PASS  Isolated candidate from two streams with only the owner reauthorized", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        raise SystemExit("Run python3 -B tests/backup_transport.py PATH_TO_TEST_VM_WRAPPER")
    with isolated_keyring():
        isolated(exercise)
