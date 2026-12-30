# Trying Coset 1.0 with a coauthor

Use Coset 1.0 on both computers. Keep an independent copy of the paper and its Git repository. Start with a disposable project so you can practice recovering a change. Use only one copy of Coset per folder at a time.

## First session

1. Open a local example. Build the PDF, jump between source and preview and export it. Close and reopen the project.
2. Both authors [sign in](PasswordAccounts.md) with their own accounts. Keep activation keys and recovery codes private. Before sharing, review the [Git history](Git.md#share-an-existing-paper) of the live branches, including deleted files. Invite the second author by username. Have them open it in a new, empty folder.
3. Edit different sentences at the same time. Check that the files converge and the preview catches up. Try a comment, a suggestion, an external save and a change of live branch. Check that switching your branch leaves your coauthor on theirs.
4. If you added Git after sharing the project, choose **Git → Share Git History…** to include it. Current and future members can read that history.

## Two authors, one branch

With Git installed and history shared, try the following on the example. Compare the latest commit ID on both computers after each round. Check the paper separately since it can be newer than the commit.

| Try | Expect |
| --- | --- |
| Stage a sentence. Ask the other author to revise it before you choose **Commit and Share**. | The commit contains the staged version. The latest wording stays in the source. |
| Each stage a different file and commit close together. | One commit lands first. The other author's independent edits stay staged for confirmation. A change already committed disappears from staging. |
| Stage different revisions of one file. Have one author commit, then open **Review Incoming…** on the other computer. | Compare the three views. Cancel leaves Git unchanged. A reviewed update can keep edits to separate lines. |
| Choose conflicting wording for the same line. | **Save Branch and Continue** shows where your staging will be kept. Inspect that local branch with `git show`. Check the live paper, including any text added during review. |
| Disconnect one computer from the network and commit. Keep writing on the other. Reconnect and reopen. | The pending commit is either acknowledged or available to review against a newer commit. No live edits disappear. |

A private terminal commit needs **Share Local Commits…** to reach your coauthor. External Git remotes use their own Fetch, Pull and Push. Leave the external remote alone during the trial unless you intend to change it.

## During the week

Use a normal paper once the example works. Include an illustrated section, a citation and a cross-reference. Compare cold startup and warm typing after a pause. Try a broken command, correct it and check PDF position and zoom. At the end, reopen both copies, compare branch tips and source, and read the exported PDF. Check that an exported source archive contains custom scripts and figures.

If an edit goes missing, an unexpected commit appears or a new branch exposes unintended files, **pause sync**, preserve both folders including Git data and stop the trial. Avoid resets and force-pushes. Record the app build, OS, steps, expected result and observed result. Share only inspected details from **Help → Report a Problem**. Keep paper contents, account information and credentials private.

## Before a wider release

Use the [readiness checklist](Readiness.md) to record results separately for physical Macs, Ubuntu and Windows PCs. An emulated install checks compatibility. Timing and visual responsiveness need actual hardware.

Have a second engineer review sign-in, session persistence, password changes, recovery, revoked devices, invitation permissions and access to shared history with disposable accounts. Have an independent operator rehearse a restore in an isolated environment. Record the revision reviewed, date, findings and any fixes that still need retesting. An author running the automated suite cannot supply an independent sign-off.
