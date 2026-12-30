#if COSET_QA
    import Foundation

    /// These cases run in each app's own process, with its normal Swift types and
    /// platform Foundation. Native UI tests separately exercise the bridges.
    enum DesktopParity {
        static func run() throws -> [String] {
            var passed: [String] = []
            func check(_ label: String, _ ok: Bool) throws {
                guard ok else { throw CosetError("Desktop behavior failed for " + label) }
                passed.append(label)
            }

            let context = ProjectPicker.Context(viewer: "ada", online: true, canManage: true)
            func firstUpload(_ folder: ProjectPicker.Paper.Folder) -> ProjectPicker.Control {
                ProjectPicker.Paper(
                    id: "one", name: "Paper", owner: "ada", path: "paper",
                    folder: folder, modified: 0, uploading: true
                )
                .primary(context)
            }
            try check(
                "resume first upload",
                firstUpload(.available).enabled && firstUpload(.available).action == .open
                    && !firstUpload(.none).enabled && !firstUpload(.missing).enabled)
            var paper = WorkspaceProject(["id": "p", "owner": "ada", "name": "Paper"])
            let owner = Collaborator(["username": "ada"])
            let editor = Collaborator(["username": "emmy"])
            let invite = Collaborator(["username": "berta", "pending": true])
            let reviewer = Collaborator(["username": "clara", "reviewer": true])
            func access(_ others: [Collaborator], as viewer: String = "ada") -> ProjectAccessUI {
                ProjectAccessUI(project: paper, viewer: viewer, members: [owner] + others)
            }
            let group = [editor, invite, reviewer]
            paper.uploading = true
            try check("wait for first upload", access([]).waitingForUpload && !access([]).canInvite("emmy"))
            let oneBranch = try ProjectShareUI([
                "token": "review", "commits": 2, "branches": [["name": "trunk"]],
            ])
            let twoBranches = try ProjectShareUI([
                "token": "review", "commits": 1, "branches": [["name": "trunk"], ["name": "notes"]],
            ])
            let noGit = try ProjectShareUI(["token": "local", "commits": 0, "branches": []])
            let nested = try ProjectShareUI(["token": "nested", "commits": 0, "branches": [], "enclosing": true])
            try check(
                "shared Git history notice",
                oneBranch.notice == "Git history will be shared, including deleted files."
                    && twoBranches.notice == oneBranch.notice
                    && noGit.notice == "Project history will be shared, including deleted files."
                    && nested.notice == noGit.notice)
            paper.uploading = false
            try check(
                "invite by username",
                access([]).canInvite(" @Emmy ") && !access(group).canInvite("@Emmy")
                    && !access(group, as: "clara").canInvite("alex"))
            try check(
                "last member",
                access([invite]).confirm(.delete)?.fields.str("confirmRoom") == "p"
                    && access([reviewer]).actions.isEmpty && access(group).confirm(.delete) == nil)
            let offer = access(group).confirm(.offer, target: "emmy", leave: true)
            try check(
                "ownership eligibility",
                offer?.fields.flag("leave") == true && access(group).editors == ["emmy"]
                    && access(group).confirm(.offer, target: "berta") == nil)
            let before = paper
            paper.offer = "request"
            paper.successor = "emmy"
            try check(
                "pending transfer",
                !before.sameAccess(as: paper) && access(group).actions == [.cancel]
                    && access(group, as: "emmy").actions == [.accept, .decline]
                    && access(group, as: "clara").confirm(.accept) == nil)

            func account(_ pending: Bool, _ removed: Bool) -> AccountUI {
                AccountUI(active: true, registering: false, pending: pending, removed: removed, enrolled: true)
            }
            try check(
                "restore after removal",
                account(false, true).restore && !account(false, true).recovery
                    && !account(true, true).restore && account(true, false) == .pending
                    && account(false, false).recovery)
            try check(
                "retry same device",
                !AccountUI.canRemove("me", current: "me", pending: nil)
                    && !AccountUI.canRemove("other", current: "me", pending: "lost")
                    && AccountUI.canRemove("lost", current: "me", pending: "lost"))

            let edit = EditSession(ready: true, switching: false, pending: false, blocked: false)
            try check(
                "hidden suggestions",
                !edit.canEdit(suggesting: true, visible: false)
                    && edit.canEdit(suggesting: false, visible: false))
            let pending = EditSession(ready: true, switching: false, pending: true, blocked: false)
            try check(
                "paused checkout",
                !pending.canAct
                    && !EditSession(ready: true, switching: false, pending: false, blocked: true).canAct)
            func heldStatus(_ session: EditSession, _ sync: JSON = [:]) -> EditSession.Status {
                session.status(
                    sync: sync, opening: false, stopped: false, journalIssue: false, error: false,
                    outside: true, saving: false, hidden: false, platform: .qt)
            }
            try check(
                "open the review named by the status",
                heldStatus(edit) == .review && heldStatus(pending) == .details("Finish branch switch")
                    && heldStatus(edit, ["signInRequired": true]) == .review
                    && heldStatus(edit, ["removed": true]) == .removed)
            let held: JSON = ["signInRequired": true, "device": "earlier", "pending": 2]
            try check(
                "new sign-in asks before sending the previous queue",
                FolderReconnect(sync: held, device: "current", through: 18)?.through == 18
                    && FolderReconnect(sync: held, device: "earlier", through: 18) == nil
                    && edit.status(sync: held, opening: false, stopped: false, journalIssue: false, error: false,
                                   outside: false, saving: false, hidden: false, platform: .mac) == .signIn)
            let comment = String(repeating: "α", count: 4096)
            try check(
                "UTF-8 discussion limit",
                DiscussionUI.Composer.canSend(comment)
                    && !DiscussionUI.Composer.canSend(comment + "a") && !DiscussionUI.Composer.canSend(" \n"))
            let staged = GitUI(busy: false, switching: false, saved: true, outside: false, blocked: nil)
            try check(
                "staging scope",
                GitUI.indexHold(
                    staging: true, outsidePaths: ["a"], selected: ["b"],
                    sameDraft: true, sameSequence: true) == nil
                    && GitUI.indexHold(
                        staging: true, outsidePaths: ["a"], selected: ["a"],
                        sameDraft: true, sameSequence: true) != nil
                    && !staged.canCommit(staged: true, message: " \t")
                    && staged.canCommit(staged: true, message: "Edit"))
            func pull(_ clean: Bool = true, diverged: Bool = false, current: Bool = true, reviewer: Bool = false)
                -> Bool
            {
                staged.pullHold(
                    incoming: 1, diverged: diverged, packet: true, reviewer: reviewer, current: current,
                    clean: clean, warnings: false, synced: true) == nil
            }
            try check(
                "safe pull",
                pull() && !pull(false) && !pull(diverged: true) && !pull(current: false)
                    && !pull(reviewer: true))
            func shared(_ data: JSON, reviewer: Bool = false) -> SharedGitUI {
                SharedGitUI(data: data, localHead: "one", reviewer: reviewer)
            }
            let enabled: JSON = ["enabled": true, "head": "one"]
            let queued = shared(["enabled": true, "head": "one", "queued": true])
            let paused = shared(["enabled": true, "head": "two", "following": true, "error": "Unstage"])
            try check(
                "Git sharing consent",
                shared([:]).action.isEmpty
                    && shared(["canShare": true]).action == "previewGitShare"
                    && shared(["canShare": true], reviewer: true).action.isEmpty
                    && shared(["available": true]).action == "followGit"
                    && shared(enabled).commitTitle == "Commit and Share"
                    && shared(enabled).commitHold == nil && shared(enabled, reviewer: true).commitHold != nil
                    && shared(["enabled": true, "head": "zero"]).title == "Share Local Commits…")
            try check(
                "staging during shared commit review",
                queued.commitHold != nil && queued.action.isEmpty
                    && paused.action == "retryGit" && paused.commitHold == "Unstage"
                    && GitUI(busy: false, switching: false, saved: true, outside: false, blocked: nil,
                             collaboration: paused).changeIndex)
            let incoming = shared(["enabled": true, "head": "two", "following": true,
                                   "error": "Overlap", "review": true])
            let gitUpdate = IncomingGitUI(plan: [
                "local": "one", "shared": "two", "token": "reviewed", "branch": "main",
                "stagedDiff": "+private", "incomingDiff": "+shared", "backup": "coset-saved-123",
                "savedCount": 1, "saved": ["main.tex"],
            ])
            try check(
                "incoming commit review",
                incoming.action == "previewGitUpdate" && incoming.title == "Review Incoming…"
                    && incoming.commitHold != nil && gitUpdate.tabs.count == 3
                    && gitUpdate.detail.contains("coset-saved-123") && gitUpdate.detail.contains("main.tex")
                    && gitUpdate.command.str("op") == "applyGitUpdate"
                    && gitUpdate.command.str("token") == "reviewed"
                    && gitUpdate.description.array("tabs").last?.str("patch") == "No changes will remain staged.")
            var fresh = shared(["enabled": true, "head": "one", "draft": ["index": "ours", "message": "Proof"]])
            fresh.indexReview = "ours"
            try check("resume matching commit message", fresh.savedMessage == "Proof")
            fresh.indexReview = "different"
            try check("discard stale commit message", fresh.savedMessage.isEmpty)
            let branches = LiveBranch.Actions(working: false, pending: false, blocked: false, reviewer: true)
            try check(
                "reviewer can switch",
                branches.canSwitch(to: "new", from: "") && !branches.create
                    && !branches.canMerge(from: "new", to: "", current: ""))
            let layer = MergeLayer([
                "token": "git", "mode": "merge",
                "files": [["id": "a", "path": "main.tex", "parts": [["key": "conflict"]]]],
            ])
            func merge(_ choice: MergeChoice, git: Bool, resolved: Bool = false) -> MergeUI {
                MergeUI(
                    source: "proof", target: "", token: "live", record: true, paper: layer, git: layer,
                    liveAnswers: ["conflict": choice, "stale": .ours],
                    gitAnswers: resolved ? ["conflict": .theirs] : [:], includeGit: git)
            }
            let live = merge(.ours, git: false).command
            let both = merge(.ours, git: true, resolved: true).command
            try check(
                "independent merge decisions",
                merge(.draft("work"), git: false).command == nil
                    && merge(.ours, git: true).command == nil && live?.obj("resolutions").count == 1
                    && live?["gitToken"] == nil && both?.str("gitToken") == "git"
                    && both?.obj("resolutions").obj("conflict").str("choice") == "ours"
                    && both?.obj("gitResolutions").obj("conflict").str("choice") == "theirs")
            try check(
                "late branch edit",
                MergeUI.Session(saved: true, current: true, synced: true, unchanged: false).hold != nil)
            let changed: JSON = [
                "token": "new", "from": ["id": "proof"], "to": ["id": ""],
                "live": ["files": [["id": "a", "key": "kept"], ["id": "b", "key": "added"]]],
                "git": ["token": "another", "mode": "merge", "files": [["id": "x", "key": "kept"]]],
            ]
            let refreshed = try MergeUI.Refresh(
                changed, from: "proof", to: "", priorGit: "old",
                liveKeys: ["kept", "removed"], gitKeys: ["kept"])
            try check(
                "refresh conflict answers",
                refreshed.keepLive == ["kept"] && refreshed.keepGit.isEmpty
                    && refreshed.resetGit && !refreshed.notice.isEmpty)
            let browse = MergeUI(
                source: "proof", target: "", token: "new", record: true,
                paper: refreshed.paper, git: refreshed.git, liveAnswers: ["kept": .draft("old")],
                gitAnswers: [:], includeGit: true)
            try check(
                "next unresolved passage",
                browse.nextConflict(showingGit: false, after: "kept")?.key == "added"
                    && browse.nextConflict(showingGit: false, after: "added")?.key == "kept"
                    && merge(.theirs, git: true).nextConflict(showingGit: false, after: nil)?.git == true
                    && merge(.theirs, git: false).nextConflict(showingGit: false, after: nil) == nil)
            let history = HistoryUI.Target(file: "a", sequence: 12, stamp: "stamp", review: "outside")
            let restore = history.fileVersion(["v1"])
            try check(
                "restore exact version",
                restore.str("id") == "a" && restore.int("seq") == 12
                    && restore.str("stamp") == "stamp" && restore.str("review") == "outside"
                    && restore["version"] as? [String] == ["v1"])
            func disk(_ id: String, _ token: String, deleted: Bool = false) -> FileRevision {
                FileRevision([
                    "external": true, "id": id, "token": token, "path": "\(id).tex", "original": "\(id).tex",
                    "deleted": deleted,
                ])
            }
            let batch = [disk("z", "z1"), disk("a", "a1"), FileRevision(["id": "local", "token": "draft"])]
            let prompt = OutsideReviewPrompt(batch, shown: [], active: "z")
            try check(
                "compare current file in one outside batch",
                prompt.first?.fileID == "z" && prompt.rows.map(\.fileID) == ["a", "z"]
                    && prompt.message == "2 files changed outside Coset" && prompt.unseen == ["z1", "a1"])
            let deferred = OutsideReviewPrompt(batch.reversed(), shown: prompt.tokens, active: "a")
            let resave = OutsideReviewPrompt([batch[0], disk("a", "a2")], shown: prompt.tokens, active: "z")
            let removed = OutsideReviewPrompt([disk("a", "a3", deleted: true)], shown: [], active: "z")
            try check(
                "defer this disk version only",
                deferred.unseen.isEmpty && deferred.first?.fileID == "a"
                    && resave.unseen == ["a2"] && resave.first?.fileID == "a"
                    && removed.message == "a.tex was deleted outside Coset")
            func outside(_ deletion: Bool, reviewer: Bool, changed: Bool, ready: Bool = true,
                         chosen: Bool = false) -> OutsideReviewUI {
                let item = FileRevision([
                    "token": "held", "external": true, "deleted": deletion, "id": "previous",
                    "path": "a.tex", "original": "a.tex",
                ])
                let file = ProjectFile(["id": "current", "path": "a.tex"])
                return OutsideReviewUI(
                    choice: .init(row: item, live: file), current: ready, reviewer: reviewer,
                    changedLive: changed, partial: !deletion, tooLarge: false, hasSelection: chosen,
                    wantsRename: false)
            }
            let deletion = outside(true, reviewer: false, changed: false)
            try check(
                "outside deletion",
                deletion.command(.file, version: ["v"], selection: [], save: [])?.str("confirmedFile") == "current"
                    && !outside(true, reviewer: false, changed: true).allows(.file)
                    && !outside(true, reviewer: true, changed: false).allows(.file))
            let beforeSave = "A 🍎\nSame\nProof.\n"
            let afterSave = "B 🍎\nSame\nProof revised.\n"
            let comparison = HistoryDiff(current: beforeSave, selected: afterSave)
            let packet = OutsideReviewUI.savePacket(comparison, live: beforeSave, outside: afterSave)
            let subset = Array(packet.prefix(1))
            let quick = outside(false, reviewer: false, changed: false)
            try check(
                "whole outside save",
                !quick.selecting && !quick.confirmKeep && quick.keepTitle == "Ignore Changes"
                    && quick.applyTitle == "Apply Changes" && !quick.showSuggestion && quick.allows(.keep)
                    && quick.allows(.apply) && !quick.allows(.suggest) && !quick.allows(.file)
                    && packet.count == 2 && OutsideReviewUI.savePacket(
                        comparison, live: beforeSave, outside: "saved again").isEmpty
            )
            func editedCount(_ ui: OutsideReviewUI) -> Int? {
                ui.command(.apply, version: ["v"], selection: subset, save: packet)?.array("edits").count
            }
            var selecting = outside(false, reviewer: false, changed: true, chosen: true)
            selecting.choosing = true
            var empty = quick
            empty.choosing = true
            let stale = outside(false, reviewer: false, changed: false, ready: false)
            try check(
                "choose changes explicitly",
                editedCount(selecting) == 1 && selecting.showSuggestion && !selecting.allows(.keep)
                    && editedCount(empty) == nil && editedCount(stale) == nil && !stale.allows(.keep)
            )
            selecting.choosing = false
            try check("back applies the full save", editedCount(selecting) == 2 && editedCount(quick) == 2)
            let suggestion = outside(false, reviewer: true, changed: true)
            try check(
                "review while typing",
                !suggestion.allows(.apply)
                    && suggestion.command(.suggest, version: ["prior"], selection: [], save: packet)?["version"] as? [String]
                        == ["prior"]
            )
            try check(
                "tab order",
                ReadingUI.adjacentTab(0, count: 3, backward: true) == 2
                    && ReadingUI.adjacentTab(2, count: 3, backward: false) == 0
                    && ReadingUI.adjacentTab(0, count: 1, backward: false) == nil)
            let inputs = ["left", "right"]
                .map {
                    ProjectReplacement.Document(id: $0, path: $0 + ".tex", text: "same term", isTeX: true)
                }
            let replacements = ProjectReplacement(
                documents: inputs,
                query: .init(find: "term", replacement: "word", label: false, exact: true, file: "right"))
            let planned = try replacements.plan(Set(replacements.rows.map(\.id)), current: inputs)
            try check(
                "file replacement scope",
                planned.count == 1 && planned[0].file == "right"
                    && replacements.rows.map(\.file) == ["right"])
            let text = "📚 A.[x]\n  B"
            let first = PDFSearch.Hit(page: 0, range: NSRange(location: 3, length: 9))
            guard var search = PDFSearch("a.[x] b", pages: 2, near: 0, previous: first, backward: true)
            else { throw CosetError("Missing wrapped PDF search") }
            try check(
                "PDF search coordinates",
                search.nextPage() == 0 && search.range(in: text) == nil
                    && search.nextPage() == 1 && search.range(in: "nothing") == nil
                    && search.nextPage() == 0 && search.range(in: text) == first.range && search.nextPage() == nil)
            return passed
        }
    }
#endif
