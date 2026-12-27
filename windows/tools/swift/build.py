#!/usr/bin/env python3
"""Build a Windows x64 CosetFeatures DLL from macOS using the shared app sources."""

import argparse
from collections import deque
from functools import partial
import hashlib
import json
from pathlib import Path
import re
import shutil
import sys
import tempfile

sys.dont_write_bytecode = True
from sources import HERE, REPO, WORK, digest
from toolchain import Toolchain

sys.path.insert(0, str(HERE.parent))
from stage import inspect, system

sys.path.insert(0, str(REPO / "scripts"))
from typeset import require_typeset

TEX = REPO / "typeset/Sources"
PLATFORM = REPO / "windows/native"
ENGINE = REPO / "target/x86_64-pc-windows-gnullvm/release"
QA_MARKERS = (
    "COSET_TEST_", "COSET_HOME", "COSET_TOOL", "desktopParity", "DesktopParity",
    "interruptBeforeSend", "interruptAfterSend",
)


def features():
    # SwiftPM evaluates #if os(Windows) for its host. Keep one shared list in
    # Package.swift and select the Windows target directories explicitly here.
    package = (REPO / "Package.swift").read_text()
    shared = re.search(r"let\s+shared\s*=\s*\[(.*?)\]\s*\.map", package, re.S)
    if not shared:
        raise ValueError("Check the shared Swift source list in Package.swift")
    names = re.findall(r'"(\w+)"', shared[1])
    if not names or re.sub(r'"\w+"|[\s,]', "", shared[1]):
        raise ValueError("Unrecognized shared Swift source list in Package.swift")
    files = [REPO / "mac/Coset" / f"{name}.swift" for name in names]
    for folder in ("desktop/ui", "linux/swift", "windows/swift"):
        matches = sorted((REPO / folder).rglob("*.swift"))
        if not matches or f'"{folder}"' not in package:
            raise ValueError(f"Check the {folder} source list in Package.swift")
        files.extend(matches)
    return files


def zlib_headers(prefix, folder):
    # Exposing the whole MinGW include tree would mix two different CRTs.
    folder.mkdir(exist_ok=True)
    for name in ("zlib.h", "zconf.h"):
        data = (prefix / "include" / name).read_bytes()
        if name == "zconf.h":
            data = data.replace(b"#define HAVE_UNISTD_H 1", b"/* MSVC lacks unistd.h */")
        (folder / name).write_bytes(data)
    (folder / "module.modulemap").write_text('module zlib [system] { header "zlib.h" export * }\n')


def cached(target, inputs, build, *additional):
    """Reuse a whole Windows module only while both inputs and results match."""
    marker = target.with_suffix(".sha256")
    outputs = [target, *additional]

    def fingerprint(files):
        hashes = [(str(p), digest(p)) for p in files]
        return hashlib.sha256(json.dumps(hashes).encode()).hexdigest()

    before = fingerprint(inputs)
    if marker.is_file() and all(p.is_file() for p in outputs):
        if marker.read_text() == before + fingerprint(outputs):
            print(f"Reusing {target.stem}", flush=True)
            return target
    marker.unlink(missing_ok=True)
    build()
    if fingerprint(inputs) != before:
        raise ValueError(f"{target.stem} inputs changed while compiling. Retry the build.")
    marker.write_text(before + fingerprint(outputs))
    return target


def application(tools, output, crypto, engine, qa, check):
    obj = tools.objects / ("qa" if qa else "release")
    obj.mkdir(exist_ok=True)
    native = (TEX / "CWindowsTeX/WindowsTeX.cpp", PLATFORM / "CosetPlatform.cpp")
    zlib = obj / "zlib"
    zlib_headers(tools.clang64, zlib)
    includes = [obj, zlib, *(src.parent / "include" for src in native)]
    flags = [arg for folder in includes for arg in ("-I", folder)]
    common = [HERE / "build.py", HERE / "sources.py", tools.modules / "inputs.sha256",
              REPO / "mac/Bridge.h", REPO / "Package.swift", TEX.parent / "Package.swift"]
    common.extend(sorted(p for folder in includes[1:] for p in folder.rglob("*") if p.is_file()))
    typeset_files = sorted((TEX / "CosetTypeset").glob("*.swift"))
    typeset_module = obj / "CosetTypeset.swiftmodule"
    # Keep compiler work and deadlines representative in the illustrated
    # benchmark. Only the feature bridge needs the loopback test hooks.
    typeset = cached(
        obj / "CosetTypeset.obj", [*common, *typeset_files],
        lambda: tools.compile("CosetTypeset", typeset_files, obj, flags=flags, static=True),
        typeset_module,
    )
    app_files = features()
    if check:
        tools.compile("CosetFeatures", app_files, obj, flags=flags, check=True, qa=qa)
        return None
    app = cached(
        obj / "CosetFeatures.obj", [*common, typeset_module, *app_files],
        lambda: tools.compile("CosetFeatures", app_files, obj, flags=flags, qa=qa),
    )
    objects = [app, typeset]
    for src in native:
        target = obj / f"{src.stem}.obj"
        options = ["-std=c++20", "-Wall", "-Wextra", "-DUNICODE", "-D_UNICODE",
                   "-I", src.parent / "include", "-I", zlib]
        objects.append(cached(target, [*common, src], partial(tools.native, src, target, options)))
    rust = engine / "libcoset_desktop.dll.a"
    if not rust.is_file():
        rust = engine / "coset_desktop.dll.lib"
    return tools.link(
        "CosetFeatures", output, [*objects, *crypto],
        [rust, tools.clang64 / "lib/libz.dll.a", "userenv.lib", "uuid.lib", "shlwapi.lib", "oleaut32.lib"],
    )


