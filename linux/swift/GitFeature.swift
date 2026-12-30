import Foundation

extension Revision {
    fileprivate var wire: JSON { ["id": id, "title": title, "author": author, "when": when] }
}

extension GitState {
    fileprivate var wire: JSON {
        let files = changes.map { file -> JSON in
            [
                "id": file.id, "path": file.path, "description": file.description,
                "area": file.staged ? "staged" : file.area == .working ? "working" : "conflict",
            ]
        }
        let addresses = remotes.map { remote -> JSON in
            [
                "name": remote.name, "fetch": remote.fetchAddress, "push": remote.pushAddress,
                "target": destination(for: remote.name)?.branch ?? "",
            ]
        }
        return [
            "repository": repository, "nested": nested, "branch": branch, "head": head,
            "indexReview": Data(indexIdentity.utf8).cosetHash,
            "tracking": tracking, "ahead": ahead, "behind": behind, "author": author, "email": identity,
            "changes": files, "history": history.map(\.wire), "remotes": addresses,
            "preferred": preferredRemote?.name ?? "", "trackingBranches": trackingBranches,
            "blocked": blocked ?? "", "installed": GitRunner.installed,
        ]
    }
}

/// Keep the exact inspected Git objects on the Swift side. Widget selections
/// reference these objects by id. Commands never accept arbitrary Git flags,
/// paths to stage, revisions to show or a caller-supplied push specification.
final class GitFeature {
    private static let lock = NSLock()
    private static var contexts = [String: GitFeature]()
    private let serial = NSLock()
    private let runner: GitRunner
    private var base = GitState()
    private var token = ""
    private var outgoing: (nonce: String, target: GitDestination)?

    private init(_ folder: URL) { runner = GitRunner(folder: folder) }

    static func call(_ v: JSON) throws -> JSON {
        let session = v.str("session")
        guard !session.isEmpty else { throw CosetError("Open the Git panel.") }
        if v.str("op") == "close" {
            lock.withLock { _ = contexts.removeValue(forKey: session) }
            return [:]
        }
        let context: GitFeature = try lock.withLock {
            if let stored = contexts[session] { return stored }
            guard v.str("op") == "inspect", let url = try WorkingFolder(URL(fileURLWithPath: v.str("path"))).url
            else {
                throw CosetError("Refresh Git before continuing.")
            }
            let created = GitFeature(url)
            contexts[session] = created
            return created
        }
        return try context.serial.withLock { try context.perform(v) }
    }

    private func inspect() throws -> JSON {
        token = ""
        outgoing = nil
        base = try runner.inspect()
        token = UUID().uuidString
        var result = base.wire
        result["token"] = token
        return result
    }

    private func file(_ id: String) throws -> GitFile {
        guard let file = base.changes.first(where: { $0.id == id }) else {
            throw CosetError("This file is no longer in the list. Refresh Git.")
        }
        return file
    }
    private func perform(_ v: JSON) throws -> JSON {
        let op = v.str("op")
        guard v.str("path") == runner.folder.path else { throw CosetError("Reopen the project folder.") }
        if op == "inspect" { return try inspect() }
        guard !token.isEmpty, v.str("token") == token else {
            throw CosetError("Refresh Git and review the current changes.")
        }
        let value = v.str("id")
        switch op {
        case "init":
            let state = try runner.inspect()
            guard GitRunner.installed, !state.repository, !state.nested, !base.repository else {
                throw CosetError("Check that Git is installed and this folder is outside other repositories.")
            }
            try runner.run(["init", "-b", "main"])
        case "diff":
            if v.flag("commit") {
                guard let revision = base.history.first(where: { $0.id == value }) else {
                    throw CosetError("Select a commit in the current history.")
                }
                return ["text": try runner.diff(revision)]
            }
            return ["text": try runner.diff(file(value))]
        case "index":
            let selected = try (v["files"] as? [String] ?? []).map(file)
            try runner.changeIndex(selected, against: base)
        case "commit":
            let name = v.str("author").trimmingCharacters(in: .whitespacesAndNewlines)
            let email = v.str("email").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !email.isEmpty,
                (name + email).rangeOfCharacter(from: .controlCharacters) == nil
            else {
                throw CosetError("Enter the name and email for this commit.")
            }
            if v.flag("shared") {
                return ["request": base.sharedCommit(message: v.str("message"), author: name, email: email)]
            }
            try runner.commit(v.str("message"), against: base, identity: (name, email))
        case "addRemote":
            try runner.addRemote(
                name: v.str("name").trimmingCharacters(in: .whitespacesAndNewlines),
                address: v.str("address").trimmingCharacters(in: .whitespacesAndNewlines))
        case "fetch", "outgoing", "push", "incoming":
            guard let remote = base.remotes.first(where: { $0.name == v.str("remote") }) else {
                throw CosetError("Select a Git remote.")
            }
            let target = GitDestination(remote: remote, branch: v.str("branch"))
            if op == "fetch" {
                try runner.fetch(remote)
            } else if op == "outgoing" {
                let info = try runner.outgoing(to: target, against: base)
                let nonce = UUID().uuidString
                outgoing = (nonce, target)
                return [
                    "nonce": nonce, "label": target.label, "count": info.count, "tracked": info.tracked,
                    "commits": info.commits.map(\.wire), "address": remote.pushAddress,
                ]
            } else if op == "push" {
                guard let plan = outgoing, plan.nonce == v.str("nonce"), plan.target == target else {
                    throw CosetError("Review the outgoing commits and destination again.")
                }
                outgoing = nil
                try runner.push(to: target, against: base, track: v.flag("track"))
            } else {
                if v.flag("fetch") { try runner.fetch(remote, branch: target.branch) }
                let info = try runner.incoming(from: target, against: base)
                var result: JSON = [
                    "label": target.label, "address": remote.fetchAddress, "count": info.count,
                    "outgoing": info.outgoing, "commits": info.commits.map(\.wire),
                    "text": info.diff, "diverged": info.diverged, "clean": info.base.changes.isEmpty,
                ]
                if let packet = info.request(sequence: v.int("seq")) { result["packet"] = packet }
                return result
            }
        default: throw CosetError("Unknown Git action.")
        }
        return try inspect()
    }
}
