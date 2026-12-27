import Foundation

enum ReviewScope: String, CaseIterable {
    case open = "Open"
    case unread = "Unread"
    case closed = "Closed"
    case drafts = "Drafts"
}

struct ReviewFilter: Equatable {
    enum Kind: String, CaseIterable {
        case all = "All discussions"
        case edits = "Suggestions"
        case comments = "Comments"
        case mentions = "Mentions of me"
        case held = "Needs review"
    }
    var scope = ReviewScope.open
    var kind = Kind.all
    var author: String?
    var file: String?
    var query = ""
    var mine = false
    var filtered: Bool { kind != .all || author != nil || file != nil || mine }
}

struct ReviewLocation {
    let path: String
    let range: NSRange
    let line: Int
    let exact: Bool
}

struct ReviewComparison {
    let original: String
    let options: [(row: Suggestion, text: String)]

    /// Compare proposals against the union of their original ranges. Each
    /// option is applied independently, never spliced into another option.
    static func prepare(
        _ row: Suggestion, source: String, candidates: [Suggestion], range: (Suggestion) -> NSRange?
    ) -> ReviewComparison? {
        guard let initial = range(row) else { return nil }
        let source = source as NSString
        var extent = initial
        var all = [(row: Suggestion, range: NSRange)]()
        for other in candidates where other.anchor.file == row.anchor.file {
            guard let r = range(other) else { continue }
            let intersects = initial.location < NSMaxRange(r) && r.location < NSMaxRange(initial)
            guard intersects || initial.location == r.location else { continue }
            all.append((other, r))
            extent = NSUnionRange(extent, r)
        }
        guard all.count > 1, NSMaxRange(extent) <= source.length else { return nil }
        let original = source.substring(with: extent)
        let options = all.sorted { ($0.row.note.author, $0.row.id) < ($1.row.note.author, $1.row.id) }
            .map { item in
                let local = NSRange(location: item.range.location - extent.location, length: item.range.length)
                return (item.row, (original as NSString).replacingCharacters(in: local, with: item.row.replacement))
            }
        return ReviewComparison(original: original, options: options)
    }
}

/// Source order for open threads, activity order for decisions and unread replies.
/// All positions are in the displayed UTF-16 document, including tracked edits.
enum ReviewOrder {
    static func rows(
        _ suggestions: [Suggestion], filter: ReviewFilter, viewer: String, unread: Set<String>,
        focused: String?, files: [String], masterID: String, position: (String) -> Int?,
        held: (Suggestion) -> Bool, paths: [String: String] = [:]
    ) -> [Suggestion] {
        guard filter.scope != .drafts else { return [] }
        let term = DesktopSearch(filter.query)
        let focusedUnread = filter.scope == .unread ? focused : nil
        let rows = suggestions.filter { row in
            // Keep the focused item in the navigation order until the
            // reader leaves it, even after it has just been marked read.
            if filter.scope == .unread {
                guard
                    unread.contains(row.id)
                        || focusedUnread == row.id
                else { return false }
            } else if row.pending != (filter.scope == .open) {
                return false
            }
            guard !filter.mine || viewer == row.note.username,
                filter.author == nil || filter.author == row.note.username,
                filter.file == nil || filter.file == row.anchor.file
            else { return false }
            if !term.empty {
                var fields = [paths[row.anchor.file] ?? "", row.anchor.original, row.replacement,
                              row.note.text, row.note.author]
                for reply in row.replies { fields.append(contentsOf: [reply.author, reply.text]) }
                guard term.matches(fields) else { return false }
            }
            switch filter.kind {
            case .all: return true
            case .edits: return !row.isComment
            case .comments: return row.isComment
            case .mentions: return row.note.addresses(viewer) || row.replies.contains { $0.addresses(viewer) }
            case .held: return held(row)
            }
        }
        if filter.scope == .unread || filter.scope == .closed {
            return rows.sorted { ($0.lastActivity, $0.id) > ($1.lastActivity, $1.id) }
        }
        let files = Dictionary(uniqueKeysWithValues: files.enumerated().map { ($1, $0) })
        func key(_ row: Suggestion) -> (Int, Int, Int, String) {
            (
                row.anchor.file == masterID ? -1 : files[row.anchor.file] ?? Int.max,
                position(row.id) ?? Int.max, row.note.time, row.id
            )
        }
        return rows.sorted { key($0) < key($1) }
    }

    static func step(
        _ direction: Int, rows: [Suggestion], scope: ReviewScope, origin: String?, activeID: String,
        at: Int, position: (String) -> Int?
    ) -> Int? {
        guard !rows.isEmpty else { return nil }
        let index: Int
        if let origin, let prior = rows.firstIndex(where: { $0.id == origin }) {
            index = (prior + direction + rows.count) % rows.count
        } else if scope == .open {
            let here = rows.indices.filter { rows[$0].anchor.file == activeID }
            if direction > 0 {
                let next = here.first { (position(rows[$0].id) ?? 0) >= at }
                index = next ?? here.last.map { ($0 + 1) % rows.count } ?? 0
            } else {
                let prior = here.last { (position(rows[$0].id) ?? 0) <= at }
                index = prior ?? here.first.map { ($0 + rows.count - 1) % rows.count } ?? (rows.count - 1)
            }
        } else {
            index = direction > 0 ? 0 : rows.count - 1
        }
        return index
    }
}
