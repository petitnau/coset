# Coset desktop session

Each project window has a local replica. The Rust [folder service](../sync/src) owns the checkout, network connection, live branch and file watcher. All three desktop apps use the same [journal](src/journal.rs) for unacknowledged edits, [anchored undo checks](../engine/src/editor.rs) and reviewer permissions. The [Qt session](src/lib.rs) uses them directly on Linux and Windows. The Mac links the same Rust library and calls the queue through [EditQueue](../mac/Coset/EditQueue.swift). AppKit still manages text input, UndoManager and the in-memory Mac replica. Qt and the Swift feature library share one Rust library in each process, `libcoset_desktop.so` on Linux and `coset_desktop.dll` on Windows.

See the [desktop feature checklist](PARITY.md) for paired checks, expected results and intentional native differences.

## Shared desktop controls

All three desktop apps compile the Swift files in `desktop/ui`. [Package.swift](../Package.swift) also lists portable Swift sources under `mac/Coset`, including Vim, writing tools, Git and account management. The Mac reads them directly in AppKit and SwiftUI. The [Qt adapters](../linux/swift) expose the same choices and calculations to Qt through the existing feature library. Labels, order, shortcuts and availability belong with the shared feature. Widgets, icons, focus, platform keys, sizing and accessibility belong with the native view.

| Change | Shared code | Mac | Ubuntu and Windows |
| --- | --- | --- | --- |
| Toolbar, layout and editing preferences | [WorkspaceUI](ui/WorkspaceUI.swift) | [Paper toolbar](../mac/Coset/PaperToolbar.swift), [settings](../mac/Coset/AppPreferences.swift) | [Window](../linux/src/window.cpp), [preferences](../linux/src/preferences.cpp) |
| Sidebar, file menu, file tree and outline | [SidebarUI](ui/SidebarUI.swift) | [Sidebar](../mac/Coset/Sidebar.swift) | [Navigator](../linux/src/navigator.cpp), [files](../linux/src/files.cpp) |
| Projects, favorites, folder actions and templates | [ProjectPicker](ui/ProjectPicker.swift) | [Library](../mac/Coset/LibraryView.swift), [window](../mac/Coset/ProjectsWindow.swift) | [Projects](../linux/src/projects.cpp) |
| Review menu, search, filters, previews, notices and decisions | [DiscussionUI](ui/DiscussionUI.swift), [ReviewOrder](../mac/Coset/ReviewOrder.swift) | [List](../mac/Coset/SuggestionViews.swift), [thread](../mac/Coset/ReviewDiscussion.swift) | [Discussions](../linux/src/review.cpp) |
| Page ranges, zoom, tabs, reading controls and PDF text search | [ReadingUI](ui/ReadingUI.swift), [PDFSearch](ui/PDFSearch.swift) | [Reading bars](../mac/Coset/ReadingBars.swift), [PDFKit search](../mac/Coset/FindPDF.swift) | [Reading](../linux/src/reading.cpp), [Qt PDF search](../linux/src/papertext.cpp) |
| Sign-in, device enrollment and removal | [AccountUI](ui/AccountUI.swift) | [Library](../mac/Coset/Library.swift) | [Accounts](../linux/swift/Accounts.swift) |
| Sharing, Git history, invitations, transfers and disconnect | [ProjectAccessUI](ui/ProjectAccessUI.swift) | [Access](../mac/Coset/ProjectAccess.swift) | [People](../linux/src/sharing.cpp) |
| Git, live branches, merge choices and conflict navigation | [GitUI](ui/GitUI.swift), [MergeUI](ui/MergeUI.swift), [merge model](../mac/Coset/BranchMerge.swift) | [Git](../mac/Coset/GitActions.swift), [merge](../mac/Coset/BranchMergePanel.swift) | [Git](../linux/src/gitpanel.cpp), [merge](../linux/src/merge.cpp) |
| Selective restore, exports and outside saves | [HistoryUI](ui/HistoryUI.swift), [OutsideReviewUI](ui/OutsideReviewUI.swift) | [History](../mac/Coset/ProjectTimeline.swift), [outside review](../mac/Coset/ExternalReview.swift) | [History](../linux/swift/HistoryFeature.swift), [outside review](../linux/src/external.cpp) |
| Edit permissions, checkout and sync status | [EditSession](ui/EditSession.swift) | [Project](../mac/Coset/Project.swift) | [Project](../linux/src/project.cpp) |

