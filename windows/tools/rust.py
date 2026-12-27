#!/usr/bin/env python3
"""Cross-build the Coset Windows x64 service, desktop DLL and optional isolated tests."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
KIT = ROOT / ".build/windows-cross"
TARGET = "x86_64-pc-windows-gnullvm"
# Rust 1.89.0, sorted sha256sum lines for the target library tree (see Rust.md).
STD_HASH = "70d9719ae9c7865a511c6d366ce227519ec5cda1bebc9976a458e27c01116c29"


def environment(args):
    tools = args.llvm.resolve() / "bin"
    clang = "x86_64-w64-mingw32-clang"
    for tool in (clang, "llvm-ar", "llvm-readobj"):
        if not (tools / tool).is_file():
            raise SystemExit(f"Missing LLVM-MinGW tool {tools / tool}")
    home = Path.home()
    cargo_home = Path(os.environ.get("CARGO_HOME", home / ".cargo")).resolve()
    # Rust uses the last matching prefix. Remap the checkout independently
    # of the account so diagnostics cannot retain a private workspace name.
    paths = [(home, "/builder"), (cargo_home, "/cargo"), (ROOT, "/src"),
             (args.target_dir, "/target")]
    flags = []
    if args.sysroot:
        root = args.sysroot.resolve()
        manifest = hashlib.sha256()
        for path in sorted((root / "lib").rglob("*")):
            if path.is_file():
                digest = hashlib.sha256(path.read_bytes()).hexdigest()
                manifest.update(f"{digest}  {path.relative_to(root).as_posix()}\n".encode())
        if manifest.hexdigest() != STD_HASH:
            raise SystemExit("Unexpected Windows standard library checksum. See Rust.md.")
        if not subprocess.check_output(["rustc", "-V"]).startswith(b"rustc 1.89.0 (29483883e "):
            raise SystemExit("The pinned Windows standard library requires Rust 1.89.0.")
        flags.append(f"--sysroot={root}")
        paths.append((root, "/rust-std"))
    else:
        lib = subprocess.check_output(["rustc", "--target", TARGET, "--print", "target-libdir"], text=True)
        if not any(Path(lib.strip()).glob("libstd-*.rlib")):
            raise SystemExit(f"Run rustup target add {TARGET} or use --sysroot as described in Rust.md.")
    flags.extend(f"--remap-path-prefix={src}={dest}" for src, dest in paths)
    return dict(os.environ, PATH=str(tools) + os.pathsep + os.environ["PATH"],
                CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_LINKER=clang,
                CC_x86_64_pc_windows_gnullvm=clang, AR_x86_64_pc_windows_gnullvm="llvm-ar",
                CARGO_ENCODED_RUSTFLAGS="\x1f".join(flags), CC_SHELL_ESCAPED_FLAGS="1",
                CFLAGS_x86_64_pc_windows_gnullvm=shlex.join(
                    f"-ffile-prefix-map={src}={dest}" for src, dest in paths))


def tests(messages, output):
    suites = dict(coset_files="files", local="local", coset="service", coset_desktop="desktop",
                  files="folder", coset_core="core", branch_review_reconnect="reconnect", service="process")
    for line in messages.splitlines():
        item = json.loads(line)
        if item.get("executable") and item["profile"]["test"] and "bin" not in item["target"]["kind"]:
            name = item["target"]["name"]
            if name in suites:
                shutil.copyfile(item["executable"], output / f"coset-{suites.pop(name)}-check.exe")
    if suites:
        raise SystemExit(f"Missing Windows tests {sorted(suites)}")


def verify(output, args, loopback):
    forbidden = [str(ROOT), str(Path.home()), str(args.target_dir), "/Users/", "/private/var/folders/"]
    if ROOT.is_relative_to(Path.home()):
        forbidden.append("/builder/" + ROOT.relative_to(Path.home()).as_posix())
    for path in sorted(output.iterdir()):
        data = path.read_bytes()
        if path.suffix in (".dll", ".exe"):
            info = subprocess.check_output([args.llvm / "bin/llvm-readobj", "--file-headers", path])
            if b"Format: COFF-x86-64\n" not in info:
                raise SystemExit(f"Expected Windows x64 in {path.name}")
        production = path.name == "coset-service.exe" and not loopback
        if (b"wss://coset.petitnau.com/sync" in data) != production:
            raise SystemExit(f"Unexpected service endpoint in {path.name}")
        if path.name == "coset-service.exe" and (b"COSET_TEST_PORT" in data) != loopback:
            raise SystemExit("Mismatched service build")
        if any(s.encode(enc) in data for s in forbidden for enc in ("utf-8", "utf-16le")):
            raise SystemExit(f"Private build path left in {path.name}")
        print(hashlib.sha256(data).hexdigest(), output.name + "/" + path.name)


def build(args):
    args.target_dir = args.target_dir.resolve()
    out = args.output.resolve()
    if out.exists() or args.target_dir.is_relative_to(out):
        raise SystemExit("Choose a fresh output directory separate from the Cargo target directory.")
    runtime = args.qt.resolve() / "bin/libunwind.dll"
    if not runtime.is_file():
        raise SystemExit(f"Missing CLANG64 runtime {runtime}")
    env = environment(args)
    common = ["--locked", "--release", "--target", TARGET, "--target-dir", args.target_dir]
    if args.offline:
        common.append("--offline")
    release = args.target_dir / TARGET / "release"
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as temp:
        stage = Path(temp) / "rust"
        for loopback in ([True, False] if args.tests else [False]):
            folder = stage / ("loopback" if loopback else "production")
            folder.mkdir(parents=True)
            features = "coset-desktop/local-folder" + (",coset/loopback-tests" if loopback else "")
            options = [*common, "--features", features]
            subprocess.run(["cargo", "build", *options, "-p", "coset", "-p", "coset-desktop"],
                           cwd=ROOT, env=env, check=True)
            # Cargo's coset.exe collides with the GUI on case-insensitive drives.
            shutil.copyfile(release / "coset.exe", folder / "coset-service.exe")
            for name in ("coset_desktop.dll", "libcoset_desktop.dll.a"):
                shutil.copyfile(release / name, folder / name)
            shutil.copyfile(runtime, folder / runtime.name)
            if loopback:
                shutil.copyfile(folder / "coset-service.exe", folder / "coset-loopback.exe")
                messages = subprocess.check_output(["cargo", "test", *options, "--workspace", "--no-run",
                                                    "--message-format=json-render-diagnostics"], cwd=ROOT, env=env)
                tests(messages, folder)
            verify(folder, args, loopback)
        stage.rename(out)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--tests", action="store_true", help="also build a separate loopback test kit")
    cli.add_argument("--offline", action="store_true", help="use cached Cargo dependencies only")
    cli.add_argument("--sysroot", type=Path, help="verified standalone Rust 1.89 Windows component")
    cli.add_argument("--llvm", type=Path, default=KIT / "llvm")
    cli.add_argument("--qt", type=Path, default=KIT / "msysqt/clang64")
    cli.add_argument("--target-dir", type=Path, default=ROOT / ".build/windows-rust-target")
    cli.add_argument("--output", type=Path, default=ROOT / ".build/windows-rust")
    build(cli.parse_args())
