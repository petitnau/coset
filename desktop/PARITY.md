# Coset desktop feature checklist

Use this list to review a desktop change. A check in one column alone does not establish parity. Compare the working folder, the visible result, what the other writer receives and what survives reopening. Use disposable papers and a local test service.

| Workflow | Expected behavior on every desktop | Mac checks in [tests](../tests) | Linux and Windows checks in [workspace.cpp](../linux/tests/workspace.cpp) |
| --- | --- | --- | --- |
| Projects | Create locally or shared, import, reopen, relocate, pin, archive, duplicate, invite and disconnect. Resume a first upload from its bound folder. Block a second download until it finishes. | ProjectLifecycleQA, DesktopUIQA | projectCatalog, interruptedUpload, replacedFolder, desktopOpen, [library.cpp](../linux/tests/library.cpp) |
| First share with Git | Warn once that Git history includes deleted files. Reject stale confirmation. Cancel leaves the paper local. The second writer receives the reviewed tips. | ProjectLifecycleQA, [shared_git.py](../tests/shared_git.py) | [library.cpp](../linux/tests/library.cpp), [commits.py](../linux/tests/commits.py) |
| Access | An accepted editor can take ownership. An invitation alone cannot. A reviewer can propose changes. Only the last member can delete the shared copy. Local copies survive. | ProjectLifecycleQA, RecoveryQA | sharedParity, library |
| Account | Sign in with a password, remember or revoke a device, recover with the latest code and check interrupted changes. Preserve recovery for earlier accounts. | PasswordQA, [passwords.py](../tests/passwords.py), RecoveryQA, [devices.py](../tests/devices.py) | library, [accounts.py](../linux/tests/accounts.py), [keyring.py](../linux/tests/keyring.py) |
| Workspace | Switch tabs and layouts, follow an online writer, search the tree, set a master and edit settings. Signal builds longer than half a second without moving controls or covering an error. | WorkspaceQA, DesktopUIQA, DesktopPairQA | sharedWorkspaceUI, navigator, compactDesktop, buildActivity, buildDiagnostics, library |
| Writing | Complete commands, environment pairs, lists, paths, references and citations. Match delimiters. Run Vim mappings, macros, marks and surround edits. | WritingQA, CompletionQA, CitationQA, ReferenceQA, QA | writingTools, vimEditing, citationsInsideInclude, inspectCompletions |
| Search and replace | Review a file-only replacement, project-wide replacement or label rename. Never apply the preview to a newly changed passage. | WritingQA, DesktopUIQA | projectSearchAndRename, sharedParity |
| Collaboration | Comment inline, keep private drafts, filter and reopen discussions, accept or reject a suggestion and preserve remote cursors across edits. | WorkspaceQA, DesktopPairQA, QA | inlineDiscussions, reviewFlow, reviewReceipts, relatedSuggestions, competingSuggestions |
| Save and undo | Persist edits before a folder service restart. Recover pending work in order. Never undo intervening coauthor text or accept a receipt for another draft. | WorkspaceQA, DesktopUIQA, QA upgrade fixture | helperRestartAndOfflineSave, crashBeforeDelivery, closingAfterLastKey, incomingAndUndo |
| Outside edits | Keep the latest live version, accept reviewed changes or propose selected text. Confirm the file identity on deletion. Preserve an outside edit while a writer continues. | QA, [external.py](../tests/external.py) | partialOutsideSave, heldExternalSave, externalDeletion, visibleDeletions |
| History | Inspect authors, editing sessions and changes since review. Restore selectively, revert an eligible merge and save a historical paper as a ZIP or folder. | WorkspaceQA, QA, [timeline.py](../tests/timeline.py) | fileHistoryAndLineAuthors, projectHistoryAndReviewPoint |
| Git | Keep staging private, share commits, carry independent stages, review overlaps and save divergent tips, configure a remote, fetch and compare, fast-forward a clean checkout, push explicitly. An outside checkout pauses writes. | GitQA, GitSmoke, [pull.py](../tests/pull.py), [shared_git.py](../tests/shared_git.py) | sharedParity, gitOperations, outsideGitSwitch |
| Live branches | Switch the live version with its Git overlay. Review in either direction. Resolve text and figures, inspect a private result and merge live or also in Git. Refresh a stale comparison. | QA, [merges.py](../tests/merges.py) | liveBranchesAndMerge, mergeFigures, cursorAndBranchIsolation |
| Reading | Search the PDF in both directions. Jump at the same relative height, follow at the clicked height, unlink to keep a passage in view, keep zoom and use the last good PDF during errors. | ReadingQA, WorkspaceQA | pdfTextAndLinks, linkedScrolling, frozenPdfEditions, failedBuildKeepsPageAndZoom |
| Typeset and deliver | Preview quickly, verify with the full compiler, export PDF or paper, include selected extras and keep a private copy. | [typeset tests](https://github.com/petitnau/coset-typeset/tree/1.0.0-rc3/Tests), ProjectLifecycleQA, QA | fastTypesetting, concurrentTypesetting, pdfDialogs, exportIncludesChosenFiles, [illustrated workload](../linux/tests/measure.py) |

## Run the matching checks

[DesktopParity.run](ui/ParityChecks.swift) runs the same inputs and expectations inside the Mac test app and the Linux and Windows test libraries. It is excluded from distribution builds. Run the checks at the same revision on each desktop.

On the Mac run `scripts/build.sh --tests` and `scripts/qa.sh --workspace`. Run `scripts/check.sh` for the full suite, including the folder service, Git and reading tests.

On Linux follow [Checks](../linux/README.md#checks) and configure the loopback test build. With both apps built, run the focused checks from the Linux checkout.

```sh
COSET_FIXTURE="$PWD/demo" QT_QPA_PLATFORM=offscreen .build/qa/coset-check sharedParity
ctest --test-dir .build/qa -R '^library$' --output-on-failure
ctest --test-dir .build/linux --output-on-failure
```

On Windows, run [Check.cmd](../windows/Check.cmd) in the separate [QA kit](../windows/README.md#test-on-windows). The extra Windows tests cover Win32 file handling, account protection, the NTFS recovery folder, editor and PDF scaling, and the isolated page renderer. Check the real installer, native toolbar, Start shortcut, clipboard, saving and reopening on the Windows desktop.

On Ubuntu the workspace test skips the portal and performance cases in an ordinary run. CTest runs the portal case separately. Run the illustrated performance test on the target TeX installation.

```sh
QT_QPA_PLATFORM=offscreen python3 -B linux/tests/measure.py .build/linux --illustrated --tour --idle --detail
```

For interoperability, run [interop.py](../linux/tests/interop.py), [accounts.py](../linux/tests/accounts.py) and [editors.py](../linux/tests/editors.py) from the Mac as described in the [Linux guide](../linux/README.md#checks). These checks use temporary identities, a loopback relay and a dedicated guest. The standard wrapper expects Ubuntu. The same [Qt test peers](../windows/README.md#two-computer-checks) also run on Windows. Keep loopback builds separate from installers.

For a simultaneous check, [coauthors.py](../linux/tests/coauthors.py) opens one project with the three folder services. It compares text and authors after two offline restarts, then puts the Ubuntu and Windows writers on another live branch while the Mac continues on main. See [running three writers](../windows/README.md#three-computers).

## Native differences

Swift and Rust share product rules, document operations and data formats. AppKit and Qt own window layout, focus, accessibility, input methods, undo integration, clipboard and system dialogs. The Mac uses Keychain and PDFKit. Linux uses Secret Service, Qt PDF, Poppler and desktop portals. Windows uses Data Protection, Qt PDF, the system spelling service and Windows print and share dialogs. Windows reads ahead in a separate process while the editor is idle and can stop after the requested pages. It rechecks the full document independently. The Mac and Linux workers can reuse a saved process checkpoint for multiple page previews and a complete build. Font metrics, spelling dictionaries, page rendering, keyboard shortcuts and host permissions can differ. The Mac release uses Sparkle. The [Linux updater](../docs/LinuxUpdates.md) checks for signed stable releases and opens a verified package in Ubuntu. Windows shares the update verifier with Ubuntu. Its private installer is unsigned and has no public update feed. See [Windows update checks](../windows/README.md#update-checks).
