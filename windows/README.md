# Coset for Windows

Coset for Windows 11 x64 opens **Projects**. Choose **Example Paper…** for a disposable paper, create a local project, or open a folder on a local NTFS volume. You can write, save and export local projects without a Coset account. Keep an independent backup.

## Install Coset

Run **Coset-Windows-x64-Setup.exe** and open **Coset** from Start. Setup installs for the current Windows user. Explorer’s **Open with** menu offers Coset for `.tex`, `.ltx` and `.bib` files. You keep your default editor. No administrator access is needed. This build is unsigned. Check its origin and SHA-256 digest before running it.

For a portable copy, extract the complete ZIP into a new local folder and open **Coset.exe**. Keep the files together.

- If the preview asks for TeX Live, choose **Get TeX Live…** to open the [installer page](https://tug.org/texlive/windows.html). Once installed, choose **Check Again** in the open paper. Coset looks for a year directory under `C:\texlive` or `%LOCALAPPDATA%\Programs\texlive`. Use **Help → TeX Live Setup** to check pdfLaTeX and BibTeX. The full scheme includes the fonts, bibliography styles and preview packages used by the example. The first compilation copies the TeX files it needs into a private runtime under `%LOCALAPPDATA%\Coset\Typeset`. Allow extra time and disk space on the first run and after a TeX Live update.
- Open the Git panel, choose **Get Git for Windows…** to visit [the publisher](https://gitforwindows.org/), install it in the standard system or per-user folder, then refresh the panel. Stage, inspect and commit locally. Fetch before reviewing an incoming change. Use Coset's branch switcher on a shared paper so the checkout and live branch stay together.
- Windows supplies the spelling dictionaries, print dialog and file chooser. If Windows has no printers, **Print** offers **Export PDF…** before starting a build. Sharing by email needs a compatible desktop mail app.
- The app stores local settings, project records and account data under `%LOCALAPPDATA%\Coset`. For [password accounts](../docs/PasswordAccounts.md), **Remember me** uses Windows Data Protection. Save your recovery code and sign in with your username and password on a new PC. Earlier accounts still use a separate encrypted recovery file. Papers stay in the folders you choose.
- Close Coset before installing a newer version. Use the [installer](tools/installer/README.md) again for an installed copy or extract the new ZIP to a fresh directory for a portable copy. Keep personal files outside the program directory. Use **Help → Check for Updates** to look for new versions.

## What the clients share

**Project → Share Project** includes [Git history](../docs/Git.md#share-an-existing-paper) for the live branches, including deleted files. For an existing shared project or a repository added later, use **Git → Share Git History…**.

Each writer keeps their staging area and external remotes private. Newer live text stays in the editor when a commit arrives. Already committed changes clear from staging. Independent edits stay staged. **Review Incoming…** lets you compare overlapping changes or save divergent history on a local branch before accepting the shared commit.

Windows and Ubuntu build the same [Qt workspace](../linux/src/desktop.cmake) and the same [desktop checks](../linux/tests/workspace.cpp). This includes Projects, the editor, PDF view and navigation, review, history, sharing, branches, Git and export. The display model, command rules, Vim engine, document engine, folder service, encryption, editing history and typesetting pipeline also run on the Mac. The shared Swift sources are listed in [Package.swift](../Package.swift).

The Windows adapters handle file identity and replacement, the account vault, spelling, printing and sharing. The [typesetting adapter](https://github.com/petitnau/coset-typeset/tree/1.0.0-rc3/Sources/CWindowsTeX) runs Windows TeX Live in a restricted process with a private working copy. The compiler can read past earlier figures while the cursor is resting, take the latest edit and stop after the requested pages. It checks this preparation against all pages of an unchanged build. Windows prepares a new process for each edit. macOS and Ubuntu can reuse the same checkpoint. The full build supplies the authoritative PDF and source map. Check performance on native hardware before comparing latency across systems.

## Build the desktop from macOS

Start with a [complete checkout](../README.md#build-and-test) including the `typeset/` submodule. Use an Apple silicon Mac with the Command Line Tools, CMake 3.22 or later, Ninja, Rust and Python 3.14 or newer. The packaging check reads Zstandard-compressed archives. Run commands from the repository root. Toolchains and Microsoft libraries stay in the private build directory and must stay out of source archives.

1. Prepare LLVM-MinGW, the Qt host tools, the Windows x64 CLANG64 packages and the Rust builds. The [Rust notes](tools/Rust.md) include a verified standalone target alternative to rustup.
2. Follow [Prepare a private toolchain](tools/swift/README.md#prepare-a-private-toolchain) for Swift and the Windows SDK. Check the Microsoft terms before acquiring those components.
3. Build the Swift desktop library with the matching Rust directory. Use a fresh staging directory each time.

```sh
python3 windows/tools/qt.py --fetch
rustup target add x86_64-pc-windows-gnullvm
python3 windows/tools/rust.py --tests
# Complete the private Swift toolchain preparation before the next commands.
python3 windows/tools/swift/build.py --engine .build/windows-rust/production
python3 windows/tools/swift/notices.py --fetch
python3 windows/tools/swift/build.py --qa --engine .build/windows-rust/loopback
python3 windows/tools/swift/notices.py --qa --fetch
```

The following example builds both variants. Each has a separate CMake cache, Swift runtime, service and staging directory. Omit the QA iteration if you only built the user binaries.

```sh
set -e
kit="$PWD/.build/windows-cross"
qt="$kit/msysqt/clang64"
for flavor in release qa; do
  testbuild=OFF
  engine="$PWD/.build/windows-rust/production"
  check=
  if [ "$flavor" = qa ]; then
    testbuild=ON
    engine="$PWD/.build/windows-rust/loopback"
    check=--qa
  fi
  features="$PWD/.build/winswift/$flavor"
  build="$PWD/.build/windows-qt-$flavor"
  cmake -S windows -B "$build" -G Ninja \
    -DCMAKE_TOOLCHAIN_FILE="$PWD/windows/llvm-mingw.cmake" \
    -DCMAKE_BUILD_TYPE=Release -DCOSET_BUILD= \
    -DOPENSSL_ROOT_DIR="$qt" -DOPENSSL_USE_STATIC_LIBS=ON \
    -DCOSET_ENGINE_DIR="$engine" -DCOSET_FEATURES_DIR="$features" \
    -DBUILD_TESTING="$testbuild" -DCOSET_LOOPBACK_TESTS="$testbuild"
  cmake --build "$build" --parallel 3
  python3 windows/tools/stage.py --build "$build" --qt "$qt" \
    --engine "$engine" --features "$features" --readobj "$kit/llvm/bin/llvm-readobj" \
    --output ".build/windows-stage-$flavor" $check
done
```

Package only the user stage. Point `--std` to the extracted Windows Rust standard library component containing `COPYRIGHT`, `LICENSE-MIT` and `LICENSE-APACHE`. The [Rust notes](tools/Rust.md) identify the pinned component. Keep its version in step with the compiler.

```sh
python3 windows/tools/package.py --stage .build/windows-stage-release \
  --std .build/winrust/rust-std-1.89.0-x86_64-pc-windows-gnullvm \
  --openssl "$qt/share/licenses/openssl/LICENSE" \
  --output artifacts/Coset-Windows-x64.zip
```

The stage checks x64 image types, imports, matching exports and test-only markers. Packaging rechecks file digests, collects notices and reads back the ZIP. A checksum sidecar identifies the resulting archive. The Git and TeX installations are independent and are excluded from the payload.

For installation and upgrade checks, build a per-user installer from the verified ZIP. See [installer preparation and checks](tools/installer/README.md) for the NSIS tools and removal tests.

```sh
python3 windows/tools/installer/prepare.py
python3 windows/tools/installer/build.py --version 1.0.0 \
  --zip artifacts/Coset-Windows-x64.zip \
  --output artifacts/Coset-Windows-x64-Setup.exe
```

## Test on Windows

Copy the entire `.build/windows-stage-qa` folder to a disposable Windows account on a local NTFS volume. Use a normal desktop session. Run `Check.cmd --quick` first. Install Git and TeX Live for the full `Check.cmd` run. Use `Check.cmd --illustrated` to measure 20 edits across the same 15-page LLNCS and TikZ paper as Ubuntu, including a return after one minute of inactivity. Add `--batch` to return the exit code without pausing. The checks use temporary papers and a test-only loopback service. The QA account lives in memory. The native vault check uses an isolated folder and generated data.

To package this test folder separately, use `windows/tools/package.py --checks` with the QA stage, the same library paths as the portable build and an output name ending in `-Checks.zip`. Its folder name and contents keep it distinct from the user build. The installer builder rejects this archive.

For a real desktop check, open **Example Paper…** with the user build and wait for the PDF. Save an edit, reopen the paper, follow a reference in both directions and export the paper. Verify a review of an outside save with a second writer in the QA build. Never point a QA instance at an active project. Wine and a cross-build are helpful for finding integration problems. Native NTFS, account protection and isolated compilation require real Windows checks.

When emulating x64 instructions on another architecture, you can set `COSET_TEST_EMULATED=1` in the test shell. Only the test runner waits longer for external operations. Tests and the regular app use the same per-pass deadlines and require the same output. Timings on an emulator cannot predict performance on a Windows PC.

### Two-computer checks

The Mac and both Qt desktops use the same test protocol for [folder sync](../linux/tests/interop.py), [accounts and recovery](../linux/tests/accounts.py) and [two writers](../linux/tests/editors.py). Each check uses fresh accounts, its own temporary server and a disposable project. The installed app and the production server have no role in these tests.

On the Windows test machine, put the extracted contents of the checks package directly under `.build/qa` in a matching source checkout. The folder should contain `coset-service.exe`, `coset-bridge.exe` and `coset-library-check.exe`. Use Python 3.11 or newer. The test scripts check for a loopback-only service.

The Mac runner uses an Ubuntu SSH wrapper by default. A Windows test harness should forward the test relay to an unused guest loopback port and set `COSET_TEST_PORT` to that port. Launch the matching peer from the checkout with `python -X utf8 -B linux/tests/interop.py --qt-peer`, replacing `interop.py` with `accounts.py` or `editors.py` for the other checks. Route the runner’s standard input and output to the peer over a private channel. These streams carry disposable test credentials. Keep them out of terminal logs and command arguments.

### Three computers

Build the Mac integration helpers and stage the same Qt tests on Ubuntu and Windows. Each guest needs the checkout and the matching QA build in `.build/qa`. From the Mac checkout run the test with two trusted local launcher scripts.

```sh
python3 -B linux/tests/coauthors.py /path/to/ubuntu-launcher /path/to/windows-launcher
```

Each launcher takes the disposable relay’s port as its only argument. Forward that loopback port to the guest and set `COSET_TEST_PORT` to the guest’s local port. Run `python3 -X utf8 -B linux/tests/coauthors.py --qt-peer` from the guest checkout. On Windows use `python.exe`. Connect standard input and output directly to the launcher. Keep diagnostics on standard error. Use a private connection, since the test sends project access packets through these pipes. If a VM uses a fixed local forwarding rule, set `COSET_TEST_PORT` to that unused host port before launching the Mac test.

The test compares all three writers’ text and line authors after offline edits. Windows creates an alternate branch, Ubuntu adds a proof there and the Mac continues on main. Both guests switch back, restart and verify the owner’s latest text.

### Shared Git between macOS and Windows

Use the same private launcher protocol with the Windows guest running `python.exe -X utf8 -B linux/tests/commits.py --qt-peer`. Set `COSET_TEST_GIT` in the guest to the absolute path of the test copy of Git for Windows. For an emulated x64 guest, set `COSET_TEST_EMULATED=1` on both sides to allow extra time for the test. On the Mac run

```sh
python3 -B linux/tests/commits.py --windows /path/to/windows-launcher
```

The Mac stages a line, Windows edits it again, and both check that the commit contains only the staged text. Windows then commits the newer version and creates another branch. The Mac verifies both authors, the exact commit IDs and the inactive branch without leaving its own draft.

## Update checks

Coset takes the update verification key from the same source as the Mac and Ubuntu builds. The Windows and Ubuntu readers use the same release selection, download and verification code. Each accepts a distinct signing domain, asset name and target platform. Setup installations receive the installer. Portable copies receive the ZIP. Both go through Windows Attachment Services. Coset reveals the verified download in File Explorer and leaves installation to the user.

To rehearse the protocol, run `python3 -B tests/linux_updater.py --fixture .build/update-fixture` on macOS. This generates one disposable signing identity and inert Linux and Windows files. Copy only the fixture directory to the test PC, set `COSET_SIGNER_FIXTURE` to that directory, and run `coset-update-check.exe -platform offscreen` from the QA stage. The same fixture works with the Ubuntu updater tests.

For a future stable build, check that `SUPublicEDKey` in the Mac release matches the intended signing identity. Prepare the [NSIS tools](tools/installer/README.md) first. With the Mac version set to the matching stable version, `scripts/desktop-update.py --windows PATH.zip --notes NOTES.txt --output NEW_DIRECTORY` stages `Coset-Windows-x64.zip`, `Coset-Windows-x64-Setup.exe` and an unsigned payload covering both packages. It checks the archive against the adjacent checksum, rejects development versions and checks that the correct public key was embedded. Only an authorized release build should use `--sign` to create `Coset-Windows.json`. The script does not upload anything.
