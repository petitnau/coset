#!/usr/bin/env python3
"""Archive the committed Coset source and an Ubuntu 26.04 build recipe."""
import argparse
from datetime import datetime, timezone
import os
from pathlib import Path
import re
import subprocess as sp
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
FOLDER = "Coset-Ubuntu-26.04/"
SOURCE = FOLDER + "coset/"


def git(*args):
    return sp.check_output(["git", *args], cwd=ROOT, env=dict(os.environ, TZ="UTC"))


def package(output):
    commit = git("rev-parse", "HEAD").decode().strip()
    if git("status", "--porcelain", "--untracked-files=normal").strip():
        raise SystemExit("Commit the intended changes before archiving the source.")
    output.mkdir(parents=True, exist_ok=True)
    time = int(git("show", "-s", "--format=%ct", commit))
    stamp = datetime.fromtimestamp(time, timezone.utc).timetuple()[:6]
    with TemporaryDirectory(dir=output) as temp:
        path = Path(temp) / "source.zip"
        git("archive", "--format=zip", "--prefix=" + SOURCE, "--output=" + str(path.resolve()), commit)
        with ZipFile(path, "a") as archive:
            def add(name, data, mode=0o644):
                entry = ZipInfo(FOLDER + name, stamp)
                entry.external_attr = (0o100000 | mode) << 16
                archive.writestr(entry, data, compress_type=ZIP_DEFLATED)

            cmake = archive.read(SOURCE + "linux/CMakeLists.txt").decode()
            version = re.search(r"project\(CosetLinux VERSION (\d+\.\d+\.\d+) ", cmake)
            build = re.search(r'set\(COSET_BUILD "((?:(?:dev|rc)[1-9]\d*)?)" CACHE', cmake)
            if not version or not build:
                raise SystemExit("Check the Coset version in linux/CMakeLists.txt.")
            deb = version[1] + ("~" + build[1] if build[1] else "")
            app = deb.replace("~", "-")
            target = output / f"Coset-{app}-Ubuntu-26.04-Source.zip"
            if target.exists():
                raise SystemExit(f"Already exists — {target}")
            templates = SOURCE + "linux/ubuntu/"
            for name in ("Containerfile", ".dockerignore"):
                add(name, archive.read(templates + name))
            script = archive.read(templates + "build.sh.in").decode()
            script = script.replace("@REVISION@", commit[:12]).replace("@DEB_VERSION@", deb)
            sp.run(["bash", "-n"], input=script, text=True, check=True)
            add("build.sh", script, 0o755)
            status = "Private test build. Use a copy of your paper.\n" if build[1] else ""
            add("START HERE.txt", f"""Coset {app} source for Ubuntu 26.04 on Intel and AMD PCs
Revision {commit}
{status}
Extract the ZIP. Open a terminal in the folder containing this file.

If you use Docker or Podman, run

    bash build.sh

You can install Podman first with sudo apt install podman.
Run the build as a regular user. The first build downloads several GB.

To install the resulting package, run

    sudo apt install ./coset-linux_{deb}_amd64.deb

Launch Coset from Applications. Choose Example Paper for a local project.
Press Ctrl+Enter to typeset. F10 opens the main menu.
To collaborate, use a one-use activation key in Account and choose your username.

The container builds on Ubuntu 24.04 for library compatibility and uses the
TeX Live 2025 helper for Ubuntu 26.04. Keep CosetTypeset-source.zip beside
the installer. It includes the corresponding modified compiler sources.

The complete checkout is in coset/. See coset/linux/README.md for the native
build and tests. The Mac build is described in coset/README.md. See
coset/docs/Release.md for changes and coset/docs/LinuxUpdates.md for updates.
""")
        with ZipFile(path) as archive:
            if archive.testzip() or archive.comment != commit.encode():
                raise SystemExit("Failed to verify the source archive.")
            files = {SOURCE + name for name in git("ls-tree", "-r", "--name-only", "-z", commit).decode().split("\0")
                     if name}
            entries = [p for p in archive.namelist() if p.startswith(SOURCE) and not p.endswith("/")]
            if set(entries) != files or len(entries) != len(files):
                raise SystemExit("The ZIP contents differ from the committed file list.")
        os.link(path, target)
    print(f"Archived {commit} in {target}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("output", type=Path, nargs="?", default=ROOT / "artifacts")
    package(cli.parse_args().output)
