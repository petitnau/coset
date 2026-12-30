import Foundation

/// A comparison has two independent sets of answers. Git is optional, and
/// a live resolution is never an implicit answer to a Git conflict.
struct MergeUI {
    let source: String
    let target: String
    let token: String
    let record: Bool
    let paper: MergeLayer
    let git: MergeLayer
    let liveAnswers: [String: MergeChoice]
    let gitAnswers: [String: MergeChoice]
    let includeGit: Bool

    var paperRemaining: Int { paper.files.reduce(0) { $0 + $1.remaining(liveAnswers) } }
    var gitRemaining: Int { git.files.reduce(0) { $0 + $1.remaining(gitAnswers) } }
    var remaining: Int { paperRemaining + (includeGit ? gitRemaining : 0) }

    /// Reuse a resolution only if its conflict survives. A Git answer is
    /// additionally scoped to the exact pair of commits it was made against.
    struct Refresh {
        let paper: MergeLayer
        let git: MergeLayer
        let keepLive: Set<String>
        let keepGit: Set<String>
        let resetGit: Bool
        let notice: String

        init(
            _ value: JSON, from: String, to: String, priorGit: String,
            liveKeys: Set<String>, gitKeys: Set<String>
        ) throws {
            guard from != to, value.obj("from")["id"] as? String == from, value.obj("to")["id"] as? String == to,
                !value.str("token").isEmpty
            else { throw CosetError("The branch changed. Open the merge again.") }
            paper = MergeLayer(value.obj("live"))
            git = MergeLayer(value.obj("git"))
            resetGit = priorGit != git.token || !git.available
            keepLive = liveKeys.intersection(paper.keys)
            keepGit = resetGit ? [] : gitKeys.intersection(git.keys)
            let changed = keepLive != liveKeys || keepGit != gitKeys
            notice = changed ? "Changed conflicts need another review." : ""
        }
    }

    struct Conflict: Equatable {
        let git: Bool
        let file: String
        let key: String
    }

    /// Continue in the current layer until it is resolved, then move to
    /// the other layer only if it is included in this merge.
    func nextConflict(showingGit: Bool, after key: String?) -> Conflict? {
        for local in [showingGit, !showingGit] where !local || includeGit {
            let answers = local ? gitAnswers : liveAnswers
            let files = local ? git.files : paper.files
            let open = files.flatMap { file in
                file.keys.filter { answers[$0]?.confirmed != true }
                    .map { Conflict(git: local, file: file.id, key: $0) }
            }
            guard !open.isEmpty else { continue }
            if local == showingGit, let key, let last = open.firstIndex(where: { $0.key == key }) {
                return open[(last + 1) % open.count]
            }
            return open.first
        }
        return nil
    }

    static let reversePrompt = "Discard your choices and compare in the other direction?"
    static let discardPrompt = "Discard merge resolutions?"
    static func applyTitle(record: Bool, includeGit: Bool, liveTarget: String, gitTarget: String) -> String {
        if includeGit && !record { return "Merge into \(gitTarget) in Git" }
        return includeGit ? "Merge Paper & Git" : "Merge into \(liveTarget)"
    }

    static func gitTitle(fastForward: Bool, shared: Bool) -> String {
        if shared { return fastForward ? "Fast-forward shared Git" : "Merge shared Git branches" }
        return fastForward ? "Fast-forward local Git" : "Merge local Git branches"
    }

    var command: JSON? {
        guard source != target, !token.isEmpty, record || includeGit, remaining == 0,
            !includeGit || (git.available && !git.token.isEmpty)
        else { return nil }
        let liveKeys = paper.keys
        var packet: JSON = [
            "op": "mergeBranches", "from": source, "to": target, "token": token,
            "resolutions": liveAnswers.filter { liveKeys.contains($0.key) }.mapValues(\.packet),
        ]
        if includeGit {
            let keys = git.keys
            packet["gitToken"] = git.token
            packet["gitResolutions"] = gitAnswers.filter { keys.contains($0.key) }.mapValues(\.packet)
        }
        return packet
    }

    /// Compare the displayed sequence again on submit. The service then
    /// checks both branch tips (including edits on the other branch).
    struct Session {
        let saved: Bool
        let current: Bool
        let synced: Bool
        let unchanged: Bool

        var hold: String? {
            if !current { return "The active branch or your access changed." }
            if !saved { return "Finish saving and reviewing outside changes first." }
            if !synced { return "Wait for sync to finish." }
            if !unchanged { return "The paper changed. Refresh the comparison." }
            return nil
        }
    }

    static func figure(_ hash: String, from: String = "", to: String = "", gitToken: String? = nil) -> JSON {
        guard let gitToken else { return ["op": "mergeAsset", "hash": hash] }
        return ["op": "mergeGitAsset", "from": from, "to": to, "gitToken": gitToken, "hash": hash]
    }
}

enum VersionAsset {
    /// Live blobs use a Coset digest. A Git object name is a different
    /// identifier, so use the digest returned by the validated Git review.
    static func decode(_ encoded: String, digest: String) throws -> Data {
        var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
        guard !digest.isEmpty, let data = Data(base64Encoded: base64), data.cosetHash == digest else {
            throw CosetError("A figure is incomplete. Refresh the comparison after syncing.")
        }
        return data
    }
}
