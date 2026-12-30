import AppKit

extension QA {
    @MainActor static func checkSharedGit(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView
    ) async throws {
        guard let window = alice.window,
              ProcessInfo.processInfo.environment["COSET_QA_STORE"] != nil,
              !FileManager.default.fileExists(atPath: alice.root.appendingPathComponent(".git").path),
              !FileManager.default.fileExists(atPath: bob.root.appendingPathComponent(".git").path)
        else { throw CosetError("Expected two disposable working folders") }
        alice.select(alice.masterID)
        bob.select(bob.masterID)
        try await wait("both sources ready") {
            alice.synced && bob.synced && !writer.string.isEmpty && writer.string == guest.string
        }
        let git = alice.git.runner
        try git.run(["init", "-b", "trunk"])
        try git.run(["add", "--", "main.tex"])
        try git.run([
            "-c", "core.hooksPath=/dev/null", "-c", "user.name=Noether", "-c", "commit.gpgSign=false",
            "-c", "user.email=ada@example.invalid", "commit", "-m", "The first version",
        ])
        let first = try git.run(["rev-parse", "HEAD"])
        alice.choosePane(.git)
        bob.choosePane(.git)
        try await wait("explicit opt-in") { alice.sharedGit.action == "previewGitShare" && !bob.git.state.repository }
        alice.reviewSharedGit()
        try await wait("Git disclosure") { window.attachedSheet != nil }
        guard let sheet = window.attachedSheet else { throw CosetError("No confirmation sheet") }
        capture(sheet, "GitShareHistory")
        window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        try await wait("two shared repositories", timeout: 20) {
            alice.sharedGit.enabled && bob.sharedGit.enabled && !alice.sharedGit.busy && !bob.sharedGit.busy
                && alice.git.state.head == first && bob.git.state.head == first && bob.git.state.branch == "trunk"
        }
        let before = writer.string
        let staged = "% staged\n" + before
        writer.replace(NSRange(location: 0, length: 0), with: "% staged\n")
        try await wait("first save on both machines") {
            alice.synced && bob.synced && !alice.dirty && writer.string == staged && guest.string == staged
        }
        alice.git.refresh()
        try await wait("file to stage") { alice.git.state.working.contains { $0.path == "main.tex" } }
        alice.changeGitIndex(alice.git.state.working.filter { $0.path == "main.tex" })
        try await wait("private staged contents") { !alice.git.busy && alice.git.state.staged.count == 1 }
        let reviewed = alice.git.state
        let live = "% later\n" + staged
        guest.replace(NSRange(location: 0, length: 0), with: "% later\n")
        try await wait("newer live edit") {
            alice.synced && bob.synced && !alice.dirty && guest.string == live && writer.string == live
        }
        try require(alice.gitUI.canCommit(staged: true, message: "Chapter") && bob.git.state.staged.isEmpty,
                    "A live edit prevented a commit or shared the index")
        alice.sendGit(reviewed.sharedCommit(message: "Chapter", author: "Noether", email: "ada@example.invalid"))
        try await wait("shared commit and private working changes", timeout: 20) {
            let tip = alice.git.state.head
            return !tip.isEmpty && tip != first && bob.git.state.head == tip
                && !alice.sharedGit.busy && !bob.sharedGit.busy
        }
        for project in [alice, bob] {
            try require(try project.git.runner.run(["show", "HEAD:main.tex"], trim: false) == staged,
                        "A later edit leaked into the reviewed commit")
            try require(project.git.state.staged.isEmpty && project.git.state.working.contains { $0.path == "main.tex" }
                        && project.externalChanges.isEmpty, "Unexpected shared stage or external review")
        }
        try require(writer.string == live && guest.string == live, "A commit changed the paper")
        capture(window, "GitShared")
        output("PASS  Native Git confirmation, private staging and identical shared commits over newer live text")
        try bob.git.runner.run(["add", "--", "main.tex"])
        let earlier = try bob.git.runner.inspect()
        let latest = "% final addition\n" + live
        writer.replace(NSRange(location: 0, length: 0), with: "% final addition\n")
        try await wait("edit after staging") {
            alice.synced && bob.synced && !alice.dirty && writer.string == latest && guest.string == latest
        }
        try git.run(["add", "--", "main.tex"])
        let index = try git.run(["write-tree"])
        bob.sendGit(earlier.sharedCommit(message: "Second author", author: "Emmy", email: "e@example.invalid"))
        try await wait("concurrent staging review", timeout: 20) {
            alice.sharedGit.action == "previewGitUpdate" && !bob.sharedGit.busy
        }
        alice.reviewSharedGit()
        try await wait("incoming Git sheet") { window.attachedSheet != nil }
        try await Task.sleep(for: .milliseconds(300))
        guard let incoming = window.attachedSheet, case .incoming(let plan) = alice.git.panel else {
            throw CosetError("Expected a comparison in the Git sheet")
        }
        let comparison = IncomingGitUI(plan: plan)
        capture(incoming, "GitIncoming")
        try require(!comparison.backup.isEmpty && comparison.tabs.count == 3, "Missing local Git backup")
        try require(try git.run(["write-tree"]) == index, "Review changed the index")
        alice.sendGit(comparison.command) { _ in alice.sheet = nil }
        try await wait("kept local stage and updated history") {
            window.attachedSheet == nil && alice.git.state.head == bob.git.state.head
                && !alice.sharedGit.waiting && alice.sharedGit.error.isEmpty
        }
        try require(try git.run(["rev-parse", comparison.backup + "^{tree}"]) == index, "Original staging lost")
        try require(try git.run(["show", "HEAD:main.tex"], trim: false) == live, "Shared version changed")
        try require(writer.string == latest && guest.string == latest, "Git resolution disturbed writing")
        output("PASS  Incoming commit sheet, saved local branch and unchanged live paper")
    }

