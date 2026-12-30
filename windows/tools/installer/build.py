#!/usr/bin/env python3
"""Wrap a checked Coset x64 user ZIP in an unsigned per-user NSIS installer."""
import argparse
import hashlib
import io
import os
from pathlib import Path, PureWindowsPath
import re
import shutil
import stat
import struct
import subprocess
import tempfile
import zipfile


HERE = Path(__file__).resolve().parent
PREFIX = "Coset-Windows-x64/"
INDEX = "SHA256SUMS.txt"
NOTICE = "Licenses/Installer.txt"
REQUIRED = {
    INDEX, "Read me.txt", "qt.conf", "Example/main.tex", "Licenses/Rust.txt",
    "Coset.exe", "coset-service.exe", "CosetFeatures.dll", "coset_desktop.dll",
    "Qt6Widgets.dll", "platforms/qwindows.dll",
}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def pe_header(data):
    offset = int.from_bytes(data[60:64], "little")
    if len(data) < offset + 24 or not data.startswith(b"MZ") or data[offset:offset + 4] != b"PE\0\0":
        raise ValueError("Invalid Windows executable")
    return offset


def machine(data):
    return struct.unpack_from("<H", data, pe_header(data) + 4)[0]


def resources(data):
    pe = pe_header(data)
    count, = struct.unpack_from("<H", data, pe + 6)
    optional, = struct.unpack_from("<H", data, pe + 20)
    table = pe + 24 + optional
    if table + 40 * count <= len(data):
        for offset in range(table, table + 40 * count, 40):
            name, size, start = struct.unpack_from("<8s8xII", data, offset)
            if name.rstrip(b"\0") == b".rsrc" and start + size <= len(data):
                return data[start:start + size]
    raise ValueError("Missing or truncated Windows resources")


def product_version(data):
    """Read the UTF-16 ProductVersion string record emitted by Coset.rc."""
    data = resources(data)
    key = "ProductVersion\0".encode("utf-16le")
    versions = set()
    for match in re.finditer(key, data):
        start = match.start() - 6
        if start < 0 or start % 4:
            continue
        size, count, kind = struct.unpack_from("<HHH", data, start)
        if kind != 1 or size != 6 + len(key) + 2 * count or start + size > len(data):
            continue
        value = data[match.end():start + size].decode("utf-16le")
        if value.endswith("\0") and re.fullmatch(r"[0-9A-Za-z.+-]+", value[:-1]):
            versions.add(value[:-1])
    if len(versions) != 1:
        raise ValueError("Missing or ambiguous ProductVersion in Coset.exe")
    return versions.pop()


def validate_name(name):
    # These names become literal NSIS instructions and Windows paths.
    if len(name) > 160:
        raise ValueError(f"Package path is too long {name!r}")
    for part in name.split("/"):
        if (not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_. +\-]*", part)
                or part.endswith((".", " "))
                or re.fullmatch(r"(?i)(CON|PRN|AUX|NUL|COM\d|LPT\d)", part.split(".")[0].rstrip())):
            raise ValueError(f"Unexpected package path {name!r}")
    suffix = Path(name).suffix.lower()
    if name in REQUIRED:
        return
    if name.startswith("Licenses/") and suffix in {"", ".txt", ".lib", ".inc", ".ijg", ".md"}:
        return
    if name.startswith("Example/") and suffix in {".tex", ".bib", ".pdf"}:
        return
    plugins = {".", "platforms", "styles", "imageformats", "networkinformation", "tls"}
    if (suffix != ".dll" or Path(name).parent.as_posix() not in plugins
            or Path(name).name.lower() in {"qt6test.dll", "qoffscreen.dll"}):
        raise ValueError(f"Unexpected user payload {name!r}")


def version_numbers(version):
    if version.endswith("-dev"):  # the first offline preview
        version += "0"
    match = re.fullmatch(r"([0-9]{1,5})\.([0-9]{1,5})\.([0-9]{1,5})(?:-(?:dev|rc)([0-9]{1,5}))?", version)
    if not match or any(int(part or 0) > 65535 for part in match.groups()):
        raise ValueError("Expected a Windows release, release candidate or development version")
    # Match the numeric version in windows/CMakeLists.txt. A candidate
    # follows every development build of the same version, e.g. dev10 < rc3.
    number = int(match[4] or 0)
    if number > 32767 or ("-rc" in version and not number):
        raise ValueError("Invalid prerelease build number")
    revision = 65535 if match[4] is None else number + (32767 if "-rc" in version else 0)
    return ".".join(str(int(part)) for part in (*match.groups()[:3], revision))


