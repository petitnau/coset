#!/usr/bin/env python3
"""Collect third-party runtime notices and provenance for an existing DLL build."""

import argparse
from pathlib import Path
import sys

sys.dont_write_bytecode = True
from sources import CRYPTO, PACKAGES, RELEASE, TOOLCHAIN, WINDOWS, WORK, dependencies, digest, obtain

SWIFT_REPO = "https://raw.githubusercontent.com/swiftlang"
CORE = "0ca84095d1de77cad1a866ebbad28f8db98a0826c6055d92b0608c5baa1643e2"
FOUNDATION = "2245a990b635558be210fb3eb4f8a6f7a49aebc0fefbf5859146a65ddc7ddcf3"
LICENSES = {
    "Swift": (
        f"{SWIFT_REPO}/swift/{RELEASE}/LICENSE.txt",
        "770af8291f708538d8ff885a0bbc4e045cd700531741c4f99528d435c14d7f55",
    ),
    "Swift-Dispatch": (f"{SWIFT_REPO}/swift-corelibs-libdispatch/{RELEASE}/LICENSE", CORE),
    "Swift-Corelibs-Foundation": (f"{SWIFT_REPO}/swift-corelibs-foundation/{RELEASE}/LICENSE", CORE),
    "Swift-Foundation": (f"{SWIFT_REPO}/swift-foundation/{RELEASE}/LICENSE.md", FOUNDATION),
    "Swift-Foundation-ICU": (f"{SWIFT_REPO}/swift-foundation-icu/{RELEASE}/LICENSE.md", FOUNDATION),
    "ICU76": (
        "https://raw.githubusercontent.com/unicode-org/icu/release-76-1/LICENSE",
        "01edac20612b1e590c1c1cfb02b7218c6adc7b0a944eda7a1e03aeee10725aed",
    ),
    "BoringSSL": (
        "https://raw.githubusercontent.com/google/boringssl/0226f30467f540a3f62ef48d453f93927da199b6/LICENSE",
        "827c8d8fc207c2392794eef9e00fe246f9f61fdcc132556c275be3dd8c3cd97f",
    ),
}


def collect(work, fetch, qa=False):
    mode = "qa" if qa else "release"
    dlls = work / mode
    if not (dlls / "CosetFeatures.dll").is_file():
        raise ValueError(f"Run the {mode} build first")
    source = work / "packages/swift-crypto"
    llvm, prefix = dependencies(work)
    target = work / ("notices-qa" if qa else "notices")
    target.mkdir(exist_ok=True)
    titles = [
        "Coset for Windows x64",
        "Swift and native dependencies",
        "",
        "Swift 6.3.2, Foundation, Dispatch and BlocksRuntime are from the Swift.org",
        "Windows x64 runtime. Copyright Apple Inc. and the Swift project authors.",
        "Foundation ICU contains ICU 76 data and code. Its Unicode and third-party",
        "notices are included with the Swift project licenses.",
        "",
        "msvcp140.dll, vcruntime140.dll and vcruntime140_1.dll are Microsoft Visual",
        "C++ runtime 14.42.34433.0 from that same Swift.org runtime package.",
        "Copyright Microsoft Corporation. All rights reserved.",
        "The applicable Microsoft terms govern these files.",
        "https://learn.microsoft.com/visualstudio/releases/2022/redistribution",
        "",
        "The feature DLL includes Swift Crypto 4.5.2, its vendored BoringSSL and XKCP",
        "sources, and compiler support routines from LLVM-MinGW. The zlib and",
        "libunwind runtime packages come from MSYS2 CLANG64.",
        "",
        "Runtime and source packages, with SHA-256",
    ]
    for url, checksum in (WINDOWS, PACKAGES["swift-crypto-4.5.2.tar.gz"], *TOOLCHAIN.values()):
        titles.extend([url, checksum, ""])

    entries = {}
    for key, spec in LICENSES.items():
        name = f"{key}.txt"
        file = obtain(work / "downloads/notices" / name, spec, fetch)
        entries[name] = (file.read_bytes(), spec[0])
    for part in ("LICENSE", "NOTICE"):
        name = f"{part}.txt"
        entries[f"Swift-Crypto-{name}"] = ((source / name).read_bytes(), f"{CRYPTO}/{name}")
    for library in ("zlib", "libunwind"):
        path = f"clang64/share/licenses/{library}/LICENSE"
        entries[f"{library}.txt"] = ((prefix.parent / path).read_bytes(), f"{TOOLCHAIN[library][0]} ({path})")
    entries["LLVM.txt"] = ((llvm / "LICENSE.TXT").read_bytes(), TOOLCHAIN["llvm"][0] + " (LICENSE.TXT)")

    # XKCP includes a separate notice for the byte order header.
    sub = "Sources/CXKCP/FIPS202-opt64"
    for name in ("KeccakHash.c", "brg_endian.h"):
        comment = (source / sub / name).read_bytes().split(b"*/", 1)[0]
        if not comment.startswith(b"/*") or len(comment) > 4000:
            raise ValueError(f"Unexpected notice in {name}")
        entries[f"XKCP-{name}.txt"] = (comment + b"*/\n", f"{CRYPTO}/{sub}/{name}")
    titles.append("Notice sources")
    for filename, (body, url) in sorted(entries.items()):
        (target / filename).write_bytes(body)
        titles.extend([filename, url, ""])

    # The package manifest separately covers the app, its Rust DLL and Qt.
    binaries = []
    for dll in sorted(dlls.glob("*.dll")):
        if dll.name == "CosetFeatures.dll":
            continue
        origin = (work / "runtime" / dll.name)
        if not origin.is_file():
            origin = prefix / "bin" / dll.name
        if not origin.is_file() or digest(origin) != digest(dll):
            raise ValueError(f"Unverified runtime origin for {dll.name}")
        binaries.append(f"{digest(dll)}  {dll.name}")
    (target / "Sources.txt").write_text("\n".join(titles), encoding="utf-8")
    (target / "Runtime-SHA256.txt").write_text("\n".join(binaries) + "\n", encoding="utf-8")
    names = sorted([*entries, "Sources.txt", "Runtime-SHA256.txt"])
    (target / "Notices-SHA256.txt").write_text(
        "".join(f"{digest(target / name)}  {name}\n" for name in names), encoding="utf-8"
    )
    print(f"Recorded {len(entries)} notices and {len(binaries)} runtime hashes in {target}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--work", type=Path, default=WORK)
    cli.add_argument("--fetch", action="store_true", help="Download missing upstream notices")
    cli.add_argument("--qa", action="store_true")
    args = cli.parse_args()
    collect(args.work.resolve(), args.fetch, args.qa)
