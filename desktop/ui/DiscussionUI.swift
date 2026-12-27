import Foundation

/// A plain search, including terms that occur in different fields. Never
/// interpret document text as a regular expression or a command.
struct DesktopSearch {
    let terms: [Substring]
    init(_ text: String) { terms = text.split(whereSeparator: \.isWhitespace) }
    var empty: Bool { terms.isEmpty }
    private func contains(_ term: Substring, in fields: [String]) -> Bool {
        fields.contains { $0.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }
    func matches(_ fields: [String]) -> Bool {
        terms.allSatisfy { contains($0, in: fields) }
    }
    func bestReply(in thread: Suggestion) -> ReviewNote? {
        guard !empty else { return nil }
        // Some terms may be in the path or an earlier post. Prefer the
        // reply covering the most search terms, then the most recent one.
        var best: ReviewNote?
        var hits = 0
        for reply in thread.replies.reversed() {
            let fields = [reply.text, reply.author]
            let count = terms.count { contains($0, in: fields) }
            if count > hits {
                best = reply
                hits = count
                if hits == terms.count { break }
            }
        }
        return best
    }
}

enum DiscussionUI {
    static let tabs: [ReviewScope] = [.open, .closed, .drafts]
    static let search = "Find a discussion"
    static let searchDrafts = "Find a draft"
    static let options = "Filter by author or file"
    static let showSuggestions = "Show Suggestions in Document"
    static let add = "Add Comment"
    static let readAll = "Mark All Discussions Read"
    static let clear = "Clear Filters"
    static let noSource = "Source unavailable"

    static let menuTitle = "Review"
    static let showShortcut = WorkspaceUI.Shortcut(key: .character("d"), shift: true)

    /// Both menus follow this order. A comment and an edit each have one
    /// discussion, so stepping through the list visits both.
    enum Command: String, CaseIterable {
        case suggest, reviewComment, suggestions, collapseDiscussions, nextSuggestion, previousSuggestion,
            readDiscussions

        var title: String {
            switch self {
            case .suggest: return WorkspaceUI.suggesting
            case .reviewComment: return add + "…"
            case .suggestions: return "Show Discussions"
            case .collapseDiscussions: return "Collapse All Discussions"
            case .nextSuggestion: return "Next Discussion"
            case .previousSuggestion: return "Previous Discussion"
            case .readDiscussions: return readAll
            }
        }

        var separator: Bool { self == .suggestions || self == .readDiscussions }
    }

    enum Composer: String, CaseIterable {
        case comment, reply
        static let newComment = "New comment"
        static let discard = "Discard"
        static let close = "Close and keep draft"
        // Mirrors MAX_NOTE in the sync engine. Count UTF-8 bytes, not
        // characters or UTF-16 code units.
        static let limit = 8 * 1024
        var title: String { self == .comment ? "Comment" : "Reply" }
        var placeholder: String { self == .comment ? "Add a comment…" : "Reply…" }
        var tooLong: String {
            self == .comment ? "Shorten this comment to 8 KiB." : "Shorten your reply to 8 KiB."
        }

