#!/usr/bin/env python3
"""Stage a stable GitHub Windows or Linux update on a Mac. Never uploads anything.

Run with --sign only when preparing a public release. The asset name and
signed package fields are the contract in linux/src/updatefeed.cpp.
"""
import argparse
import base64
import hashlib
from email.parser import BytesParser
import json
from pathlib import Path
import plistlib
import re
import shutil
import sys
import zipfile
import subprocess as sp
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
DOMAIN = b"Coset Linux updates v1\n"
WINDOWS = b"Coset Windows updates v1\n"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def contents(path):
    # CPack on Coset's Ubuntu builders uses a gzip-compressed control file.
    # macOS has both ar and tar. Never extract or execute the installer.
    control = sp.check_output(["ar", "-p", path.resolve(), "control.tar.gz"])
    body = sp.check_output(["tar", "-xzOf", "-", "./control"], input=control)
    return BytesParser().parsebytes(body)


def digest(path):
    h = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def encode(value):
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()


def release_notes(version, notes):
    require(re.fullmatch(r"(?:0|[1-9][0-9]{0,5})(?:\.(?:0|[1-9][0-9]{0,5})){2}", version),
            "Expected a stable version")
    notes = notes.strip()
    require(0 < len(notes.encode("utf-16-le")) <= 16384, "Use up to 8192 characters of plain release notes")
    return notes


def windows_payload(version, notes, archive, installer):
    notes = release_notes(version, notes)
    entries = []
    for kind, package in (("zip", archive), ("setup", installer)):
        size = package.stat().st_size
        require(0 < size <= 512 * 1024**2, "Unexpected Windows package size")
        entries.append(dict(system="windows", architecture="x64", format=kind, bytes=size, sha256=digest(package)))
    return WINDOWS + encode(dict(version=version, notes=notes, packages=entries))


def prepare_windows(stage, version, notes, path, key):
    # A portable release must already have the correct version and update key.
    release_notes(version, notes)
    original = digest(path)
    require(Path(f"{path}.sha256").read_text().strip() == f"{original}  {path.name}",
            "The Windows archive doesn’t match its checksum")
    target = stage / "Coset-Windows-x64.zip"
    require(not target.exists(), "Duplicate Windows package")
    shutil.copyfile(path, target)
    require(digest(target) == original, "Windows package changed while staging")
    with zipfile.ZipFile(target) as package:
        application = package.read("Coset-Windows-x64/Coset.exe")
        require(len(base64.b64decode(key, validate=True)) == 32 and key.encode() in application,
                "This build does not carry the matching Windows release key")
    # Build Setup from exactly the portable bytes the updater will verify.
    # The installer builder verifies each file, product version and architecture.
    Path(f"{target}.sha256").write_text(f"{original}  {target.name}\n")
    setup = stage / "Coset-Windows-x64-Setup.exe"
    sp.run([sys.executable, "-B", ROOT / "windows/tools/installer/build.py",
            "--version", version, "--zip", target, "--output", setup], check=True)
    require(digest(target) == original, "Windows package changed while staging")
    return windows_payload(version, notes, target, setup)


def prepare(stage, version, notes, packages):
    notes = release_notes(version, notes)
    entries = []
    for ubuntu, path in packages:
        require(ubuntu in ("24.04", "26.04"), "Unknown Ubuntu target")
        fields = contents(path)
        arch = fields["Architecture"]
        require(fields["Package"] == "coset-linux" and fields["Version"] == version
                and arch in ("amd64", "arm64"), "Expected the matching stable Coset .deb")
        target = stage / f"coset-linux_{version}_ubuntu{ubuntu}_{arch}.deb"
        require(not target.exists(), "Duplicate package for this Ubuntu release and architecture")
        original = digest(path)
        shutil.copyfile(path, target)
        size = target.stat().st_size
        require(0 < size <= 512 * 1024**2 and original == digest(target),
                "Installer size or checksum changed during staging")
        entries.append(dict(ubuntu=ubuntu, architecture=arch, bytes=size, sha256=original))
    require(entries, "Choose at least one package")
    return DOMAIN + encode(dict(version=version, notes=notes, packages=entries))


def sign(data, tool, options, plist):
    require(data.startswith((DOMAIN, WINDOWS)), "Unexpected desktop signing domain")
    platform = "Windows" if data.startswith(WINDOWS) else "Linux"
    with TemporaryDirectory() as work:
        payload = Path(work) / f"Coset-{platform}.bin"
        payload.write_bytes(data)
        signature = sp.check_output([tool, *options, "-p", payload], text=True).strip()
        require(len(base64.b64decode(signature, validate=True)) == 64 and payload.read_bytes() == data,
                f"Invalid {platform} signature")
        sp.run(["swift", "-module-cache-path", ROOT / ".build/modules", ROOT / "scripts/verify-update.swift",
                "--" + platform.lower(), plist, payload, signature], check=True)
    return encode(dict(payload=base64.b64encode(data).decode("ascii"), edSignature=signature)) + b"\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    targets = parser.add_mutually_exclusive_group(required=True)
    targets.add_argument("--package", nargs=2, metavar=("UBUNTU", "DEB"), action="append")
    targets.add_argument("--windows", type=Path, metavar="ZIP", help="Checked stable Windows x64 archive")
    parser.add_argument("--notes", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True, help="New assets directory")
    parser.add_argument("--sign", action="store_true", help="Sign with the regular Sparkle account")
    args = parser.parse_args()
    platform = "Windows" if args.windows else "Linux"
    plist = ROOT / "mac/Info.plist"
    info = plistlib.loads(plist.read_bytes())
    version = info["CFBundleShortVersionString"]
    require(not args.output.exists(), "Choose a new assets directory")
    require("CosetCandidate" not in info and info["CFBundleIdentifier"] == "studio.coset.editor",
            "The public feed is reserved for stable builds")
    args.output.parent.mkdir(exist_ok=True, parents=True)
    with TemporaryDirectory(dir=args.output.parent) as tmp:
        stage = Path(tmp) / platform
        stage.mkdir()
        notes = args.notes.read_text(encoding="utf-8")
        if args.windows:
            data = prepare_windows(stage, version, notes, args.windows, info["SUPublicEDKey"])
        else:
            data = prepare(stage, version, notes, [(ubuntu, Path(path)) for ubuntu, path in args.package])
        if args.sign:
            sparkle = Path(sp.check_output([ROOT / "scripts/sparkle.sh"], text=True).strip())
            envelope = sign(data, sparkle / "bin/sign_update", ["--account", info["CFBundleIdentifier"]], plist)
            require(len(envelope) <= 96 * 1024, "Shorten the release notes")
            (stage / f"Coset-{platform}.json").write_bytes(envelope)
        else:
            (stage / "unsigned-payload.bin").write_bytes(data)
        stage.rename(args.output)
    print(f"Prepared {'signed' if args.sign else 'unsigned'} {platform} assets in {args.output}")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, zipfile.BadZipFile, sp.CalledProcessError) as error:
        raise SystemExit(f"Couldn’t prepare the desktop update — {error}")
