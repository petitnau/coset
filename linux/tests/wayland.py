#!/usr/bin/env python3
"""Exercise the Ubuntu updater and paper windows under an isolated Wayland desktop."""
import argparse
import os
from pathlib import Path
import subprocess as sp
from tempfile import TemporaryDirectory
import time

ROOT = Path(__file__).resolve().parents[2]


def exercise(build, home):
    # A seatless Weston headless backend crashes Qt 6.4's inputDirection().
    # Nest Weston in Xvfb to provide input devices. Qt only sees Wayland.
    env = dict(PATH="/usr/bin:/bin", HOME=str(home), XDG_RUNTIME_DIR=str(home),
               LANG="C.UTF-8", WAYLAND_DISPLAY="coset-wayland", XDG_SESSION_TYPE="wayland",
               COSET_FIXTURE=str(ROOT / "demo"), COSET_DISABLE_UPDATE_CHECKS="1",
               LIBGL_ALWAYS_SOFTWARE="1", QT_QPA_PLATFORM="wayland")
    if os.environ.get("COSET_SIGNER_FIXTURE"):
        env["COSET_SIGNER_FIXTURE"] = str(Path(os.environ["COSET_SIGNER_FIXTURE"]).resolve(strict=True))
    weston = ["weston", "--no-config", "--backend=x11-backend.so", "--use-pixman",
              "--socket=coset-wayland", "--width=1640", "--height=1100", "--idle-time=0"]
    with (home / "weston.log").open("w") as log:
        proc = sp.Popen(weston, env=dict(env, DISPLAY=os.environ["DISPLAY"], XAUTHORITY=os.environ["XAUTHORITY"]),
                        stdout=log, stderr=sp.STDOUT)
        try:
            for _ in range(120):
                if proc.poll() is not None:
                    raise RuntimeError("Weston exited before the test")
                if (home / "coset-wayland").is_socket():
                    break
                time.sleep(0.1)
            else:
                raise TimeoutError("Weston did not start")
            sp.run([build / "coset-update-check"], env=env, cwd=home, timeout=60, check=True)
            sp.run([build / "coset-check", "documentAndNavigation", "helpAndReport", "gitOperations",
                    "linkedScrolling", "failedBuildKeepsPageAndZoom", "frozenPdfEditions",
                    "automaticOutsideReview", "heldExternalSave", "partialOutsideSave",
                    "externalDeletion", "visibleDeletions", "closingAfterLastKey"],
                   env=env, cwd=home, timeout=180, check=True)
        except Exception:
            print((home / "weston.log").read_text()[-1200:])
            raise
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except sp.TimeoutExpired:
                proc.kill()
                proc.wait()


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("build", type=Path)
    args = cli.parse_args()
    if not os.environ.get("DISPLAY") or not os.environ.get("XAUTHORITY"):
        raise SystemExit("Use xvfb-run -a -s '-screen 0 1800x1280x24 -nolisten tcp' python3 -B linux/tests/wayland.py .build/linux")
    with TemporaryDirectory(prefix="coset-wayland-") as work:
        exercise(args.build.resolve(strict=True), Path(work))
