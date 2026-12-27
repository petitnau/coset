#!/usr/bin/env python3
"""Use the CosetTypeset commit recorded by the editor's Git index."""
import argparse
from pathlib import Path
import subprocess as sp

ROOT = Path(__file__).resolve().parents[1]
TYPESET = ROOT / "typeset"
UPDATE = "git submodule update --init --checkout -- typeset"


def require_typeset(clean=False):
    if (ROOT / ".git").exists():
        pin = sp.check_output(["git", "rev-parse", "--verify", ":typeset"], cwd=ROOT, text=True).strip()
        # A plain clone has an empty submodule. Never switch an existing checkout
        # behind a contributor's back, even when it has no uncommitted changes.
        if not (TYPESET / ".git").exists() and (not TYPESET.exists() or not any(TYPESET.iterdir())):
            sp.run(UPDATE.split(), cwd=ROOT, check=True)
        if not (TYPESET / ".git").exists():
            raise SystemExit(f"Expected a Git submodule at typeset/. Save any local work before running {UPDATE}.")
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