        static func canSend(_ text: String) -> Bool {
            text.utf8.count <= limit && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    enum Filter: String, CaseIterable {
        case all, unread, mentions, comments, edits, mine, held

        var title: String {
            switch self {
            case .unread: return ReviewScope.unread.rawValue
            case .mine: return "Mine"
            default: return kind.rawValue
            }
        }
        var kind: ReviewFilter.Kind {
            switch self {
            case .all, .unread, .mine: return .all
            case .mentions: return .mentions
            case .comments: return .comments
            case .edits: return .edits
            case .held: return .held
            }
        }
        func available(in scope: ReviewScope, signedIn: Bool) -> Bool {
            if scope == .drafts { return false }
            switch self {
            case .unread, .held: return scope != .closed
            case .mentions: return signedIn
            default: return true
            }
        }
    }

    static func empty(_ filter: ReviewFilter) -> String {
        if filter.filtered || !DesktopSearch(filter.query).empty { return "No matches" }
        switch filter.scope {
        case .unread: return "You’re all caught up"
        case .open: return "No open discussions"
        case .closed: return "No closed discussions"
        case .drafts: return "No drafts"
        }
    }

    static func author(_ username: String) -> String { username.isEmpty ? "Local" : "@" + username }
    static func location(_ path: String, line: Int? = nil, exact: Bool = true) -> String {
        guard let line, line > 0 else { return path }
        return path + (exact ? " · " : " · near ") + "line \(line)"
    }

    static func label(_ row: Suggestion, conflict: Bool, held: Bool) -> String {
        if row.pending && !row.isComment && !row.diverged {
            if conflict { return "Overlapping" }
            if held { return "Source changed" }
        }
        return row.decision ?? row.title
    }

    static func notice(
        _ row: Suggestion, reviewer: Bool, changed: Bool, stale: Bool, comparing: Bool, held: Bool,
        hasDraft: Bool
    ) -> String? {
        guard row.pending else {
            return hasDraft ? "This discussion closed. Your unsent reply is still private." : nil
        }
        if changed {
            return row.isComment
                ? "This comment moved while you were reviewing." : "The wording changed while you were reviewing."
        }
        if row.anchor.ambiguous == true {
            return reviewer
                ? "This discussion moved to different passages offline."
                : "This discussion moved to different passages offline. Select where it belongs."
        }
        if row.diverged { return "A different version was reviewed offline. Compare it with the source." }
        if stale {
            if !row.isComment { return "The source changed. This suggestion can’t be applied." }
            return reviewer
                ? "The original passage changed."
                : "The original passage changed. Select a new passage to reattach."
        }
        if comparing {
            return reviewer
                ? "These suggestions overlap." : "Reject an alternative to preview the remaining change."
        }
        if held { return "This change is too large to include in the preview." }
        return nil
    }

    /// The matching reply is more useful than the original post when
    /// searching a conversation. A direct mention takes priority otherwise.
    struct Preview {
        let snippet: String
        let isReply: Bool
        let direct: Bool
        let time: Int
        init(
            _ row: Suggestion, viewer: String, unread: Bool, incoming: [ReviewNote],
            mentions: Bool, search: DesktopSearch
        ) {
            let addressed = incoming.last { $0.addresses(viewer) }
            let match = search.bestReply(in: row)
            let reply = match ?? addressed ?? (mentions ? row.replies.last { $0.addresses(viewer) } : incoming.last)
            direct = unread && (addressed != nil || row.note.addresses(viewer))
            isReply = reply != nil
            time = reply?.time ?? row.lastActivity
            if let reply {
                snippet = reply.author + " replied “" + String(reply.text.prefix(200)) + "”"
            } else {
                let body =
                    row.isComment ? row.note.text : row.replacement.isEmpty ? row.anchor.original : row.replacement
                snippet = String(body.prefix(240))
            }
        }
    }

    /// Describes the buttons for a single version. The editor still checks
    /// the live version, branch, selection and permissions again at submit.
    enum Action: String {
        case latest, reattach, resolve, reject, rejectVersion, source, accept, reopenComment, reopenSuggestion
        var title: String {
            switch self {
            case .latest: return "Review Latest"
            case .reattach: return "Reattach…"
            case .resolve: return "Resolve"
            case .reject: return "Reject"
            case .rejectVersion: return "Reject This Version"
            case .source: return "Show Source"
            case .accept: return "Accept"
            case .reopenComment: return "Reopen Comment"
            case .reopenSuggestion: return "Reopen Suggestion"
            }
        }
    }

    struct Button {
        let action: Action
        let enabled: Bool
        init(_ action: Action, enabled: Bool = true) {
            self.action = action
            self.enabled = enabled
        }
    }

    static func actions(
        _ row: Suggestion, reviewer: Bool, changed: Bool, stale: Bool, comparing: Bool, held: Bool,
        active: Bool, available: Bool
    ) -> [Button] {
        if !row.pending {
            guard row.state == "closed", !reviewer, row.isComment || !stale else { return [] }
            return [Button(row.isComment ? .reopenComment : .reopenSuggestion, enabled: available)]
        }
        if changed { return [Button(.latest)] }
        guard !reviewer else { return [] }
        if comparing { return [Button(.rejectVersion, enabled: available)] }
        if row.isComment {
            let resolve = Button(.resolve, enabled: available)
            return stale ? [Button(.reattach, enabled: available), resolve] : [resolve]
        }
        let accept = Button(.accept, enabled: available && !stale && !row.diverged && !held)
        return [Button(.reject, enabled: available), active ? accept : Button(.source, enabled: available)]
    }
}

extension ReviewFilter {
    var tab: ReviewScope { scope == .unread ? .open : scope }
    var hasFilters: Bool { filtered || scope == .unread }

    func switching(to tab: ReviewScope) -> Self {
        // Keep a search across open and closed discussions. Private drafts
        // have a separate set of searchable fields.
        ReviewFilter(scope: tab, query: scope == .drafts || tab == .drafts ? "" : query)
    }

    func matching(_ choice: DiscussionUI.Filter) -> Self {
        var next = self
        next.scope = choice == .unread ? .unread : tab
        next.kind = choice.kind
        next.mine = choice == .mine
        if next.mine { next.author = nil }
        return next
    }

    var choice: DiscussionUI.Filter {
        if scope == .unread { return .unread }
        if mine { return .mine }
        return DiscussionUI.Filter.allCases.first { $0.kind == kind } ?? .all
    }
}
