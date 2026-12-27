"""Read the pinned Swift WiX bundle and Windows SDK MSI file names without installing them."""

from pathlib import Path
import re
import struct
import subprocess
import tempfile
import xml.etree.ElementTree as ET

from sources import SWIFT, digest


def msi_files(package):
    """Read the three file mapping tables in these MSIs. No custom actions run."""
    import olefile

    def stream_name(raw):
        # Windows Installer encodes pairs of characters in one storage code point.
        alphabet = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._"
        name = ""
        for char in map(ord, raw):
            if 0x3800 <= char < 0x4800:
                name += alphabet[char & 63] + alphabet[(char - 0x3800) >> 6]
            elif 0x4800 <= char < 0x4840:
                name += alphabet[char & 63]
            elif char != 0x4840:
                name += chr(char)
        return name

    with olefile.OleFileIO(package) as db:
        data = {stream_name(s): db.openstream(s).read() for s, in db.listdir()}

    pool = list(struct.iter_unpack("<HH", data["_StringPool"]))
    if pool[0][1] != 0:
        raise ValueError("This reader expects two-byte string table indices")
    encoding = "cp" + str(pool[0][0] or 1252)
    strings = [""]
    offset = 0
    for length, _ in pool[1:]:
        strings.append(data["_StringData"][offset:offset + length].decode(encoding))
        offset += length
    if offset != len(data["_StringData"]):
        raise ValueError("Invalid MSI string pool")

    def rows(name, columns):
        # Column-major storage. s is a string index, i and L are biased integers.
        buf = data[name]
        stride = sum(4 if kind == "L" else 2 for kind in columns)
        if len(buf) % stride:
            raise ValueError(f"Unexpected {name} table layout")
        count = len(buf) // stride
        start = 0
        values = []
        for kind in columns:
            unit = 4 if kind == "L" else 2
            fmt = "<" + str(count) + ("I" if unit == 4 else "H")
            column = struct.unpack_from(fmt, buf, start)
            if kind == "s":
                values.append([strings[n] for n in column])
            else:
                bias = 1 << (unit * 8 - 1)
                values.append([n - bias if n else 0 for n in column])
            start += count * unit
        return zip(*values)

    folders = {key: (parent, name.split(":")[0].split("|")[-1])
               for key, parent, name in rows("Directory", "sss")}

    def folder(key):
        parts = []
        while key:
            key, name = folders[key]
            if name not in ("", ".", "SourceDir"):
                parts.insert(0, name)
        return Path(*parts)

    components = {key: folder(d) for key, _, d, *_ in rows("Component", "sssiss")}
    result = {}
    for key, component, name, size, *_ in rows("File", "sssLssiL"):
        path = components[component] / name.split("|")[-1]
        if path.is_absolute() or ".." in path.parts:
            raise ValueError("Unexpected installation path")
        result[key] = (path, size)
    return result


def cabinet(helper, source, destination, selected, offset=0):
    """Extract chosen files from a signed input's cabinet into a fresh directory."""
    with source.open("rb") as file:
        file.seek(offset)
        header = file.read(512 << 10)
    position = struct.unpack_from("<I", header, 16)[0]
    groups, files, flags = struct.unpack_from("<HHH", header, 26)
    if header[:4] != b"MSCF" or flags:
        raise ValueError(f"Unsupported cabinet header in {source.name}")
    commands = []
    for group in range(groups):
        block, count, compression = struct.unpack_from("<IHH", header, 36 + 8 * group)
        if compression != 0x1503:
            raise ValueError("Expected LZX with a 2 MiB window")
        commands.append([helper, source, str(offset + block), str(count)])
    for _ in range(files):
        length, start, group = struct.unpack_from("<IIH", header, position)
        position += 16
        end = header.index(b"\0", position)
        name = header[position:end].decode("ascii")
        position = end + 1
        if name in selected:
            if not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.]*", name):
                raise ValueError("Unexpected cabinet member")
            commands[group].extend([str(start), str(length), destination / name])
    for command in commands:
        if len(command) > 4:
            subprocess.run(command, check=True)


