#!/usr/bin/env python3
"""Build a portable Windows x64 ZIP or a separate, explicitly named QA kit."""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import zipfile


def digest(data):
    return hashlib.sha256(data).hexdigest()


def include_tree(files, root, section):
    if not root.is_dir():
        raise FileNotFoundError(root)
    for path in sorted(root.rglob("*")):
        if path.is_file() and not path.is_symlink() and not path.name.startswith("."):
            files[f"{section}/{path.relative_to(root).as_posix()}"] = path.read_bytes()


def msys(files, kit):
    """Match the actual loaded DLLs to original CLANG64 packages, not guesses."""
    index = json.loads(Path(__file__).with_name("clang64.json").read_text())
    qt = kit / "msysqt/clang64/share"
    required = {Path(p).name.casefold(): p for p in files if p.endswith(".dll")}
    origins = defaultdict(set)
    for key, info in index.items():
        src = kit / "downloads" / info["file"]
        if not src.is_file():
            continue
        if digest(src.read_bytes()) != info["sha"]:
            raise ValueError(f"Package checksum changed for {key}")
        with tarfile.open(src, "r:*") as archive:
            for item in archive:
                candidate = required.get(Path(item.name).name.casefold())
                if candidate and item.isfile() and archive.extractfile(item).read() == files[candidate]:
                    origins[key].add(candidate)
    covered = set().union(*origins.values())
    notices = [
        "This Windows build links the Qt libraries dynamically.",
        "The original packages are available from https://repo.msys2.org/mingw/clang64/.",
        "For upstream sources and patches, see https://github.com/msys2/MINGW-packages.",
        "",
    ]
    for key, names in sorted(origins.items()):
        info = index[key]
        notices.extend([info["file"], "SHA-256 " + info["sha"], "  " + ", ".join(sorted(names)), ""])
        if key == "icu":
            license_file = next((qt / "icu").glob("*/LICENSE"))
            files["Licenses/MSYS2/icu/LICENSE"] = license_file.read_bytes()
        else:
            include_tree(files, qt / "licenses" / key, "Licenses/MSYS2/" + key)
    files["Licenses/MSYS2 packages.txt"] = "\r\n".join(notices).encode()
    files["Licenses/LLVM-MinGW.txt"] = (kit / "llvm/LICENSE.TXT").read_bytes()
    for path in (kit / "llvm/x86_64-w64-mingw32/share/mingw32").glob("COPYING*"):
        files["Licenses/MinGW-w64/" + path.name] = path.read_bytes()
    return covered


def notices(files, args):
    covered = msys(files, args.kit)
    files["Licenses/OpenSSL.txt"] = args.openssl.read_bytes()
    include_tree(files, args.swift, "Licenses/Swift")
    for record in (args.swift / "Runtime-SHA256.txt").read_text().splitlines():
        if not record.strip():
            continue
        checksum, name = record.split(None, 1)
        if digest(files[name]) != checksum:
            raise ValueError(f"{name} differs from Swift runtime manifest")
        covered.add(name)
    for name in sorted(files):
        if name.endswith(".dll") and name not in ("CosetFeatures.dll", "coset_desktop.dll") and name not in covered:
            raise ValueError(f"Unattributed Windows library {name}")
    for title in ("COPYRIGHT", "LICENSE-APACHE", "LICENSE-MIT"):
        files[f"Licenses/Rust std/{title}.txt"] = (args.std / title).read_bytes()
    with tempfile.TemporaryDirectory() as work:
        result = Path(work) / "Rust.txt"
        subprocess.run([sys.executable, args.root / "scripts/notices.py", "--target",
                        "x86_64-pc-windows-gnullvm", "--output", result], check=True)
        files["Licenses/Rust.txt"] = result.read_bytes()


