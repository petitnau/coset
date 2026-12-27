import Foundation

/// Local read receipts never enter the shared document. The only persisted
/// values are opaque thread, revision, decision and reply IDs. A late reply can
/// arrive in the middle of a conversation after an offline session.
final class ReviewInbox {
    private typealias Receipt = ReviewReceipt
    private var seen = [String: Receipt]()
    private var unread = Set<String>()
    private var scope = ""
    private var viewer = ""
    private var key = ""
    private let prefs: UserDefaults

    init(defaults: UserDefaults = .standard) { prefs = defaults }

    func newReplies(_ row: Suggestion) -> [ReviewNote] {
        (seen[row.id] ?? Receipt()).newReplies(row, viewer: viewer)
    }

    func refresh(_ rows: [Suggestion], scope: String, viewer: String, changed: Set<String>? = nil) -> Set<String> {
        let switched = self.scope != scope || self.viewer != viewer || key.isEmpty
        if switched {
            self.scope = scope
            self.viewer = viewer
            key = "review.seen.v1." + Data((viewer + "/" + scope).utf8).cosetHash
            seen =
                prefs.data(forKey: key).flatMap { try? JSONDecoder().decode([String: Receipt].self, from: $0) }
                ?? [:]
        }
        let delta = switched ? nil : changed
        if let delta { unread.subtract(delta) } else { unread.removeAll(keepingCapacity: true) }
        for row in rows where delta?.contains(row.id) != false {
            if (seen[row.id] ?? Receipt()).unread(row, viewer: viewer) { unread.insert(row.id) }
        }
        return unread
    }

    func read(_ rows: [Suggestion]) -> Set<String> {
        guard !key.isEmpty else { return [] }
        var changed = false
        for row in rows where unread.remove(row.id) != nil {
            seen[row.id] = (seen[row.id] ?? Receipt()).reading(row, viewer: viewer)
            changed = true
        }
        if changed, let data = try? JSONEncoder().encode(seen) { prefs.set(data, forKey: key) }
        return unread
    }
}

extension Project {
    func refreshReviewInbox(changed: Set<String>? = nil) {
        let room = remote?.id ?? sync.str("room")
        let scope = (room.isEmpty ? key : room) + "/" + liveID
        let unread = reviewInbox.refresh(suggestions, scope: scope, viewer: sync.str("username"), changed: changed)
        if unread != unreadReviewIDs { unreadReviewIDs = unread }
    }
    func readReview(_ row: Suggestion) {
        guard unreadReviewIDs.contains(row.id), suggestions.first(where: { $0.id == row.id }) == row else { return }
        unreadReviewIDs = reviewInbox.read([row])
    }
    func markDiscussionsRead() {
        unreadReviewIDs = reviewInbox.read(suggestions)
    }
}
