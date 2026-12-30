# History and outside edits

When you return to a paper, use **Since Last Review** to catch up. Use **Project History** for a whole version, **File History** for a passage and **External Changes** for a save from another program. A restore creates a new live edit. To inspect an older copy privately, choose **Save Private Copy** or **Save Folder Copy**.

The menu paths and shortcuts below are for macOS. Ubuntu and Windows offer the same history tools in the project menu.

## Project History

**Project → Since Last Review** compares the net changes across the current branch. Start from an earlier version, or choose **Start Here** to set a baseline on this computer. Look through changed files and figures, pending suggestions and unread discussions. **Mark Reviewed** advances only to the snapshot in the window. An edit that arrives while you read will appear next time. Your review point stays private to this computer, project, branch and account. Marking a review leaves suggestions and discussions untouched.

Choose **Project → Project History** (⇧⌘H). A shared project shows changes in the order the server received them. You can browse downloaded versions offline. A local folder uses its own history.

- **Name Version** marks the selected draft or the current project. **Named** filters the list to those milestones. Everyone in the project can see a shared name after sync.
- **Compare with** lets you compare the selected version with the current project or another version in the list. Choose **Show Older Versions** to load more. Pick a file to see its text, changes or figure preview. Names follow the file through renames.
- To undo part of a save from another editor, select **External save → Before This Save**. Check just the passage you want, preview **Result** and choose **Restore Selection**. Leave later contributions unchecked. You can restore only against the current project.
- **Restore File** replaces one file’s contents, keeping its current path. A deleted file can return if its old path is free. Every restore becomes a new edit. The service checks that the file still matches what you reviewed.
- **Save Folder Copy** creates a private folder of the included sources and assets in **Recovered Files**. **Show in Finder** reveals the copy. This leaves the working folder and all coauthors’ copies unchanged.

## Find who wrote a passage

Choose **View → Show Line Authors** (⌃⌘A). The margin shows who contributed the words still on each line. Click a name or its colored bar to open that edit in File History. You can also press **⌃⌘I** to inspect the line at the caret. A **+1** means another writer contributed too. Choose whose edit to inspect. **All Versions** returns to the newest changes.

The margin follows surviving characters. Adding a line above a paragraph leaves the paragraph’s credit intact. For a deletion, check **Project → File History** to see who removed the text. An external save, paste or restore credits the account making that edit.

**@username** comes from the writing app and travels inside the encrypted project, including when you work offline. For older edits, a label such as **Session 9ec2ad** groups work from the same editing session. One person can have several sessions. Coset leaves missing identities unknown.

When server receipts are available, **via @username** identifies a separate uploader, for example someone who recovered a backup. Project History timestamps show when the change reached the server. Older servers can lack these receipt details.

## File History

- Open a source file and choose **Project → File History**. The list follows the file through renames. A revision records a change to the file. One editor command can produce several revisions. Times indicate when this computer recorded a change. Older entries can have only a revision number.
- **Group edits** shows related edits together. Click the triangle beside a group to inspect the individual steps, or turn grouping off for the whole list. **No net change** means that the file ended with exactly the same text it started with. The intermediate drafts are still available. That label tells you nothing about which command caused the edits.
- **Previous revision** shows what changed in that revision, or in the selected group. Red lines were removed, green lines were added. **Before** and **After** open the corresponding source at the change. Two adjacent file revisions can have gaps in their numbers when other files also changed.
- **Current file** compares the current text with the selected revision. Red lines would be removed and green lines added if you restored all the changes. A large later edit can appear in many earlier comparisons. **Save Private Copy** saves the selected text outside the project. Open **Project → Show Recovered Files** to find it.
- To bring back a missing proof, choose a revision that contains it, switch to **Current file**, check its insertion and leave any unrelated changes unchecked. Choose **Result** to read the file with just the checked changes. **Restore Selection** creates a new edit. Coauthors receive it through ordinary sync. If the file changes during review, choose **Compare Again** and select against the latest text.

## External changes

Once a folder is open, a save from another editor, an AI tool or an outside Git command waits for your decision. The file stays on disk while the source and PDF follow the live paper. Other files keep syncing. Opening a local folder for the first time, using **Add Files** and confirming **Pull and Sync** explicitly import the selected work.

The comparison opens when you return to the paper and pause typing. Saves that arrive together appear in one list. **Review Later** leaves both versions untouched. Click **Review** above the paper or **External changes** in the status bar to come back. A newer outside save can open the comparison again.

1. **Apply Changes** takes all the edits shown for this file. **Ignore Changes** keeps the live text and restores it in your folder. Reviewers can use **Suggest Changes** to propose the whole save.
2. To take only part of a save, use **Choose Changes…**. Check the passages you want and preview **Result**. **Apply Selection** or **Suggest Selection** finishes the review for this file. Unchecked edits stay in the private recovery copy. **Back** returns to the whole save.
3. If the outside file changes again, compare the latest save. If a coauthor changes a passage you’re applying, Coset asks you to compare again. Later edits elsewhere stay in place. Added, deleted and binary files have separate file actions. Reload the file in the other app after deciding.

Coset keeps the full outside copy in Recovered Files after a decision. Older clients can still import outside edits automatically on their own machines. Keep independent backups.

The status bar shows pending uploads while paused or offline. **People** shows the last upload confirmation when available. A receipt means the server accepted the data. A coauthor may still be offline.

See [Git and live branches](Git.md) for committed snapshots and [project exports](Projects.md#files-and-archives) to keep an independent copy.