def package(args):
    build = args.stage
    report = json.loads(build.with_name(build.name + ".json").read_text())
    if report["qa"] != args.checks or not report["validated_imports"]:
        raise ValueError("The checked build must match the requested package type")
    if args.checks and not args.output.name.endswith("-Checks.zip"):
        raise ValueError("Use a separate filename ending in -Checks.zip for the QA kit")
    files = {}
    for name, metadata in report["files"].items():
        data = (build / name).read_bytes()
        if digest(data) != metadata["sha256"]:
            raise ValueError(f"{name} changed after dependency verification")
        files[name] = data
    required = {"Coset.exe", "coset-service.exe", "CosetFeatures.dll", "coset_desktop.dll", "platforms/qwindows.dll"}
    if args.checks:
        required.update({"Qt6Test.dll", "Check.cmd", "coset-check.exe", "coset-native-check.exe",
                         "coset-update-check.exe", "coset-library-check.exe", "Illustrated/main.tex"})
    elif "Qt6Test.dll" in files or "Check.cmd" in files or b"COSET_TEST_PORT" in files.get("coset-service.exe", b""):
        raise ValueError("Unexpected test build")
    if not required <= files.keys():
        raise ValueError("Incomplete Windows package")
    if not {"qt.conf", "Example/main.tex", "Example/preamble.tex"} <= files.keys():
        raise ValueError("Missing the checked Qt configuration or example paper")
    guide = "Checks.txt" if args.checks else "Read me.txt"
    files["Read me.txt"] = (args.root / "windows" / guide).read_text().replace("\n", "\r\n").encode()
    notices(files, args)
    files["SHA256SUMS.txt"] = "".join(
        f"{digest(data)}  {name}\n" for name, data in sorted(files.items())
    ).encode()
    if len(set(name.casefold() for name in files)) != len(files):
        raise ValueError("Duplicate filename on Windows")
    args.output.parent.mkdir(exist_ok=True, parents=True)
    if args.output.exists() or args.output.suffix.lower() != ".zip":
        raise ValueError("Choose a new ZIP output path")
    directory = "Coset-Windows-x64-Checks/" if args.checks else "Coset-Windows-x64/"
    with tempfile.TemporaryDirectory(dir=args.output.parent) as work:
        temporary = Path(work) / "Coset.zip"
        with zipfile.ZipFile(temporary, "w", compression=zipfile.ZIP_DEFLATED) as archive:
            for name, data in sorted(files.items()):
                if name.startswith("/") or ".." in Path(name).parts or ":" in name or "\\" in name:
                    raise ValueError(f"Invalid archive member {name}")
                if str(Path.home()).encode() in data:
                    raise ValueError(f"Private build path in {name}")
                archive.writestr(directory + name, data)
        with zipfile.ZipFile(temporary) as archive:
            for name, data in files.items():
                if archive.read(directory + name) != data:
                    raise ValueError(f"Archive verification failed for {name}")
        temporary.replace(args.output)
    checksum = digest(args.output.read_bytes())
    args.output.with_suffix(".zip.sha256").write_text(f"{checksum}  {args.output.name}\n")
    print(args.output.name, len(files), "files", checksum)


if __name__ == "__main__":
    root = Path(__file__).resolve().parents[2]
    build = root / ".build"
    cli = argparse.ArgumentParser(description=__doc__)
    cli.set_defaults(root=root)
    cli.add_argument("--stage", type=Path, required=True)
    cli.add_argument("--checks", action="store_true", help="Package only a loopback test stage")
    cli.add_argument("--output", type=Path, required=True)
    cli.add_argument("--kit", type=Path, default=build / "windows-cross")
    cli.add_argument("--std", type=Path, default=build / "winrust/rust-std-1.89.0-x86_64-pc-windows-gnullvm")
    cli.add_argument("--swift", type=Path, help="Matching Swift runtime notices directory")
    cli.add_argument("--openssl", type=Path, help="Override the Qt kit's OpenSSL license")
    arguments = cli.parse_args()
    if arguments.openssl is None:
        arguments.openssl = arguments.kit / "msysqt/clang64/share/licenses/openssl/LICENSE"
    if arguments.swift is None:
        arguments.swift = build / "winswift" / ("notices-qa" if arguments.checks else "notices")
    package(arguments)
