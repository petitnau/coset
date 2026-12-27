#!/usr/bin/env python3
"""Archive the committed editor and its pinned CosetTypeset sources together."""
import argparse
from io import BytesIO
import os
from pathlib import Path
import subprocess as sp
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from typeset import ROOT, TYPESET, require_typeset


def git(*args, cwd=ROOT):
    return sp.check_output(["git", *args], cwd=cwd, env=dict(os.environ, TZ="UTC"))


def revision():
    if not (ROOT / ".git").exists():
        raise SystemExit("Create source archives from a Git checkout.")
    require_typeset(clean=True)
    commit = git("rev-parse", "HEAD").decode().strip()
    if git("status", "--porcelain", "--untracked-files=normal", "--ignore-submodules=none").strip():
        raise SystemExit("Commit the intended changes before archiving the source.")
    return commit


def export(path, prefix, commit):
    # git archive leaves an empty directory for a gitlink. Read the second tree
    # by its recorded ID, never by branch name or by walking the build directory.
    pin = git("rev-parse", commit + ":typeset").decode().strip()
    git("archive", "--format=zip", "--prefix=" + prefix, "--output=" + str(path.resolve()), commit)
    data = git("archive", "--format=zip", "--prefix=" + prefix + "typeset/", pin, cwd=TYPESET)
    with ZipFile(BytesIO(data)) as package, ZipFile(path, "a") as archive:
        for entry in package.infolist():
            if not entry.is_dir():
                archive.writestr(entry, package.read(entry))
    return pin


def verify(path, prefix, commit):
    def files(folder, rev):
        names = git("ls-tree", "-r", "--name-only", "-z", rev, cwd=folder).decode().split("\0")
        return set(filter(None, names))

    pin = git("rev-parse", commit + ":typeset").decode().strip()
    expected = files(ROOT, commit) - {"typeset"}
    expected.update("typeset/" + name for name in files(TYPESET, pin))
    with ZipFile(path) as archive:
        if archive.testzip() or archive.comment != commit.encode():
            raise SystemExit("Failed to verify the source archive.")
        entries = [p for p in archive.namelist() if p.startswith(prefix) and not p.endswith("/")]
        if len(entries) != len(expected) or set(entries) != {prefix + name for name in expected}:
            raise SystemExit("The ZIP contents differ from the committed file list.")


def package(target):
    commit = revision()
    if target.exists():
        raise SystemExit(f"Already exists — {target}")
    target.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=target.parent) as temp:
        path = Path(temp) / "source.zip"
        pin = export(path, "Coset/", commit)
        verify(path, "Coset/", commit)
        os.link(path, target)
    print(f"Archived Coset {commit} and CosetTypeset {pin} in {target}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("target", type=Path, help="Path for a new source ZIP")
    package(cli.parse_args().target)
