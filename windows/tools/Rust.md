# Build the Windows x64 Rust engine

Run these commands at the repository root on macOS or Linux. Use Python 3.9 or newer, Rust and Cargo 1.89 or newer, [LLVM-MinGW](https://github.com/mstorsjo/llvm-mingw) for x64 UCRT and a matching MSYS2 CLANG64 runtime. The builder looks for the compiler in `.build/windows-cross/llvm/bin` and `libunwind.dll` in `.build/windows-cross/msysqt/clang64/bin`. Pass `--llvm` and `--qt` to select different roots, each containing `bin`.

```sh
rustup target add x86_64-pc-windows-gnullvm
python3 windows/tools/rust.py --tests
```

Omit `--tests` for the production build alone. Add `--offline` when the crates in `Cargo.lock` are already cached. Each run needs a fresh output directory. Use `--output` to change `.build/windows-rust`. The reusable Cargo cache defaults to `.build/windows-rust-target` and can be changed with `--target-dir`.

## Use the output

- Pass the absolute path to `production` as `COSET_ENGINE_DIR` when configuring the Windows CMake project. It contains `coset_desktop.dll`, its import library, `libunwind.dll` and `coset-service.exe`. The helper gets a distinct filename so it can coexist with `Coset.exe`.
- Pair `loopback` only with a test build using `COSET_LOOPBACK_TESTS=ON`. Keep `coset-loopback.exe` beside `coset-process-check.exe`. The process tests verify that their companion uses a disposable local relay. Exclude the whole test directory from user packages.

The builder remaps source paths, checks the x64 binaries and service endpoints, and prints SHA-256 digests. Cross-compilation leaves the tests ready to run. On Windows, copy `loopback` to a local NTFS volume, supply Git for Windows or put MinGit in `loopback/Git` with `cmd/git.exe`, then run this PowerShell command inside `loopback`.

```powershell
Get-ChildItem coset-*-check.exe | ForEach-Object {
    & $_.FullName --test-threads=2
    if ($LASTEXITCODE) { throw "Failed $($_.Name)" }
}
```

## Use the standalone Rust 1.89 component

When using Rust 1.89.0 without a rustup target, extract the [official Windows standard library](https://static.rust-lang.org/dist/rust-std-1.89.0-x86_64-pc-windows-gnullvm.tar.xz) under `.build/winrust`. Verify the archive against the [published SHA-256](https://static.rust-lang.org/dist/rust-std-1.89.0-x86_64-pc-windows-gnullvm.tar.xz.sha256) before extracting. The expected digest is `f4755e2a7a037df20f2053d3bea5739ced6f0e3459f792b8aae175ffe24ead14`. Skip extraction if the verified component is already present.

```sh
target=x86_64-pc-windows-gnullvm
python3 windows/tools/rust.py --tests --offline \
  --sysroot ".build/winrust/rust-std-1.89.0-$target/rust-std-$target" \
  --output .build/windows-rust-standalone
```

The builder checks the compiler revision and the complete library tree. `STD_HASH` is the SHA-256 of sorted file entries under `lib`. Each entry contains the lowercase file SHA-256, two spaces, the path relative to the component with forward slashes and one LF. The toolchain installation stays unchanged.
