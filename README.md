<img src="brand/Icon-128.png" width="82" height="82" alt="The letters a and H sharing a stroke">

# Coset

Write a paper with coauthors on macOS, Ubuntu and Windows. The project lives in an ordinary folder on each computer. Edit offline, see a live PDF and follow a collaborator’s cursor. A single Coset service manages accounts, projects, invitations and sync.

[Try 1.0 RC3 on macOS, Ubuntu or Windows](https://github.com/petitnau/coset/releases/tag/v1.0.0-rc3) · [Download 0.9 for Mac](https://github.com/petitnau/coset/releases/latest/download/Coset-macOS.zip) · [Build from source](#build-and-test) · [How sync works](docs/Architecture.md)

## Coset 1.0 RC3

`main` tracks 1.0 development. The [release candidate](docs/Release.md) is available for macOS 14 or later, [Ubuntu 26.04 on Intel and AMD PCs](linux/README.md) and [Windows 11 x64](windows/README.md). Use a copy of your paper and keep an independent backup. The [regular Mac update channel](https://github.com/petitnau/coset/releases/latest) remains on 0.9.0.

On Mac, quit Coset and drag the unzipped app into **Applications** before opening it. The universal build runs on Apple silicon and Intel. It is ad hoc signed and lacks Apple notarization, so macOS may block the download. See [the installation notes for all three platforms](docs/Release.md#try-this-candidate) before upgrading.

![The source and PDF of the example chapter in Nightly](site/writing.png)

## Start a paper

Coset opens to **Projects**. Local work needs no account. Install [MacTeX](https://tug.org/mactex/) for pdfLaTeX, BibTeX and SyncTeX. If you install it while writing, use **Check Again** in the PDF pane.

- **New Project** lets you start with Cosets or a blank article in a folder with `main.tex`. **Open Project** uses an existing folder in place. Put each paper in its own folder. Open a chapter from Finder to focus the right file in a known project.
- **Import Project from ZIP** extracts an Overleaf or Finder download to a new folder. It leaves the original intact. Archives must contain a TeX source. See [import and export limits](docs/Projects.md).
- **Open Example Paper** gives you a local chapter with equations, a figure, sections and citations. **Project → Project Settings** selects the main file and automatic BibTeX for this branch.
- Search by title, folder or @owner. Use a project’s menu to add a favorite. A downloaded shared paper appears in both **Shared** and **On This Mac**. **All Projects** lists it once.
- **Rename** changes the project’s displayed name. **Archive** puts it aside in your own list. If the folder moves, use **Locate** to keep its history. **Remove from Projects** forgets a local entry. To delete the files themselves use Finder.

## Write with a coauthor

1. Open **Project → People and Sync** (⇧⌘S). Activate with a single-use key from the server operator and choose a username, or restore your account. Save and verify your recovery file. Each coauthor needs their own account.
2. **Share Project** publishes the paper, its branches, history, deleted files and published discussions. Review those before sharing. For a fresh history, choose **File → Duplicate Project** and share the copy. Private drafts, recovery files and Git metadata stay local.
3. Invite someone in **People** by username. For an independent check, ask them to choose **Account → Copy Public ID** and send it directly. Paste the complete ID in place of their username. Coset checks it before encrypting that invitation. Editors can change the paper and decide on suggestions. Reviewers can propose edits, comment and read history. Ask everyone on that paper to update before inviting a reviewer. Recipients choose **Invitations → Accept** and select their own empty working folder.
4. Click a coauthor’s initial to jump to their cursor. Pause and resume sync in People. Sync runs while the project is open. Pending changes stay on your Mac across a close and resume on reopening unless paused.
5. Disconnect to leave the shared paper and keep your downloaded copy. An owner with other members can transfer ownership to a joined editor and wait for acceptance. The last member can explicitly delete the shared copy. Removing someone stops server access and leaves prior downloads on their devices.

An updated server is required for sharing an existing folder, reviewer invitations, ownership changes and shared archive and rename. **File → New Shared Project** and ordinary editor invitations remain available on the 0.9 service. To use the public 0.9 app, follow its [matching guide](https://github.com/petitnau/coset/blob/v0.9.0/README.md).

## Export or duplicate

**File → Export Paper** makes a source ZIP. It keeps all project files, even unused figures. Select additional local files such as scripts in the save dialog. Open suggestions are counted and left out. Choose **Export PDF** separately for a typeset copy. Use **Project → Project History** for an earlier source archive.

### Upgrading a shared project from 0.2.0

Choose **Coset → Check for Updates**. If a paper with **Needs attention** blocks the restart, close its window and run the update from Projects. Reopen the same working folder after updating. Coset replays queued edits and catches up with the other writers. Allow it to reach **Up to date**. Reload stale buffers in other editors before saving again.

### Upgrading from 0.1.0

Only the central service can connect collaborators. The previous invitation links and nearby sessions no longer work. Your working files remain on disk. Each macOS login keeps one Coset account in its login Keychain. See [the server operator guide](docs/Architecture.md#server-operations) for issuing registration keys.

## Account recovery

Save and verify a recovery file before changing computers. Keep the file outside project folders and its code separately. A recovery file lets you reopen shared papers and history. Back up unsent and private work separately. See [account recovery](docs/AccountRecovery.md).

**Coset 1.0** adds optional [device access](docs/Devices.md). With an updated server, **Account → Devices** lets you enroll computers and remove a missing one using your verified recovery file and code. You can also replace a lost computer during restore. Installing an app or server update alone leaves existing accounts unchanged.

## Editor and preview

Open **Discussions** (⇧⌘D) to search by passage, file, author or reply. Try a file name and a few words from a reply in the same search. Use the highlighter to show or hide suggested edits in the source and preview. Add a comment with ⌥⌘K. Return sends it and Shift–Return adds a line.

Press **⌘F** in the source or PDF to search that pane. **Edit → Find in PDF** opens the same search from the source. Return and Shift–Return move between PDF matches. Escape returns focus to the PDF. Use **⇧⌘[** and **⇧⌘]** to switch tabs.

Use **Edit → Replace in File** (⌥⌘F) or **Replace in Project** (⌥⇧⌘F) to preview and select matches. **Rename Label** updates a unique literal label and its references together. A coauthor’s intervening edit invalidates the preview. Switch to Suggesting to propose the replacements. Enable **Check Spelling While Typing** to check prose with macOS while skipping ordinary math, commands, verbatim passages and reference keys.

Hover over a `\begin{proof}` or `\end{proof}` command to highlight its partner. Moving the caret onto the command works too. **Go → Jump to Matching Delimiter** (⌃⇧M) moves between the two commands even with Vim mode off.

Choose **Edit → Vim Mode** for modal editing. Press **i** to insert and **Escape** to return to Normal mode. Use `%` to jump between matching commands, `ma` to mark a position and `ysiw)` to surround a word. Record a macro with `qa`, stop with `q` in Normal mode and replay with `@a`. Add personal configuration files in **Settings → Configure Vim**. See [Vim mode](docs/Vim.md) for more commands and an example vimrc.

**Example Paper** opens a short chapter on cosets and index. In the live preview, Coset keeps the current page visible while rendering its replacement and batches rapid changes from coauthors. Vim’s change operator keeps the last PDF visible while it waits for replacement text. The source still syncs immediately.

With **Live** on, let the first build finish, then type in a paragraph you can see in the preview. Coset prepares common font styles in the background to reduce delays the first time you use bold, italic or monospaced text. Coset can resume TeX near the cursor and redraw the visible pages while the complete document finishes in the background. **Page** in the status bar shows the time from the page request through drawing. Changing the preamble, moving to another file or using a different TeX distribution can require a regular build. Search and SyncTeX use the complete document. Export starts a fresh build with MacTeX.

### Reading source and PDF together

**⌘-click** a source line or press **⇧⌘J** at the caret. The matching line in the PDF appears at the same visible height when there is room. **⌘-click** or double-click the PDF to go back to source, including across files. From **PDF Only**, this opens the split view and places the matching source line at the height you clicked.

- Choose **Go → Go to Page** (⇧⌘P) or click the page number above the PDF.
- Click the chain above the PDF or choose **View → Link Scrolling** (⌃⌘L). The pane you scroll leads. Matching starts at the middle. ⌘-click in either pane to choose a new height. Scroll several pages and the panes will still match at that height. Following stays within the open source file.
- Turn the chain off to keep a PDF passage in view while writing elsewhere. ⌘-click still works for a single jump. Turn the chain back on to return to the visible caret or the current passage if the caret is offscreen. Each paper remembers whether you enabled linking on this Mac.
- On a reference, **Show Definition in PDF** (⌃⌥⌘J) temporarily turns the chain off to keep the statement beside your writing. **Go to Definition** (⌃⌘J) visits the source definition.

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

**Environments and display math.** Complete `\begin{proof` or press Return just after typing `\begin{proof}`. Coset inserts the matching `\end{proof}` and leaves any following text beside it on the same line. Type `\[` and press Return to get an indented line and a matching `\]`. Shift–Return starts a plain line.

**Lists.** Complete `\begin{itemize` with Return. Type the first item, then press Return for another. Return on an empty final item moves past the existing `\end` if there is an item above it. This also works with `enumerate` and `description`. In a description, type the term in the brackets and press Return or Tab to write the body. **Settings → Editor** lets you turn list continuation off.

**Project files and labels.** Try `\input{cou` or `\includegraphics[width=.4\linewidth]{cos` in the example. Coset offers matching files from this project, preserving the options. After a section heading, theorem or figure caption, `\label{` offers a new key. The suggestion avoids existing keys in both approved and proposed text.

**Browse references.** Choose **Project → Browse References** and search by title, author or key. Look for theorem and figure numbers after a successful build. Press **⌃⌘R** on a reference, label, citation or BibTeX key to see its definition and uses. Select a location to visit it and press **⌘[** to return. **Issues** links duplicate and missing literal keys to their source. In References, filter by **No Direct Uses** to find entries you might no longer need. The filter respects `\nocite{*}` in the paper. Typeset to check computed keys and package-specific commands. Coset warns before accepting a reference that depends on a definition in a separate suggestion.

Editing the opening name of a matched environment updates its closing name in the same file. The body and optional title stay in place. In Suggesting, review both name changes together. You can disable linked names and automatic command suggestions independently under **Settings → Editor**.

Coset reads commands and environments from the current paper, local style files and the packages it finds in MacTeX. For example, `\topr` suggests `\toprule` with `booktabs` loaded. A successful typeset helps identify dependencies loaded by package options. Commands generated at runtime and complex package conditions can lead to missing or extra suggestions.

## Suggesting mode

Choose **Suggesting** from the pencil in the toolbar or press **⇧⌘K**. Write directly in the editor. Insertions, deletions, paste, Vim commands and macros are now suggestions. Keep typing in a replacement to revise the same suggestion. Your choice follows you across tabs and is remembered for this folder on this Mac. Switch back to **Editing** to make direct changes.

Open **Discussions** (⌥⌘6) and use **Show Suggestions in Document** in the filter menu to show or hide suggested edits in the source and live PDF. When suggestions are hidden, the source shows approved text and is read-only while Suggesting. Comments stay available in either view.

- Crossed-out text appears beside the replacement or above the affected paragraph. It stays out of the text you copy, search or typeset. An unapplied suggestion stays out of the local source files and Git.
- Click another writer’s change to review it. **Option-click** works on your own changes too. Right-click for **Accept Suggestion**, **Reject Suggestion** or **View Discussion**. For a comment, select a passage and press **⌥⌘K**. On a suggestion this opens the existing discussion.
- Use **Return** or **⌘Return** to post a comment or reply. **Shift–Return** inserts a line. **Escape** closes just that discussion and keeps the draft. **Discard** removes it.
- Click the bubbles beside line numbers to open multiple discussions in the source. **Resolve**, **Accept** and **Reject** close only the thread you acted on and leave you at the passage. **Review → Collapse All Discussions** folds them together.
- **Review → Show Discussions** opens **Open**, **Closed** and **Drafts** in the sidebar. Filter by author, file and type. Use **⌃⌘↓** and **⌃⌘↑** to step through threads in source order.
- Type **@username** in a comment or reply, or use the **@** button to choose a project member. Choose **Mentions of me** in the filter menu to find requests. Mentioning someone is visible to the project. It neither sends an email nor grants access.
- **Unread** brings together new proposals, comments, revised wording, replies and decisions on discussions you took part in. The discussion names the reviewer. Line Authors credits the writer of accepted text. Read status stays on this Mac. Signed-in writers can pick up encrypted drafts on the same Mac after reopening the project. Local folders without an account keep drafts until the project closes.
- A writer can keep revising their own suggestion. If the wording changes while you review it, choose **Review Latest** before deciding. **Accept** writes the change to the approved text in one undoable step. Undo leaves the review in **Closed**. Reopen a resolved comment or a rejected change from there if you need another pass.
- If someone rewrites a commented passage, select its new location in the same file, choose **Reattach…**, check both quotations and choose **Move Comment**. The thread and replies move together. Coset never moves a proposed replacement onto different text.
- The warning triangle beside Find opens changes left out of the proposed text and PDF. For overlapping suggestions, compare both versions against the same passage. After you reject one, you can open the remaining suggestion directly in the source. If the source itself changed, check the current passage before making a fresh suggestion.
- **Export PDF** lets you choose **Original** or **Proposed** when changes are pending. It takes a snapshot when you open the save dialog, so edits arriving while you pick a name won’t change that PDF. Both editions omit review marks and comments.
- Changes sync as you type. If two writers accept the same revision offline, it appears once after reconnection. A simultaneous rejection cannot undo an acceptance. Independently accepted alternatives and concurrent direct edits to the same words can still need manual reconciliation.
- Everyone reviewing needs a build with inline tracking. Older clients see approved text. To suggest edits from an outside save, use **Choose Changes…** and **Suggest Selection**. Reviewers can use **Suggest Changes** for the entire save.

## Project History

**Project → Since Last Review** compares the net changes across the current branch. Start from an earlier version, or choose **Start Here** to set a baseline on this Mac. Look through changed files and figures, pending suggestions and unread discussions. **Mark Reviewed** advances only to the snapshot in the window. An edit that arrives while you read will appear next time. Your review point stays private to this Mac, project, branch and account. Marking a review leaves suggestions and discussions untouched.

Upgrading from 0.4? Choose **Coset → Check for Updates** and reopen the same project folder. Writers can update independently. Use 0.5 or later on each Mac that needs live branches or line authors.

Choose **Project → Project History** (⇧⌘H). A shared project shows changes in the order the server received them. You can browse downloaded versions offline. A local folder uses its own history.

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

### External changes

Once a folder is open, a save from another editor, an AI tool or an outside Git command waits for your decision. The file stays on disk while the source and PDF follow the live paper. Other files keep syncing. Opening a local folder for the first time, using **Add Files** and confirming **Pull and Sync** explicitly import the selected work.

The comparison opens when you return to the paper and pause typing. Saves that arrive together appear in one list. **Review Later** leaves both versions untouched. Click **Review** above the paper or **External changes** in the status bar to come back. A newer outside save can open the comparison again.

1. **Apply Changes** takes all the edits shown for this file. **Ignore Changes** keeps the live text and restores it in your folder. Reviewers can use **Suggest Changes** to propose the whole save.
2. To take only part of a save, use **Choose Changes…**. Check the passages you want and preview **Result**. **Apply Selection** or **Suggest Selection** finishes the review for this file. Unchecked edits stay in the private recovery copy. **Back** returns to the whole save.
3. If the outside file changes again, compare the latest save. If a coauthor changes a passage you’re applying, Coset asks you to compare again. Later edits elsewhere stay in place. Added, deleted and binary files have separate file actions. Reload the file in the other app after deciding.

The full outside copy is kept in Recovered Files after a decision. Older clients can still import outside edits automatically on their own machines. Keep independent backups.

The status bar shows pending uploads while paused or offline. **People** shows the last upload confirmation when available. A receipt means the server accepted the data. A coauthor may still be offline.

## Working with files

- Use a separate folder per writer. Before opening it, put local exclusions in `.cosetignore` using Git-style patterns. The [file policy](engine/src/paths.rs) includes several source formats in addition to TeX, plus images, PDFs and fonts. Dotfiles, `.git` and common build directories are excluded. Excluding a file later cannot remove past versions from the history.
- The import limits are 4 MiB per UTF-8 source and 24 MiB per asset. Avoid another file sync service on the same folder. See **Project → Show Recovered Files** for local recovery copies.
- Command-click source or PDF to jump between them. The [local compiler](https://github.com/petitnau/coset-typeset) prepares the pages before the cursor while you write. It checks previews against regular builds and keeps the last successful PDF visible during errors. Export builds a clean copy. This version supports pdfLaTeX and classic BibTeX. Shell escape is disabled.

### Live branches

Click the current branch beside the title or choose **Project → Live Branches**. The menu shows where coauthors are writing. The Git sidebar lists live branches and their local Git names when different. **New Branch** starts from the current live files, including uncommitted changes. Everyone in the project can see it. Switching moves only your folder.

- **With local Git**, make an initial commit on your original branch. Switching to `proof` in Coset checks out the corresponding local Git branch, creating it from your current commit if needed. Coset then writes the latest downloaded live version of `proof` over that checkout. Returning to `main` uses your original Git branch, even if it has another name. Newer live work appears as ordinary uncommitted changes. There is no automatic commit, stash, push or merge.
- **Without Git**, choose a live branch in the same menu. Its files appear in the same folder. A coauthor can use Git on their Mac independently.
- **While offline**, you can work on downloaded branches. Pending edits upload to their original branches once reconnected. Cursors, history and line authors follow the selected draft. Switch back to `main` before using an older Coset with this folder. A coauthor running 0.4 in a separate folder can keep editing `main`.
- **Before switching**, finish a merge or other Git operation, commit or unstage staged changes, and review external saves. Save external buffers first and reload them after switching.
- **Switching in Terminal** pauses Coset until you restore the pinned Git branch. Switching inside Coset coordinates the checkout with live sync. Merging is a separate review step.

### Merge a paper

On `proof`, open the branch menu and choose **Merge into main…**. To bring changes the other way, choose **Update from main…**. The arrow points to the branch that will change. Everyone stays on their current branch.

Review **Changes**, resolve conflicting passages or files, and check **Result** or **PDF**. The review stays on your Mac. A merge includes uncommitted paper edits. Comments and pending suggestions stay on their branches. If someone edits during review, refresh before merging. Shared projects must finish syncing to apply a merge. Open **Project History** and select **Before This Merge** to inspect or recover an earlier version.

The local Git option starts off. Enable it to review the two local commits on the **Git** tab and fast-forward or create a two-parent merge. Confirm any wording you want to reuse in Git. Other live edits stay outside the commit. Neither the source ref nor a coauthor’s checkout moves. You can finish Git later by reopening the same merge. No remote is contacted.

Git’s command-line tools are used to compare overlapping source edits even in a folder without a repository. See [merge behavior and limits](docs/Architecture.md#live-merges). For the older 0.9 release, see [branch suggestions](docs/BranchSuggestions.md).

### Git and the working folder

Open **Project → Local Git** (⌃⌘G). Use the system Git tools with an existing checkout, or initialize a repository on the main draft.

- Use **+** and **−** to stage and unstage individual files, or **Stage All** and **Unstage All** for a whole list. Click any file to inspect its diff. A file can appear in both lists. **Commit…** (⌘↩ in the review) records exactly what is staged. Newer edits remain in **Changes**.
- Choose **Add Remote…** for an HTTPS address, SSH address or local repository path. Use the remote menu to change the destination or add another. Configure authentication through Git or SSH on this Mac. **Push…** asks for a destination branch and sends committed history. It can set the branch as your upstream. A push can publish the full Git history, including files outside Coset’s sync rules.
- **Fetch** updates remote-tracking branches without changing the index or paper. Click the incoming count to review what you fetched. **Pull…** fetches a branch and shows incoming commits and a combined diff. Confirm to fast-forward a clean, caught-up checkout. The folder service checks the local branch, both reviewed commits and the live version again. If histories have diverged, resolve them separately in Git. Coset never automatically stashes, rebases or force-pushes.

- **Outside Git changes** on the active branch appear in External Changes. Inspect the result before applying or proposing it. Git commands still affect the actual checkout and can overwrite an uncommitted file. Keep a backup before using destructive commands.
- **Experiment privately** in a separate worktree or clone outside the shared folder. Bring back only the changes you want to share. For a project inside a larger repository, use Git from that repository’s root.

## Build and test

All three desktops use [CosetTypeset](https://github.com/petitnau/coset-typeset). Git records the exact compiler revision in the `typeset/` submodule. Clone both together with

```sh
git clone --recurse-submodules https://github.com/petitnau/coset.git
cd coset
```

In an existing clone, save any compiler edits before pulling. When upgrading from 0.9, run `python3 -B scripts/typeset.py` once. It sets aside old build caches under `.build/` and initializes the submodule. For subsequent compiler updates, run `git submodule update --init --checkout -- typeset`.

For a build without a Git checkout, use the [complete RC3 source ZIP](https://github.com/petitnau/coset/releases/download/v1.0.0-rc3/Coset-1.0.0-rc3-Source.zip). GitHub’s automatic **Download ZIP** omits submodule files.

See the [Ubuntu](linux/README.md#build-from-source) and [Windows](windows/README.md#build-the-desktop-from-macos) guides for their toolchains. On a Mac with Apple command line tools, Rust 1.89 or newer and Python 3, run

```sh
scripts/build.sh
open .build/Local/Coset.app
```

For a separate universal development build, run `COSET_NIGHTLY_VERSION=1.0.0 COSET_NIGHTLY_BUILD=35 scripts/build.sh --nightly` and open `.build/Nightly/Coset.app`. Nightly has a distinct bundle identifier and no production update feed. It shares the Mac account and real project folders with the release app. Use the example or a test project for experiments.

By default, rebuilding Nightly changes its ad hoc signature and macOS can ask for Keychain access again. For a personal development build, choose the 40-character fingerprint of your **Apple Development** certificate from `security find-identity -v -p codesigning`. Pass it as `COSET_NIGHTLY_SIGN_IDENTITY` to the Nightly build or store just that fingerprint in `.build/Nightly/signing-identity.local` for repeated builds. This is the public certificate fingerprint. Keep the private key in Keychain. The first signed Nightly may need its own approval. Future builds check that macOS recognizes the previous signed Nightly and the new one as the same app. Signing choices for Nightly do not affect release or test builds.

For a public Developer ID build, configure the separate release certificate and follow [the signing and notarization steps](docs/Architecture.md#mac-releases). Only the explicit submission step sends a build to Apple.

The local build uses the host architecture and disables the production update feed. The build downloads the pinned Sparkle framework and checks its SHA-256 digest. Cargo dependencies are locked. The Swift build was tested with Swift 6.3 in Swift 5 language mode.

Run `typeset/test.sh` to test [CosetTypeset](https://github.com/petitnau/coset-typeset) independently on macOS or Linux. On Mac, to measure edit latency on a generated research paper, run `swift run --package-path typeset -c release coset-bench`. Add `--no-read-ahead` for a comparison.

The distributed Mac app includes the [native page worker](https://github.com/petitnau/coset-typeset/blob/1.0.0-rc3/Native/README.md). To include it in a local build, run `typeset/Native/build.sh`, then `COSET_PAGE_ENGINE=1 scripts/build.sh`. MacTeX supplies the format, fonts and packages. For a command-line measurement, run `swift run --package-path typeset -c release coset-bench --pages`. The [RC3 worker source package](https://github.com/petitnau/coset/releases/download/v1.0.0-rc3/CosetTypeset-source.zip) includes the TeX Live source archive for an offline worker build.

To archive a clean checkout with the pinned compiler sources, run `python3 -B scripts/source.py artifacts/Coset-Source.zip`. See [how to update the compiler](docs/Architecture.md#tex-package).

Run the full checks with `scripts/check.sh`. They cover the Rust engine, compiler, closed account service, native UI, offline replay, Git and automatic updates. The compiler tests use Swift Testing in Swift 6.

The integration tests use temporary projects and loopback networking. Native PDF checks need MacTeX. Install GnuPG to include the [encrypted server recovery drill](docs/Recovery.md). Set `COSET_TEST_OLD_HELPER` to an absolute path to a 0.4 helper built with `--features loopback-tests` to include mixed-version tests. The updater test uses a disposable app and test signing key. See the [release procedure](docs/Architecture.md#mac-releases) for universal distribution.

After the full checks, run `python3 -B tests/compatibility.py` to [test a coauthor on 0.9](tests/compatibility.py). The test builds the local `v0.9.0` tag offline, runs both relay versions on loopback and checks branch presence, review of outside files, edits arriving mid-review and an in-place upgrade. It also checks that a coauthor on 0.9 can keep working when a different account replaces a computer.

## Help and updates

Use **Help → Report a Problem** to review, copy or save a short list of technical details. No report is uploaded automatically. GitHub Issues are public. Keep personal information, manuscript excerpts, logs, project paths and secrets private.

The Mac release checks for updates on launch and periodically through [the signed Sparkle feed](https://github.com/petitnau/coset/releases/latest/download/appcast.xml). It announces new versions, downloads automatically and installs on quit by default. Change these options in Settings or use **Coset → Check for Updates**.

If Coset says it can’t update from its current location, macOS may be running a temporary read-only copy. Quit with **⌘Q**, move Coset to Applications in Finder if needed, and reopen it there. If a release was just published and Coset still says you’re up to date, wait a minute and check again. The feed can briefly return the previous release.

The [aH mark](brand/Design.md) comes from a left coset in group theory. The curve of the italic *a* forms the crossbar of *H*. See the [third-party notices](docs/ThirdParty.txt) for Rust dependencies. The Mac app includes Sparkle’s license in its resources.
