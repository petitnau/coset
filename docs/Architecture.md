# How Coset works

Coset opens to a project directory. A single server at `coset.petitnau.com` manages registration, invitations, membership and encrypted project records. The Mac app renders the editor and runs TeX. A separate service per open folder handles persistence, file changes and sync. The user can keep writing without a network connection. The app and its background service have a fixed endpoint. There is no direct peer connection or alternative server setting.

## Activation and project access

- The server operator generates a random 150-bit activation key locally. Only its hash is stored in the activation table. The Mac picks a private account seed before sending a registration request. In one SQLite transaction the server deletes the key and creates the account. Failure rolls back both operations. Duplicate usernames and invalid input leave the key usable.
- The [Mac account](../mac/Coset/Account.swift) derives separate account, key agreement and per-project credentials. The account seed stays in the login Keychain. An interrupted signup can confirm the account using its independent authentication credential. The server keeps no redeemed key record.
- [Project creation](../engine/src/records.rs) prepares a random project key and encrypts the first Automerge change locally. A transaction commits the name, owner, initial membership and ciphertext together. The first open on each Mac materializes that same draft.
- The [directory client](../mac/Coset/Directory.swift) looks up a registered recipient by exact username. It encrypts the project key for that person using authenticated [HPKE](https://www.rfc-editor.org/rfc/rfc9180.html) through [CryptoKit](https://developer.apple.com/documentation/cryptokit/hpke). The encryption context includes project, owner and recipient. The server is trusted to associate usernames with the correct public keys.
- Pending invitations show up in the recipient’s account. The server withholds the encrypted key and sync access until acceptance. The folder process receives only a project-specific credential and the project key. The server verifies membership when connecting and transferring records, and identifies the writer in forwarded cursor messages.

## From a keystroke to a coauthor

1. The native editor applies a UTF-16 edit to an in-process Automerge replica through the [Rust bridge](../engine/src/editor.rs). Stable file IDs let cursors follow a rename. A coauthor’s range is represented by document anchors.
2. The [agent](../sync/src/agent.rs) serializes writes for the folder and journals changes in a local SQLite database. It forwards changes to other editors and queues them for active network connections. Asset bytes travel separately, keyed by content.
3. The [disk adapter](../sync/src/disk.rs) tracks each file’s last projected version, digest and filesystem identity. It rechecks the previous contents before replacing a file and records pending writes for crash recovery. External edits are applied to the previous disk version and merged with work since that version. Notifications trigger scans. Periodic scans catch missed notifications.
4. The [transport](../sync/src/net.rs) records acknowledgments and resumes each connection separately. Duplicate content is recognized on receipt after a reconnect. Selections travel as temporary presence messages and do not enter the relay history.
5. The receiving editor applies the changes, resolves cursor anchors and sends an immutable snapshot to [CosetTypeset](../typeset/README.md). The editor controls typing delays, Vim replacement boundaries and presentation. The compiler owns its private files, TeX processes, dependency cache, diagnostics and SyncTeX. A cursor hint lets it process the unchanged prefix in advance. [Regular builds](../typeset/Sources/CosetTypeset/Compiler.swift) check the result, handle references and run BibTeX as needed. Export creates a clean build.

The optional [native page worker](../typeset/Native/README.md) runs only on the writer's Mac. [LivePages](../typeset/Sources/CosetTypeset/LivePages.swift) keeps a short-lived copy of the loaded document and one checkpoint at the edit. The editor can move that checkpoint as the cursor moves. Only the latest waiting edit needs to render. The host can start rendering proposed local text while it records the edit. [PageSurface](../mac/Coset/PageSurface.swift) displays only accepted revisions, with no pending replacement, at the same viewport and zoom. It draws from a PDF prefix on a background queue. PDFKit retains its whole document for navigation. A complete replacement is drawn behind the stationary page, and the same region is then drawn from the complete PDF to avoid a change of rasterization. Any interaction or layout change removes this temporary layer. No preview bytes, process images or compiler intermediates participate in sync or Git.

## Other editors

Run `cargo build --locked --release`. Use `target/release/coset connect /path/to/folder` to open a JSON Lines session on standard input and output. The same binary is in `Coset.app/Contents/Helpers/coset`. Connecting starts the service if necessary. Its local socket is in a user-only directory.

A session starts with a `hello` snapshot. Match replies to the request ID (`rid`) and handle asynchronous status, change and presence events separately. A simple client can request files, then use an ID from `result.files` to read a source and submit an edit. Substitute the current file ID and sequence number in these examples.

```json
{"op":"files","rid":1}
{"op":"text","id":"FILE_ID","rid":2}
{"op":"edit","id":"FILE_ID","seq":42,"start":0,"delete":0,"text":"% Draft\n","rid":3}
```

The edit must use the latest `result.seq` and UTF-16 offsets. On a stale sequence, read again and reconcile before retrying. Use `mark` and `resolve` to translate between offsets and cursor anchors. The native editor uses the lower-level `change` operation for optimistic local edits. See [the working client tests](../tests/replicas.py) for the account and sync flow.

The default Mac state directory is `~/Library/Application Support/Coset`. Treat it as sensitive. It contains project history, recovery copies and per-project credentials. Keep each shared working folder at a stable path. Use `coset status`, `pause`, `resume`, `flush` and `stop` with the folder path, or `background /path/to/folder on` to keep syncing after editor exit.

## Live branches in 0.5

The [folder service](../sync/src/agent.rs) owns the active branch for one working folder. All project members can open all branches. A branch is identified by its immutable random ID. The original draft has ID `""` and the display name `main`, regardless of its local Git branch name. A branch switch starts in a local client. Receiving a record from another Mac never triggers a checkout.

The [branch journal](../sync/src/branches.rs) uses the existing encrypted project log. Original changes keep their existing record format. A fork records a name, creator, parent ID and the digests of the exact change packets in its base. This includes changes inherited from earlier branches. Two Macs can assign different local sequences to the same history, so a sequence alone cannot identify the fork. The manifest grows with the number of changes, and a single record must fit within the 24 MiB asset limit.

Alternate edits and fork records travel as encrypted blobs. A version prefix and a keyed BLAKE3 tag derived from the project key distinguish them from figures. Old clients retain and acknowledge these blobs while applying only original changes. An upgraded client indexes previously downloaded packets. The relay uses the existing membership checks, ordering, receipts and recovery protocol. It does not need the TeX source, Git credentials or a new database schema. Branch membership is the same as project membership.

Each folder has one upload queue. Inactive edits are saved before acknowledgement and stay out of the editor and disk projection. A connection-local SQLite view selects the inherited changes and the branch’s own edits. File History, Project History and blame read this view. A missing base packet, unsatisfied dependency or unavailable asset stops activation. The active branch has its own checkpoint and edit outbox. Presence on alternate branches includes the branch ID. Older clients ignore its unfamiliar envelope.

On the first visit to a branch, the [store](../sync/src/store.rs) can start from the main checkpoint if both drafts contain exactly the same local event IDs through that checkpoint. The two-way comparison excludes later edits on main and catches branch-only changes already covered by the global sequence number. Otherwise the loader replays the selected history from the beginning. It verifies each record’s digest and batches ordinary edits using the same dependency checks as File History. After a successful switch, the service caches the complete snapshot it sends the editor. The original journal stays intact.

Read `status.live` from the initial `hello` or a status response. It contains `id`, `name` and the `branches` array. Put the **current** `branchID` on document, history, presence and switching requests. Omitting it selects the original draft and fails on an alternate branch. Give `switchBranch` the **destination** in `to`. On success, the reply’s `result` is a new `hello`. Replace the editor replica, clear outstanding input from the old branch, and use the new `state` directory for queued edits. `projectState` is the project-wide directory for recovery copies. A folder switch requires a single connected client.

```json
{"op":"createBranch","branchID":"","name":"proof","rid":20}
{"op":"text","branchID":"PROOF_ID","id":"FILE_ID","rid":21}
{"op":"switchBranch","branchID":"PROOF_ID","to":"","rid":22}
{"op":"switchBranch","branchID":"","to":"PROOF_ID","rid":23}
```

### A project and its Git checkout

The [switch transaction](../sync/src/disk/live.rs) runs on the folder’s single writer. First it reconciles the current folder and checks for outstanding recovery writes, external saves and queued edits. It resolves the destination replica, verifies the existing files, saves the changed bytes in a private staging directory and records an intent in SQLite before changing disk contents.

For a [local Git repository](../sync/src/disk/local_git.rs), the service verifies the branch, commits and clean index. Only files whose Git entries differ need the underlying committed bytes restored before Git runs. Coset runs a guarded local switch with hooks, remote guessing and recursive submodules disabled. It creates a missing ref at the current commit without tracking a remote. Creating a new live draft refuses an unrelated existing Git branch with a different tip. Different live branches can have the same name after concurrent offline creation. The picker shows a short ID in that case, and each Mac keeps a separate local Git reference for each draft.

The service writes the selected live files over the checkout, then updates the branch pin and projection together. The watcher sees the final projection, so intermediate checkout files never become ordinary project edits. A folder without Git skips the checkout. A restart checks where Git stopped, restores the previous overlay or completes the selected one, and refuses to overwrite an unexpected file. While `switchPending` is true the folder stays read-only. Preserve outside changes, correct the checkout and use `retryBranch` with the current `branchID` to retry. See the [disposable branch tests](../tests/branches.py).

The [checkout guard](../sync/src/disk/checkout.rs) remembers the first Git HEAD it sees, including the symbolic branch reference. Only a successful Coset switch moves that pin. A normal commit advances a branch without changing that reference. A detached HEAD pins the commit itself. The guard checks the nearest checkout, including a parent repository or a linked worktree with a verified link back to its root. If metadata goes missing or Git holds an index or HEAD lock, reconciliation waits. It checks again after discovery and before replacing or retiring files. These checks reduce races with other processes. They cannot make two independent filesystem writers atomic.

While blocked, incoming project records still reach the local journal. The editor shows the shared text read-only, leaves the other checkout alone, and retries queued edits in order on return. A clean checkout will pick up the latest shared text. Local changes present on the original branch still go through normal external edit handling. A branch rename also changes the pinned reference. Return to the original branch or open a fresh project folder to bind another checkout.

The Git panel runs explicit operations at the project root. For a chapter within a larger repository, use the repository's own tools to avoid committing a parent index from the chapter. Pull, reset, merge or a single-file checkout on the same branch can change the shared draft. For an isolated experiment use a separate working tree outside the shared folder. See the [two-writer branch test](../tests/checkout.py).

## Branch suggestions

The folder service handles `compareBranch` on its bounded history worker. A read-only SQLite transaction fixes one local snapshot. `Store::fork_heads` replays the child's recorded inherited packet digests through the direct parent's journal. This reconstructs Automerge heads without relying on another Mac's sequence numbers. Both current replicas must contain those heads and have no missing dependencies. Existing text files are joined by ID across all three versions.

`Replica::compare_passages` walks UTF-16 patches from the fork to each approved tip, follows surviving characters and splits pasted replacements at distinctive lines. A parent-only insertion shifts later ranges. Overlapping ranges require an explicit decision. Under-specified placement, size limits and pending replacements are held for review. Snapshots include the destination text so **Result** can apply just one edit privately on a worker.

`suggestBranch` takes an opaque passage token. The worker recomputes the comparison, checks the token and creates an ordinary tracked suggestion on its private replica. The sole folder writer scans for external saves and verifies the parent branch, heads, child edit watermark, policy and writer before journaling that delta. The tracked key derives from the child identity, file, fork span and child wording. Retries therefore resolve to the same review thread. No new relay record or merge operation is involved. Service generation 9 uses the existing graceful handover from an older helper.

The first draft also needs a common Automerge object. Its creation depends on the fork and the operations that supplied the selected characters on the parent. The `branch.1.` revision marker records any gaps left by deletions between those characters. Acceptance follows the first replaced character so a newly inserted paragraph immediately before it stays in place. Earlier clients can read the thread and reply, but cannot approve this revision. The branch writer supplies the initial text credit. A separate `submittedBy` value records who brought it over and when. If two people submit it offline, the earliest submission supplies the displayed owner. Replies and approval markers merge independently on the same thread.

See [Branch suggestions](BranchSuggestions.md) for the walkthrough, fallback cases and test commands.

## Project History in 0.5

The service already stores encrypted changes and content-addressed assets in its ordered relay log. The [relay](../sync/src/relay.rs) adds a receipt for each new record, including project creation. It writes the authenticated uploader and server time in milliseconds to `frame_info` in the same SQLite transaction. A duplicate upload never changes the receipt. The uploader can be the coauthor who supplied the record after recovery. Receipt time orders neither authorship nor offline composition. Old records have no receipt metadata.

- **Compatibility.** A client requests the optional `timeline` capability in Hello. After a confirming Welcome, each persisted frame going to that client has a sequence number, receipt time, username length and username, followed by the same encrypted packet. Zero time and empty username mark an unknown receipt. Other connections use the original sequence and packet. Cursor presence is unchanged. The [wire tests](../sync/src/wire.rs) cover receipt framing.
- **Order.** The [client](../sync/src/net.rs) maps each confirmed server position to a durable local event, including its own echoed uploads. The download cursor and that mapping advance together. An existing Mac backfills any missing prefix, deduplicating by content. A new server history identifier invalidates the mapping and resets the upload cursor so surviving copies can supply missing data. Local-only projects use local journal order.
- **Content.** The [timeline reader](../sync/src/timeline.rs) replays that order on its own replica. The server sees ciphertext for file paths, text, assets and version labels. A name is an empty Automerge change carrying the encrypted label and the exact target heads, even when naming a past draft. This avoids copying every file or creating a change to the text. A name received ahead of its dependencies appears once the target can be read. Clients can still read downloaded versions offline.
- **Restore.** Two old versions are compared read-only. For the live project the Mac proposes UTF-16 edits or one file restore, checks for a changed file, and asks the service to scan and check again before appending. An intervening change to the same file invalidates the selection. A deleted file requires an unchanged local sequence and a free original path. Restoring preserves the current path after a rename. Changes still in flight from an offline coauthor can later merge in the ordinary way. There is no project-wide rewind.

### Project history API

`timeline` returns `versions`, `through`, `generation`, `shared` and `more`. Use the last row’s `first` as the exclusive `before` bound for older pages. Each row has an immutable `version` array of hashes. A row’s `seq` denotes a position in this timeline. Use the local `seq` from `files` or `text` for edits. An unnamed row can carry `prior` for the state before that group. The browser groups up to 100 consecutive edits by the same writer and uploader at most 60 seconds apart. Set `expanded` to see individual records. Use `named` to see just milestones.

```json
{"op":"timeline","rid":11}
{"op":"timeline","generation":"GENERATION","before":100,"expanded":true,"rid":12}
{"op":"versionFiles","version":["HEAD"],"generation":"GENERATION","rid":13}
{"op":"versionFile","id":"FILE_ID","version":["HEAD"],"generation":"GENERATION","rid":14}
{"op":"versionAsset","id":"FILE_ID","hash":"ASSET_HASH","version":["HEAD"],"generation":"GENERATION","rid":15}
{"op":"nameVersion","name":"First submission","version":["HEAD"],"rid":16}
{"op":"exportVersion","version":["HEAD"],"generation":"GENERATION","rid":17}
{"op":"restoreFile","id":"FILE_ID","version":["HEAD"],"seq":42,"stamp":"CURRENT_REVISION","rid":18}
```

Pass every hash in the selected version. Omit `version` on `nameVersion` to mark the current draft. Omit it on `versionAsset` to request a verified live figure. Asset previews use unpadded URL-safe base64 up to 8 MiB. Larger assets remain available in full in folder copies. Each export writes checked files into a new private subfolder of Recovered Files using the current inclusion policy. The operation returns its `folder` and file `count`. Use an empty `stamp` only for a deleted file. Selective restores use the file API below. See [the timeline tests](../tests/timeline.py).

## Authors and line history

The [writer label](../engine/src/authorship.rs) is part of the encrypted Automerge change. A shared writer’s actor ID starts with 16 fresh random bytes, then the ASCII tag `coset/user/1/` and the canonical username. Separate processes, forks and account changes use independent actor IDs. The editor uses the username attached to the folder. The service uses the same account for imports, restores and guarded edits submitted through the local socket. Local-only folders keep random actor IDs. This needs no server upgrade or journal rewrite. An older client can read an annotated change and continue writing unnamed changes.

History returns the writer’s self-reported `author` and the server receipt’s authenticated `uploader` separately. Either can be null. The label is for collaboration and provides no cryptographic proof of individual authorship. A client with the project key can supply arbitrary changes. Recovery can deliver an edit through a different account. Unknown writers may have a six-character `session` display label derived from the actor hash. Multiple sessions can belong to one person. Comparisons use full identities. Bundles or ambiguous dependency replays can have no single author.

The read-only `blame` query resolves the Automerge operation IDs of visible text to exact original changes. It never diffs the paper against every older revision. Each line lists the most recent surviving contribution from each distinct writer or unknown session, using server order when available and local order for pending changes. Indentation and line breaks only supply credit for otherwise blank lines. An empty trailing line has no contributor. Deletions remain visible in File History. A restore attributes newly inserted text to the person who restored it. Excluded historical paths cannot supply attribution. The [Mac ruler](../mac/Coset/LineAuthors.swift) requests this data only when visible and only enables links after checking the active file’s current revision stamp.

## Source navigation in 0.8

The [reference index](../mac/Coset/ReferenceIndex.swift) follows literal includes and bibliography links from the selected main document. A serial worker uses in-memory text snapshots and reuses scans of unchanged files. The [navigator](../mac/Coset/ReferenceNavigation.swift) discards stale results across edits, branch switches and changes of main document. A return position uses the same movable anchors as other editor actions.

Original reads the approved source. Suggestions and Proposed index the visible text and compare it with the approved edition. A definition available only through a proposal is marked accordingly. Inserting a reference to it requires Suggesting. For an unlabelled target, the [linked edit](../mac/Coset/ReferenceEditing.swift) plans the definition and its use against the same edition. The local replica validates both file edits before committing them. Undo belongs to the originating file. Renaming a matched environment changes only its two names, leaving the body editable by other writers.

[List continuation](../mac/Coset/LaTeXList.swift) uses the visible source and the scanner’s list membership. A plan goes through the normal editor transaction, including tracked changes and undo. [File arguments](../mac/Coset/ParameterChoice.swift) use project manifest paths relative to the build directory. No completion enumerates directories on the Mac. New labels reserve literal keys from both editions.

The [reference report](../mac/Coset/ReferenceReport.swift) groups complete literal uses by namespace and exact key bytes. It runs in the background when the References pane is open. A jump checks both the report version and destination text. On acceptance of a proposed reference, Coset compares the effect of just that edit with the proposed edition and warns about definitions still pending elsewhere. The review decision still passes the original version and anchor checks.

The [command catalogue](../mac/Coset/CommandCatalog.swift) combines LaTeX defaults, project declarations and installed package sources. Package lookup uses MacTeX’s local filename databases and follows literal dependencies within bounded file and byte counts. A successful regular build can refine that list from recorded input names. The editor never opens arbitrary paths from the recorder or launches TeX for completion. Dynamic macros and complex package conditions remain approximate. The index, argument positions and navigation history stay on this Mac.

## Reading positions

Each successful pdfLaTeX pass captures its own plain or compressed SyncTeX sidecar before scratch files can be reused. The compiler indexes the current PDF. When another edit is already waiting, a background queue can index one intermediate preview while TeX moves on. The index resolves recorded names using only the job’s saved roots and inputs. The immutable index contains project-relative input names, UTF-16 line starts and rendered glyph runs by line and page. The project captures branch, master, edition, source IDs and revision at submission. The visible and staged PDF views carry their own maps, including when a regular verification leaves an equivalent fast PDF on screen. A provisional page never supplies a map.

`ReadingCoordinator` owns local intent, deferred jumps and scroll observations for one window. `Viewport` converts a rendered location to a fraction of the content clip. The destination uses its own origin and height, converts page points through PDFKit, preserves horizontal position when possible and asks AppKit to constrain the result. The source uses TextKit line fragments. Programmatic scrolls and text changes never take over from the pane the user is scrolling.

[Linked scrolling](../mac/Coset/LinkedScroll.swift) uses one ordered set of printed rows per source file. The compiler keeps the longest sequence that advances through the PDF in source order. Explicit jumps still use the full index, including out-of-order figures. At each display refresh the editor looks up a small neighborhood and spreads wrapped baselines over the rendered height of each TeX line. Averaging neighboring pairs on both axes makes page margins and source-only gaps gradual in either direction. A gesture that begins after a jump keeps the current alignment and lets the offset shrink with distance scrolled. Stopping or reversing requires no queued animation.

A live source anchor and the visible fraction identify a passage when possible. With an older visible map, an exact unique source line can provide continuity. Staging first restores the usual viewport and zoom, then refines the position if a passage survives. Before swapping, `PaperStack` checks the front viewport again. Without reliable correspondence the existing viewport is retained. See [Keep your place](KeepYourPlace.md) for limits and verification.

## Inline review in 0.7

The [editor](../mac/Coset/Suggestions.swift) keeps approved source separate from [proposed text](../mac/Coset/ReviewText.swift). Both Suggestions and Proposed edit the latter string with UTF-16 offsets. Deleted text is a [TextKit decoration](../mac/Coset/ReviewDrawing.swift). Search, marks, line numbers, SyncTeX and all TeX input files refer to the current view. An optional thread ID and relative offset augment normal presence marks. The Original view uses the approved source and becomes read only in Suggesting mode. External saves and history restores continue to modify approved text.

[Review editing](../mac/Coset/ReviewEditing.swift) routes native typing and Vim commands through the same code. A disjoint edit can update several suggestions in one packet. Undo records which layer to invert and checks the original passage or thread before applying the inverse. The user's mode is local. Review content travels in the encrypted branch journal. There is no new server endpoint, working-tree file or Git requirement.

The [review engine](../engine/src/suggestions.rs) reads the earlier immutable proposals and comments, and stores each [editable thread](../engine/src/suggestions/tracked.rs) in its own versioned map on the file. The draft is an Automerge Text. The writer amends that text with small splices, retaining replies under independent keys. The original range uses both character identity and exact text. An insertion uses a point anchor. A review action names the revision that the reviewer saw. Typing, replying, rejecting and withdrawing leave the file’s live marker alone, so they create no source revisions. Project History groups consecutive proposal activity. Each changed passage is limited to 64 KiB and each comment to 8 KiB.

Acceptance recreates a deterministic sequence of edits for the successive drafts. The receiver constructs the operations from local character IDs, checks a trial merge against the expected complete source and delivers the steps together in one journal packet. Identical offline approvals share the same source operation IDs. A later acceptance in the same revision chain contains the earlier steps once. A decision on an older draft cannot silently dismiss newer wording. Narrowing the original range after undo starts a fresh chain to protect characters outside the final selection. The history reader credits surviving words to the proposer and keeps the separate server receipt for the uploader.

An approval by a signed-in reviewer appends a separate metadata change to that same journal packet. Its actor and time label the decision. The history reader checks the receipt and follows the exact preceding source bytes before assigning writing credit. Two offline reviewers can each approve identical text once. Both names remain visible after merge. The current close and reopen operations supply their own reviewer labels. Older approvals without a reviewer remain unattributed.

[Mentions](../mac/Coset/ReviewMentions.swift) are parsed locally from comment and reply text. The picker reads existing members of this project when requested. A typed mention works offline and changes no permissions. The server sees no mention or notification payload.

Stale and overlapping alternatives stay available for discussion. They are excluded from compilation until resolved. A concurrent rejection retains the discussion without reversing accepted text. Direct edits and independently accepted alternatives made offline still follow normal Automerge merging. Coauthors should compare those passages after reconnecting.

[Review navigation](../mac/Coset/ReviewNavigation.swift) indexes line locations once per file on demand. A projected edit needs an exact match to the original bytes and the character IDs of the first and final scalars. A stale cursor can hint at the location of a discussion but cannot authorize a text replacement. [Moving a comment](../engine/src/suggestions/comments.rs) records a separate placement on the original thread. Its version covers all visible placement operations. Conflicting offline placements require a fresh selection. Closing or reopening also checks the observed review round.

[Private drafts](../mac/Coset/ReviewDrafts.swift) use an account and project specific key derived from already unlocked account material. Signed-in drafts are sealed locally with ChaChaPoly. A separate [local inbox](../mac/Coset/ReviewInbox.swift) keeps only opaque thread, revision, decision and reply identifiers. Neither drafts nor read receipts enter the Automerge document. Both are scoped by live branch.

For a local typing command the engine returns the affected thread IDs. The editor reuses the other anchors while the approved document is unchanged. An edit within one proposal can reuse TextKit spacing and recompute the location of each deletion after wrapping. Incoming merges, external edits and structural changes revalidate the source and anchors. [PDF export](../mac/Coset/ReviewExport.swift) captures both editions before the save panel opens and the selected edition runs through the normal clean compiler.

## File History and review in 0.5

The [history reader](../sync/src/history.rs) opens the local journal read-only on a separate worker. It indexes a single active text file by ID, skips asset records and keeps each revision’s Automerge heads. [Batch replay](../engine/src/history.rs) checks ordinary changes and their dependencies in order, then reads the markers at each set of heads. Compound records, duplicates and queued dependencies use normal Automerge loading. It discards the in-memory cache after a minute of inactivity. A checkpoint speeds up normal opening without removing earlier records.

`event_info` records the local receipt time in milliseconds and the origin of new text changes in the same transaction as the journal entry. Origins are `local`, `remote`, `external` and `restore`. Records from older clients on this Mac are `legacy` with a null time. Origin describes how the change reached this folder. It does not identify a person. Local sequence numbers can differ across Macs.

An optional `operation` field comes from explicit markers for `external` saves or `restore` operations inside the change. A coauthor can see these even when their journal records the origin as `remote`. A missing marker gives no information about the command that produced an edit.

In **File History**, the default **Previous revision** comparison reads two immutable versions of a single file. The editor uses the most recent included file revision before the selected row’s `first`, including across page boundaries. Subtracting one from a project sequence could land on an edit to another file or an asset. Grouped rows show the effect of the entire group. The first available revision opens as source. Live changes do not invalidate a historical pair.

The journal records changes to the replica. One command, including an undo of a grouped edit, can emit several changes. A retry sends the same bytes with the same tag. The relay accepts each tag once per room. A fresh edit that puts back the same text has a new change ID. Neither a return to previous text nor a session ID establishes which command or person initiated it.

**Group edits** only changes how the reader presents records. It groups ordinary edits from the same Automerge actor and origin up to 15 seconds apart, with a maximum of 100 steps. For legacy records with no timestamp it looks for successive changes from the same actor, including a deletion followed by an insertion and runs of typing along adjacent character IDs. These are presentation heuristics. The reader keeps separate rows for first appearances, renames, marked external saves, restores and records it cannot classify. To recognize a return to an earlier draft it uses operation counts to find candidates and compares BLAKE3 digests of the complete UTF-8 versions. It checks at most 16 candidates per page. A match can leave different Automerge heads and cursor anchors. The reader retains every revision and never rewrites those heads.

**Current file** reads the latest text and stamp from the service. Only this comparison can prepare a selective restore. An external save held for review always uses the current file. Switching comparisons clears the selection and checks the live stamp again before applying any changes.

### Local API

Use a current, included text file ID. Match responses by `rid` because history reads may complete after later requests. The following requests use example values.

```json
{"op":"history","id":"FILE_ID","members":true,"rid":4}
{"op":"history","id":"FILE_ID","expanded":true,"before":30,"rid":5}
{"op":"revision","id":"FILE_ID","revision":18,"rid":6}
{"op":"text","id":"FILE_ID","rid":7}
{"op":"blame","id":"FILE_ID","rid":9}
{"op":"restore","id":"FILE_ID","seq":42,"stamp":"CURRENT_STAMP","edits":[{"start":120,"delete":0,"text":"Proof.\\n"}],"rid":8}
```

- `history` returns the project sequence, current file stamp, `revisions` newest first and a `more` flag. Each row has `seq`, `first`, `path`, `origin`, `recorded` and `count`. For the next page send the last row’s `first` as the exclusive `before` bound. Pages contain up to 80 rows. Pass `members: true` to include each group's actual sequence numbers and receipt times, newest first. An optional `unchangedSince` identifies the preceding revision whose text matches the group's final text. Pass `expanded: true` for the individual revisions.
- `revision` takes the row’s `seq` as `revision` and returns historical text and path. `text` returns the current text, project `seq` and file `stamp`. The latter covers all concurrent live markers. Compare those strings locally. Keep the two sequence numbers separate.
- `blame` returns the project `seq`, file `stamp`, `lines` and `revisions`. The first entry in `lines` covers source line 1. Each entry contains zero or more local revision numbers. Look them up by `seq` in `revisions`. The same credit fields (`author`, `session`, `uploader`, `local`, `recorded`) appear on file revisions, groups and individual members. To open a specific edit, request expanded history with `before` set to its sequence plus one and check that the first returned sequence matches.
- `restore` submits sorted, disjoint UTF-16 ranges against that one current text. The agent scans the folder and verifies the stamp before making a single new change. With a matching stamp, edits to another chapter are allowed. Without a stamp, the project sequence must still match. If rejected, read again and ask the writer to review a fresh comparison. Never automatically retry old offsets.
- `status.reviews` lists pending private saves with `id`, `token`, `path` and `recorded`. Read one using `{"op":"review","id":"FILE_ID","review":"TOKEN","rid":9}`. Add `review` to a restore to resolve the proposal in the same transaction. To keep the current file, use `dismiss` with the ID, token in `review`, current sequence and stamp. Dismissal removes only the notice.
- `status.sync.pending` counts locally generated records awaiting acknowledgment, capped at 1,001. `lastUpload` is the local time of the last server receipt in milliseconds, or null. A pending review is private and has its own status. A client can finish network sync while an external proposal is under review.

### Saving from another editor

An ordinary file cannot identify the version an editor had open. The [external save check](../sync/src/disk/review.rs) remembers up to four previous projection heads for files affected by incoming changes. It looks for a return to those bytes, edits elsewhere that undo an incoming change, and unusually large deletions. The service verifies private copies of the previous disk text and proposed replacement before recording a review and writing the known version back. Pending bytes stay out of the shared journal. Repeated saves of the same proposal are deduplicated.

When switching drafts, the service remembers the previous projected heads for that branch. For source paths with different text in the two drafts, it also keeps the previous bytes locally until the next switch. This lets a late save from an old buffer enter review without merging the other branch into the current replica.

This check is a heuristic for replacements at the same path. It can miss old buffers or hold an intentional deletion. It cannot retroactively guard projections made entirely by earlier versions. Keep independent backups. The [client tests](../tests/history.py) cover old and new helpers, restart, stale writes, concurrent review and a fresh reader.

## Server operations

The Linux service is built with `cargo build --locked --release -p coset`. The [systemd unit](../deploy/coset-relay.service) uses a dynamic user, a private state directory and a loopback listener. The [gateway](../deploy/Caddyfile) terminates TLS and forwards WebSocket upgrades for `/sync`. The gateway health check does not exercise the account service. The [relay](../sync/src/relay.rs) applies the [directory rules](../sync/src/directory.rs) on the same connection.

Install the Linux binary as `/usr/local/libexec/coset-relay` and the [key command](../deploy/coset-key) as `/usr/local/sbin/coset-key` owned by root with mode `0700`. From the server’s administrative shell, run

```sh
coset-key
```

Each invocation prints one new single-use key. Give that key privately to the intended person. An unused key remains valid until claimed. There is no key generation or key listing operation available over the network. A registration key creates an account and grants no project access. The project owner still needs to invite the username.

Follow the [backup and recovery runbook](Recovery.md) to create and check encrypted online snapshots. Restoring a raw snapshot can reuse positions with the old history identifier and leave writers silently out of sync. Stage a restore with fresh identifiers and reviewed membership before resuming writes. Include space for the write-ahead log. The current unit sets a 160 MiB database cap. When full, remote writes fail and the folder service keeps pending changes locally. Version 0.2 adds directory tables without deleting existing project records. Legacy rooms stay inaccessible from the new protocol.

### Trust and limits

The server sees usernames, public keys, project names, membership, invitations, connection metadata and the account and acceptance time for each new upload. Project changes, figures and selections are encrypted on the client using XChaCha20-Poly1305. Keyed BLAKE3 tags support deduplication within a project. Members share a content key. Removing someone stops the service from sending new records to that account. It cannot retract prior downloads or rotate existing copies of the content key.

The service has no independent security audit. Use trusted coauthors, keep backups, and inspect projects before running external tools. A new activation key cannot recover a lost account. The preview has no automatic history pruning.

### Account recovery in 0.7

On an activated Mac, **Account → Create Recovery File** uses device-owner authentication and saves an encrypted account backup. A separate random code unlocks the file. The writer can check it offline. On a fresh login, **Restore Account** authenticates the recovered identity with the existing directory before showing the username and again after confirmation. The final Keychain operation can only add an account. A pending activation or existing account blocks restore.

The server continues to hold encrypted projects and shared history. The recovery file contains only the username and account seed. Unposted drafts, unsent changes and local files stay on the original Mac. The UI distinguishes confirmed, pending and unknown upload status and lists closed folders without starting their services. See the [recovery format, limits and tests](AccountRecovery.md).

## Recovery across Mac updates

The editor keeps each unacknowledged change in a private per-branch `Outbox` under Application Support. The filename records the digest of the decoded change. On reconnect the editor validates its journal, applies the entries locally and retries them. SQLite deduplicates by kind and digest. An acknowledged edit can safely be received again after a crash.

A disk save is relative to the heads that produced the last projected bytes. Imports use a fresh Automerge actor on a fork. For an older projection, the fork is isolated to those heads while computing the edit. The exported delta excludes all changes already held by the service, including concurrent changes hidden by isolation. The service forwards the journaled bytes to its attached editors. An external program that overwrites a newer version from an older buffer can still undo new work. Compare or reload first.

Version 0.5 retains existing changes and negotiates optional receipt metadata with the server. New local tables are additive. If an older background service is running, the editor requests a graceful local shutdown once and reconnects before sending its journal. Service `diskVersion` 8 adds batched branch loading and caches completed switches. Each writer gets these improvements by updating their own Mac.

## Mac releases

The [build script](../scripts/build.sh) produces separate local, test and distribution bundles. The public release uses Sparkle, with the public Ed25519 key pinned in [Info.plist](../mac/Info.plist). The matching signing key belongs in the publisher’s login Keychain under `studio.coset.editor`. A fork needs its own key, bundle ID, feed URL and repository. Never include a private key in a bundle or commit.

1. Increase `CFBundleVersion` for each published build. Update `CFBundleShortVersionString`, workspace version, lockfile and [release notes](Release.md). Run the tests listed in the [README](../README.md).
2. Install both Rust standard library targets with `rustup target add aarch64-apple-darwin x86_64-apple-darwin`.
3. Build the [native preview worker](../typeset/Native/README.md) with `typeset/Native/build.sh`. Run `COSET_PAGE_ENGINE=1 scripts/check.sh`. Follow the signing steps below, then run `scripts/package.sh`. Packaging signs the feed and archive, verifies both against the public key in the bundle, verifies an extracted app and prepares the corresponding source.
4. Push the reviewed commit and matching `vX.Y.Z` tag. Attach `dist/Coset-macOS.zip`, `dist/appcast.xml`, `dist/CosetTypeset-source.zip` and `dist/SHA256SUMS` to the same GitHub release. Verify all four assets before publishing. The feed points to the versioned app archive. Mark the release as latest so the stable feed URL resolves.
5. Download the public assets, compare checksums and verify signatures. Keep previously published versioned archives intact.
6. Check the URL that installed apps actually use. Run `curl -fsSL https://github.com/petitnau/coset/releases/latest/download/appcast.xml | cmp - dist/appcast.xml` and confirm it exits successfully. The latest redirect can briefly lag behind the versioned download. If the bytes differ, retry and inspect the release marked latest.
7. Test a writable copy of the previous release with **Coset → Check for Updates**. Verify that quitting installs the new version, then reopen it and confirm the same menu reports the current version. Use a test Mac or a separate macOS login to keep the test independent of a writing session.

### Local update trial

The [updater test](../tests/updater.py) rejects a changed feed before downloading an archive. It also rejects a modified archive and then installs the intact update on quit. It uses a temporary app and signing key.

For the ad hoc preview, run the [full app trial](../tests/release_upgrade.py) after building a candidate with a higher build number. For example, to test an upgrade from 0.8.0, use `python3 -B tests/release_upgrade.py dist/0.8.0 .build/Release/Coset.app`. The previous release directory must contain the signed `appcast.xml` and `Coset-macOS.zip`.

The trial verifies the previous release against the project's Sparkle public key. It gives temporary app copies a unique bundle identifier, a disposable update key and a feed on this Mac. It launches the example paper, checks installation on normal quit, then repeats the upgrade with a higher version number on the same candidate. A final launch checks for a redundant download. It compares the installed files and the paper and checks the local project database. It leaves the original apps untouched. The release key, GitHub redirects, first-download checks and Keychain prompts need separate verification.

### Signing and notarization

The public 0.8 preview uses an ad hoc application signature. Sparkle signs the update archive and feed separately. Both channels read the same account. Each app has its own bundle identifier. macOS may ask for Keychain access when switching channels or after an ad hoc update. See [Apple’s explanation of code identity](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements).

1. On the release Mac, use `security find-identity -v -p codesigning` to find the **Developer ID Application** certificate. Put its 40-character fingerprint in `COSET_RELEASE_SIGN_IDENTITY` or `.build/Release/signing-identity.local`. Keep the private key in Keychain. The local Nightly uses a separate Apple Development identity. Public signing ignores that setting. Nightly omits Sparkle and its helpers entirely. The main app and its own helpers use the [hardened runtime](https://developer.apple.com/documentation/security/hardened-runtime) on both architectures. A cached helper signature is reusable only for identical executable bytes, the pinned certificate and a hardened signature on both slices.
2. Run `COSET_PAGE_ENGINE=1 scripts/build.sh --release`. A configured build signs the helpers, [Sparkle components](https://sparkle-project.org/documentation/sandboxing/) and app from the inside out with the hardened runtime and secure timestamps. It verifies both architectures against the pinned certificate. When the preceding release was signed with Developer ID, each app must satisfy the other’s designated requirement.
3. For submission to Apple, prepare a [notarytool Keychain profile](https://developer.apple.com/documentation/security/customizing-the-notarization-workflow) and set `COSET_NOTARY_PROFILE` to the profile name. Only when ready to submit, run `scripts/notarize.sh --submit`. It validates the archive, submits it to Apple, waits for acceptance, attaches the ticket and checks the result with Gatekeeper. See [Apple’s notarization requirements](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution).
4. Run `scripts/package.sh`. For a configured distribution build, packaging requires a valid ticket on both the original and the extracted app. It verifies the native preview worker against its build on temporary copies after removing signatures and, where needed, using identical ad hoc signatures to normalize reserved space. No build, notarization or packaging script publishes to GitHub.

A checkout without a configured certificate or previously signed release still supports the existing ad hoc preview build. Explicit empty, malformed or unavailable certificate settings stop the build. Removing the setting while a Developer ID release is present also stops the build. The local [distribution tests](../tests/distribution.sh) use disposable ad hoc signatures and do not submit an app.
