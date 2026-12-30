# Building Coset

All three desktops use [CosetTypeset](https://github.com/petitnau/coset-typeset). Git records the exact compiler revision in the `typeset/` submodule. Clone both together with

```sh
git clone --recurse-submodules https://github.com/petitnau/coset.git
cd coset
```

In an existing clone, save any compiler edits before pulling. When upgrading from 0.9, run `python3 -B scripts/typeset.py` once. It sets aside old build caches under `.build/` and initializes the submodule. For subsequent compiler updates, run `git submodule update --init --checkout -- typeset`.

For a build without a Git checkout, use the complete source ZIP supplied with the release. It includes the pinned compiler. GitHub’s automatic **Download ZIP** omits submodule files.

## macOS

See the [Ubuntu](../linux/README.md#build-from-source) and [Windows](../windows/README.md#build-the-desktop-from-macos) guides for their toolchains. On a Mac with Apple command line tools, Rust 1.89 or newer and Python 3, run

```sh
scripts/build.sh
open .build/Local/Coset.app
```

The local build uses the host architecture and disables the production update feed. The build downloads the pinned Sparkle framework and checks its SHA-256 digest. Cargo dependencies are locked. The Swift build was tested with Swift 6.3 in Swift 5 language mode.

### Nightly and distribution

For a separate universal development build, run `scripts/build.sh --nightly` and open `.build/Nightly/Coset.app`. Set `COSET_NIGHTLY_VERSION` and `COSET_NIGHTLY_BUILD` together to label a particular trial. Nightly has a distinct bundle identifier and no production update feed. It shares the Mac account and real project folders with the release app. Use the example or a test project for experiments.

By default, rebuilding Nightly changes its ad hoc signature and macOS can ask for Keychain access again. For a personal development build, choose the 40-character fingerprint of your **Apple Development** certificate from `security find-identity -v -p codesigning`. Pass it as `COSET_NIGHTLY_SIGN_IDENTITY` to the Nightly build or store just that fingerprint in `.build/Nightly/signing-identity.local` for repeated builds. This is the public certificate fingerprint. Keep the private key in Keychain. The first signed Nightly may need its own approval. Future builds check that macOS recognizes the previous signed Nightly and the new one as the same app. Signing choices for Nightly do not affect release or test builds.

For a public Developer ID build, configure the separate release certificate and follow [the signing and notarization steps](Architecture.md#mac-releases). Only the explicit submission step sends a build to Apple.

## Tests

Run the full checks with `scripts/check.sh`. They cover the Rust engine, compiler, closed account service, native UI, offline replay, Git and automatic updates. The compiler tests use Swift Testing in Swift 6.

The integration tests use temporary projects and loopback networking. Native PDF checks need MacTeX. Install GnuPG to include the [encrypted server recovery drill](Recovery.md). Set `COSET_TEST_OLD_HELPER` to an absolute path to a 0.4 helper built with `--features loopback-tests` to include mixed-version tests. The updater test uses a disposable app and test signing key. See the [release procedure](Architecture.md#mac-releases) for universal distribution.

After the full checks, run `python3 -B tests/compatibility.py` to [test a coauthor on 0.9](../tests/compatibility.py). The test builds the local `v0.9.0` tag offline, runs both relay versions on loopback and checks branch presence, review of outside files, edits arriving mid-review and an in-place upgrade. It also checks that a coauthor on 0.9 can keep working when a different account replaces a computer.

For paired checks on Mac, Ubuntu and Windows, see [desktop parity](../desktop/PARITY.md). Before distributing a build, use the [release checklist](Readiness.md).

## Compiler and source archives

Run `typeset/test.sh` to test [CosetTypeset](https://github.com/petitnau/coset-typeset) independently on macOS or Linux. On Mac, to measure edit latency on a generated research paper, run `swift run --package-path typeset -c release coset-bench`. Add `--no-read-ahead` for a comparison.

The distributed Mac app includes the [native page worker](https://github.com/petitnau/coset-typeset/blob/1.0.0-rc3/Native/README.md). To include it in a local build, run `typeset/Native/build.sh`, then `COSET_PAGE_ENGINE=1 scripts/build.sh`. MacTeX supplies the format, fonts and packages. For a command-line measurement, run `swift run --package-path typeset -c release coset-bench --pages`. The [1.0 worker source package](https://github.com/petitnau/coset/releases/download/v1.0.0/CosetTypeset-source.zip) includes the TeX Live source archive for an offline worker build.

To archive a clean checkout with the pinned compiler sources, run `python3 -B scripts/source.py artifacts/Coset-Source.zip`. See [how to update the compiler](Architecture.md#tex-package).

## Updates

The Mac release checks for updates on launch and periodically through [the signed Sparkle feed](https://github.com/petitnau/coset/releases/latest/download/appcast.xml). It announces new versions, downloads automatically and installs on quit by default. Change these options in Settings or use **Coset → Check for Updates**.

If Coset says it can’t update from its current location, macOS may be running a temporary read-only copy. Quit with **⌘Q**, move Coset to Applications in Finder if needed, and reopen it there. If a release was just published and Coset still says you’re up to date, wait a minute and check again. The feed can briefly return the previous release.

Ubuntu and Windows use signed update lists. See [Linux updates](LinuxUpdates.md) and [Windows update checks](../windows/README.md#update-checks).
