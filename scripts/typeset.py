#!/usr/bin/env python3
"""Use the CosetTypeset commit recorded by the editor's Git index."""
import argparse
from pathlib import Path
import subprocess as sp
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TYPESET = ROOT / "typeset"
UPDATE = "git submodule update --init --checkout -- typeset"


def initialize():
    # Upgrading from a vendored version leaves ignored caches where Git needs
    # an empty directory. Keep them out of the new compiler's build and never
    # move a checkout, a symlink or an unrecognized file.
    if TYPESET.is_symlink() or (TYPESET.exists() and not TYPESET.is_dir()):
        raise SystemExit("Expected a directory at typeset/. Move the existing path aside first.")
    if (TYPESET / ".git").exists():
        return
    entries = list(TYPESET.iterdir()) if TYPESET.exists() else []
    for item in entries:
        cache = item.name in (".build", ".swiftpm") and item.is_dir()
        if item.is_symlink() or not (cache or (item.name == ".DS_Store" and item.is_file())):
            raise SystemExit(f"Found local files in typeset/. Move the directory aside, then run {UPDATE}.")
    if entries:
        builds = ROOT / ".build"
        builds.mkdir(exist_ok=True)
        backup = Path(tempfile.mkdtemp(prefix="previous-typeset-", dir=builds)) / "typeset"
        TYPESET.rename(backup)
        print(f"Saved old compiler caches in {backup}", file=sys.stderr)
    if sp.run(UPDATE.split(), cwd=ROOT).returncode:
        raise SystemExit(f"Could not fetch CosetTypeset. Retry with {UPDATE}.")


def require_typeset(clean=False):
    if (ROOT / ".git").exists():
        pin = sp.check_output(["git", "rev-parse", "--verify", ":typeset"], cwd=ROOT, text=True).strip()
        initialize()
        actual = sp.check_output(["git", "rev-parse", "HEAD"], cwd=TYPESET, text=True).strip()
        if actual != pin:
            raise SystemExit(f"Coset expects CosetTypeset {pin[:12]}, found {actual[:12]}. "
                             f"Save any local work, then run {UPDATE}.")
        if clean and sp.check_output(["git", "status", "--porcelain", "--untracked-files=normal"], cwd=TYPESET):
            raise SystemExit("Commit or set aside changes in typeset/ before packaging.")
    # Complete source ZIPs include the pinned package without any Git metadata.
    for name in ("Package.swift", "Sources/CosetTypeset/Typeset.sb", "Native/sources.txt"):
        if not (TYPESET / name).is_file():
            raise SystemExit("Missing CosetTypeset. Use the complete source ZIP or run "
                             "git clone --recurse-submodules https://github.com/petitnau/coset.git")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--clean", action="store_true", help="Reject local compiler edits when packaging")
    require_typeset(clean=cli.parse_args().clean)
