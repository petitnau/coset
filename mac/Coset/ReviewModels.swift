import Foundation
#if os(Linux) || os(Windows)
    import Crypto
#else
    import CryptoKit
#endif

struct SuggestionAnchor: Equatable, Codable {
    let file: String
    let mark: AnchorPair
    let original: String
    var last: String?
    var ambiguous: Bool?
}

struct ReviewNote: Equatable {
    let id: String
    let username: String
    var author: String { username.isEmpty ? "Local" : "@" + username }
    let time: Int
    let text: String
    let mentions: [ReviewMention]
    init(_ data: JSON) {
        id = data.str("id")
        username = data.str("author")
        time = data.int("time")
        text = data.str("text")
        mentions = ReviewMention.parse(text)
    }
}

struct Suggestion: Identifiable, Equatable {
    let id: String
    let anchor: SuggestionAnchor
    let replacement: String
    let note: ReviewNote
    let replies: [ReviewNote]
    let reviewers: [ReviewNote]
    let state: String
    let version: String
    let round: String
    let tracked: Bool
    let diverged: Bool
    let movedBy: ReviewNote?
    let originalQuote: String?
    var pending: Bool { state == "open" }
    var isComment: Bool { anchor.original.sameSource(as: replacement) }
    var lastActivity: Int {
        max(note.time, movedBy?.time ?? 0, replies.last?.time ?? 0, reviewers.last?.time ?? 0)
    }
    var decision: String? {
        guard !reviewers.isEmpty else { return nil }
        let people = Set(reviewers.map(\.author)).sorted().joined(separator: ", ")
        return (pending ? "Reopened" : title) + " by " + people
    }
    var title: String {
        if state == "accepted" { return "Accepted" }
        if state == "withdrawn" { return "Withdrawn" }
        if state == "closed" { return isComment ? "Resolved" : "Rejected" }
        if diverged { return "Revised offline" }
        if isComment { return "Comment" }
        return anchor.original.isEmpty ? "Insertion" : replacement.isEmpty ? "Deletion" : "Replacement"
    }
    init(_ value: JSON) {
        id = value.str("id")
        let data = value.obj("proposal")
        let placement = value.obj("placement")
        originalQuote = placement["from"] as? String
        movedBy = originalQuote == nil ? nil : ReviewNote(placement)
        anchor = SuggestionAnchor(
            file: value.str("file"), mark: AnchorPair(data), original: data.str("original"),
            last: data["last"] as? String, ambiguous: placement["ambiguous"] as? Bool)
        replacement = data.str("replacement")
        note = ReviewNote(data.obj("note"))
        replies = value.array("replies").map(ReviewNote.init)
        reviewers = value.array("reviewers").map(ReviewNote.init)
        state = value.str("state")
        version = value.str("version")
        round = value.str("round")
        tracked = value.flag("tracked")
        diverged = value.flag("diverged")
    }
}

extension Suggestion {
    func edit(at range: NSRange, viewer: String) -> ProposedEdit? {
        guard pending, !isComment, !diverged else { return nil }
        return ProposedEdit(
            id: id, range: range, replacement: replacement, author: note.author,
            editable: tracked && note.username == viewer,
            hasDiscussion: !note.text.isEmpty || !replies.isEmpty)
    }
}

/// A reply from an offline coauthor can arrive out of chronological order.
/// Remember the IDs we saw, even when the latest timestamp is unchanged.
struct ReviewReceipt: Codable {
    let version: String
    var replies: Set<String>
    var decisions: Set<String>?

    init(version: String = "", replies: Set<String> = [], decisions: Set<String>? = nil) {
        self.version = version
        self.replies = replies
        self.decisions = decisions
    }

    func newReplies(_ row: Suggestion, viewer: String) -> [ReviewNote] {
        row.replies.filter { $0.username != viewer && !replies.contains($0.id) }
    }

    func unread(_ row: Suggestion, viewer: String) -> Bool {
        let other = (row.movedBy?.username ?? row.note.username) != viewer || row.anchor.ambiguous == true
        if row.pending && other && row.version != version { return true }
        if !newReplies(row, viewer: viewer).isEmpty { return true }
        guard !row.reviewers.isEmpty, !viewer.isEmpty,
            row.pending || row.note.username == viewer || row.replies.contains(where: { $0.username == viewer })
        else { return false }
        let known = decisions ?? []
        return row.reviewers.contains { $0.username != viewer && !known.contains($0.id) }
    }

    func reading(_ row: Suggestion, viewer: String) -> Self {
        var ids = replies
        ids.formUnion(row.replies.lazy.filter { $0.username != viewer }.map(\.id))
        return Self(version: row.version, replies: ids, decisions: Set(row.reviewers.map(\.id)))
    }
}

/// Drafts belong to an unlocked account and never enter a shared document.
/// Preserve the original Mac file format when no additional context is needed.
struct ReviewDraftCipher {
    private let key: SymmetricKey

    init(account: Account, scope: String) {
        key = account.reviewDraftKey(scope)
    }

    func seal(_ data: Data, context: Data = Data()) throws -> Data {
        try ChaChaPoly.seal(data, using: key, authenticating: context).combined
    }

    func open(_ data: Data, context: Data = Data()) throws -> Data {
        try ChaChaPoly.open(ChaChaPoly.SealedBox(combined: data), using: key, authenticating: context)
    }
}