def probe(tools, output, crypto):
    source = HERE / "tests"
    obj = tools.compile("Smoke", [source / "Smoke.swift"], tools.objects)
    tools.link("Smoke", output, [obj, *crypto])
    target = output / "probe.exe"
    tools.run(tools.bin / "x86_64-w64-mingw32-clang", source / "probe.c", output / "Smoke.lib", "-o", target)
    return target


def check_exports(dll, exports, qa):
    expected = set()
    for path in features():
        expected.update(re.findall(r'@_cdecl\("(coset_\w+)"\)', path.read_text()))
    required = expected | {"coset_features", "coset_features_free", "coset_vim_call", "coset_typeset_call"}
    if required - exports:
        raise ValueError(f"Missing exported functions {sorted(required - exports)}")
    data = dll.read_bytes()
    if qa and b"desktopParity" not in data:
        raise ValueError("QA helper missing from test DLL")
    if not qa:
        for word in QA_MARKERS:
            if word.encode() in data or word.encode("utf-16le") in data:
                raise ValueError(f"QA marker {word} in production DLL")
    print(f"Verified {len(expected)} exported Coset functions")


def verify(tools, entry, engine, qa):
    """Reuse the desktop packager's PE reader. Leave the Rust DLL in its own folder."""
    locations = (tools.clang64 / "bin", tools.work / "runtime", entry.parent)
    available = {p.name.lower(): p for folder in locations for p in folder.glob("*.dll")}
    if engine:
        available["coset_desktop.dll"] = engine / "coset_desktop.dll"
    pending = deque([entry])
    imports, exports, paths = {}, {}, {}
    while pending:
        file = pending.popleft()
        key = file.name.lower()
        if key in paths:
            continue
        required, public = inspect(file, tools.bin / "llvm-readobj")
        paths[key], exports[key] = file, public
        imports[key] = {lib: names for lib, names in required.items() if not system(lib)}
        for lib in imports[key]:
            if lib not in available:
                raise ValueError(f"{file.name} needs {lib}")
            pending.append(available[lib])
    count = 0
    for name, imported in imports.items():
        for lib, names in imported.items():
            missing = names - exports[lib]
            if missing:
                raise ValueError(f"{name} cannot resolve {lib} symbols {sorted(missing)}")
            count += len(names)
    if engine:
        if "coset_desktop.dll" not in paths:
            raise ValueError("CosetFeatures does not import the desktop engine")
        check_exports(entry, exports[entry.name.lower()], qa)
    for file in [*paths.values(), *entry.parent.glob("*.lib")]:
        data = file.read_bytes()
        prefixes = [str(Path.home()), str(Path.home()).replace("/", "\\")]
        if file.stem in ("CosetFeatures", "Smoke"):
            # Avoid leaking workspace subfolders in native __FILE__ diagnostics.
            prefixes.extend(["/builder/", "\\builder\\", "/.build/", "\\.build\\"])
        for prefix in prefixes:
            if any(prefix.encode(fmt) in data for fmt in ("utf-8", "utf-16le")):
                raise ValueError(f"Local build path in {file.name}")
    for key, file in paths.items():
        if key != "coset_desktop.dll" and file.parent != entry.parent:
            shutil.copyfile(file, entry.parent / file.name)
    print(f"Verified {len(paths)} x64 PE files and {count} named non-system imports")
    return {path.name: digest(path) for path in paths.values()}


def build(args):
    if not args.probe:
        require_typeset()
    work = args.work.resolve()
    tools = Toolchain(work, args.jobs, args.verbose)
    engine = None if args.probe else args.engine.resolve()
    name = "probe" if args.probe else "qa" if args.qa else "release"
    if engine and not args.check and not (engine / "coset_desktop.dll").is_file():
        raise SystemExit("Supply --engine with a built coset_desktop.dll and import library")
    crypto = tools.build_crypto()
    with tempfile.TemporaryDirectory(dir=work / "cache") as tmp:
        folder = Path(tmp)
        if args.probe:
            entry = probe(tools, folder, crypto)
        else:
            entry = application(tools, folder, crypto, engine, args.qa, args.check)
        if args.check:
            return
        hashes = verify(tools, entry, engine, args.qa)
        destination = work / name
        destination.mkdir(exist_ok=True)
        extra = {p.name for p in destination.glob("*.dll")} - {p.name for p in folder.glob("*.dll")}
        if extra:
            raise ValueError(f"Unmanaged or stale DLLs in {destination}: {sorted(extra)}")
        for file in folder.iterdir():
            file.replace(destination / file.name)
        report = work / f"cache/{name}-sha256.json"
        report.write_text(json.dumps(hashes, indent=2, sort_keys=True) + "\n")
        print(f"Wrote {destination / entry.name}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--work", type=Path, default=WORK)
    cli.add_argument("--engine", type=Path, default=ENGINE, help="Prebuilt Rust DLL and import library")
    cli.add_argument("--qa", action="store_true", help="Build a separate test DLL with COSET_QA")
    mode = cli.add_mutually_exclusive_group()
    mode.add_argument("--check", action="store_true", help="Type-check application Swift without linking")
    mode.add_argument("--probe", action="store_true", help="Build the standalone C and Swift runtime probe")
    cli.add_argument("--jobs", type=int, default=4, help="Parallel C/C++ jobs for Swift Crypto")
    cli.add_argument("--verbose", action="store_true", help="Print all compiler and linker commands")
    options = cli.parse_args()
    if options.probe and options.qa:
        cli.error("--probe is independent of the app configuration")
    build(options)
