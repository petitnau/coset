#!/usr/bin/env python3
"""Stage private Qt and LLVM cross-build tools on macOS, with a pinned cache."""

import argparse
import json
from pathlib import Path
import subprocess
import tempfile

from swift.sources import CROSS, TOOLCHAIN, obtain

HOST_QT = (
    "https://download.qt.io/online/qtsdkrepository/mac_x64/desktop/qt6_6121/qt6_6121/"
    "qt.qt6.6121.clang_64/6.12.1-0-202611180803qtbase-MacOS-MacOS_26-Clang-MacOS-MacOS_26-X86_64-ARM64.7z",
    "e62976c77ce878b1aa04eac204a5e77eafe08cba7aae7fbf545f00b7df12978c",
)
REPO = "https://repo.msys2.org/mingw/clang64/"
INDEX = Path(__file__).with_name("clang64.json")


def prepare(kit, fetch):
    downloads = kit / "downloads"
    downloads.mkdir(parents=True, exist_ok=True)
    llvm = downloads / TOOLCHAIN["llvm"][0].split("/")[-1]
    host = downloads / "qtbase-macos.7z"
    obtain(llvm, TOOLCHAIN["llvm"], fetch)
    obtain(host, HOST_QT, fetch)
    packages = json.loads(INDEX.read_text())
    for item in packages.values():
        obtain(downloads / item["file"], (REPO + item["file"], item["sha"]), fetch)
    with tempfile.TemporaryDirectory(dir=kit) as scratch:
        def extract(name, archives, expect, *arguments):
            folder = kit / name
            if not folder.exists():
                work = Path(scratch) / name
                work.mkdir()
                for archive in archives:
                    subprocess.run(["/usr/bin/bsdtar", "-xf", archive, "-C", work, *arguments], check=True)
                work.rename(folder)
            for path in expect:
                if not (folder / path).is_file():
                    raise ValueError(f"{path} missing in {folder}. Use a fresh kit directory.")

        extract("llvm", [llvm], ["bin/llvm-readobj", "bin/x86_64-w64-mingw32-clang++"], "--strip-components", "1")
        extract("qt-macos", [host], ["libexec/moc", "libexec/rcc"])
        extract("msysqt", (downloads / i["file"] for i in packages.values()),
                ["clang64/bin/Qt6Core.dll", "clang64/bin/Qt6Pdf.dll", "clang64/lib/libcrypto.a"], "clang64")
    print(f"Qt host tools, LLVM-MinGW and {len(packages)} CLANG64 packages ready in {kit}")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--kit", type=Path, default=CROSS)
    cli.add_argument("--fetch", action="store_true", help="Download missing archives from the pinned upstream URLs.")
    args = cli.parse_args()
    prepare(args.kit, args.fetch)
