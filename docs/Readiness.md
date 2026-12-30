# Preparing Coset 1.0 on macOS, Ubuntu and Windows

Use disposable copies for release checks. Check [password sign-in](PasswordAccounts.md), [Git sharing](../README.md#share-git-commits) and the [coauthor trial](CoauthorTrial.md) with current clients. The [operations plan](ServerOperations.md) covers backups and monitoring.

## Checks for a candidate

1. Start from a [complete checkout](../README.md#build-and-test). Build the page worker with `typeset/Native/build.sh`. On an unlocked Mac with the Command Line Tools, MacTeX, GnuPG and Rust installed, run `COSET_PAGE_ENGINE=1 COSET_REFERENCE_BENCH=1 scripts/check.sh`. Use a separate test account and a disposable copy of a paper. Keep real accounts out of the tests.
2. Run `python3 -B tests/compatibility.py` from the repository root. This builds the local 0.9 tag and uses both relay versions on loopback. Check the old coauthor, the transition away from the previous menu helper, device replacement and upgrade in place. Test a reviewer in a separate room with all writers updated.
3. Exercise a clean macOS user account with no TeX tools and no pre-existing keychain grant. Verify local creation, Finder routing, import, editing, export, the setup link and retry after installation. A simulated missing compiler covers the editor path in automation. The simulator cannot check the installer or macOS security prompts.
4. Test Intel hardware as well as Apple silicon. Check VoiceOver names, keyboard navigation, large editor fonts, dark mode and a narrow window. Keep source position and zoom across a build failure, recovery and an incoming edit. Verify a real paper with a nonstandard main document, a large bibliography, a referenced figure and a deliberately unused figure.
5. Check migrations against copies of the old application support directory and working folders. Confirm file contents, undoable recent edits, review points, unsent work, private external changes, branches and a staged Git change. A separate clone is needed for destructive checkout tests.
6. Verify the signed app’s designated requirement in both architectures. Test an update from the last public app with a disposable signed feed. Nightly has a distinct bundle identifier and omits the public updater.

## Ubuntu checks

1. Build on the target architecture. Run CTest for release and isolated builds, including the updater, account, library and portal tests. Install into a clean Ubuntu guest and upgrade from the previous package. Compare the installed version to the GUI and check the matching TeX helper and source ZIP.
2. Run the [desktop pairing tests](../linux/README.md) and a real Wayland session on an Intel or AMD PC. Include the keyring, external edits, linked scrolling, a 15-page illustrated paper and a PDF export. An emulated upgrade does not measure typing latency on hardware.
3. Rehearse Linux update signing with a disposable key. Verify the signature on Linux and reject a malformed feed, wrong platform, older version, incomplete download and a modified installer. Follow the [update guide](LinuxUpdates.md) when preparing stable assets.

## Windows checks

1. On a clean x64 Windows 11 account, check the per-user installer, **Open with**, the Start menu and an upgrade from RC3. Compare the installed binaries to the portable ZIP. Confirm that a saved project, an exported PDF, file associations and user settings survive the upgrade. Exercise uninstall on a disposable account.
2. Check the setup prompts before installing Git and TeX Live, then use **Check Again**. Test a real NTFS folder with spaces and non-ASCII characters, the first build and a warm edit, PDF navigation, export, the clipboard, printing, shortcuts and display scaling.
3. Pair with a Mac or Ubuntu writer using separate test accounts. Exercise both session-only sign-in and **Remember me**, an offline restart, a shared commit and an incoming staging review. Check timing on physical hardware. Call out unsigned Windows downloads in the release notes and provide checksums.

## Server and site staging

- Build the Linux binary from the same commit using `cargo build --locked --release -p coset`. Exclude the loopback test feature from deployed binaries. Test on a staging host over WebSocket and HTTPS. Keep the public endpoint fixed in the app.
- Follow the [backup runbook](Recovery.md) before any migration. Rehearse a restore with the current authorization database. Include a room mid-upload, ownership transfer, a reviewer, a revoked device and a confirmed deletion. Verify the newest and an older client against staging. Run the [local TLS check](../tests/gateway.py) and the [private health checker](../deploy/coset-health). The static gateway health response alone cannot test sync.
- Review disk and memory capacity before installing the [example unit](../deploy/coset-relay.service). The supplied limits are 2 GiB for the database and 512 MiB of unique encrypted history per project. Budget separately for the write-ahead log, encrypted backups and temporary plaintext during a backup. Set alerts for failed snapshots, stale backup copies, storage growth and write refusals. Check that retries retain pending work.
- Confirm the deployed relay and recovery tools support password accounts and shared Git before inviting testers. Existing older clients can still edit compatible papers with a supported earlier account. A project with a joined reviewer requires clients that understand reviewer records. Do not downgrade its server or invite reviewers before all of its writers are ready. Keep a verified recovery path if the deployment must be withdrawn.
- Stage just the static contents of [site](../site) in `/usr/local/share/coset/site` with read access for the gateway. The [gateway configuration](../deploy/Caddyfile) keeps the existing sync endpoint and health check. Validate the configuration with `caddy validate`, verify the real download and release-note links and check both pages on a phone. Keep the site’s version text consistent with the currently published download.

## Before broadening access

Have a second engineer review project access, key recovery, the reviewer operation checks, ZIP paths, Git handling and the compiler boundary. Include a rehearsal by a second operator using an independently held backup key. Record findings and resolve access-control or data-loss issues before expanding the audience.

Invite a small number of writers who can test on their own disposable multi-file papers. Ask each pair to join, edit concurrently, review a suggestion and an outside save, work temporarily offline, reconnect, rename a label and export source. Include a pair with different Git setups. Ask them to report any missing edit, surprise upload or difficulty reopening their project and to include only the inspected details from **Help → Report a Problem**. Collect no paper or account data by default.

Prepare the [release notes](Release.md), set the next public version and update counter, and follow [Mac releases](Architecture.md#mac-releases). Review [Apple’s distribution guidance](https://developer.apple.com/developer-id/) before general distribution. A locally trusted Apple Development identity is only for local testing. If Developer ID and notarization are unavailable, keep the signing limitations explicit and provide source-build instructions. Publication, a production restart, sending invites and changing the public download are separate operator decisions.