    /// Start with the normal disposable example. Both the Git server and
    /// second checkout are temporary folders under the isolated QA home.
    @MainActor static func checkGit(_ p: Project, _ window: NSWindow) async throws {
        guard let home = ProcessInfo.processInfo.environment["COSET_HOME"],
            p.root.resolvingSymlinksInPath().path.hasPrefix(URL(fileURLWithPath: home)
                .appendingPathComponent("Examples").resolvingSymlinksInPath().path + "/"),
            !FileManager.default.fileExists(atPath: p.root.appendingPathComponent(".git").path)
        else { throw CosetError("Git QA needs a fresh, disposable example") }
        let controller = p.git
        let git = controller.runner
        let root = URL(fileURLWithPath: home)
        let bare = root.appendingPathComponent("Papers.git")
        let peer = GitRunner(folder: root.appendingPathComponent("Other writer"))
        let author = ("A. Writer", "alice@example.invalid")
        func configure(_ repo: GitRunner) throws {
            try repo.run(["config", "core.hooksPath", "/dev/null"])
            try repo.run(["config", "commit.gpgsign", "false"])
            try repo.run(["config", "user.name", author.0])
            try repo.run(["config", "user.email", author.1])
        }
        func shot(_ name: String) async throws {
            try await wait("open \(name)") { window.attachedSheet != nil }
            try await Task.sleep(for: .milliseconds(310))
            guard let sheet = window.attachedSheet else { throw CosetError("Lost \(name) sheet") }
            capture(sheet, name)
        }
        func dismiss() async throws {
            p.sheet = nil
            // AppKit can detach the sheet before SwiftUI clears the previous
            // comparison. Never mistake that result for the next fetch.
            try await wait("dismiss Git sheet") { window.attachedSheet == nil && controller.pullReview == nil }
        }

        window.setFrame(NSRect(x: 0, y: 0, width: 930, height: 575), display: true)
        try await wait("open local example", timeout: 25) {
            p.isConnected && !p.dirty && p.status.int("diskVersion") >= ServiceClient.minimumDiskVersion && p.result != nil
        }
        try git.run(["init", "-b", "main"])
        try configure(git)
        try git.run(["add", "--", "."])
        try git.run(["commit", "-m", "Start the chapter on cosets"])
        p.choosePane(.git)
        try await wait("Git repository") { controller.state.history.count == 1 }
        p.showGit(.remotes)
        try await shot("GitAddRemote")
        try await dismiss()

        try git.run(["init", "--bare", "-b", "main", bare.path])
        try git.addRemote(name: "origin", address: bare.path)
        controller.refresh()
        try await wait("local remote") { controller.remote != nil }
        let file = p.root.appendingPathComponent("sections/counting.tex")
        let text = try String(contentsOf: file, encoding: .utf8)
        let next = text + "\n% Staged proof\n"
        try next.write(to: file, atomically: true, encoding: .utf8)
        try await approveOutside(p)
        try await wait("save in the Git navigator") { controller.state.working.count == 1 && !p.dirty }
        p.changeGitIndex(controller.state.working)
        try await wait("stage a single file") { !controller.busy && controller.state.staged.count == 1 }
        try (next + "% Later edit\n").write(to: file, atomically: true, encoding: .utf8)
        try await approveOutside(p)
        try await wait("two versions of the same file") {
            controller.state.staged.count == 1 && controller.state.working.count == 1 && !p.dirty
        }
        capture(window, "GitNavigator")
        p.showGit(.changes(controller.state.working[0]))
        try await wait("diff against index") { controller.diffText.contains("+% Later edit") }
        try require(!controller.diffText.contains("+% Staged proof"), "Unstaged diff mixed with staged version")
        try await shot("GitChanges")
        controller.view(file: controller.state.staged[0])
        try await wait("diff against HEAD") { controller.diffText.contains("+% Staged proof") }
        try require(!controller.diffText.contains("% Later edit"), "Staged patch contains later edit")
        try await shot("GitStaged")
        try await dismiss()
        try git.commit("Clarify the counting proof", against: controller.state, identity: nil)
        controller.refresh()
        try await wait("commit through index") {
            controller.state.working.count == 1 && controller.state.staged.isEmpty && controller.state.history.count == 2
        }
        p.showGit(.push)
        try await shot("GitPush")
        try await dismiss()
        guard let destination = controller.destination else { throw CosetError("Missing origin") }
        try git.push(to: destination, against: controller.state, track: true)
        try git.run(["clone", bare.path, peer.folder.path])
        try configure(peer)
        let pushed = try String(contentsOf: peer.folder.appendingPathComponent("sections/counting.tex"), encoding: .utf8)
        try require(pushed == next, "Push included uncommitted changes")
        let peerMain = peer.folder.appendingPathComponent("main.tex")
        let paper = try String(contentsOf: peerMain, encoding: .utf8) + "\n% Incoming lemma\n"
        try paper.write(to: peerMain, atomically: true, encoding: .utf8)
        try peer.run(["commit", "-am", "Add a lemma on finite groups"])
        try peer.run(["push"])
        p.fetchGit(destination.remote)
        try await wait("fetch while dirty") { !controller.busy && controller.state.behind == 1 }
        for iteration in 1...3 {
            p.showGit(.fetched)
            let started = Date()
            do {
                try await wait("compare while dirty") {
                    if !controller.busy && !controller.problem.isEmpty { return true }
                    return controller.pullReview != nil && !controller.busy
                }
                try require(controller.problem.isEmpty && controller.pullReview != nil,
                            "Git comparison failed: " + controller.problem)
            } catch {
                if let sheet = window.attachedSheet { capture(sheet, "GitComparisonIssue") }
                output("Comparison \(iteration), panel \(String(describing: p.sheet)), attached \(window.attachedSheet != nil), " +
                       "busy \(controller.busy), branch \(controller.state.branch), behind \(controller.state.behind), " +
                       "destination \(controller.destination != nil), review \(controller.pullReview != nil), \(controller.problem)")
                throw error
            }
            output("Opened Git comparison \(iteration) in \(Int(-started.timeIntervalSinceNow * 1000)) ms")
            try require(controller.pullReview?.blocked(p) != nil, "Dirty checkout allowed pull")
            if iteration == 1 { try await shot("GitDirtyPull") }
            try await dismiss()
        }
        try next.write(to: file, atomically: true, encoding: .utf8)
        try await approveOutside(p)
        try await wait("current worktree clean") { controller.state.changes.isEmpty && !p.dirty }
        p.showGit(.pull)
        try await wait("clean Git comparison") {
            controller.pullReview?.incoming.diff.contains("+% Incoming lemma") == true && !controller.busy
        }
        try await shot("GitPull")
        guard let review = controller.pullReview else { throw CosetError("Incoming commits missing") }
        try require(review.blocked(p) == nil, review.blocked(p) ?? "Pull blocked")
        p.pullGit(review)
        try await wait("fast-forward into editor") {
            !controller.busy && controller.state.head == review.incoming.tip && controller.state.changes.isEmpty
                && p.sheet == nil && window.attachedSheet == nil && p.sources.values.contains(paper)
        }
        try require(p.liveID.isEmpty && controller.state.behind == 0 && controller.problem.isEmpty, "Wrong branch")
        capture(window, "GitClean")
        output("PASS  Git navigator, staged & working diffs, local push, reviewed pull, live editor update")
    }
}
