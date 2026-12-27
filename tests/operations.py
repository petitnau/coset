#!/usr/bin/env python3
"""Exercise relay health and its operator-only alerts, entirely on loopback."""
import argparse
import json
from pathlib import Path
import re
import subprocess as sp
from tempfile import TemporaryDirectory
import time


def exercise(tmp, relay):
    db = tmp / "relay.sqlite"
    report = tmp / "status.json"
    with sp.Popen([relay, "relay", "--store", db, "--port", "0", "--max-store-mib", "128",
                   "--max-project-mib", "32", "--health-file", report],
                  stdout=sp.PIPE, text=True) as server:
        try:
            startup = server.stdout.readline()
            port = re.search(r"ws://127\.0\.0\.1:(\d+)/sync", startup)[1]
            args = ["deploy/coset-health", "--store", db, "--relay", relay,
                    "--port", port, "--min-free-mib", "1"]
            deadline = time.monotonic() + 5
            while not report.exists() and time.monotonic() < deadline:
                time.sleep(0.02)
            initial = json.loads(report.read_bytes())
            assert report.stat().st_mode & 0o077 == 0
            assert initial["databaseLimit"] == 128 * 1024**2 and initial["projectLimit"] == 32 * 1024**2
            assert set(initial) == {"format", "checked", "connections", "databaseBytes", "databaseLimit",
                                    "largestProjectBytes", "projectLimit", "lastRefusal", "lastConnectionLimit"}

            def run(expected, path=report, *extra):
                result = sp.run([*args, "--report", path, *extra], capture_output=True, timeout=16)
                assert result.returncode == expected, (result.stderr, result.stdout)
                if expected != 2:
                    data = json.loads(result.stdout)
                    assert data["ok"] == (expected == 0) and data["budgetMiB"] == 128
                    return data["alerts"]

            assert run(0) == []
            stale = tmp / "operator-test.json"
            for field, value, warning in [
                ("checked", 1, "stale"),
                ("lastRefusal", int(time.time()), "refused"),
                ("lastConnectionLimit", int(time.time()), "connection limit"),
                ("databaseBytes", 105 * 1024**2, "database at"),
                ("largestProjectBytes", 26 * 1024**2, "project at"),
            ]:
                stale.write_text(json.dumps({**initial, field: value}))
                assert any(warning in msg for msg in run(1, stale)), warning
            assert any("low space" in msg for msg in run(1, report, "--min-free-mib", "9999999999"))
            for payload in [None, [], {}, {**initial, "lastRefusal": "invalid"}]:
                stale.write_text(json.dumps(payload))
                run(2, stale)
        finally:
            server.terminate()
    run(2)
    print("ok  Live relay, private health report, stale/missing service, capacity, refusals and free space")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--relay", type=Path, default=Path(".build/check-service/release/coset"))
    with TemporaryDirectory(prefix="coset-health-") as folder:
        exercise(Path(folder), parser.parse_args().relay.absolute())
