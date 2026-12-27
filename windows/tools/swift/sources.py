"""Immutable input locations for the macOS to Windows x64 build."""

import hashlib
from pathlib import Path
import subprocess

HERE = Path(__file__).resolve().parent
REPO = HERE.parents[2]
WORK = REPO / ".build/winswift"
CROSS = REPO / ".build/windows-cross"
SWIFT = "6.3.2"
RELEASE = f"swift-{SWIFT}-RELEASE"
BASE = f"https://download.swift.org/swift-{SWIFT}-release"
WIN = (
    "https://download.visualstudio.microsoft.com/download/pr/"
    "8d9439fc-b60d-44e9-88b6-bae33b111f88/Win11Sdk/"
    "Sept2026Servicing26100/WindowsSDK261009457/Installers"
)
CRYPTO_REV = "da9d28d69ebe3894b18376c8f2395c2f37b8448f"
CRYPTO = f"https://github.com/apple/swift-crypto/tree/{CRYPTO_REV}"
MSYS2 = "https://repo.msys2.org/mingw/clang64/mingw-w64-clang-x86_64-"
WINDOWS = (
    f"{BASE}/windows10/{RELEASE}/{RELEASE}-windows10.exe",
    "f5158308a937c0e9cbaa538993f7c2e46bd77ce56f271659f7a0629e6037092e",
)
PACKAGES = {
    f"Swift-{SWIFT}.exe": WINDOWS,
    f"Swift-{SWIFT}.pkg": (
        f"{BASE}/xcode/{RELEASE}/{RELEASE}-osx.pkg",
        "3dd8da736318b6f0a5d7c01b039dd8511f7994cababf9b10534dce1b19ccdca7",
    ),
    "swift-crypto-4.5.2.tar.gz": (
        f"https://codeload.github.com/apple/swift-crypto/tar.gz/{CRYPTO_REV}",
        "a99226ce0535133ac5b54dc528904c3db7eddfca520853b2c3495b72f4f2b9cb",
    ),
    "ucrt11.msi": (
        f"{WIN}/Universal%20CRT%20Headers%20Libraries%20and%20Sources-x86_en-us.msi",
        "34d30c0dd185017dda4f1442bd0a67233feccabe733d9270f0a00e70fc4a497b",
    ),
    "ucrt11-headers.cab": (
        f"{WIN}/b2f03f34ff83ec013b9e45c7cd8e8a73.cab",
        "9055eb364ff4d90354454c5a1e2f174aebb37a8710d79bbee90921071be38588",
    ),
    "ucrt11-libs.cab": (
        f"{WIN}/a1e2a83aa8a71c48c742eeaff6e71928.cab",
        "16b0e2c193ca1f6ec10659081b492af23188c5389a167f5dd516e8d5190ef7b1",
    ),
}
TOOLCHAIN = {
    "llvm": (
        "https://github.com/mstorsjo/llvm-mingw/releases/download/20261215/"
        "llvm-mingw-20261215-ucrt-macos-universal.tar.xz",
        "b4351e7d29b9b0a706802a29e9006b0c617e06608d8d781d521d463c783bf46c",
    ),
    "zlib": (
        MSYS2 + "zlib-1.4-3-any.pkg.tar.zst",
        "7aa94952f051c8fc18af1d0eb893f29935fba83fc9f1a5dc7714e77ad64dac0d",
    ),
    "libunwind": (
        MSYS2 + "libunwind-23.1.8-1-any.pkg.tar.zst",
        "8d4c687167cb1d9662b8c8e86e927c832204fe634a5af588645a790065c7970b",
    ),
}


def digest(file, algorithm="sha256"):
    with file.open("rb") as src:
        return hashlib.file_digest(src, algorithm).hexdigest()


def obtain(path, source, fetch):
    """Check all bytes before extraction, including cached downloads."""
    url, expected = source
    if not path.is_file():
        if not fetch:
            raise SystemExit(f"Missing {path.name}. Supply it from {url} or request --fetch.")
        path.parent.mkdir(parents=True, exist_ok=True)
        part = path.with_suffix(path.suffix + ".part")
        subprocess.run([
            "curl", "--fail", "--location", "--proto", "=https", "--proto-redir", "=https",
            "--show-error", "--silent", "--retry", "3", "--max-time", "5400",
            "--output", part, url,
        ], check=True)
        if digest(part) != expected:
            raise ValueError(f"Incorrect SHA-256 for {url}")
        part.replace(path)
    elif digest(path) != expected:
        raise ValueError(f"Incorrect SHA-256 for cached file {path}")
    return path


def dependencies(work):
    """Prefer a private toolchain when the separate Windows Qt build is absent."""
    llvm = work / "llvm"
    prefix = work / "msysqt/clang64"
    if not (llvm / "bin/clang").is_file():
        llvm = CROSS / "llvm"
    if not (prefix / "include/zlib.h").is_file():
        prefix = CROSS / "msysqt/clang64"
    return llvm, prefix