For example, to change when a reviewer sees **Accept**, edit `DiscussionUI.actions` and test both views. Adding a new action also requires binding the handler on each platform. Keep identifiers stable when moving commands or renaming labels. The editor checks permissions, branch and content again before applying a change.

Qt reads the static description once. Dynamic lists use display metadata, with indices valid for a single snapshot. Keep bookmarks and account credentials in the native controller. File trees use paths and IDs. Text editing, scrolling, PDF drawing and input methods stay native. App preferences apply immediately on the Mac and on Save in Qt.

The [Mac surface checks](../tests/DesktopUIQA.swift) run with `scripts/build.sh --tests`, `scripts/qa.sh --workspace` and `scripts/qa.sh --integration`. See the [Linux checks](../linux/README.md#checks) and [Windows build](../windows/README.md#build-the-desktop-from-macos) for the Qt workspace and account tests. Run `python3 -B linux/tests/editors.py /path/to/guest` to check both editors against the same disposable project.

## Contract

- Make session calls on the editor thread. Pass UTF-8 JSON through [coset_session.h](coset_session.h) and release each reply. A returned `error` indicates a failed operation. Coordinates are UTF-16 code units in the original source, including both halves of a CRLF.
- Pass the service’s initial `hello` to `open`. Validate the root and match the active branch on every reconnect. Send every returned `pending` delta back to that service in order. Never repurpose a window with outstanding edits for another branch.
- An `edit` supplies the exact old text and its offset. The response includes the delta, token and caret. Store edits in the local journal before passing them to the service. On journal failure, stop editing and keep the unsaved buffer available to copy.
- Send that delta to the service as `change`. Check the successful reply against the original request and token before calling `ack` for its branch. The disk projection can still be waiting for outside-change review. A receipt means the service has the change.
- Apply incoming deltas using `receive`. Suppress text change notifications during refresh. Bind selections to `mark` and `resolve`. Undo and redo replay anchored edits made locally and check that passages still match. A macro can group several nonadjacent edits. A project replacement can span several files.
- Keep approved text separate from the suggested projection. Use the shared [review model](../mac/Coset/ReviewText.swift) to map displayed positions to source or suggestion offsets. Comments, replies, tracked changes and decisions pass through the same journal. Reviewers can comment and propose edits. Operations which change approved text require editor access.
- Keep requests scoped to the current branch. Stop writes while a switch is pending or an outside checkout blocks the folder. After a successful switch, open a fresh session from the new branch's `hello`. Outside changes wait for an explicit decision when the two copies differ.

Run `cargo test --locked --release -p coset-desktop` from the workspace. The [desktop tests](../linux/README.md#checks) also cover abrupt shutdown, lost receipts, shared branches, simultaneous review and folder changes on a real filesystem.

## Legacy Windows folder recovery

The [Windows desktop](../windows) uses the full folder service. To work with recovery files from the original offline prototype, its separate `COSET_LOCAL_PREVIEW` build still uses the optional `local-folder` feature. The [offline host](src/local.rs) accepts existing local sources and reads existing PDFs. It uses the same [filesystem checks](../sync/files) as the service for source types, byte limits, exclusions and Git checkouts. On Windows it rejects network drives, reserved device names, hard links and reparse points within a project. No account or service connection is opened.

Use a new session handle for each project. Send `openLocal` with absolute `root` and `state` paths. The latter is the application's local data directory, separate from the paper. The reply contains `files` with source IDs and relative paths, `pdfs` with relative paths, and `dirty`. Read a listed PDF through `readLocalPDF` with its `path`. The reply's `data` uses unpadded URL-safe Base64. Source commands are `text`, `edit`, `undo`, `redo` and `historyState`. The host accepts up to 4 MiB per UTF-8 source, 16 MiB of source text on open, and 24 MiB per PDF.

One writer holds the folder lock. Uncommitted edits use a private copy of their original replica and the same outbox as service-backed sessions. `saveLocal` checks the disk copies and replaces each edited file separately. If a later write fails, earlier saves stay on disk. A matching recovery receipt lets the next session resume from each completed write. `discardLocal` explicitly closes the session and drops pending work. Destroying a handle without discarding keeps pending work for the next open.

Run `cargo test --locked -p coset-core -p coset-files -p coset-desktop --features local-folder` on the target system. The [local tests](tests/local.rs) use temporary projects and state.
