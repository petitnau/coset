# Cross-build CosetFeatures for Windows x64 on macOS

This builds the Swift library used by the full Windows Qt desktop. The resulting
folder contains `CosetFeatures.dll`, its C import library `CosetFeatures.lib`, and
the required Swift, C++ and compression runtime DLLs. The app supplies its own
matching Rust DLL and service. See [the Windows build](../../README.md) for the UI.

The scripts are specific to the pinned toolchains and a case-insensitive macOS
filesystem. They were tested on Apple silicon. Use Python 3.11 or newer with pip,
stable Rust and Cargo, Xcode Command Line Tools, and macOS's built-in `bsdtar`.
Allow about 15 GiB of scratch space. Use a separate work directory for each build
in progress. Nothing needs to be installed system-wide.

## Prepare a private toolchain

Run from the repository root. Review the [Microsoft developer tools terms](https://go.microsoft.com/fwlink/?LinkId=2086102)
and the applicable component licenses before acquiring the SDK. The Microsoft
toolset step is interactive. The scripts do not answer the license prompt.
If you have a compatible xwin layout already, put a **private copy** in
`$WORK/xwin` and skip the xwin commands. Preparation replaces the UCRT headers,
two libraries and Swift module maps in that copy.

```sh
TOOLS="$PWD/windows/tools/swift"
WORK="$PWD/.build/winswift"
mkdir -p "$WORK/bin" "$WORK/cache"
python3 -m pip --disable-pip-version-check --no-cache-dir install \
  --only-binary=:all: --no-deps --no-compile --require-hashes \
  --target "$WORK/bin/pylib" -r "$TOOLS/requirements.txt"

CARGO_HOME="$WORK/cache/cargo" CARGO_TARGET_DIR="$WORK/cache/xwin-build" \
  cargo install --locked --version 0.10.0 --root "$WORK" --jobs 4 xwin
python3 "$TOOLS/prepare.py" --work "$WORK" --manifest --fetch
"$WORK/bin/xwin" --cache-dir "$WORK/cache/xwin" --manifest "$TOOLS/vs17.json" \
  --arch x86_64 --variant desktop --timeout 360s --http-retry 3 \
  splat --disable-symlinks --output "$WORK/xwin"

python3 "$TOOLS/prepare.py" --work "$WORK" --fetch --tools
```

`--fetch` permits missing downloads. Omit it to use verified cache files and
offline Cargo. `--tools` extracts LLVM-MinGW, MSYS2 zlib and libunwind inside
the work directory. Omit it to reuse `.build/windows-cross/llvm` and
`.build/windows-cross/msysqt/clang64` from the Qt cross-build. The Swift.org
macOS installer is signature-checked and unpacked locally. The Windows installer
is read as data. The helper in [cab](cab) uses a locked `lzxd` dependency to
extract selected LZX cabinet ranges. [installer.py](installer.py) verifies the
WiX payload hashes and reads the MSI file tables. This code only supports the
listed packages.

## Compile and check

```sh
# Standalone C caller, Swift DLL and its runtime. No Rust engine or Qt required.
python3 "$TOOLS/build.py" --work "$WORK" --probe

# Type-check shared Swift and Windows code without linking the app DLL.
python3 "$TOOLS/build.py" --work "$WORK" --qa --check

# Supply the Rust output directory containing coset_desktop.dll and either
# libcoset_desktop.dll.a or coset_desktop.dll.lib.
ENGINE="$PWD/target/x86_64-pc-windows-gnullvm/release"
python3 "$TOOLS/build.py" --work "$WORK" --engine "$ENGINE" --qa
python3 "$TOOLS/build.py" --work "$WORK" --engine "$ENGINE"

# Collect runtime notices, source URLs and checksums for each build.
python3 "$TOOLS/notices.py" --work "$WORK" --fetch --qa
python3 "$TOOLS/notices.py" --work "$WORK" --fetch
```

Copy the entire `$WORK/probe` directory to a Windows test machine and run
`probe.exe` there. A successful run returns zero after a JSON round trip,
Unicode file I/O in a temporary directory, a child command with piped output,
and Swift Crypto checks for SHA-256, AES-GCM and Ed25519.

The first build compiles the pinned Swift Crypto sources. Subsequent invocations
reuse those objects and modules. Use `--jobs 4` to control the native compilation
and `--verbose` for the actual compiler and linker commands. An app-only edit
rebuilds CosetFeatures. Changes in the typesetting module, bridge headers, or native
adapters invalidate their respective objects. Each build links and verifies the
current Rust import library. Repeat the two build commands after an edit, with
`--qa` first for the faster test build.

| Build | CMake inputs | Notices |
|---|---|---|
| Production | `-DCOSET_FEATURES_DIR="$WORK/release" -DCOSET_LOOPBACK_TESTS=OFF` | `$WORK/notices` |
| Local tests | `-DCOSET_FEATURES_DIR="$WORK/qa" -DCOSET_LOOPBACK_TESTS=ON` | `$WORK/notices-qa` |

Use separate CMake build folders for these configurations. Set
`-DCOSET_ENGINE_DIR="$ENGINE"` to the corresponding Rust output with
`coset-service.exe`. The loader check uses [stage.py](../stage.py) to match
non-system DLL imports against actual x64 exports. The build records SHA-256
hashes in `$WORK/cache/{probe,qa,release}-sha256.json`. The production build
checks that the QA-only entry points and environment overrides are absent.
Include notices for Qt, Rust and any other packaged components separately.

Use the manifest from the exact build you test. An unchanged rebuild in the
same directory preserved the DLL digest. A clean build in a different directory
produced different Swift module hashes and a different PE build identifier.
Both builds had identical executable code.

## Source and compiler details

- [sources.py](sources.py) pins download locations and SHA-256 digests. Both
  [Swift.org](https://www.swift.org/install/) host and Windows toolchains use
  **6.3.2 RELEASE**. The Windows checksum matches the x64 installer manifest
  for `Swift.Toolchain` 6.3.2 in [WinGet](https://github.com/microsoft/winget-pkgs).
  The Swift compiler bundled in Xcode with the same version number rejected
  this Windows SDK's serialized modules.
- The [xwin](https://github.com/Jake-Shadle/xwin) input in [vs17.json](vs17.json)
  selects Microsoft's Visual Studio 17.14.47 manifest, VC 14.44.17.14 and Windows
  SDK 10.0.26100.0. The package index digest in [prepare.py](prepare.py) checks
  the downloaded bytes separately from the channel's manifest identifier.
  Matching Windows 11 SDK UCRT headers and x64 libraries replace the older UCRT
  selected by xwin. Swift's SDK module maps live next to those Microsoft headers.
- [LLVM-MinGW](https://github.com/mstorsjo/llvm-mingw/releases/tag/20261215)
  supplies Clang 23, LLVM archive tools, the builtins archive and `lld-link`.
  [MSYS2 CLANG64](https://repo.msys2.org/mingw/clang64/) supplies zlib 1.4-3 and
  libunwind 23.1.8-1. Only the two zlib headers enter the Swift importer. The
  private copy of zconf.h omits the MinGW-specific unistd.h setting.
- [toolchain.py](toolchain.py) uses `x86_64-unknown-windows-msvc` for Swift and
  `x86_64-pc-windows-msvc` for C and C++. Swift needs the Microsoft headers
  through `-Xcc -isystem`. Clang uses `-idirafter` to keep its own intrinsic
  headers first. App native code uses C++20 with the DLL C runtime.
- The Swift source list follows [Package.swift](../../../Package.swift) and
  [typeset/Package.swift](https://github.com/petitnau/coset-typeset/blob/1.0.0-rc3/Package.swift). Shared app files
  use Swift language mode 5. [Swift Crypto 4.5.2](https://github.com/apple/swift-crypto/tree/4.5.2)
  uses language mode 6 with its Windows package definitions. The Crypto product
  builds CryptoBoringWrapper, BoringSSL, XKCP and their shims. The CryptoExtras
  product and its Swift ASN.1 dependency are unused.
- Each module uses whole-module compilation. The static dependency objects
  link into the same DLL as the app and native adapters. Swift autolinking is
  disabled so `lld-link` can link the explicit Windows import libraries and
  `swiftrt.obj`. Both builds compile CosetTypeset with `-O`. Only the test
  build of CosetFeatures sets `-DCOSET_QA` and `-Onone`. Neither the SDK
  nor the compiler belongs in the application package.
