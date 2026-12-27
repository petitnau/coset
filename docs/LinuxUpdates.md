# Updating Coset on Ubuntu

Choose **Help → Check for Updates** from a paper or the help menu in Projects. By default Coset checks after launch when a day has passed, then periodically while it stays open. Turn off **Check GitHub for updates daily** in Settings for manual checks only.

When a compatible version is available, read its notes and choose **Download & Install**. Coset verifies the installer, saves it in a new private folder inside Downloads and opens it with the desktop’s package handler. Approve the installation in Ubuntu. Quit and reopen Coset when installation finishes. If the desktop cannot open the installer, choose **Show in Files** and open the `.deb` with Ubuntu App Center. If you prefer a terminal, run `sudo apt install ./<file>.deb` from the saved directory, replacing the placeholder with the actual filename.

An automatic check stays quiet on network errors and when no newer release matches. A manual check reports unavailable data separately from an up-to-date installation. Until a stable Linux feed is published, a manual check in a candidate build may report that there is no Linux update list. The installer remains usable independently.

## Verification

- The client fetches the [latest release asset](https://docs.github.com/en/repositories/releasing-projects-on-github/linking-to-releases) named `Coset-Linux.json` over HTTPS. The request sends a generic user agent. Account information, project contents, installed version and processor are excluded. GitHub receives ordinary connection information such as the IP address.
- [The reader](../linux/src/updatefeed.cpp) verifies the exact signed bytes with OpenSSL Ed25519 using the public release key compiled from the Mac app’s `SUPublicEDKey`. Both platforms use the same release identity. The Linux payload starts with `Coset Linux updates v1` and a line feed, followed by UTF-8 JSON. Its envelope contains only the base64 payload and `edSignature`. Release notes are plain text.
- The client accepts stable three-part versions only. It compares with the installed build numerically, including the upgrade from an RC to the matching final release. It selects a unique Ubuntu version and processor pair. It constructs the versioned download address locally and permits at most five redirects to allowed GitHub release hosts. There is no custom server setting.
- The [downloader](../linux/src/updates.cpp) bounds the metadata and file size, rejects an unexpected byte count or SHA-256 and discards a cancelled transfer. It hands a verified local file to the desktop. It never requests administrator credentials, runs package scripts itself or forces an open paper to close.
- The signature covers the installer hash, release version, target and notes. It does not guarantee availability or that a distributor is showing the newest manifest. A first installation still requires an independently trusted download. Preserve the release key and control access to it.

## Private rehearsal

Run `python3 -B tests/linux_updater.py --fixture .build/update-fixture` on a Mac with the Command Line Tools. It creates a new test identity in a temporary directory, signs a small non-installable fixture with [Sparkle](https://sparkle-project.org/documentation/publishing/) and verifies it with CryptoKit. Only a public test key, fixture metadata and sample bytes are exported. Transfer that directory to the test Ubuntu machine.

```sh
cmake --build .build/linux --target coset-update-check
COSET_SIGNER_FIXTURE="$PWD/.build/update-fixture" \
  QT_QPA_PLATFORM=offscreen .build/linux/coset-update-check
```

The test also rejects the fixture under the production key and exercises the UI with a simulated package handler. Run `ctest --test-dir .build/linux --output-on-failure` for the workspace and portal tests. Install the actual package in an isolated Ubuntu guest as a separate check. Test a real App Center confirmation on a desktop before public rollout.

## Prepare a future stable release

1. After approval, set the stable versions on Mac, Linux and Rust. Remove `CosetCandidate`, advance the Mac build above all distributed builds including RC3, and set the Linux suffix to empty in the stable source and CMake configuration. Debian orders the packages as `1.0.0~rc1 < 1.0.0~rc2 < 1.0.0~rc3 < 1.0.0`.
2. Build each target in its own directory. Verify the architecture, Ubuntu release, matching TeX helper, dependencies, source archive, clean install and upgrade. The signing tool checks the package name, architecture and version. The operator supplies the independently tested Ubuntu release.
3. On the Mac, prepare assets with a short plain-text notes file and the tested stable package. Repeat `--package` for each verified target. Use an empty destination. Omitting `--sign` prepares an unsigned rehearsal. Signing is a separate, explicit action.

```sh
python3 -B scripts/linux-update.py \
  --package 26.04 path/to/coset-linux_1.0.0_amd64.deb \
  --notes path/to/Linux-notes.txt --output dist/1.0.0/Linux --sign
```

4. Verify the resulting `Coset-Linux.json` and versioned `.deb` files, then include them with the Mac appcast, Mac ZIP, Ubuntu ZIP, matching compiler sources and combined checksums in the same future GitHub release. The tool has no upload step. Keep the Linux manifest on subsequent releases, including Mac-only fixes, so the latest-release URL keeps working.
5. Check the actual published route from the preceding installer on each supported platform. Confirm the upgrade once and verify a second check offers no further installation.
