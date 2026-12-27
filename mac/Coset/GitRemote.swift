import Foundation

struct GitRemote: Identifiable, Hashable {
    let name: String
    let fetchURLs: [String]
    let pushURLs: [String]
    var id: String { name }
    var fetchAddress: String { Self.sanitized(fetchURLs.first ?? "") }
    var pushAddress: String { Self.sanitized(pushURLs.first ?? "") }

    static func sanitized(_ text: String) -> String {
        text.replacingOccurrences(
            of: #"(?i)(https?://)[^/\s]*@"#, with: "$1", options: .regularExpression
        ).replacingOccurrences(
            of: #"(?i)([a-z][a-z0-9+.-]*://)[^/\s]*:[^/\s]*@"#, with: "$1", options: .regularExpression
        ).replacingOccurrences(
            of: #"(?i)([a-z][a-z0-9+.-]*://[^\s?#'"]+)[?#][^\s'"]*"#, with: "$1", options: .regularExpression)
    }

    static func validName(_ name: String) -> Bool {
        name.range(of: #"^[a-zA-Z0-9_][a-zA-Z0-9._-]*$"#, options: .regularExpression) != nil
            && !name.contains("..") && !name.hasSuffix(".") && !name.hasSuffix(".lock")
            && name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func validURL(_ value: String) -> Bool {
        guard !value.isEmpty, value.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
        #if os(Windows)
        if WindowsPaths.local(value) { return true }
        #else
        if value.hasPrefix("/") { return true }
        #endif
        if value.hasPrefix("file:///"), let url = URL(string: value), url.isFileURL,
           url.query == nil, url.fragment == nil { return true }
        if value.hasPrefix("https://") || value.hasPrefix("ssh://") {
            guard let url = URLComponents(string: value), let host = url.host, !host.isEmpty,
                !host.hasPrefix("-"), !url.path.isEmpty, url.query == nil, url.fragment == nil,
                url.password == nil, url.user == nil || url.scheme == "ssh",
                value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return false }
            return true
        }
        // Git's scp-style SSH syntax. Avoid remote-helper commands such as ext::.
        return value.range(
            of: #"^(?:[A-Za-z0-9_][A-Za-z0-9_.-]*@)?[A-Za-z0-9_][A-Za-z0-9_.-]*:[^:\s][^\s]*$"#,
            options: .regularExpression) != nil && !value.contains("://")
    }

    func check(push: Bool) throws {
        guard Self.validName(name) else { throw CosetError("Use a simple remote name, such as origin.") }
        let urls = push ? pushURLs : fetchURLs
        guard urls.count == 1, let url = urls.first, Self.validURL(url) else {
            throw CosetError("Use a single HTTPS, SSH or local repository address without a password or token.")
        }
    }
}

struct GitDestination: Hashable {
    let remote: GitRemote
    let branch: String
    var label: String { "\(remote.name)/\(branch)" }
    var trackingRef: String { "refs/remotes/" + label }
    var remoteRef: String { "refs/heads/" + branch }
}

struct GitIncoming {
    let base: GitState
    let target: GitDestination
    let tip: String
    let outgoing: Int
    let count: Int
    let commits: [Revision]
    let diff: String
    var canAdvance: Bool { count > 0 && outgoing == 0 }
    var diverged: Bool { count > 0 && outgoing > 0 }
    func request(sequence: Int) -> JSON? {
        guard canAdvance, let address = target.remote.fetchURLs.first else { return nil }
        return ["op": "pullGit", "seq": sequence, "branch": base.branch, "head": base.head,
                "remote": target.remote.name, "address": address, "remoteBranch": target.branch, "tip": tip]
    }
}

struct PullReview {
    let incoming: GitIncoming
    let liveID: String
    let sequence: Int
    let shared: Bool
}

struct GitOutgoing {
    let tracked: Bool
    let count: Int
    let commits: [Revision]
}

extension GitRunner {
    func remotes() throws -> [GitRemote] {
        try run(["remote"]).split(separator: "\n").map { line in
            let name = String(line)
            func addresses(push: Bool) -> [String] {
                guard GitRemote.validName(name) else { return [] }
                let args = ["remote", "get-url", "--all"] + (push ? ["--push"] : []) + [name]
                return (try? run(args).split(separator: "\n").map(String.init)) ?? []
            }
            return GitRemote(name: name, fetchURLs: addresses(push: false), pushURLs: addresses(push: true))
        }
    }

    func addRemote(name: String, address: String) throws {
        guard GitRemote.validName(name) else {
            throw CosetError("Use letters, numbers, underscores, dots or hyphens for the remote name.")
        }
        guard GitRemote.validURL(address) else {
            throw CosetError("Use an HTTPS or SSH address without embedded credentials, or an absolute local path.")
        }
        let state = try inspect()
        guard state.repository else { throw CosetError("Open a Git repository first.") }
        guard !state.remotes.contains(where: { $0.name == name }) else {
            throw CosetError("This project already has a remote named \(name).")
        }
        try run(["remote", "add", name, address])
    }

    private func verify(_ remote: GitRemote, in state: GitState, push: Bool) throws {
        try remote.check(push: push)
        guard state.repository, state.remotes.contains(remote) else {
            throw CosetError("The remote changed. Check its address and try again.")
        }
    }

    private func verify(_ target: GitDestination, in state: GitState, push: Bool) throws {
        try verify(target.remote, in: state, push: push)
        guard !target.branch.hasPrefix("-"), target.branch != "HEAD", !target.branch.isEmpty,
            !target.branch.contains("\0"), (try? run(["check-ref-format", target.remoteRef])) != nil
        else { throw CosetError("Enter a valid Git branch name.") }
    }

    private func transfer(_ args: [String]) throws {
        do {
            try run(args, extra: ["GIT_ALLOW_PROTOCOL": "https:ssh:file"])
        } catch let error as CosetError {
            if error.message.contains("non-fast-forward") || error.message.contains("fetch first") {
                throw CosetError("The remote has other commits. Fetch and review them before pushing.")
            }
            if ["Authentication failed", "terminal prompts disabled", "Permission denied", "could not read Username"]
                .contains(where: { error.message.contains($0) })
            {
                throw CosetError("Git couldn’t authenticate. Check this Mac’s Git credentials or SSH key and try again.")
            }
            throw error
        }
    }

    // Only remote-tracking refs may be written by Fetch. Ignore any broad
    // fetch refspecs configured in the project (including mirror defaults).
    func fetch(_ remote: GitRemote, branch: String? = nil) throws {
        let state = try inspect()
        try verify(remote, in: state, push: false)
        if let branch { try verify(GitDestination(remote: remote, branch: branch), in: state, push: false) }
        let pattern = branch ?? "*"
        try transfer([
            "fetch", "--atomic", "--no-tags", "--no-prune", "--no-recurse-submodules", "--no-write-fetch-head",
            "--no-auto-maintenance", "--refmap=", "--", remote.name,
            "+refs/heads/\(pattern):refs/remotes/\(remote.name)/\(pattern)",
        ])
    }

    // No network access while choosing a push destination. A distinct push
    // URL has no trusted tracking tip, so show the local branch history.
    func outgoing(to target: GitDestination, against base: GitState) throws -> GitOutgoing {
        try verify(target, in: base, push: true)
        guard !base.head.isEmpty else { throw CosetError("Make a commit before pushing.") }
        let sameURL = target.remote.pushURLs == target.remote.fetchURLs
        let tip = sameURL
            ? try run(["rev-parse", "--verify", "--quiet", target.trackingRef + "^{commit}"], accept: [0, 1]) : ""
        let range = tip.isEmpty ? base.head : tip + ".." + base.head
        let count = try run(["rev-list", "--count", range, "--"])
        guard let total = Int(count) else { throw CosetError("Couldn’t read this branch’s history.") }
        return GitOutgoing(tracked: !tip.isEmpty, count: total, commits: try tip.isEmpty ? base.history : log(range))
    }

    func push(to target: GitDestination, against base: GitState, track: Bool) throws {
        let state = try inspect()
        try state.checkBranch(base)
        try verify(target, in: state, push: true)
        guard !state.head.isEmpty else { throw CosetError("Make a commit before pushing.") }
        let mirror = try run(["config", "--bool", "--get", "remote.\(target.remote.name).mirror"], accept: [0, 1])
        guard mirror != "true" else { throw CosetError("Choose a remote that isn’t configured as a mirror.") }
        // Never let push.default, remote.*.push or a moving HEAD choose what to send.
        try transfer([
            "push", "--no-follow-tags", "--recurse-submodules=no", "--", target.remote.name,
            state.head + ":" + target.remoteRef,
        ])
        if track && state.upstream != target {
            do {
                try run(["branch", "--set-upstream-to=\(target.trackingRef)", "--", state.branch])
            } catch {
                throw CosetError("Pushed to \(target.label), but Git couldn’t set the upstream for \(state.branch).")
            }
        }
    }

    func incoming(from target: GitDestination, against base: GitState) throws -> GitIncoming {
        let state = try inspect()
        try state.checkBranch(base)
        try verify(target, in: state, push: false)
        guard !state.head.isEmpty else { throw CosetError("Make a first local commit before pulling.") }
        let tip = try run(["rev-parse", "--verify", "--quiet", target.trackingRef + "^{commit}"], accept: [0, 1])
        guard !tip.isEmpty else { throw CosetError("Fetch \(target.label) first.") }
        let counts = try run(["rev-list", "--left-right", "--count", state.head + "..." + tip, "--"])
            .split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
        guard counts.count == 2 else { throw CosetError("Git couldn’t compare these branches.") }
        let revisions = counts[1] > 0 ? try log(state.head + ".." + tip) : []
        var diff = ""
        if counts[1] > 0 {
            // On divergent branches show only their edits when a common base exists.
            let common = try run(["merge-base", state.head, tip], accept: [0, 1])
            if !common.isEmpty {
                diff = preview(try run(["diff"] + diffOptions + [common, tip, "--"], trim: false))
            }
        }
        return GitIncoming(base: state, target: target, tip: tip, outgoing: counts[0],
                           count: counts[1], commits: revisions, diff: diff)
    }
}
