# Git and live branches

Coset syncs the live paper as you write. Git records snapshots at the points you choose. Suppose you stage a proof, then a coauthor adds a sentence before you commit. The commit contains the proof you staged. Both of you keep the new sentence in the live draft and see it under **Changes**.

| Action | Who receives it |
| --- | --- |
| Edit the paper | Everyone on that live branch, as they sync |
| Stage or unstage | Only your local Git index changes |
| Commit and Share | Everyone with access to this project, through Coset |
| Push | The external Git remote you choose |
| Fetch | Your local remote-tracking branches |
| Confirm Pull | Your clean checkout advances. The paper syncs, along with the new commits if history is shared |

## Share an existing paper

1. Open the **repository root** as the project. Set the main file in **Project Settings**. If it is a new repository, make an initial commit on the original draft.
2. Choose **Project → People and Sync** on Mac or **Project → Share Project** on Ubuntu and Windows. Everyone who joins can read the Git history linked to the live drafts, including deleted files. To start fresh, duplicate the paper and share the copy.
3. Choose **Share Project** once. If a branch changes before sharing, review the changes in Git and confirm again. Invite your coauthors by username. Each picks a separate empty folder.
4. With Git installed, an empty folder receives the shared branches automatically. With a repository already in that folder, choose **Get Shared History…**. Each author selects a live branch independently.

The initial transfer includes the Git tip of each live branch and its ancestors. Other local branch tips, stashes, settings, staging and remotes stay private. A commit reachable through a merge is part of the history. Files previously committed to Git remain in that history even if they are now ignored or excluded from live sync.

If there are no commits, the live paper can still be shared. A repository enclosing the project folder stays private. Git sharing needs a complete checkout at the project root. Each transfer, including branch information, must fit in 24 MiB compressed.

**Already shared a paper?** An update never publishes an existing repository by itself. Use **Git → Share Git History…** to add it. Use this same command if you initialize Git later.

## Commit together

1. Stage what you want to record and choose **Commit and Share**. If your coauthor rewrites that paragraph while you type the message, their newer text stays in the paper. You both see the same commit, with the newer text in **Changes**. An offline commit waits for the server to accept it before the branch advances.
2. If someone commits first, Coset recognizes changes already included in that commit. Your independent edits stay staged. Check them and choose **Commit and Share** again. Coset can restore the message when the exact staged changes still match.
3. If both commits changed the same file differently, open **Review Incoming…**. Compare **Incoming**, **Your Staging** and **Staged After Update**. Separate edits to a source file can stay staged on the new base. For conflicting edits, **Save Branch and Continue** keeps your original staging on the named local Git branch and takes the shared version for those files. Cancel to leave Git as it is. The live paper stays editable.
4. A terminal commit stays local until you choose **Share Local Commits…** or explicitly include it in shared history. If histories diverge, compare the tips. **Save Branch and Continue** keeps the old commits and any staging on a local branch named `coset-saved-…` and moves the linked branch to the shared commit. Inspect the saved branch with `git log` or `git show` using the name in the review. Use a separate worktree for further experiments.

Coset encrypts the history alongside the live paper. An approved pull or Git merge shares the resulting commits when history is enabled. Older clients keep syncing text and need an update to see shared commits.

## Live branches

Click the current branch beside the title or choose **Project → Live Branches**. The menu shows where coauthors are writing. The Git sidebar lists live branches and their local Git names when different. **New Branch** starts from the current live files, including uncommitted changes. Everyone in the project can see it. Switching moves only your folder.

- **With local Git**, make an initial commit on your original branch. Switching to `proof` in Coset checks out the corresponding local Git branch, creating it from your current commit if needed. Coset then writes the latest downloaded live version of `proof` over that checkout. Returning to `main` uses your original Git branch, even if it has another name. Newer live work appears as ordinary uncommitted changes. There is no automatic commit, stash, push or merge.
- **Without Git**, choose a live branch in the same menu. Its files appear in the same folder. A coauthor can use Git independently.
- **While offline**, you can work on downloaded branches. Pending edits upload to their original branches once reconnected. Cursors, history and line authors follow the selected draft.
- **Before switching**, finish a merge or other Git operation, commit or unstage staged changes, and review external saves. Save external buffers first and reload them after switching.
- **Switching in another app** pauses Coset until you restore the pinned Git branch. Switching inside Coset coordinates the checkout with live sync. Merging is a separate review step.

## Merge a paper

On `proof`, open the branch menu and choose **Merge into main…**. To bring changes the other way, choose **Update from main…**. The arrow points to the branch that will change. Everyone stays on their current branch.

Review **Changes**, resolve conflicting passages or files, and check **Result** or **PDF**. The review stays on your computer. A merge includes uncommitted paper edits. Comments and pending suggestions stay on their branches. If someone edits during review, refresh before merging. Shared projects must finish syncing to apply a merge. Open **Project History** and select **Before This Merge** to inspect or recover an earlier version.

The Git option starts off. Enable it to review the two commits on the **Git** tab and fast-forward or create a two-parent merge. Confirm any wording you want to reuse in Git. Other live edits stay outside the commit. If you share Git history, the destination branch advances for coauthors too. Everyone stays on their chosen branch. You can finish Git later by reopening the same merge. Pushing to an external Git server is a separate action.

Git’s command-line tools are used to compare overlapping source edits even in a folder without a repository. See [merge behavior and limits](Architecture.md#live-merges).

## Git and the working folder

Open **Project → Git** (⌃⌘G). Use the system Git tools with an existing checkout, or initialize a repository on the main draft.

- Use **+** and **−** to stage and unstage individual files, or **Stage All** and **Unstage All** for a whole list. Click any file to inspect its diff. A file can appear in both lists. The commit action (⌘↩ on Mac in the review) records exactly what is staged. Newer edits remain in **Changes**.
- Choose **Add Remote…** for an HTTPS address, SSH address or local repository path. Use the remote menu to change the destination or add another. Configure authentication through Git or SSH on this computer. **Push…** asks for a destination branch and sends committed history. It can set the branch as your upstream. A push can publish the full Git history, including files outside Coset’s sync rules.
- **Fetch** updates remote-tracking branches without changing the index or paper. Click the incoming count to review what you fetched. **Pull…** fetches a branch and shows incoming commits and a combined diff. Confirm to fast-forward a clean, caught-up checkout. The folder service checks the local branch, both reviewed commits and the live version again. If histories have diverged, resolve them separately in Git. Coset never automatically stashes, rebases or force-pushes.
- **Outside Git changes** on the active branch appear in [External Changes](History.md#external-changes). Inspect the result before applying or proposing it. Git commands still affect the actual checkout and can overwrite an uncommitted file. Keep a backup before using destructive commands.
- **Experiment privately** in a separate worktree or clone outside the shared folder. Bring back only the changes you want to share. For a project inside a larger repository, use Git from that repository’s root.
