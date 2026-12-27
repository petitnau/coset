import AppKit

extension QA {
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
            try await wait("dismiss Git sheet") { window.attachedSheet == nil }
        }

        window.setFrame(NSRect(x: 0, y: 0, width: 930, height: 575), display: true)
        try await wait("open local example", timeout: 25) {
            p.isConnected && !p.dirty && p.status.int("diskVersion") == 13 && p.result != nil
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
