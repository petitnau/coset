import AppKit

extension PullReview {
    func blocked(_ p: Project) -> String? {
        let state = p.git.state
        let current = state.head == incoming.base.head && state.branch == incoming.base.branch
            && state.remotes.contains(incoming.target.remote)
            && liveID == p.liveID && sequence == p.status.int("seq") && shared == p.shared
        return p.gitUI.pullHold(
            incoming: incoming.count, diverged: incoming.diverged, packet: incoming.request(sequence: sequence) != nil,
            reviewer: p.reviewer, current: current, clean: state.changes.isEmpty,
            warnings: !p.reviews.isEmpty || !p.warnings.isEmpty, synced: !p.shared || p.synced)
    }
}

extension Project {
    var sharedGit: SharedGitUI {
        let data = status.obj("sharedGit")
        let index = data.obj("draft").isEmpty ? "" : Data(git.state.indexIdentity.utf8).cosetHash
        return SharedGitUI(data: data, localHead: git.state.head, reviewer: reviewer, indexReview: index)
    }

    func sendGit(_ request: JSON, done: ((JSON) -> Void)? = nil) {
        guard !git.busy, !switchingBranch, !checkoutBlocked else { return }
        let draft = liveID
        let room = sync.str("room")
        git.busy = true
        git.problem = ""
        service.send(request) { [weak self] result in
            guard let self else { return }
            self.git.busy = false
            self.git.refresh()
            guard self.liveID == draft, self.sync.str("room") == room else { return }
            switch result {
            case .success(let reply): done?(reply)
            case .failure(let error): self.git.problem = error.localizedDescription
            }
        }
    }

    func reviewSharedGit() {
        let feature = sharedGit
        guard !feature.action.isEmpty, let window else { return }
        let draft = liveID
        let room = sync.str("room")
        func confirm(_ plan: JSON?) {
            let alert = NSAlert()
            alert.messageText = plan == nil ? "Get Shared Git History?" : "Share Git History?"
            alert.informativeText = plan.map(SharedGitUI.confirmation) ?? SharedGitUI.followInfo
            alert.addButton(withTitle: plan == nil ? "Get History" : "Share History")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self, response == .alertFirstButtonReturn, self.liveID == draft,
                      self.sync.str("room") == room else { return }
                if let plan {
                    self.sendGit(["op": "shareGit", "token": plan.str("token")])
                } else {
                    self.sendGit(["op": "followGit"])
                }
            }
        }
        switch feature.action {
        case "previewGitUpdate", "previewGitShare":
            sendGit(["op": feature.action]) { [weak self] plan in
                guard !plan.str("token").isEmpty else { return }
                if plan["shared"] != nil {
                    self?.showGit(.incoming(plan))
                } else {
                    confirm(plan)
                }
            }
        case "followGit": confirm(nil)
        default: sendGit(["op": feature.action])
        }
    }

    var gitUI: GitUI {
        GitUI(
            busy: git.busy, switching: switchPending || switchingBranch || checkoutBlocked || git.state.nested,
            saved: isConnected && !dirty && syncError.isEmpty && !joinInProgress,
            outside: !externalChanges.isEmpty, blocked: git.state.blocked, collaboration: sharedGit)
    }

    func showGit(_ panel: GitPanel) {
        guard !git.busy, sheet == nil, !switchingBranch else { return }
        git.problem = ""
        git.info = ""
        git.panel = panel
        sheet = .git
    }

    func changeGitIndex(_ files: [GitFile], done: (() -> Void)? = nil) {
        guard let first = files.first, gitUI.changeIndex else { return }
        let base = git.state
        let live = liveID
        let seq = status.int("seq")
        let change = { [weak self] in
            guard let self, self.gitUI.changeIndex else { return }
            let outside = Set(self.externalChanges.flatMap { [$0.path, $0.originalPath] })
            if let reason = GitUI.indexHold(
                staging: !first.staged, outsidePaths: outside, selected: files.map(\.path),
                sameDraft: live == self.liveID, sameSequence: seq == self.status.int("seq"))
            {
                self.git.problem = reason
                if live != self.liveID || seq != self.status.int("seq") { self.git.refresh() }
                return
            }
            self.git.execute("", work: { try $0.changeIndex(files, against: base) }) {
                if first.staged && self.git.state.staged.isEmpty && self.sharedGit.waiting {
                    self.sendGit(["op": "retryGit"])
                }
                done?()
            }
        }
        if first.staged { change() } else { saveNow(change) }
    }

    func fetchGit(_ remote: GitRemote) {
        git.execute("", work: { try $0.fetch(remote) }) { [weak self] in self?.notify("Fetched \(remote.name)") }
    }

    func compareGit(_ target: GitDestination, against base: GitState, fetch: Bool) {
        let live = liveID
        git.perform({ runner in
            if fetch { try runner.fetch(target.remote, branch: target.branch) }
            return try runner.incoming(from: target, against: base)
        }) { [weak self] incoming in
            guard let self, live == self.liveID else { return }
            self.git.state = incoming.base
            self.git.pullReview = PullReview(incoming: incoming, liveID: live,
                                              sequence: self.status.int("seq"), shared: self.shared)
        }
    }

    func pullGit(_ review: PullReview) {
        guard !git.busy else { return }
        flushDeferred()
        if let reason = review.blocked(self) {
            git.problem = reason
            return
        }
        let incoming = review.incoming
        let target = incoming.target
        guard let request = incoming.request(sequence: review.sequence) else { return }
        git.busy = true
        git.problem = ""
        git.info = ""
        // The folder writer flushes first, then checks the sequence and both
        // refs immediately before advancing. No network request after review.
        service.send(request) { [weak self] result in
            guard let self else { return }
            self.git.busy = false
            self.git.refresh()
            switch result {
            case .success(let value):
                self.status = value.obj("status")
                self.flushDeferred()
                self.sheet = nil
                self.git.problem = value.str("warning")
                if self.git.problem.isEmpty { self.notify("Pulled \(target.label)") }
            case .failure(let error): self.git.problem = error.localizedDescription
            }
        }
    }
}
