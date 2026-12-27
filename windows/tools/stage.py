#!/usr/bin/env python3
"""Stage a Windows x64 build and validate every bundled, named DLL import.

The QA and user builds have different executables, link targets and destinations.
No path lookup, project code or downloaded installer runs during packaging.
"""
import argparse
import collections
import hashlib
import json
from pathlib import Path
import re
import runpy
import shutil
import subprocess

SYSTEM = set("""
advapi32 ncrypt authz bcrypt bcryptprimitives comdlg32 combase comctl32 crypt32
d2d1 d3d11 d3d12 d3d9 dbghelp dnsapi dwmapi dwrite dxgi gdi32 imm32 iphlpapi kernel32
mpr mscms msimg32 msvcrt netapi32 ntdll ole32 oleaut32 psapi rpcrt4 secur32 setupapi
shcore shell32 shlwapi user32 userenv uxtheme version winhttp winmm ws2_32 wtsapi32
cryptui cryptnet normaliz winspool wintrust dcomp powrprof propsys hid wininet wldap32
wsock32 oleacc winnsi usp10 wevtapi shfolder winbrand msvcp_win ucrtbase pathcch
cryptbase mswsock kernelbase
""".split())


def system(name):
    return name.startswith(("api-ms-win-", "ext-ms-win-")) or name == "winspool.drv" or (
        name.endswith(".dll") and name[:-4] in SYSTEM
    )


def inspect(path, tool):
    result = subprocess.check_output(
        [tool, "--coff-imports", "--coff-exports", path], text=True
    )
    if "Format: COFF-x86-64\n" not in result:
        raise ValueError(f"{path.name} is not a Windows x64 binary")
    imports, exports = {}, set()
    for block, content in re.findall(
        r"^(Import|DelayImport|Export) \{\n(.*?)^\}", result, flags=re.S | re.M
    ):
        match = re.search(r"^  Name: (.*)$", content, re.M)
        if not match:
            continue
        name = match[1].strip()
        if block == "Export":
            exports.add(name)
        else:
            imports[name.lower()] = set(re.findall(r"^  Symbol: (.*?) \(\d+\)$", content, re.M))
    return imports, exports


def stage(args):
    build = args.build.resolve()
    out = args.output.resolve()
    if out.exists():
        raise ValueError("Choose a fresh output folder to avoid stale DLLs")
    available = {}
    for folder in (args.qt / "bin", args.engine, args.features):
        for file in folder.glob("*.dll"):
            key = file.name.lower()
            if key in available and file.read_bytes() != available[key].read_bytes():
                raise ValueError(f"Different builds provide {key}")
            available[key] = file
    pending = collections.deque([
        (build / "Coset.exe", "Coset.exe"),
        (args.engine / "coset-service.exe", "coset-service.exe"),
    ])
    plugins = [
        "platforms/qwindows.dll", "styles/qmodernwindowsstyle.dll",
        "imageformats/qgif.dll", "imageformats/qjpeg.dll", "imageformats/qico.dll",
        "imageformats/qpdf.dll", "networkinformation/qnetworklistmanager.dll",
        "tls/qschannelbackend.dll",
    ]
    if args.qa:
        plugins.append("platforms/qoffscreen.dll")
        for name in ("coset-windows-check", "coset-bridge", "coset-check", "coset-library-check",
                     "coset-update-check", "coset-native-check"):
            pending.append((build / f"{name}.exe", f"{name}.exe"))
        if (args.engine / "coset-core-check.exe").is_file():
            pending.append((args.engine / "coset-loopback.exe", "coset-loopback.exe"))
            for suite in ("core", "desktop", "files", "folder", "local", "process", "reconnect", "service"):
                name = f"coset-{suite}-check.exe"
                pending.append((args.engine / name, name))
    pending.extend((args.qt / "share/qt6/plugins" / p, p) for p in plugins)

    imports, exports, paths, manifest = {}, {}, {}, {}
    systems = set()
    while pending:
        src, dest = pending.popleft()
        key = src.name.lower()
        if key in imports:
            continue
        required, public = inspect(src, args.readobj)
        imports[key] = {}
        exports[key] = public
        paths[dest] = src
        for library, names in required.items():
            if system(library):
                systems.add(library)
                continue
            if library not in available:
                raise ValueError(f"{dest} requires an absent DLL {library}")
            file = available[library]
            imports[key][library] = names
            pending.append((file, file.name))
        data = src.read_bytes()
        home = str(Path.home())
        if home.encode() in data or home.encode("utf-16le") in data:
            raise ValueError(f"{dest} contains a local build path")
        manifest[dest] = {
            "size": len(data), "sha256": hashlib.sha256(data).hexdigest(),
            "deps": sorted(imports[key]),
        }

    symbols = 0
    for name, imported in imports.items():
        for key, names in imported.items():
            symbols += len(names)
            missing = names - exports[key]
            if missing:
                raise ValueError(f"{name} cannot resolve {key} symbols {sorted(missing)}")
    if not {"cosetfeatures.dll", "coset_desktop.dll", "qt6widgets.dll"} <= imports.keys():
        raise ValueError("This is not a full desktop build")
    if args.qa:
        if b"COSET_TEST_PORT" not in (args.engine / "coset-service.exe").read_bytes() or (
            b"desktopParity" not in (args.features / "CosetFeatures.dll").read_bytes()
        ):
            raise ValueError("Both test libraries must use isolated accounts and the loopback transport")
    else:
        if "qt6test.dll" in imports or any(n in imports for n in ("coset-loopback.exe", "coset-bridge.exe")):
            raise ValueError("Found test binaries in the user package")
        for key, word in (("coset-service.exe", b"COSET_TEST_PORT"),
                          ("cosetfeatures.dll", b"desktopParity")):
            src = next(src for src in paths.values() if src.name.lower() == key)
            if word in src.read_bytes():
                raise ValueError(f"Refusing a test build of {key}")

    out.mkdir(parents=True)
    for dest, src in paths.items():
        target = out / dest
        target.parent.mkdir(exist_ok=True)
        shutil.copyfile(src, target)
    (out / "qt.conf").write_text("[Paths]\nPrefix=.\nPlugins=.\n")
    root = Path(__file__).resolve().parents[2]
    shutil.copytree(root / "demo", out / "Example", ignore=shutil.ignore_patterns(".*"))
    if args.qa:
        command = (root / "windows/Check.cmd").read_text().replace("\n", "\r\n")
        (out / "Check.cmd").write_bytes(command.encode("ascii"))
        # Generate the same paper as the Ubuntu benchmark on the build
        # host so a Windows tester needs neither Python nor the source tree.
        runpy.run_path(str(root / "linux/tests/illustrated.py"))["illustrated"](out / "Illustrated")
    for path in sorted(out.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Unexpected link in the staged build: {path.name}")
        if path.is_file():
            name = path.relative_to(out).as_posix()
            data = path.read_bytes()
            checksum = hashlib.sha256(data).hexdigest()
            if name in manifest and checksum != manifest[name]["sha256"]:
                raise ValueError(f"{name} changed during staging")
            manifest.setdefault(name, {"size": len(data), "sha256": checksum})
    report = dict(qa=args.qa, files=manifest, system=sorted(systems), validated_imports=symbols)
    out.with_name(out.name + ".json").write_text(json.dumps(report, indent=2) + "\n")
    print(f"Checked {len(paths)} x64 binaries and {symbols} bundled imports in {out.name}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    for key in ("build", "qt", "engine", "features", "output", "readobj"):
        cli.add_argument("--" + key, required=True, type=Path)
    cli.add_argument("--qa", action="store_true")
    stage(cli.parse_args())
