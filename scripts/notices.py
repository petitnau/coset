#!/usr/bin/env python3
"""Build deduplicated dependency notices for a locked desktop target."""
import argparse
from pathlib import Path
import json
import subprocess

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--target", default="aarch64-apple-darwin")
parser.add_argument("--cargo", default="cargo")
parser.add_argument("--output", type=Path, default=root / "docs" / "ThirdParty.txt")
args = parser.parse_args()
platform = "Windows" if "windows" in args.target else "Linux" if "linux" in args.target else "macOS"
tex = "MacTeX" if platform == "macOS" else "TeX Live"
metadata = json.loads(subprocess.check_output([
    args.cargo, "metadata", "--locked", "--offline", "--format-version", "1",
    "--filter-platform", args.target,
], cwd=root))
packages = [p for p in metadata["packages"] if p["source"]]
out = [
    "Coset · Third-party software",
    "",
    f"The following Rust crates are dependencies of the {platform} build, including build tools.",
    "The license column reproduces the expressions in their manifests. Identical texts are",
    "collected once. Numbers in brackets refer to those texts below.",
    f"{tex} and Git are separate programs provided by the user.",
    "",
    "libsqlite3-sys includes SQLite. The core SQLite source is in the public domain.",
    "https://www.sqlite.org/copyright.html",
    "",
]
licenses = {}
extra = root / "docs" / "licenses"
for p in sorted(packages, key=lambda p: (p["name"], p["version"])):
    base = Path(p["manifest_path"]).parent
    files = sorted(q for q in base.iterdir() if q.is_file() and q.name.upper().startswith(
        ("LICENSE", "LICENCE", "COPYING", "NOTICE", "COPYRIGHT")))
    if not files:
        fallback = extra / (("objc2" if p["name"].startswith("objc2-") else p["name"]) + ".txt")
        if not fallback.is_file():
            raise SystemExit("Missing license text for " + p["name"])
        files.append(fallback)
    references = []
    for path in files:
        text = path.read_text(errors="replace").strip()
        if text:
            nr = licenses.setdefault(text, len(licenses)+1)
            references.append(f"[{nr}]")
    out.append(f"{p['name']} {p['version']}  ·  {p['license']}  {' '.join(references)}")
    out.append("  " + (p["repository"] or f"https://crates.io/crates/{p['name']}"))
out += ["", "License texts"]
for text, number in licenses.items():
    out += ["", "-" * 72, f"[{number}]", "", text]
dest = args.output
dest.write_text("\n".join(out) + "\n")
print(f"{len(packages)} dependencies, {len(licenses)} distinct license texts in {dest}")
