# Projects in Coset 1.0

Start in **Projects**. **All Projects** includes local papers and your shared papers. Use the menu beside a paper to mark a favorite, rename it, archive it or show its folder. Archiving changes your own list. It leaves access, file contents and sync alone.

## Bring a paper into Coset

- **New Project** creates an ordinary folder with a small `main.tex`. Choose where it lives.
- **Open Project** uses an existing project folder in place. Put local exclusions in `.cosetignore` before first opening a folder. A ZIP from Overleaf goes through **Import Project from ZIP** instead.
- **Open Example Paper** uses a private, editable example. Open it again to return to your changes. To keep the example intact, work in a duplicate.
- Opening a file inside a known folder returns to the corresponding editor and branch. For unfamiliar folders, Coset looks for a relative `% !TeX root = ../main.tex` or a nearby main document. If an unusual layout opens in the wrong place, close it and open the containing paper folder directly. Choose the root file in **Project Settings**.
- A moved project can be located again on the same volume. Select the original folder. A different folder bearing the same name must never inherit an old project’s access. To move across volumes, keep the old copy until the new one has been checked and backed up. Shared projects can download to a fresh empty folder.

On macOS 14 or newer, install [MacTeX](https://tug.org/mactex/) to use the PDF preview, pdfLaTeX, classic BibTeX and source navigation. For TeX Live setup see [Ubuntu](../linux/README.md) or [Windows](../windows/README.md). Use **Check Again** in the PDF pane after installing. The preview runs in a temporary working directory without shell escape. Projects requiring another engine or arbitrary custom scripts may need an outside build. The main file and automatic BibTeX setting follow the live branch. Fonts, Vim, spelling, scrolling and preview zoom are personal settings.

## Files and archives

| Operation | Contents |
| --- | --- |
| Open folder | Supported sources, figures and fonts in place, subject to the local ignore rules |
| Import ZIP | Regular files in a new folder. One enclosing folder is unwrapped for third-party ZIPs. Coset ZIPs retain the full directory structure. Finder metadata is skipped |
| Export Paper | A plain ZIP of the active branch or selected version, including every included source and figure |
| Duplicate Project | A separate folder with the same snapshot and fresh local history, without the Git repository |
| Export PDF | A fresh PDF of the chosen edition, with no discussion markup |
| Share Project | Coset files, branches, earlier versions, deleted files, published discussions and Git history for the live branches |

Use **File → Export Paper** to send source to a publisher. No compilation or dependency analysis takes place. Coset preserves comments in source, unused project files and relative paths. Accepted text goes into the ZIP. A note in the save dialog counts open suggestions. Discussion threads, unsent drafts, recovery files, Git metadata and pending outside saves stay out. A ZIP is unencrypted and may contain private comments and data. Inspect the files before distributing them.

For the current branch the save dialog offers additional local files such as scripts. Check the selection if you need local build inputs. The root `.latexmkrc` can be included explicitly. Historical exports use only the files stored in that version. Your working folder stays in place. Keep independent backups of the folder and any local Git repository, including untracked files.

- Import accepts a single ordinary ZIP up to 1 GiB, with up to 10,000 entries and at most 1 GiB expanded. ZIP64, encryption, links, special files, conflicting names and unsafe paths are rejected. The archive must contain a `.tex` or `.ltx` file. Import extracts into a temporary sibling folder and installs it only when complete. An existing destination is never merged or replaced.
- The [shared file policy](../engine/src/paths.rs) covers UTF-8 text up to 4 MiB per file and assets up to 24 MiB. A live paper may contain up to 10,000 files. An imported file may remain local if the live editor cannot use it. Dotfiles, build directories, linked files and local exclusions are outside the shared file set. Git ignores and Coset ignores are separate.
- Generated files can be private too. Use Git-style patterns in `.cosetignore` before adding the files to Coset. Ignoring something later leaves any previous versions in history. If the history contains confidential material, duplicate and inspect the new folder before sharing it.

## Collaboration

Local editing works without an account. [Sign in](PasswordAccounts.md) when you want to share a paper. Open **Project → People and Sync** (⇧⌘S) on Mac or **Project → Share Project** on Ubuntu and Windows.

1. Choose a project name. **Share Project** includes [Git history](Git.md#share-an-existing-paper) for each live branch, including deleted files. For a fresh start, **File → Duplicate Project** makes a separate local copy.
2. Choose **Share Project** and keep the editor open for the first upload. If the connection drops, reopen the same project and allow sync to resume.
3. Invite coauthors by username and choose each person’s role. After accepting, they choose their own folders.

| Access | What a person can do |
| --- | --- |
| Reviewer | Read files and history, switch drafts, suggest edits and comment |
| Editor | Also edit files, review suggestions, create and merge branches and change the main document |
| Owner | Also invite and remove people, rename the shared project, transfer ownership or delete the shared copy when alone |

Update all writers before a reviewer joins. Older clients won’t understand reviewer records, even after the reviewer leaves. Only invite trusted coauthors. They have access to past versions, can save private copies and may keep previously downloaded content after leaving.

- **Pause Sync** stops the connection on this computer while you keep writing. Resume when ready. Closing the last connected editor stops automatic folder sync. Reopen to send queued edits and receive new work.
- **Disconnect Project** ends your membership on all devices. Local files, Git and downloaded history stay. Unsent changes stay private. A new invitation is needed to join again.
- **Transfer and Stay** makes you an editor after the successor accepts. **Transfer and Disconnect** leaves you a local copy. Only a joined editor can become the owner. You remain owner until they accept. Cancel a request in People.
- **Delete Shared Copy** is available only to the last member and requires confirmation. It removes the project from the active service and cancels invitations. Existing local copies and operator backups may still contain earlier material. Use Finder to delete local files yourself.
- **Remove from Projects** removes a local item from the list. Reopening its folder restores access to the local journal on this computer. Removing an entry is separate from erasing private application data.

For a file saved in another editor, use **Apply Changes** to take the whole save or **Ignore Changes** to put the live file back in your folder. **Choose Changes…** lets you apply or suggest selected passages. Reviewers can suggest the entire save. Coset keeps a private copy in Recovered Files. If a passage changes while you decide, Coset checks it again.

## Get help

For a [password account](PasswordAccounts.md), use **Account → Devices** to sign out a lost computer. Save the latest recovery code separately. Earlier accounts use a [recovery file](AccountRecovery.md) or [device kit](Devices.md). Account recovery cannot restore local-only work. Keep an independent backup of your folders, Git data and private notes.

**Help → Report a Problem** builds a local summary from the app build, operating system version, processor architecture, tool availability and coarse editor and sync states. Read it before saving or copying it. Opening GitHub Issues sends no attachment. Public reports should omit project files, personal details, credentials, logs and recovery material.