def payloads(work, helper):
    """Locate the attached WiX cabinet and verify the x64 packages by SHA-512."""
    bundle = work / f"downloads/Swift-{SWIFT}.exe"
    with bundle.open("rb") as file:
        data = file.read(4 << 20)
    pe = struct.unpack_from("<I", data, 60)[0]
    sections = struct.unpack_from("<H", data, pe + 6)[0]
    size = struct.unpack_from("<H", data, pe + 20)[0]
    table = pe + 24 + size
    entry = next(i for i in range(table, table + 40 * sections, 40) if data[i:i + 8] == b".wixburn")
    base = struct.unpack_from("<I", data, entry + 20)[0]
    stub, _, signature, sig_size, kind, count, ux_size, _ = struct.unpack_from("<8I", data, base + 24)
    if kind != 1 or count != 2 or stub + ux_size > signature:
        raise ValueError("Unexpected Swift installer layout")
    raw = subprocess.check_output(
        ["/usr/bin/bsdtar", "-xOf", "-", "0"], input=data[stub:stub + ux_size]
    )
    wanted = {"windows.msi", "windows.cab", "sdk.windows.x64.cab", "rtl.msi", "rtl.cab"}
    targets = {entry.get("SourcePath"): (entry.get("FilePath"), entry.get("Hash").lower())
               for entry in ET.fromstring(raw).findall(".//{*}Payload")
               if entry.get("FilePath") in wanted}
    if {name for name, _ in targets.values()} != wanted:
        raise ValueError("Missing Swift platform or runtime payload")
    cache = work / "downloads/sdk"
    cache.mkdir(exist_ok=True)
    missing = {key for key, (name, sha) in targets.items()
               if not (cache / name).is_file() or digest(cache / name, "sha512") != sha}
    if missing:
        with tempfile.TemporaryDirectory(dir=work / "cache") as tmp:
            cabinet(helper, bundle, Path(tmp), missing, signature + sig_size)
            for key in missing:
                item = Path(tmp) / key
                name, sha = targets[key]
                if digest(item, "sha512") != sha:
                    raise ValueError(f"Invalid WiX payload {name}")
                item.replace(cache / name)
    return cache


def install_sdk(work, helper):
    cache = payloads(work, helper)
    for product, cabs in (("windows", ["windows", "sdk.windows.x64"]), ("rtl", ["rtl"])):
        files = msi_files(cache / f"{product}.msi")
        for cab in cabs:
            with tempfile.TemporaryDirectory(dir=work / "cache") as tmp:
                cabinet(helper, cache / f"{cab}.cab", Path(tmp), files)
                for item in Path(tmp).iterdir():
                    path, size = files[item.name]
                    if item.stat().st_size != size:
                        raise ValueError(f"Incorrect size for {path.name}")
                    if "Windows.sdk" in path.parts:
                        target = work.joinpath(*path.parts[path.parts.index("Windows.sdk"):])
                    elif product == "rtl" and path.suffix.lower() == ".dll":
                        target = work / "runtime" / path.name
                    else:
                        continue
                    target.parent.mkdir(exist_ok=True, parents=True)
                    item.replace(target)


def install_ucrt(work):
    """Use the matching Windows 11 UCRT headers instead of xwin's legacy UCRT."""
    files = msi_files(work / "downloads/ucrt11.msi")
    for kind, expected in (("headers", 66), ("libs", 2)):
        cab = work / f"downloads/ucrt11-{kind}.cab"
        count = 0
        with tempfile.TemporaryDirectory(dir=work / "cache") as tmp:
            subprocess.run(["/usr/bin/bsdtar", "-xf", cab, "-C", tmp], check=True)
            for item in Path(tmp).iterdir():
                path, size = files[item.name]
                if path.suffix == ".cat":
                    continue
                if size != item.stat().st_size:
                    raise ValueError(f"Incorrect size for {path.name}")
                if kind == "headers":
                    rel = path.relative_to("Windows Kits/10/Include/10.0.26100.0/ucrt")
                    target = work / "xwin/sdk/include/ucrt" / rel
                else:
                    if path.name not in ("ucrt.lib", "libucrt.lib"):
                        continue
                    rel = path.relative_to("Windows Kits/10/Lib/10.0.26100.0/ucrt/x64")
                    target = work / "xwin/sdk/lib/ucrt/x86_64" / rel
                target.parent.mkdir(parents=True, exist_ok=True)
                item.replace(target)
                count += 1
        if count != expected:
            raise ValueError(f"Unexpected count of UCRT {kind}")
