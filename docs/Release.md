# Coset 1.0 RC3

[Public release candidate](https://github.com/petitnau/coset/releases/tag/v1.0.0-rc3) for macOS 14 or later, Ubuntu 26.04 on Intel and AMD PCs, and Windows 11 x64. The public Mac release is still 0.9.0. Use a copy of a paper and keep an independent backup.

## New in RC3

- Try the Windows installer or portable copy. The Windows and Ubuntu builds share the same writing and review tools.
- In the split view, Command-click on Mac or Ctrl-click on a PC to place a passage at the same height in the other pane. Link Scrolling keeps using that height as you move through the paper. Turn it off to read the PDF independently.
- Accept or ignore an outside save in one step. Review individual passages only when you need to.

## Start with a local paper

Open a folder, import a ZIP or try the example chapter. You can write, typeset, review and export without creating an account. When you choose **Share Project**, Coset includes the project’s branches, shared history, published discussions and deleted files. Duplicate the project first if you want to share a fresh copy without that history.

**Export Paper** keeps the project files together, including files the typesetter didn’t use. Check the ZIP before sending it. Private notes, Git data and pending review work have separate storage. See [projects and exports](Projects.md).

## Write together

- Click a coauthor’s initial to go to their cursor. Open several discussions directly in the source. Check changes since your last review, reply to a comment, or accept or reject a suggestion beside the passage.
- Invite a coauthor by username. For an extra identity check, ask them to choose **Account → Copy Public ID** and send it directly through a trusted channel. Paste it in place of their username. Coset checks it before encrypting that invitation.
- Sync runs while the project is open. Pending work resumes on reopening unless you paused it. Before switching computers, wait for the upload to finish.
- Disconnect to keep a local copy. An owner can offer ownership to another editor before leaving. Archiving only changes your own list.

**Update everyone on a paper before inviting a reviewer.** Once a reviewer joins, that paper requires the new app, even if the reviewer later leaves. Writers with separate accounts on 0.9 can keep working on ordinary papers.

## Review saves and merge drafts

**External Changes** opens automatically after you return to the project and pause typing. Several files appear in a single review. **Review Later** leaves both copies untouched. Reopen it from the banner or the status bar.

For a text save, choose **Apply Changes** or **Ignore Changes** for the whole file. To apply or propose individual passages, select **Choose Changes…**. Review an added file, deletion or figure as a whole. If a coauthor edits the same passage in the meantime, review it again.

Use the branch menu to merge two live drafts. Check the result in source or PDF, resolve conflicts and confirm. Comments and pending suggestions stay with their original branches. You can include uncommitted paper edits in a live merge. Recording a merge in local Git is a separate choice. Use **Local Git** to stage files, commit and review an incoming pull. Switch branches in Coset to keep the live draft and checkout together.

## Protect your account

Save a recovery file and keep its code separately. [Device access](Devices.md) remains optional. Turning it on needs a verified new recovery file and operator approval. Earlier recovery files and older apps on that account lose access after enrollment. Updating alone leaves accounts unchanged.

Removing a computer blocks future service access. Previously downloaded files stay on that computer. Keep independent copies of private work and unsent edits. The [server recovery plan](ServerOperations.md) covers separate backups by the operator.

## Try this candidate

- **Mac** — The universal build runs on Apple silicon and Intel. Install MacTeX for typesetting. RC3 uses the regular app identity and shares its local state. Quit other copies first. The app is ad hoc signed and lacks Apple notarization. macOS may block a fresh download or ask for Keychain access. A [source build](../README.md#build-and-test) is available.
- **Ubuntu** — Extract the Intel/AMD ZIP and open `coset-linux_1.0.0~rc3_amd64.deb` in Ubuntu App Center. Quit and reopen Coset after installation. Use **Help → TeX Live Setup** for missing packages. See the [Ubuntu guide](../linux/README.md).
- **Windows** — Run the per-user installer or extract the entire portable ZIP. This build is unsigned. Quit Coset before upgrading. Keep papers outside the application folder. Install TeX Live for typesetting and Git for Windows for local version control. See the [Windows guide](../windows/README.md).
- **Updates** — This candidate has no public feed entry. On Ubuntu, **Help → Check for Updates** looks for a signed list of stable releases. Until the first one is published, a manual check can report that no list is available. You can disable daily checks in Settings. When an update is available, Coset verifies its download and opens the installer for Ubuntu to confirm.

Use **Help → Report a Problem** to review the details before sharing them. Include the platform, version and steps that led to the problem. Keep private papers and recovery information out of reports.
