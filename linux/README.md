# Coset for Linux

Coset opens to **Projects**. Local papers work without an account. For collaboration, every writer uses their own folder and the same Coset service as the Mac and Windows apps.

The desktop suite runs on **Ubuntu 24.04 and 26.04 ARM64**. We also test package upgrades, launch, editing and undo in an emulated 64-bit Intel guest on Ubuntu 26.04. Build on the target architecture. The [Linux updater](../docs/LinuxUpdates.md) checks signed release information and hands a verified package to Ubuntu for installation. The Mac release uses Sparkle.

## Try it

Download the [Ubuntu 26.04 package](https://github.com/petitnau/coset/releases/download/v1.0.0/coset-linux_1.0.0_ubuntu26.04_amd64.deb) for 64-bit Intel and AMD PCs. ARM desktops require a source build. Open the matching package in Ubuntu's installer or run the following command in its directory.

```sh
sudo apt install "./coset-linux_1.0.0_ubuntu26.04_amd64.deb"
```

**Help → Check for Updates** checks for stable releases. Turn daily checks off in Settings if you prefer manual checks.

Launch **Coset** from the desktop or run `coset-linux`. Each package includes its own Swift runtime. Git, the spelling dictionary and TeX Live come from Ubuntu. **Help → TeX Live Setup** checks for pdfLaTeX and BibTeX. Editing works without TeX. If you skipped recommended packages and the example reports a missing EC font, TeX Live Setup also provides the Ubuntu font installation command.

1. In **Projects**, choose **Example Paper** to put a writable chapter on disk. **New Project** starts with the Cosets chapter or a blank article. Select **Shared** to create a shared project by default. Search by title, folder or owner. The row menu can pin a favorite. A downloaded shared paper appears in both **Shared** and **This Computer**, with one entry in **All Projects**. **Open** accepts a folder or a LaTeX source. **Import ZIP** extracts into a new folder. Choose one ordinary writable folder per paper.
2. Open `sections/counting.tex`. Type `\cite{Judson` or part of a reference. Press Enter or Tab to insert a completion. F12 goes to the definition. Use **Source → Jump to Matching Delimiter** to visit the other end of a pair. Ctrl+Page Up and Ctrl+Page Down switch tabs. Ctrl+H previews replacements in the current file. Ctrl+Alt+F previews replacements across the project. Ctrl+, opens Settings, including Vim mode and personal configuration files. Press F1 for the guide. F10 opens the main menu. Choose **View → Show Menu Bar** for a traditional menu bar.
3. Ctrl+click in the source or PDF to jump to the same passage at the same relative height when a mapping is available. Ctrl+1, 2 and 3 choose source, split and PDF views. Ctrl+Alt+L links scrolling. Ctrl+click in either pane to set the height where the two panes keep matching. Turn linking off to keep a passage in view and back on to return to your writing. Ctrl+Shift+P jumps to a page. With focus in the PDF, Ctrl+F searches its text. Enter and Shift+Enter cycle through matches. Escape returns to the PDF. Ctrl+Enter starts a full build. Ctrl+Shift+L opens its log.
4. Ctrl+Shift+K switches to Suggesting. Select a passage and press Ctrl+Alt+M to add an inline comment. Enter sends it, Shift+Enter adds a line and Esc keeps a draft. Ctrl+Shift+D shows discussions. Search across file names, authors and replies, or use the filter button to narrow results to a coauthor or file. Signed-in accounts can reopen private drafts. Without an available account key, drafts stay in memory.
5. Edit a copy in another program. Review the differences against the live text and apply or suggest only the parts you want. If both sides have already made the same change, the notice clears without creating another edit. Use **Since Last Review**, file history or line authors to inspect earlier work. Project History can export a ZIP or save a separate folder without changing the open paper.
6. **Export Paper** makes a source ZIP with the managed files and selected extras. PDF output can use approved text or include suggestions. Printing and sharing use the desktop portals.

When another app changes a project file, the comparison opens when you return to your paper and pause typing. **Apply Changes** takes the entire save for that file. **Ignore Changes** restores the live file and keeps the outside copy in Recovered Files. Use **Choose Changes…** to apply or suggest only some passages. **Review Later** leaves both copies untouched. Use **Review** above the paper or **External changes** in the status bar to come back.

## Collaborate

Choose **Account** to [sign in](../docs/PasswordAccounts.md) or create a new account with a single-use activation key. Save your recovery code. **Remember me** uses the desktop Secret Service. If your keyring is unavailable, sign in for this session. Earlier accounts still use a `.corec` file and its separate code. Local projects stay accessible without signing in.

Share a local project from the editor, or create a shared project directly. Sharing includes branches, history, deleted files in history and published discussions. **Duplicate Project** starts a fresh history. Invite editors or reviewers by username. Accept an invitation into a new folder or choose an existing empty one. If the first upload stops, reopen the original folder in Projects to resume. Click an online coauthor to jump to their cursor. You can pause sync, work offline, transfer ownership or disconnect and keep your folder. Sync runs while the paper is open.

Each live branch has its own paper and discussions. Use the branch control in Coset to switch or review a merge. Local Git is optional. Its panel can initialize a repository, stage and commit, set a remote, fetch, inspect a fast-forward pull or push committed history. Compare figure versions side by side before choosing one. A live merge can include an explicit Git merge. The live and Git comparisons keep independent choices. The live text may still have uncommitted changes. Changing the Git checkout in another program pauses editing until the expected checkout is restored.

**Project → Share Project** includes [Git history](../docs/Git.md#share-an-existing-paper) for the live branches, including deleted files. For an existing shared project or a repository added later, use **Git → Share Git History…**.

Each writer keeps their staging area and external remotes private. Newer live text stays in the editor when a commit arrives. Already committed changes clear from staging. Independent edits stay staged. **Review Incoming…** lets you compare overlapping changes or save divergent history on a local branch before accepting the shared commit.

For a checked invitation, ask a coauthor to choose **Account → Copy Public ID** and send it through a trusted channel. Paste the entire ID into the username field in **People**. The account key must match before this invitation can be sent. Bare usernames continue to work.

Full account and reviewer flows require the compatible 1.0 server and clients. The [release checklist](../docs/Readiness.md) covers the transition from 0.9. The development checks below use isolated accounts. Building the app never updates the server.

## Build from source

Use a [complete checkout](../README.md#build-and-test) with the `typeset/` submodule or the Ubuntu source ZIP supplied with 1.0. Run from the repository root in a path without spaces. Use Ubuntu 24.04 with updates and universe enabled, Rust 1.89 or later and the [Swift toolchain for Linux](https://www.swift.org/install/linux/) for your architecture. The development VM uses Swift 6.3.2. Put its `usr/bin` on PATH. The first build resolves the versions in `Cargo.lock` and `Package.resolved`.

```sh
sudo apt-get update
sudo apt-get install build-essential pkg-config cmake ninja-build binutils git python3 perl \
  cargo-1.89 rustc-1.89 curl xz-utils libicu-dev \
  libcurl4-openssl-dev libssl-dev libxml2-dev zlib1g-dev \
  qt6-base-dev qt6-pdf-dev qt6-wayland qt6-qpa-plugins libgl-dev libxkbcommon-dev \
  libpoppler-qt6-dev libsecret-1-dev libenchant-2-dev libseccomp-dev hunspell-en-us \
  gnome-keyring xdg-desktop-portal texlive-latex-base texlive-latex-recommended \
  texlive-latex-extra texlive-fonts-recommended texlive-pictures lmodern cm-super
export PATH="/usr/lib/rust-1.89/bin:$PATH"
swift --version
cargo --version
bash typeset/Native/build.sh
cmake -S linux -B .build/linux -G Ninja -DCMAKE_BUILD_TYPE=Release
cmake --build .build/linux --parallel 3
.build/linux/coset-linux
```

The [page worker](https://github.com/petitnau/coset-typeset/blob/1.0.0-rc3/Native/README.md#linux-preview-worker) is optional. Build it before configuring CMake. To use the system compiler and read-ahead alone, skip the worker and configure with `-DCOSET_PAGE_ENGINE=`. The worker accelerates temporary previews. The shared typesetter checks those previews against complete builds. The Linux runner confines each process to a private snapshot and the required system resources using Landlock ABI 3 or later and seccomp. If confinement fails, the build stops. Shell escape, arbitrary scripts and personal TeX trees are outside this configuration.

Close the editor before running `cmake --install .build/linux --prefix "$HOME/.local"` for a per-user installation. Include `~/.local/bin` in your session's PATH. No login agent is installed.

## Checks

Install the tools for the desktop tests and Debian packaging.

```sh
sudo apt-get install dbus-daemon python3-dbus python3-gi xvfb xauth xdotool weston \
  poppler-utils dpkg-dev desktop-file-utils
cargo test --locked --release --workspace
ctest --test-dir .build/linux --output-on-failure
swiftc linux/swift/ProcessOutput.swift linux/tests/ProcessOutputCheck.swift -o .build/linux/pipe-check
.build/linux/pipe-check
python3 -B linux/tests/keyring.py .build/linux/libCosetFeatures.so
python3 -B linux/tests/checkpoint.py
```

CTest runs Qt offscreen and exercises portal calls against a private test bus. To run the update dialog and key editor workflows with the Wayland plugin in a VM, use Weston nested in a temporary X display. This supplies input devices for the Qt text editor even on a headless VM.

```sh
xvfb-run -a -s '-screen 0 1800x1280x24 -nolisten tcp' python3 -B linux/tests/wayland.py .build/linux
```

The keyring test uses a separate bus and disposable keyring. Run the checkpoint probe only with the native worker built. To test real window and keyboard behavior and measure a 30-page paper on a running Wayland desktop, use these commands.

```sh
COSET_FIXTURE="$PWD/demo" QT_QPA_PLATFORM=wayland .build/linux/coset-check
QT_QPA_PLATFORM=wayland python3 -B linux/tests/measure.py .build/linux
QT_QPA_PLATFORM=wayland python3 -B linux/tests/measure.py .build/linux --single-source --sections 95
```

The second measurement places 95 sections in a single main file. Each benchmark applies 20 edits, measuring input time, first changed page, whole PDF validation and image availability to Qt. It excludes the compositor's presentation time.

For the illustrated paper, build the page worker and install LLNCS, NewTX, algorithm2e and TikZ. On Ubuntu these are in the TeX Live publishers, fonts-extra, science and pictures packages. Run the following in a desktop session, or set `QT_QPA_PLATFORM=offscreen` for headless tests.

```sh
python3 -B linux/tests/measure.py .build/linux --illustrated --detail
python3 -B linux/tests/measure.py .build/linux --illustrated --tour --idle --detail
```

The first run edits page 3 of a 15-page paper. The tour visits five passages across four source files, including text after TikZ figures. With `--idle` the test waits 62 seconds for the checkpoint to expire before returning to page 3. Preparation time is reported separately. Both runs require a visible incremental frame with the edited text before each complete render and a final comparison against ordinary pdfLaTeX.

On Linux the bundled worker builds its own LaTeX format from installed files once per process, alongside the first interactive build. This accommodates different pdfTeX patch releases within one TeX Live year. Regular builds and verification continue to use the system compiler.

### Isolated collaboration tests

Use a separate build directory. This variant uses a disposable account store and loopback relay. It has no install or packaging target.

```sh
cmake -S linux -B .build/qa -G Ninja -DCMAKE_BUILD_TYPE=Release -DCOSET_LOOPBACK_TESTS=ON
cmake --build .build/qa --target coset-library-check --parallel 3
ctest --test-dir .build/qa -R '^library$' --output-on-failure
```

For Mac–Linux checks keep the Ubuntu checkout at `~/src/coset`. Build the Mac check tools with `scripts/check.sh` in a matching Mac checkout. Use a local SSH wrapper that pins the guest host key and passes SSH options through before the remote command. Run on the Mac.

```sh
python3 -B linux/tests/interop.py /path/to/guest
python3 -B linux/tests/commits.py /path/to/guest
python3 -B linux/tests/accounts.py /path/to/guest
python3 -B linux/tests/editors.py /path/to/guest
```

To repeat the edit and review checks with the tagged 0.9 Mac client and relay, also run the following in the Mac checkout.

```sh
python3 -B tests/compatibility.py
COSET_LEGACY_MAC=1 python3 -B linux/tests/interop.py /path/to/guest
COSET_LEGACY_MAC=1 python3 -B linux/tests/editors.py /path/to/guest
```

The editor check pairs AppKit and Qt with two fresh accounts. It follows a selection across Unicode text, exchanges mentions and replies, rejects a stale review and checks the accepted text in both folders. The legacy option runs this pair on the 0.9 relay. The service check also uses the older Mac client when that option is set.

The tests forward a disposable relay on a loopback port. They cover authenticated presence, a figure, concurrent Unicode writing, offline restart, live branches, stale deletions, selective outside edits and private notes. Account checks transfer recovery files in both directions and cover activation, invitations, device setup and revocation.

### Local package

```sh
(cd .build/linux && cpack -G DEB)
python3 -B linux/tests/installed.py .build/linux/coset-linux_*_$(dpkg --print-architecture).deb .build/linux/coset-check
python3 -B typeset/Native/source.py
```

Keep the matching `typeset/.build/CosetTypeset-source.zip` beside packages that include the optional worker. Omit the final source command when building without it.

Use the worker matching the target system. Ubuntu 24.04 uses TeX Live 2023 and Ubuntu 26.04 uses TeX Live 2025. When building for 26.04 on 24.04, run the following from the root of the checkout. Use separate build directories for the two workers.

```sh
export COSET_TEX_BUILD="$PWD/typeset/.build/native26"
COSET_TEX_YEAR=2025 bash typeset/Native/build.sh
cmake -G Ninja -S linux -B .build/linux26 -DCMAKE_BUILD_TYPE=Release \
  -DCOSET_PAGE_ENGINE="$COSET_TEX_BUILD/coset-tex"
cmake --build .build/linux26 --parallel 3
(cd .build/linux26 && cpack -G DEB)
python3 -B typeset/Native/source.py
python3 -B linux/bundle.py --ubuntu 26.04 .build/linux26/coset-linux_*_$(dpkg --print-architecture).deb \
  typeset/.build/CosetTypeset-source.zip artifacts
unset COSET_TEX_BUILD
```

For the companion source ZIP, run `python3 -B linux/source.py` from a clean checkout after committing the release. It archives the complete revision, records its commit ID and adds a matching Podman or Docker recipe for Ubuntu 26.04 on Intel and AMD. It writes to `artifacts` by default. Give it a new directory to make a second copy.

The binary ZIP includes the installer, matching preview helper sources, installation notes and checksums. Test it on the target Ubuntu version before sharing. See [Linux updates](../docs/LinuxUpdates.md) for private signing tests and the stable feed.

The package check compares the Debian architecture and the processor type of the app, each helper and each private library. It extracts the package into a temporary directory, runs the launcher on an isolated display with a private home, and tests the bundled libraries and helpers. Pass the matching `coset-check` to include navigation, Git, PDF, deletion and save-on-close checks.

To check a fresh system installation, install the package in a disposable Ubuntu guest with `--no-install-recommends` and install the test tools `python3 binutils xvfb xauth xdotool fonts-dejavu-core`. From this checkout run `python3 -B linux/tests/installed.py --installed` as a regular user. This tests the real `/usr/bin/coset-linux` with isolated settings, a new paper, no keyring and a private display. It leaves the installed files alone.

## Shared implementation

See the [desktop checklist](../desktop/PARITY.md) for equivalent Mac, Linux and Windows actions, common tests and platform-specific integrations.

| Area | Shared on both desktops | Linux integration |
| --- | --- | --- |
| Workspace | [Toolbar, keyboard shortcuts, layout and editor settings](../desktop/ui/WorkspaceUI.swift) | [Swift adapter](swift/WorkspaceUIBridge.swift), Qt actions, native widgets and saved preferences |
| Local files and sync | [Rust folder service](../sync/src), [Automerge operations](../engine/src), [edit queue](../desktop/src/journal.rs), undo checks and relay protocol | [Desktop session](../desktop/README.md), Qt event loop and editor |
| Project and branch review | [Shared UI](../desktop/ui) for transfers, Git, merge conflicts, history, file restoration and outside edits | Native trees, confirmation dialogs and figure rendering |
| Accounts | Swift account registration, project keys, device protection and recovery | Secret Service, fixed directory request transport and Qt dialogs |
| Writing and review | [Swift source list](../Package.swift) for Vim, completion, references, review positions, history, Git and merges | Qt input, text layout, menus, review cards and spelling through Enchant |
| Preview | [Swift typesetter](https://github.com/petitnau/coset-typeset/tree/1.0.0-rc3/Sources/CosetTypeset), SyncTeX index, scroll mapping and checkpoint worker | Process isolation, Qt PDF, Poppler text and verification, desktop portals |

The shipped library lives next to the executable. The Qt shell and the Swift feature library load the same Rust engine. See [Architecture](../docs/Architecture.md) for the persistence and service contracts.
