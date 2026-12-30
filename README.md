<img src="brand/Icon-128.png" width="82" height="82" alt="The letters a and H sharing a stroke">

# Coset

A local-first LaTeX editor for writing papers together on macOS, Ubuntu and Windows. Each writer has an ordinary folder, a live PDF and their own place in the paper. Write offline, follow a coauthor’s cursor, suggest a change or work on a different draft.

[Start a paper](#start-a-paper) · [Collaborate](#write-with-a-coauthor) · [Git](#share-git-commits) · [Build from source](#build-and-test) · [Architecture](docs/Architecture.md)

![A chapter on cosets open in the source editor beside its typeset PDF](site/writing.png)

## Get Coset

| Coset 1.0 | Download |
| --- | --- |
| macOS 14 or later · Apple silicon and Intel | [Universal app](https://github.com/petitnau/coset/releases/download/v1.0.0/Coset-macOS.zip) |
| Ubuntu 26.04 · Intel and AMD | [Debian package](https://github.com/petitnau/coset/releases/download/v1.0.0/coset-linux_1.0.0_ubuntu26.04_amd64.deb) |
| Windows 11 x64 | [Installer](https://github.com/petitnau/coset/releases/download/v1.0.0/Coset-Windows-x64-Setup.exe) · [Portable ZIP](https://github.com/petitnau/coset/releases/download/v1.0.0/Coset-Windows-x64.zip) |

The Mac app is ad hoc signed and lacks Apple notarization. Move it to **Applications** before opening it. The Windows binaries are unsigned. Your system may warn you or block a new download. See [installation notes](docs/Release.md#install), [checksums and sources](https://github.com/petitnau/coset/releases/tag/v1.0.0) and the [two-writer walkthrough](docs/CoauthorTrial.md).

## Start a paper

Open **Projects** and choose **Example Paper**, **New Project**, **Open Project** or **Import ZIP**. Local work needs no account. Set the main file and automatic BibTeX in **Project Settings**. Install [MacTeX](https://tug.org/mactex/) on macOS 14 or later, or TeX Live on [Ubuntu 26.04](linux/README.md) or [Windows 11 x64](windows/README.md) for PDF preview and navigation.

| While writing | Guide |
| --- | --- |
| Complete a citation by title, add a missing label or jump between source and PDF | [Editor and preview](docs/Editing.md) · [Linked scrolling](docs/KeepYourPlace.md) · [Vim](docs/Vim.md) |
| Propose a change or reply beside the passage | [Suggestions and discussions](docs/Editing.md#suggesting-mode) |
| Check what changed, find who wrote a line or recover a deleted proof | [History](docs/History.md) · [Outside saves](docs/History.md#external-changes) |
| Import an Overleaf ZIP, export source or make a fresh PDF | [Files and archives](docs/Projects.md#files-and-archives) |

## Write with a coauthor

1. [Sign in](docs/PasswordAccounts.md) or create an account with a one-time activation key. Save your recovery code privately.
2. On Mac, open **Project → People and Sync** (⇧⌘S). On Ubuntu and Windows, open **Project → Share Project**. This shares live branches, earlier versions, deleted files, published discussions and linked Git history. For a fresh start, choose **File → Duplicate Project** and share the copy.
3. Invite an editor or reviewer by username. Each person accepts in **Invitations** and chooses their own empty folder. Update everyone on the paper before inviting a reviewer.
4. Click a coauthor’s initial to jump to their cursor. Sync runs while the project is open. Pending work resumes when you reopen it unless you paused sync.

See [membership, permissions and disconnecting](docs/Projects.md#collaboration) and [account recovery](docs/PasswordAccounts.md#protect-your-account).

## Share Git commits

If the project folder is a Git repository, **Share Project** shares the Git history of each live branch, including deleted files. Unrelated local branches, staging and remotes stay private. For an already shared paper or a repository added later, use **Git → Share Git History…**.

Stage a version and choose **Commit and Share**. Coauthors receive that commit through Coset. Newer edits stay in the live paper. **Push** sends commits to a separate Git remote. Read the [Git and live branches guide](docs/Git.md) for joining with an existing checkout, concurrent commits, pulls and merges.

## Build and test

All three desktops use [CosetTypeset](https://github.com/petitnau/coset-typeset). Download the [complete source ZIP](https://github.com/petitnau/coset/releases/download/v1.0.0/Coset-1.0.0-Source.zip) or clone the pinned compiler with the editor. GitHub’s automatic **Download ZIP** omits submodule contents.

```sh
git clone --recurse-submodules https://github.com/petitnau/coset.git
cd coset
```

On Mac with Command Line Tools, Rust 1.89 or newer and Python 3, run `scripts/build.sh` and open `.build/Local/Coset.app`. Run `scripts/check.sh` for the full Mac suite. See the [development guide](docs/Development.md), [Ubuntu build](linux/README.md#build-from-source) and [Windows build](windows/README.md#build-the-desktop-from-macos) for dependencies, tests and packaging.

- [Shared desktop controls](desktop/README.md#shared-desktop-controls) and [platform checks](desktop/PARITY.md)
- [Local folder service and sync](docs/Architecture.md) · [Relay operations](docs/ServerOperations.md) · [Recovery](docs/Recovery.md)
- [The aH mark](brand/Design.md) · [Third-party notices](docs/ThirdParty.txt)

## Help and updates

**Help → Report a Problem** prepares a local summary for review. [GitHub Issues](https://github.com/petitnau/coset/issues) are public. Keep personal details, manuscript excerpts, paths, logs and recovery material private. See [updates](docs/Development.md#updates) for each platform.
