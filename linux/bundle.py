#!/usr/bin/env python3
"""Make an Ubuntu ZIP from a built .deb and matching worker sources."""
import argparse
from hashlib import sha256, sha512
from pathlib import Path
import re
import subprocess as sp
import tempfile
from zipfile import ZipFile


PROCESSORS = {"amd64": "Intel-AMD", "arm64": "ARM64"}
TEX = {"24.04": "2023", "26.04": "2025"}


def digest(stream, algorithm=sha256):
    result = algorithm()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        result.update(block)
    return result.hexdigest()


def check_worker(package, source, release):
    with tempfile.TemporaryDirectory(prefix="coset-worker-check-") as work:
        sp.run(["dpkg-deb", "--extract", package, work], check=True)
        base = Path(work) / "usr"
        if not (base / "libexec/coset/coset-tex").is_file() or (base / "libexec/coset/coset-bridge").exists():
            raise SystemExit("Expected a desktop package with its preview helper")
        pin = (base / "share/doc/coset/tex/Source.txt").read_text().strip()
    pins = Path(__file__).resolve().parents[1] / "typeset/Native/sources.txt"
    if pin not in pins.read_text().splitlines():
        raise SystemExit("Unknown preview helper")
    checksum, archive = pin.split()
    if not archive.startswith("texlive-" + TEX[release]):
        raise SystemExit(f"Ubuntu {release} needs the TeX Live {TEX[release]} preview helper")
    with ZipFile(source) as z:
        prefix = "CosetTypeset/Native/"
        if z.read(prefix + "BUILD-SOURCE").decode().strip() != pin:
            raise SystemExit("Preview helper and source ZIP do not match")
        with z.open(prefix + archive) as original:
            if digest(original, sha512) != checksum:
                raise SystemExit("TeX source archive checksum mismatch")


def bundle(package, source, release, output):
    def field(name):
        return sp.check_output(["dpkg-deb", "-f", package, name], text=True).strip()

    version, arch = field("Version"), field("Architecture")
    if (field("Package") != "coset-linux" or arch not in PROCESSORS or
            not re.fullmatch(r"\d+\.\d+\.\d+(?:~(?:dev\d*|rc[1-9]\d*))?", version)):
        raise SystemExit("Expected a Coset package for amd64 or arm64")
    check_worker(package, source, release)
    title = f"Coset-{version.replace('~', '-')}-Ubuntu-{release}-{PROCESSORS[arch]}"
    installer = f"coset-linux_{version}_{arch}.deb"
    notice = ""
    if "~" in version:
        kind = "release candidate" if "~rc" in version else "development build"
        notice = f"This is a private {kind}. Keep an independent backup of important papers.\n\n"
    instructions = f"""Coset {version.replace('~', '-')} for Ubuntu {release} · {PROCESSORS[arch]}

{notice}1. Extract the ZIP. Open the .deb in Ubuntu App Center or run this command
   from the folder containing this file

   sudo apt install ./{installer}

   Ubuntu may also install TeX Live, fonts and other dependencies.

2. Open Coset from Applications. Choose Example Paper for a local project.
   Press Ctrl+Enter to typeset. F10 opens the main menu.
   If the example needs TeX Live or a font, choose Help → TeX Live Setup.

3. Open Account to sign in with your username and password. To register, use
   your own one-time activation key. Store your recovery code privately.
   Tell the person inviting you just your username. Accept the invitation in
   Projects and choose an empty folder.

4. Git is optional. Share Project includes Git history for the live
   branches, including deleted files. To add it later, use Share Git History.
   Commit and Share sends staged changes through Coset. Push goes to a separate
   Git remote. If another writer commits first, open Review Incoming for any
   overlaps. Save Branch and Continue preserves the original state on the
   named local Git branch. Working files stay in place.

5. Help → Check for Updates shows published versions for this Ubuntu release
   and processor. Coset checks GitHub daily unless you turn that off in Settings.
   It asks before downloading, verifies the installer and opens it in Ubuntu.

The Source folder includes the matching preview helper sources.
There is no need to build them.
"""
    output.mkdir(parents=True, exist_ok=True)
    target = output / (title + ".zip")
    # Use an allowlist. Project folders, account keys, QA tools and other
    # files beside the package must never get swept into a bundle.
    inputs = {installer: package, "Source/CosetTypeset-source.zip": source}
    with tempfile.TemporaryDirectory(dir=output) as temp:
        path = Path(temp) / target.name
        with ZipFile(path, "w") as z:
            hashes = {}
            for name, file in inputs.items():
                with file.open("rb") as stream:
                    hashes[name] = digest(stream)
                z.write(file, title + "/" + name)
            z.writestr(title + "/Install.txt", instructions)
            z.writestr(title + "/SHA256SUMS", "".join(f"{h}  {n}\n" for n, h in hashes.items()))
        with ZipFile(path) as z:
            for name, expected in hashes.items():
                with z.open(title + "/" + name) as stream:
                    if digest(stream) != expected:
                        raise SystemExit("An input changed while creating the preview ZIP")
        path.replace(target)
    print(target)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--ubuntu", choices=TEX, required=True)
    cli.add_argument("package", type=Path)
    cli.add_argument("worker_source", type=Path)
    cli.add_argument("output_directory", type=Path)
    args = cli.parse_args()
    bundle(args.package, args.worker_source, args.ubuntu, args.output_directory)
