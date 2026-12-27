import Foundation

@main
struct GitSmoke {
    static func rejects(_ reason: String, _ action: () throws -> Void) {
        do {
            try action()
            fatalError("Expected Git to reject: \(reason)")
        } catch let error as CosetError {
            precondition(error.message.contains(reason), error.message)
        } catch { fatalError(error.localizedDescription) }
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CosetGit-" + UUID().uuidString)
        let project = root.appendingPathComponent("Research")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = GitRunner(folder: project)
        try git.run(["init", "-b", "main"])
        try git.run(["config", "commit.gpgsign", "false"])
        try git.run(["config", "core.hooksPath", "/dev/null"])
        let chapter = project.appendingPathComponent("chapter")
        try FileManager.default.createDirectory(at: chapter, withIntermediateDirectories: false)
        let nested = try GitRunner(folder: chapter).inspect()
        precondition(nested.nested && !nested.repository)
        let source = project.appendingPathComponent("main.tex")
        let path = "related text.md"
        let second = project.appendingPathComponent(path)
        let identity = ("Tester", "tester@example.invalid")
        func commit(_ runner: GitRunner, _ title: String) throws {
            let state = try runner.inspect()
            try runner.changeIndex(state.working, against: state)
            try runner.commit(title, against: runner.inspect(), identity: identity)
        }
        try "First".write(to: source, atomically: true, encoding: .utf8)
        try "One".write(to: second, atomically: true, encoding: .utf8)
        var s = try git.inspect()
        precondition(s.working.count == 2 && s.staged.isEmpty)
        rejects("Stage changes") { try git.commit("Nothing", against: s, identity: identity) }
        try git.changeIndex(s.working, against: s)
        s = try git.inspect()
        try git.changeIndex(s.staged.filter { $0.path == path }, against: s)
        s = try git.inspect()
        precondition(s.staged.map(\.path) == ["main.tex"] && s.working.map(\.path) == [path])
        try git.commit("First version", against: s, identity: identity)
        s = try git.inspect()
        precondition(s.history.first?.title == "First version" && s.changes.map(\.path) == [path])
        try git.changeIndex(s.working, against: s)
        try "Next".write(to: source, atomically: true, encoding: .utf8)
        try "Two".write(to: second, atomically: true, encoding: .utf8)
        s = try git.inspect()
        precondition(s.staged.count == 1 && s.working.count == 2)
        let shown = try git.diff(s.staged[0])
        let pending = try git.diff(s.working.first { $0.path == path }!)
        precondition(shown.contains("+One") && !shown.contains("+Two"))
        precondition(pending.contains("-One") && pending.contains("+Two"))
        try git.run(["add", "--", path])
        rejects("Staged content changed") { try git.commit("Stale review", against: s, identity: identity) }
        rejects("Staged content changed") { try git.changeIndex(s.staged, against: s) }
        try "One".write(to: second, atomically: true, encoding: .utf8)
        try git.run(["add", "--", path])
        try "Two".write(to: second, atomically: true, encoding: .utf8)
        try git.commit("Staged only", against: s, identity: identity)
        let staged = try git.run(["show", "HEAD:" + path])
        precondition(staged == "One")
        s = try git.inspect()
        precondition(s.working.count == 2 && s.staged.isEmpty)
        try git.changeIndex(s.working, against: s)
        try "Three".write(to: second, atomically: true, encoding: .utf8)
        s = try git.inspect()
        try git.changeIndex(s.staged, against: s)
        let preserved = try String(contentsOf: second, encoding: .utf8)
        precondition(preserved == "Three")
        try commit(git, "Both")
        s = try git.inspect()
        precondition(s.changes.isEmpty)
        let bare = root.appendingPathComponent("other project.git").path
        let backup = root.appendingPathComponent("backup.git").path
        for repo in [bare, backup] { try git.run(["init", "--bare", "-b", "main", repo]) }
        for address in ["-bad", "ext::something", "https://token@host/private", "https://example.com/x?token=bogus",
                        "http://host/example", "ssh://git:password@host/test", "https://example.org/a\nb"] {
            rejects("HTTPS") { try git.addRemote(name: "origin", address: address) }
        }
        for address in ["https://example.org/a.git", "git@example.org:user/repo.git", "ssh://git@host:2222/foo",
                        "file:///tmp/test.git", bare] {
            precondition(GitRemote.validURL(address))
        }
        precondition(!GitRemote.sanitized("fatal: 'https://me:secret@example.com/repo?secret'").contains("secret"))
        rejects("Use letters") { try git.addRemote(name: "--help", address: bare) }
        try git.addRemote(name: "archive", address: backup)
        try git.addRemote(name: "origin", address: bare)
        rejects("already has") { try git.addRemote(name: "origin", address: bare) }
        s = try git.inspect()
        let main = s.destination()!
        let firstPush = try git.outgoing(to: main, against: s)
        precondition(!firstPush.tracked && firstPush.count == 3 && firstPush.commits.count == 3)
        precondition(s.remotes.count == 2 && main.label == "origin/main" && s.upstream == nil)
        try git.run(["config", "remote.origin.push", "refs/heads/*:refs/heads/*"])
        try git.run(["branch", "never-push"])
        try git.run(["config", "remote.origin.mirror", "true"])
        rejects("mirror") { try git.push(to: main, against: s, track: true) }
        try git.run(["config", "--unset", "remote.origin.mirror"])
        try git.run(["remote", "set-url", "--push", "origin", backup])
        rejects("remote changed") { try git.push(to: main, against: s, track: true) }
        try git.run(["config", "--unset", "remote.origin.pushurl"])
        try git.run(["remote", "set-url", "--add", "--push", "origin", bare])
        try git.run(["remote", "set-url", "--add", "--push", "origin", backup])
        let multi = try git.inspect()
        rejects("single HTTPS") { try git.push(to: multi.destination()!, against: multi, track: true) }
        try git.run(["config", "--unset-all", "remote.origin.pushurl"])
        rejects("valid Git branch") {
            let invalid = GitDestination(remote: main.remote, branch: "other:main")
            try git.push(to: invalid, against: s, track: false)
        }
        try git.push(to: main, against: s, track: true)
        s = try git.inspect()
        let sent = try git.run(["ls-remote", "--heads", "origin"])
        precondition(!sent.contains("never-push") && sent.contains("refs/heads/main"))
        precondition(s.tracking == "origin/main" && s.ahead == 0 && s.history.count == 3)
        let pushed = try git.outgoing(to: main, against: s)
        precondition(pushed.tracked && pushed.count == 0)
        let checkout = root.appendingPathComponent("Coauthor")
        try git.run(["clone", bare, checkout.path])
        let peer = GitRunner(folder: checkout)
        try peer.run(["config", "commit.gpgsign", "false"])
        try peer.run(["config", "core.hooksPath", "/dev/null"])
        try "By coauthor".write(to: checkout.appendingPathComponent("main.tex"), atomically: true, encoding: .utf8)
        try commit(peer, "Coauthor update")
        try peer.run(["push"])
        try "Local".write(to: source, atomically: true, encoding: .utf8)
        try git.run(["add", "--", "main.tex"])
        try "Later".write(to: source, atomically: true, encoding: .utf8)
        let savedRef = try git.run(["rev-parse", "--verify", "refs/heads/never-push"])
        try git.run(["config", "--add", "remote.origin.fetch", "+refs/heads/main:refs/heads/never-push"])
        try git.fetch(main.remote)
        let stillLocal = try git.run(["rev-parse", "--verify", "refs/heads/never-push"])
        precondition(savedRef == stillLocal)
        try git.run(["config", "--unset", "remote.origin.fetch", "never-push"])
        let incoming = try git.incoming(from: main, against: s)
        let original = try String(contentsOf: source, encoding: .utf8)
        let index = try git.run(["show", ":main.tex"])
        precondition(original == "Later" && index == "Local" && s.head == incoming.base.head)
        precondition(incoming.count == 1 && incoming.canAdvance && incoming.base.behind == 1)
        precondition(incoming.commits.first?.title == "Coauthor update" && incoming.diff.contains("+By coauthor"))
        try git.run(["restore", "--source=HEAD", "--staged", "--worktree", "--", "main.tex"])
        try git.fetch(main.remote, branch: main.branch)
        // The actual fast-forward is owned by the folder service and tested separately.
        try git.run(["merge", "--ff-only", incoming.tip])
        let body = try String(contentsOf: source, encoding: .utf8)
        precondition(body == "By coauthor")
        rejects("branch changed") { try git.push(to: main, against: s, track: false) }
        try FileManager.default.removeItem(at: second)
        try commit(git, "Remove note")
        s = try git.inspect()
        precondition(s.changes.isEmpty && s.ahead == 1 && s.history.count == 5)
        let sending = try git.outgoing(to: main, against: s)
        precondition(sending.count == 1 && sending.commits.first?.title == "Remove note")
        let other = GitDestination(remote: s.remotes.first { $0.name == "archive" }!, branch: "drafts/math")
        try git.push(to: other, against: s, track: false)
        s = try git.inspect()
        precondition(s.upstream == main)
        try "Another".write(to: checkout.appendingPathComponent("main.tex"), atomically: true, encoding: .utf8)
        try commit(peer, "Competing commit")
        try peer.run(["push"])
        try git.fetch(main.remote, branch: main.branch)
        let split = try git.incoming(from: main, against: s)
        precondition(split.diverged && !split.canAdvance && split.count == 1 && split.outgoing == 1)
        rejects("remote has other commits") { try git.push(to: main, against: s, track: true) }
        try git.push(to: other, against: s, track: true)
        s = try git.inspect()
        precondition(s.upstream == other && s.destination() == other && s.tracking == "archive/drafts/math")
        precondition(s.destination(for: "origin") == main && s.ahead == 0 && s.behind == 0)
        let unchanged = try git.incoming(from: other, against: s)
        precondition(unchanged.count == 0 && !unchanged.canAdvance && !unchanged.diverged)
        let literal = ":(glob)*.tex"
        for file in [literal, "-v.tex"] {
            try file.write(to: project.appendingPathComponent(file), atomically: true, encoding: .utf8)
        }
        s = try git.inspect()
        try git.changeIndex(s.working.filter { $0.path == literal }, against: s)
        s = try git.inspect()
        precondition(s.staged.map(\.path) == [literal] && s.working.map(\.path) == ["-v.tex"])
        try git.run(["switch", "-c", "alternate"])
        rejects("branch changed") { try git.changeIndex(s.staged, against: s) }
        try git.run(["switch", "--detach"])
        s = try git.inspect()
        precondition(s.branch.isEmpty && s.blocked != nil)
        rejects("named Git branch") { try git.commit("Detached", against: s, identity: identity) }
        print("PASS  Git index, mixed edits, remotes, explicit push, safe fetch, incoming and divergent history")
    }
}