def unpack(source, folder, version):
    """Verify all bytes and return their digests. Pass folder=None for read-only checks."""
    version_numbers(version)
    if source.stat().st_size > 512 * 1024**2:
        raise ValueError("Unexpected ZIP size")
    data = source.read_bytes()
    if Path(f"{source}.sha256").read_text().strip() != f"{digest(data)}  {source.name}":
        raise ValueError("ZIP checksum or filename does not match its sidecar")
    hashes = {}
    index = None
    seen = {NOTICE.casefold()}
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        if len(archive.infolist()) > 4096 or sum(i.file_size for i in archive.infolist()) > 512 * 1024**2:
            raise ValueError("Unexpected package size")
        for item in archive.infolist():
            if (not item.filename.startswith(PREFIX) or item.orig_filename != item.filename
                    or stat.S_IFMT(item.external_attr >> 16) not in (0, stat.S_IFREG)):
                raise ValueError(f"Invalid ZIP entry {item.filename!r}")
            name = item.filename[len(PREFIX):]
            validate_name(name)
            if name.casefold() in seen:
                raise ValueError(f"Duplicate Windows file {name}")
            seen.add(name.casefold())
            contents = archive.read(item)
            if name.lower().endswith((".exe", ".dll")) and machine(contents) != 0x8664:
                raise ValueError(f"{name} must be Windows x64")
            if name == "Coset.exe" and product_version(contents) != version:
                raise ValueError("Installer version does not match Coset.exe")
            if ((name == "coset-service.exe" and b"COSET_TEST_PORT" in contents)
                    or (name == "CosetFeatures.dll" and b"desktopParity" in contents)):
                raise ValueError(f"Refusing a test build of {name}")
            if name == INDEX:
                index = contents
            if folder is not None:
                target = folder / name
                target.parent.mkdir(parents=True, exist_ok=True)
                with target.open("xb") as file:
                    file.write(contents)
            hashes[name] = digest(contents)
    if not REQUIRED <= hashes.keys():
        raise ValueError(f"Missing package entries {sorted(REQUIRED - hashes.keys())}")
    manifest = "".join(f"{sha}  {name}\n" for name, sha in sorted(hashes.items()) if name != INDEX)
    if manifest.encode() != index:
        raise ValueError("The package does not match its file manifest")
    return hashes


def instructions(work, hashes, version, numbers):
    # Only compile-time paths from the verified ZIP can be removed. Neither
    # the registry nor the installed manifest supplies a file list at runtime.
    files = sorted(PureWindowsPath(name) for name in hashes)
    folders = sorted({parent for path in files for parent in path.parents if parent.parts})
    size = sum((work / "payload" / name).stat().st_size for name in hashes)
    lines = [
        f'!define Version "{version}"',
        f'!define Numbers "{numbers}"',
        f'!define SizeKB {(size + 1023) // 1024}',
        f'!define MaxRoot {240 - len(max(hashes, key=len))}',
        "!macro Extract",
    ]
    previous = None
    for path in files:
        if path.parent != previous:
            dest = PureWindowsPath("$INSTDIR") / path.parent
            lines.append(f'    SetOutPath "{dest}"')
            lines.append("    IfErrors failed")
            previous = path.parent
        lines.append(f'    File "payload/{path.as_posix()}"')
        lines.append("    IfErrors failed")
    lines.extend(["!macroend", "!macro Remove"])
    for directory in folders:
        lines.append(f'    !insertmacro CheckDirectory "$INSTDIR\\{directory}"')
    for path in files:
        lines.append(f'    !insertmacro RemoveFile "{path}" "{hashes[path.as_posix()]}"')
    for directory in reversed(folders):
        lines.append(f'    RMDir "$INSTDIR\\{directory}"')
    lines.append("!macroend")
    (work / "payload.nsh").write_text("\n".join(lines) + "\n", encoding="ascii")


def build(args):
    numbers = version_numbers(args.version)
    kit = args.nsis.resolve()
    compiler = kit / "bin/makensis"
    if not compiler.is_file():
        raise FileNotFoundError("Run prepare.py or provide --nsis with a local NSIS prefix")
    output = args.output
    checksum = Path(f"{output}.sha256")
    if output.suffix.lower() != ".exe" or os.path.lexists(output) or os.path.lexists(checksum):
        raise ValueError("Choose a fresh .exe output path")
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        work = Path(temp)
        folder = work / "payload"
        hashes = unpack(args.zip, folder, args.version)
        notice = (kit / "COPYING").read_bytes()
        (folder / NOTICE).write_bytes(notice)
        hashes[NOTICE] = digest(notice)
        instructions(work, hashes, args.version, numbers)
        for file in ("setup.nsi", "hash.nsh"):
            shutil.copyfile(HERE / file, work / file)
        # unpack() already matched the requested version against Coset.exe.
        icon = "CosetPreview.ico" if "-" in args.version else "Coset.ico"
        shutil.copyfile(HERE.parents[2] / "brand" / icon, work / "Coset.ico")
        subprocess.run([compiler, "-NOCONFIG", "-WX", "-V2", "setup.nsi"], cwd=work,
                       env={**os.environ, "NSISDIR": str(kit / "share/nsis")}, check=True)
        setup = work / "Coset-Setup.exe"
        data = setup.read_bytes()
        if (machine(data) != 0x14C or product_version(data) != args.version
                or b'level="asInvoker"' not in resources(data)):
            raise ValueError("Unexpected NSIS bootstrapper, version or elevation manifest")
        setup.replace(output)
    result = digest(data)
    with checksum.open("x") as file:
        file.write(f"{result}  {output.name}\n")
    print(output, len(hashes) - 1, "verified package files", result)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--zip", type=Path, required=True)
    cli.add_argument("--version", required=True)
    action = cli.add_mutually_exclusive_group(required=True)
    action.add_argument("--output", type=Path)
    action.add_argument("--check-only", action="store_true", help="Validate the input ZIP without extraction")
    cli.add_argument("--nsis", type=Path)
    args = cli.parse_args()
    if args.check_only:
        files = unpack(args.zip, None, args.version)
        print(args.zip, args.version, len(files), "verified package files")
    else:
        if args.nsis is None:
            from prepare import KIT
            args.nsis = KIT
        build(args)
