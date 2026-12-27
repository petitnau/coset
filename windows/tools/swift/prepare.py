#!/usr/bin/env python3
"""Prepare a private macOS Swift compiler and Windows x64 SDK. See README.md first."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from installer import install_sdk, install_ucrt
from sources import HERE, PACKAGES, SWIFT, TOOLCHAIN, WORK, obtain


def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)


def manifest(work, fetch):
    """Populate xwin's cache using the actual hash of the served VS package manifest."""
    source = json.loads((HERE / "vs17.json").read_text())["channelItems"][0]["payloads"][0]
    # The channel's identifier differs from the content digest of the .vsman.
    file = work / "cache/xwin/dl" / f"pkg_manifest_{source['sha256']}.vsman"
    expected = "bd78f6c7cb9edc1e9247ef071a42c47fb0a5fe5c5636a118744c8388d801dae1"
    obtain(file, (source["url"], expected), fetch)
    print("Verified Visual Studio 17.14.47 package manifest")


def mac_toolchain(work, pkg):
    run("/usr/sbin/pkgutil", "--check-signature", pkg)
    target = work / f"swift-{SWIFT}.xctoolchain"
    if not target.is_dir():
        with tempfile.TemporaryDirectory(dir=work / "cache") as tmp:
            with subprocess.Popen(["/usr/bin/bsdtar", "-xOf", pkg, "*Payload"], stdout=subprocess.PIPE) as src:
                run("/usr/bin/bsdtar", "-xf", "-", "-C", tmp, stdin=src.stdout)
                if src.wait():
                    raise ValueError("Swift package extraction failed")
            Path(tmp).replace(target)
    for binary in ("swift-frontend", "swift-driver"):
        run("/usr/bin/codesign", "--verify", "--strict", target / "usr/bin" / binary)
    run(target / "usr/bin/swiftc", "-version")


def extract_tools(work, fetch):
    for name, spec in TOOLCHAIN.items():
        package = obtain(work / "downloads" / Path(spec[0]).name, spec, fetch)
        if name == "llvm":
            target = work / "llvm"
            target.mkdir(exist_ok=True)
            run("/usr/bin/bsdtar", "-xf", package, "--strip-components", "1", "-C", target)
        else:
            target = work / "msysqt"
            target.mkdir(exist_ok=True)
            run("/usr/bin/bsdtar", "-xf", package, "-C", target, "clang64")


def prepare(work, fetch, tools):
    if not (work / "xwin/crt/include/vcruntime.h").is_file() or not (
        work / "xwin/sdk/lib/um/x86_64/kernel32.lib"
    ).is_file():
        raise SystemExit("Prepare the x64 xwin tree first. See README.md.")
    sys.path.insert(0, str(work / "bin/pylib"))
    if not (work / "bin/pylib/olefile/__init__.py").is_file():
        raise SystemExit("Install olefile into the private bin/pylib directory. See README.md.")
    cache = work / "cache"
    cache.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, CARGO_HOME=str(cache / "cargo"), CARGO_TARGET_DIR=str(cache / "cab-build"))
    cargo = ["cargo", "build", "--release", "--locked", "--manifest-path", HERE / "cab/Cargo.toml"]
    if not fetch:
        cargo.append("--offline")
    run(*cargo, env=env)
    helper = cache / "cab-build/release/coset-swift-cab"

    for name, spec in PACKAGES.items():
        print(f"Checking {name}", flush=True)
        obtain(work / "downloads" / name, spec, fetch)
    if tools:
        extract_tools(work, fetch)
    mac_toolchain(work, work / f"downloads/Swift-{SWIFT}.pkg")
    print("Extracting the Swift 6.3.2 Windows SDK, x64 runtime and UCRT", flush=True)
    install_sdk(work, helper)
    install_ucrt(work)

    share = work / "Windows.sdk/usr/share"
    crt = work / "xwin/crt/include"
    shutil.copyfile(share / "vcruntime.apinotes", crt / "vcruntime.apinotes")
    includes = work / "xwin/sdk/include"
    # Place Swift's module maps beside their matching Microsoft headers.
    for name, dest in (("vcruntime", crt), ("ucrt", includes / "ucrt"),
                       ("winsdk_um", includes / "um"), ("winsdk_shared", includes / "shared")):
        shutil.copyfile(share / f"{name}.modulemap", dest / "module.modulemap")

    crypto = work / "packages/swift-crypto"
    crypto.mkdir(parents=True, exist_ok=True)
    run("/usr/bin/bsdtar", "-xf", work / "downloads/swift-crypto-4.5.2.tar.gz",
        "--strip-components", "1", "-C", crypto)
    print(f"Windows x64 Swift tools ready in {work}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--work", type=Path, default=WORK)
    cli.add_argument("--fetch", action="store_true", help="Download missing pinned inputs")
    cli.add_argument("--manifest", action="store_true", help="Prepare just the xwin package index")
    cli.add_argument("--tools", action="store_true", help="Extract a private LLVM-MinGW, zlib and libunwind")
    args = cli.parse_args()
    if args.manifest:
        manifest(args.work.resolve(), args.fetch)
    else:
        prepare(args.work.resolve(), args.fetch, args.tools)
