<img src="brand/Icon-128.png" width="82" height="82" alt="The letters a and H sharing a stroke">

# Coset

Write a paper with coauthors in a native Mac editor. The project lives in an ordinary folder on each Mac. Edit offline, see a live PDF and follow a collaborator’s cursor. A single Coset service manages accounts, projects, invitations and sync.

[Download Coset for Mac](https://github.com/petitnau/coset/releases/latest/download/Coset-macOS.zip) · [Release notes and checksums](https://github.com/petitnau/coset/releases/latest) · [How sync works](docs/Architecture.md)

**Early preview for macOS 14 or newer** on Apple silicon and Intel. This build has an ad hoc code signature. It lacks Apple Developer ID signing and notarization, so macOS may block the downloaded app. You can also build from source. Use a copy of your work, keep independent backups and invite only trusted collaborators.

Unzip the download and use Finder to drag **Coset** into **Applications** before you open it. If you already opened it from Downloads, quit Coset first. Launch the copy in Applications so the updater can replace it.

![Coset project selector with three sample papers](docs/Projects.png)

## Updating to 0.9.0

Try **View → Link Scrolling** (⌃⌘L) to [read the source and PDF together](#reading-source-and-pdf-together). To bring one proof back from a draft, open **File → Live Branches** on the parent and click **Compare…** beside the child. You can [suggest a single passage](docs/BranchSuggestions.md) and leave the rest of the draft alone.

Choose **Coset → Check for Updates** in the regular Mac app. Quit normally to install the update and reopen your existing folder. Coauthors on 0.8.2 can keep editing and discussing suggestions. **Use 0.9 or later to accept a suggestion from another branch.** macOS may ask for Keychain access again after an update.

## Start a paper

Open Coset to see **Projects**. Local editing works without an account. For a test paper with multiple files, a figure, equations and references, choose **Example Paper**. Install [MacTeX](https://www.tug.org/mactex/) for pdfLaTeX, BibTeX and SyncTeX.

1. Get a single-use activation key from the server operator. Enter it and choose a username. The server deletes the key when signup succeeds. If the username is taken, choose another with the same key.
2. Select **New Project**. Coset creates a project with an encrypted `main.tex` before asking for a local folder. Cancel the folder picker to open the project later.
3. Choose **Open** to create a working folder on your Mac. To choose an existing empty folder, use the project’s contextual menu. Coset remembers your choice. Edit in that folder even when you are offline.
4. To collaborate on an existing paper, copy the files you want to share into the new working folder. Opening an ordinary local folder leaves it local.

## Write with a coauthor

The project owner chooses **People** in the editor or beside the project name and enters a registered username. The recipient chooses **Invitations → Accept**, opens the project and picks their own folder. Each accepted member can read the shared history and edit the supported files. Owners can cancel an invitation or remove a member. Removal ends server access and leaves prior downloads on the former member’s Mac.

Click a coauthor’s initial to follow their cursor. In **People**, pause sync or keep it running when Coset closes. The menu bar controls active background folders.

![An invitation addressed to a sample account](docs/Invitations.png)

### Upgrading a shared project from 0.2.0

Choose **Coset → Check for Updates**. If a paper with **Needs attention** blocks the restart, close its window and run the update from Projects. Reopen the same working folder after updating. Coset replays queued edits and catches up with the other writers. Allow it to reach **Up to date**. Reload stale buffers in other editors before saving again.

### Upgrading from 0.1.0

Only the central service can connect collaborators. The previous invitation links and nearby sessions no longer work. Your working files remain on disk. Each macOS login keeps one Coset account in its login Keychain. See [the server operator guide](docs/Architecture.md#server-operations) for issuing registration keys.

## Account recovery

While signed in, choose **Projects → Account → Create Recovery File**, save `username.corec` outside your project folders, keep the code separately and verify the saved file. On a new Mac, choose **Restore Account** on the activation screen. You’ll get access to shared projects and their history. Check pending uploads first and keep a separate backup of local work. Other Macs stay signed in. See [the recovery guide](docs/AccountRecovery.md).

## Editor and preview

Hover over a `\begin{proof}` or `\end{proof}` command to highlight its partner. Moving the caret onto the command works too.

Choose **Edit → Vim Mode** for modal editing. Press **i** to insert and **Escape** to return to Normal mode. Use `%` to jump between matching commands, `ma` to mark a position and `ysiw)` to surround a word. Record a macro with `qa`, stop with `q` in Normal mode and replay with `@a`. Add personal configuration files in **Settings → Configure Vim**. See [Vim mode](docs/Vim.md) for more commands and an example vimrc.

**Example Paper** opens a short chapter on cosets and index. In the live preview, Coset keeps the current page visible while rendering its replacement and batches rapid changes from coauthors. Vim’s change operator keeps the last PDF visible while it waits for replacement text. The source still syncs immediately.

With **Live** on, let the first build finish, then type in a paragraph you can see in the preview. Coset prepares common font styles in the background to reduce delays the first time you use bold, italic or monospaced text. Coset can resume TeX near the cursor and redraw the visible pages while the complete document finishes in the background. **Page** in the status bar shows the time from the page request through drawing. Changing the preamble, moving to another file or using a different TeX distribution can require a regular build. Search and SyncTeX use the complete document. Export starts a fresh build with MacTeX.

### Reading source and PDF together

**⌘-click** a source line or press **⇧⌘J** at the caret. The matching line in the PDF appears at the same visible height when there is room. **⌘-click** or double-click the PDF to go back to source, including across files. From **PDF Only**, this opens the split view and places the matching source line at the height you clicked.

- Choose **Link Scrolling** from the preview menu or **View** (⌃⌘L). The pane you scroll leads. The other pane follows matching text. The source stays in the current file until you explicitly jump. This setting starts off and is saved locally for each paper.
- Choose **Hold PDF** (⌃⌘H) to browse the live PDF while writing. **Back to Writing** (⌃⌘H again) returns to the visible caret or the current passage if the caret is offscreen. Your link choice is preserved.
- On a reference, right-click and choose **Show Definition in PDF**, or press **⌃⌥⌘J**. This holds the typeset statement beside the source. **Go to Definition** (⌃⌘J) still visits the source definition.

See [Keep your place](docs/KeepYourPlace.md) for the Example Paper walkthrough and how to check navigation offline.

## References, citations and completion

In **Example Paper**, try these in `main.tex` before the bibliography. You can leave Live typesetting off.

| Type | What to try |
| --- | --- |
| `\ref{lag` | Press Tab to insert `\ref{thm:lagrange}`. Use **Go to Definition** (⌃⌘J) to visit the theorem in `sections/counting.tex` and **Go Back** (⌘[) to return. |
| `\cite{Judson` | Search the linked bibliography by author, title, year or key. Completing a citation in a list keeps the other keys and any page notes. |
| `\beg` | Press Tab on a blank line, type `pr` and choose `proof` or `proposition`. Coset inserts both ends and puts the caret in the body. |
| `\fr` | Choose `\frac`. Tab moves through the arguments. Shift-Tab goes back. |

Use the arrow keys to select a result. Press **Return**, **Enter** or **Tab** to accept it, or click it. **Escape** dismisses the menu. **Shift–Return** starts a plain line even when a completion is showing. **Edit → Complete** (⌃⌥Space) reopens the list. A phrase from a statement can find it even if it has no label. Choose **+ Add label…** and confirm the key to add both the label and reference. Undo from the file where you typed the reference. For a target marked **Proposed**, switch to Suggesting before inserting it.

**Lists.** On a blank line, complete `\begin{itemize` with Return. Type the first item, then press Return for another. Return on an empty final item moves past the existing `\end` if there is an item above it. This also works with `enumerate` and `description`. In a description, type the term in the brackets and press Return or Tab to write the body. **Settings → Editor** lets you turn list continuation off.

**Project files and labels.** Try `\input{cou` or `\includegraphics[width=.4\linewidth]{cos` in the example. Coset offers matching files from this project, preserving the options. After a section heading, theorem or figure caption, `\label{` offers a new key. The suggestion avoids existing keys in both approved and proposed text.

**Check references.** Choose **View → Check References** to inspect duplicates and unresolved keys in the linked TeX and bibliography files. Press **⌃⌘R** on a label, reference, citation or BibTeX key to see its definitions and uses. Select a location to visit it and press **⌘[** to go back. The checks follow the current source edition and literal commands. Typeset to verify keys generated by macros. If a reference needs a definition from another suggestion, Coset warns you before accepting it. You decide on each suggestion separately.

Editing the opening name of a matched environment updates its closing name in the same file. The body and optional title stay in place. In Suggesting, review both name changes together. You can disable linked names and automatic command suggestions independently under **Settings → Editor**.

Coset reads commands and environments from the current paper, local style files and the packages it finds in MacTeX. For example, `\topr` suggests `\toprule` with `booktabs` loaded. A successful typeset helps identify dependencies loaded by package options. Commands generated at runtime and complex package conditions can lead to missing or extra suggestions.

## Suggesting mode

Choose **Editing → Suggesting** above the source, or press **⇧⌘K**. Write directly in the editor. Insertions, deletions, paste, Vim commands and macros are now suggestions. Keep typing in a replacement to revise the same suggestion. Your choice follows you across tabs and is remembered for this folder on this Mac. Switch back to **Editing** to make direct changes.

| View | Source | Live PDF and default export |
| --- | --- | --- |
| **Original** | Approved text. Read only while Suggesting. | Approved paper |
| **Suggestions** | Proposed text with writer-coloured insertions and crossed-out deletions | Proposed paper |
| **Proposed** | Clean proposed text, still editable | Proposed paper |

- The default view is **Suggestions**. Crossed-out text is drawn beside the replacement or above the affected paragraph. It stays out of the text you copy, search or typeset. An unapplied suggestion stays out of the local source files and Git.
- Click another writer’s change to review it. **Option-click** works on your own changes too. Right-click for **Accept Suggestion**, **Reject Suggestion** or **View Discussion**. For a comment, select a passage and press **⌥⌘K**. On a suggestion this opens the existing discussion.
- Click the speech bubbles or choose **View → Suggestions**. **⌃⌘↓** and **⌃⌘↑** step through discussions on this branch. Start in the main file and follow source order, or filter by author, file and type. Drag the divider to resize the discussion.
- Type **@username** in a comment or reply, or use the **@** button to choose a project member. Choose **Mentions of me** in the filter menu to find requests. Mentioning someone is visible to the project. It neither sends an email nor grants access.
- **Unread** brings together new proposals, comments, revised wording, replies and decisions on discussions you took part in. The discussion names the reviewer. Line Authors credits the writer of accepted text. Read status stays on this Mac. Close a comment or reply with Escape to keep it private in **Drafts**. Signed-in writers can pick up encrypted drafts after reopening the project. Local folders without an account keep drafts until the project closes.
- A writer can keep revising their own suggestion. If the wording changes while you review it, choose **Review Latest** before deciding. **Accept** writes the change to the approved text in one undoable step. Undo leaves the review in **Closed**. Reopen a resolved comment or a rejected change from there if you need another pass.
- If someone rewrites a commented passage, select its new location in the same file, choose **Reattach…**, check both quotations and choose **Move Comment**. The thread and replies move together. Coset never moves a proposed replacement onto different text.
- The **held** count opens changes left out of the proposed text and PDF. For overlapping suggestions, compare both versions against the same passage. Reject one to review the remaining version. If the source itself changed, check the current passage before making a fresh suggestion.
- **Export PDF** lets you choose **Original** or **Proposed** when changes are pending. It takes a snapshot when you open the save dialog, so edits arriving while you pick a name won’t change that PDF. Both editions omit review marks and comments.
- Changes sync as you type. If two writers accept the same revision offline, it appears once after reconnection. A simultaneous rejection cannot undo an acceptance. Independently accepted alternatives and concurrent direct edits to the same words can still need manual reconciliation.
- Everyone reviewing needs a build with inline tracking. Older clients see approved text. Edits made in external editors follow the ordinary file sync path even when Coset is in Suggesting mode.

## Project History

Upgrading from 0.4? Choose **Coset → Check for Updates** and reopen the same project folder. Writers can update independently. Use 0.5 or later on each Mac that needs live branches or line authors.

Choose **File → Project History** (⇧⌘H) or click the clock beside **Project**. A shared project shows changes in the order the server received them. You can browse downloaded versions offline. A local folder uses its own history.

- **Name Version** marks the selected draft or the current project. **Named** filters the list to those milestones. Everyone in the project can see a shared name after sync. Older clients carry the name, even if they can’t display it.
- **Compare with** lets you compare the selected version with the current project or another version in the list. Choose **Show Older Versions** to load more. Pick a file to see its text, changes or figure preview. Names follow the file through renames.
- To undo part of a save from another editor, select **External save → Before This Save**. Check just the passage you want, preview **Result** and choose **Restore Selection**. Leave later contributions unchecked. You can restore only against the current project.
- **Restore File** replaces one file’s contents, keeping its current path. A deleted file can return if its old path is free. Every restore becomes a new edit. The service checks that the file still matches what you reviewed.
- **Save Folder Copy** creates a private folder of the included sources and assets in **Recovered Files**. **Show in Finder** reveals the copy. This leaves the working folder and all coauthors’ copies unchanged.

### Find who wrote a passage

Choose **View → Show Line Authors** (⌃⌘A) or click the person icon beside the clock above the source. The margin shows who contributed the words still on each line. Click a name or its colored bar to open that edit in File History. You can also press **⌃⌘I** to inspect the line at the caret. A **+1** means another writer contributed too. Choose whose edit to inspect. **All Versions** returns to the newest changes.

The margin follows surviving characters. Adding a line above a paragraph leaves the paragraph’s credit intact. For a deletion, check **File → Show History** to see who removed the text. An external save, paste or restore credits the account making that edit.

Each writer needs an updated app to record their username on new changes. **@username** comes from the writing app and travels inside the encrypted project, including when you work offline. For older edits, a label such as **Session 9ec2ad** groups work from the same editing session. One person can have several sessions. Coset leaves missing identities unknown.

When server receipts are available, **via @username** identifies a separate uploader, for example someone who recovered a backup. Project History timestamps show when the change reached the server. Older servers can lack these receipt details.

### File History on this Mac

- Open a source file and choose **File → Show History** or click the clock above the editor. The list follows the file through renames. A revision records a change to the file. One editor command can produce several revisions. Times indicate when this Mac recorded a change. Older entries can have only a revision number.
- **Group edits** shows related edits together. Click the triangle beside a group to inspect the individual steps, or turn grouping off for the whole list. **No net change** means that the file ended with exactly the same text it started with. The intermediate drafts are still available. That label tells you nothing about which command caused the edits.
- **Previous revision** shows what changed in that revision, or in the selected group. Red lines were removed, green lines were added. **Before** and **After** open the corresponding source at the change. Two adjacent file revisions can have gaps in their numbers when other files also changed.
- **Current file** compares the current text with the selected revision. Red lines would be removed and green lines added if you restored all the changes. A large later edit can appear in many earlier comparisons. **Save Private Copy** puts the selected text in **Settings → Show Recovered Files** outside the project.
- To bring back a missing proof, choose a revision that contains it, switch to **Current file**, check its insertion and leave any unrelated changes unchecked. Choose **Result** to read the file with just the checked changes. **Restore Selection** creates a new edit. Coauthors receive it through ordinary sync. If the file changes during review, choose **Compare Again** and select against the latest text.
- An external save that looks like an older copy overwriting recent incoming work can trigger **Review external save**. Coset keeps both copies on this Mac and puts the current text back on disk. Choose **Compare Changes**, then **Apply Selection** or **Keep Current**. The private copy remains available either way. Reload the file in the other editor before continuing.

Ordinary external edits still sync automatically. **Compare or reload when another editor warns of changes.** Some stale saves look like intentional edits, and 0.4 clients lack this check. File History covers existing, included source files. For a deleted file, try Project History. For a binary conflict, look in Recovered Files. Keep independent backups.

The status bar shows pending uploads while paused or offline. **People** shows the last upload confirmation when available. A receipt means the server accepted the data. A coauthor may still be offline.

## Working with files

- Use a separate folder per writer. Before opening it, put local exclusions in `.cosetignore` using Git-style patterns. The [file policy](engine/src/paths.rs) includes several source formats in addition to TeX, plus images, PDFs and fonts. Dotfiles, `.git` and common build directories are excluded. Excluding a file later cannot remove past versions from the history.
- The import limits are 4 MiB per UTF-8 source and 24 MiB per asset. Avoid another file sync service on the same folder. See **Settings → Show Recovered Files** for local recovery copies.
- Command-click source or PDF to jump between them. The [local compiler](typeset/README.md) prepares the pages before the cursor while you write. It checks previews against regular builds and keeps the last successful PDF visible during errors. Export builds a clean copy. This version supports pdfLaTeX and classic BibTeX. Shell escape is disabled.

### Live branches

Choose **File → Live Branches** or click the branch name beside the project title. **New Branch** starts from the current live files, including uncommitted changes. Everyone in the project can see the new branch. Creating or switching branches moves only your folder. To work together on the same draft, both writers choose the same branch.

- **With local Git**, make an initial commit on your original branch. Switching to `proof` in Coset checks out the corresponding local Git branch, creating it from your current commit if needed. Coset then writes the latest downloaded live version of `proof` over that checkout. Returning to `main` uses your original Git branch, even if it has another name. Newer live work appears as ordinary uncommitted changes. There is no automatic commit, stash, push or merge.
- **Without Git**, choose a live branch in the same menu. Its files appear in the same folder. A coauthor can use Git on their Mac independently.
- **While offline**, you can work on downloaded branches. Pending edits upload to their original branches once reconnected. Cursors, history and line authors follow the selected draft. Switch back to `main` before using an older Coset with this folder. A coauthor running 0.4 in a separate folder can keep editing `main`.
- **Before switching**, finish a merge or other Git operation, commit or unstage staged changes, and review any held saves. Save external buffers first and reload them after switching. Coset checks for stale external text, but an ordinary file does not record where an edit began.
- **Switching in Terminal** pauses Coset until you restore the pinned Git branch. Switching inside Coset coordinates the checkout with live sync. Automatic merging between live branches is outside this preview.

### Suggest a passage from a live branch

On the parent draft, choose **File → Live Branches** and click **Compare…** beside a direct child. The comparison stays on this Mac. Select a passage to read the approved versions, inspect **Common original** or choose **Result** to read the destination file with only that passage changed. **Refresh** checks both drafts again.

Choose **Suggest on main** to bring the passage into the usual review tools. If both drafts changed it, inspect the result first or choose **Keep main**. Discussion and acceptance happen on the parent. The other draft remains independent. **Back to writing** restores your previous tab and reading position. See [the two-writer example and limits](docs/BranchSuggestions.md).

### Git and the working folder

Open **View → Source Control** to review changes, commit selected files, push or fast-forward a clean working tree. When files are staged, the commit uses the staged contents. Commits, Git branch references, credentials and remotes stay on your Mac unless you explicitly use Git to share them. Git needs the system Git tools. Configure remotes and credentials separately.

- **Pull, merge, revert or reset on the tracked Git branch** and the changes to supported working files can sync to every writer on that live branch. Save a named version first. Avoid unresolved conflict markers in a shared folder.
- **Experiment privately** in a separate worktree or clone outside the shared folder. Bring back only the changes you want to share. For a project inside a larger repository, use Git from that repository’s root.

## Build and test

On a Mac with Apple command line tools, Rust 1.89 or newer and Python 3, run

```sh
scripts/build.sh
open .build/Local/Coset.app
```

For a separate universal development build, run `COSET_NIGHTLY_VERSION=0.9.0 COSET_NIGHTLY_BUILD=26 scripts/build.sh --nightly` and open `.build/Nightly/Coset.app`. Nightly has a distinct bundle identifier and no production update feed. It shares the Mac account and real project folders with the release app. Use the example or a test project for experiments.

By default, rebuilding Nightly changes its ad hoc signature and macOS can ask for Keychain access again. For a personal development build, choose the 40-character fingerprint of your **Apple Development** certificate from `security find-identity -v -p codesigning`. Pass it as `COSET_NIGHTLY_SIGN_IDENTITY` to the Nightly build or store just that fingerprint in `.build/Nightly/signing-identity.local` for repeated builds. This is the public certificate fingerprint. Keep the private key in Keychain. The first signed Nightly may need its own approval. Future builds check that macOS recognizes the previous signed Nightly and the new one as the same app. Signing choices for Nightly do not affect release or test builds.

For a public Developer ID build, configure the separate release certificate and follow [the signing and notarization steps](docs/Architecture.md#mac-releases). Only the explicit submission step sends a build to Apple.

The local build uses the host architecture and disables the production update feed. The build downloads the pinned Sparkle framework and checks its SHA-256 digest. Cargo dependencies are locked. The Swift build was tested with Swift 6.3 in Swift 5 language mode.

The [typesetting backend](typeset/README.md) is a standalone Swift package. To measure edit latency on a generated research paper, run `swift run --package-path typeset -c release coset-bench`. Add `--no-read-ahead` for a comparison.

The distributed Mac app includes the [native page worker](typeset/Native/README.md). To include it in a local build, run `typeset/Native/build.sh`, then `COSET_PAGE_ENGINE=1 scripts/build.sh`. MacTeX supplies the format, fonts and packages. For a command-line measurement, run `swift run --package-path typeset -c release coset-bench --pages`. The matching [standalone source package](https://github.com/petitnau/coset/releases/latest/download/CosetTypeset-source.zip) includes the TeX Live source archive for an offline worker build.

Run the full checks with `scripts/check.sh`. They cover the Rust engine, compiler, closed account service, native UI, offline replay, Git and automatic updates. The compiler tests use Swift Testing in Swift 6.

The integration tests use temporary projects and loopback networking. Native PDF checks need MacTeX. Install GnuPG to include the [encrypted server recovery drill](docs/Recovery.md). Set `COSET_TEST_OLD_HELPER` to an absolute path to a 0.4 helper built with `--features loopback-tests` to include mixed-version tests. The updater test uses a disposable app and test signing key. See the [release procedure](docs/Architecture.md#mac-releases) for universal distribution.

## Updates

The Mac release checks for updates on launch and periodically through [the signed Sparkle feed](https://github.com/petitnau/coset/releases/latest/download/appcast.xml). It announces new versions, downloads automatically and installs on quit by default. Change these options in Settings or use **Coset → Check for Updates**.

If Coset says it can’t update from its current location, macOS may be running a temporary read-only copy. Quit with **⌘Q**, move Coset to Applications in Finder if needed, and reopen it there. If a release was just published and Coset still says you’re up to date, wait a minute and check again. The feed can briefly return the previous release.

The [aH mark](brand/Design.md) comes from a left coset in group theory. The curve of the italic *a* forms the crossbar of *H*. See the [third-party notices](docs/ThirdParty.txt) for Rust dependencies. The Mac app includes Sparkle’s license in its resources.
