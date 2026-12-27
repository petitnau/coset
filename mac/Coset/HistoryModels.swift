import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// The author lives on the edit. The service may also have an independent
/// receipt for the account that uploaded it, including on a later recovery.
struct ChangeAuthor: Equatable {
    let username: String
    let session: String
    let uploader: String
    let local: Bool

    init(_ record: JSON) {
        username = record.str("author")
        session = record.str("session")
        uploader = record.str("uploader")
        local = record.flag("local")
    }

    #if os(macOS)
    static let origin = "This Mac"
    static let device = "this Mac"
    #else
    static let origin = "This computer"
    static let device = "this computer"
    #endif
    var title: String {
        if !username.isEmpty { return "@\(username)" }
        if !session.isEmpty { return "Session \(session)" }
        return local ? Self.origin : "Unknown author"
    }
    var label: String {
        if uploader.isEmpty || uploader == username { return title }
        return "\(title) · via @\(uploader)"
    }
    var help: String {
        var explanation: String
        if !username.isEmpty {
            explanation = "Written as @\(username)."
        } else if !session.isEmpty {
            explanation = "Session \(session) has no recorded username. One person can have several sessions."
        } else {
            explanation = "This revision has no single recorded author."
        }
        if local { explanation += " Recorded locally on \(Self.device)." }
        if !uploader.isEmpty { explanation += " Uploaded by @\(uploader)." }
        return explanation
    }
}

#if canImport(AppKit)
extension ChangeAuthor {
    var ink: NSColor {
        if username.isEmpty && session.isEmpty { return .secondaryLabelColor }
        return Peer.ink(for: username.isEmpty ? session : username)
    }
}
#endif

struct FileRevision: Identifiable {
    let seq: Int
    let first: Int
    let count: Int
    let recorded: Date?
    let started: Date?
    let origin: String
    let operation: String
    let author: ChangeAuthor
    let token: String
    let external: Bool
    let originalPath: String
    let deleted: Bool
    let asset: Bool
    let fileID: String
    let path: String
    let unchangedSince: Int?
    var members: [FileRevision]
    var hasMoreSteps: Bool { count > 1 && !members.isEmpty && members.count < count }

    init(_ record: JSON) {
        seq = record.int("seq")
        first = record.int("first")
        count = record.int("count")
        token = record.str("token")
        external = record.flag("external")
        originalPath = record.str("original")
        deleted = record.flag("deleted")
        asset = record.flag("asset")
        origin = token.isEmpty ? record.str("origin") : "review"
        operation = record.str("operation").isEmpty ? origin : record.str("operation")
        author = ChangeAuthor(record)
        fileID = record.str("id")
        path = record.str("path")
        recorded = (record["recorded"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        started = (record["started"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        unchangedSince = record["unchangedSince"] as? Int
        let rows = record.array("members")
        members = rows.map { member in
            var value = member
            value["first"] = member.int("seq")
            value["count"] = 1
            value["path"] = record.str("path")
            value["origin"] = record.str("origin")
            return FileRevision(value)
        }
    }
    var id: String {
        if held { return token }
        return count > 1 ? "group-\(first)-\(seq)" : "revision-\(seq)"
    }
    var held: Bool { !token.isEmpty }
    var label: String {
        if unchangedSince != nil { return "No net change" }
        switch operation {
        case "review": return "Review external save"
        case "external": return "External save"
        case "local": return "Edited on \(ChangeAuthor.device)"
        case "remote": return "Received from sync"
        case "restore": return "Restored content"
        case "merge": return "Branch merge"
        case "accept": return "Accepted suggestion"
        default: return count > 1 ? "Revisions \(first)–\(seq)" : "Revision \(seq)"
        }
    }
    var symbol: String {
        switch operation {
        case "review": return "exclamationmark.triangle"
        case "external": return "square.and.arrow.down"
        case "local": return "pencil"
        case "remote": return "icloud.and.arrow.down"
        case "restore": return "arrow.uturn.backward"
        case "merge": return "arrow.triangle.merge"
        case "accept": return "checkmark.circle"
        default: return "clock"
        }
    }
}

/// One link per contributor to the text still present on a line. Clicks
/// always point to a single immutable file revision, even inside a group.
struct LineContribution {
    let revision: Int
    let author: ChangeAuthor
    let recorded: Date?
    let operation: String

    init(_ row: JSON) {
        revision = row.int("seq")
        author = ChangeAuthor(row)
        operation = row.str("operation")
        recorded = (row["recorded"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
    }

    var title: String {
        var text = "\(author.label) · #\(revision)"
        if operation == "external" { text += " · External save" }
        if operation == "restore" { text += " · Restored content" }
        if operation == "accept" { text += " · Accepted suggestion" }
        if let recorded { text += " · " + recorded.formatted(date: .abbreviated, time: .shortened) }
        return text
    }
}

/// Sequence numbers order the timeline. Only immutable heads identify the
/// actual contents, in particular when somebody names an older draft.
struct ProjectVersion: Identifiable {
    let id: Int
    let first: Int
    let count: Int
    let heads: [String]
    let prior: [String]
    let kind: String
    let name: String
    let author: ChangeAuthor
    let received: Date?
    let started: Date?
    let paths: [String]
    let fileCount: Int

    init(_ row: JSON) {
        id = row.int("seq")
        first = row.int("first")
        count = row.int("count")
        heads = row["version"] as? [String] ?? []
        prior = row["prior"] as? [String] ?? []
        kind = row.str("kind")
        name = row.str("name")
        author = ChangeAuthor(row)
        received = (row["received"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        started = (row["started"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        paths = row["paths"] as? [String] ?? []
        fileCount = row.int("fileCount")
    }
    var title: String {
        switch kind {
        case "named": return name
        case "merge": return "Merged \(name)"
        case "start": return "First version"
        case "external": return "External save"
        case "delete": return "File deleted"
        case "rename": return "File renamed"
        case "create": return "File added"
        case "restore": return "Restored content"
        case "suggest": return count > 1 ? "\(count) suggestion edits" : "Proposed change"
        case "discuss": return "Comment"
        case "accept": return "Accepted suggestion"
        case "close": return "Closed review"
        case "reopen": return "Reopened review"
        case "before": return name
        default: return count > 1 ? "\(count) edits" : "Edit"
        }
    }
    var symbol: String {
        switch kind {
        case "named": return "bookmark.fill"
        case "merge": return "arrow.triangle.merge"
        case "start": return "doc.badge.plus"
        case "external": return "square.and.arrow.down"
        case "delete": return "trash"
        case "rename": return "pencil.line"
        case "create": return "plus.square"
        case "restore", "before": return "arrow.uturn.backward"
        case "suggest": return "square.and.pencil"
        case "discuss": return "text.bubble"
        case "accept": return "checkmark.circle"
        case "close": return "bubble.left"
        case "reopen": return "arrow.uturn.backward.bubble"
        default: return "pencil"
        }
    }
    var when: String {
        received?.formatted(date: .abbreviated, time: .standard) ?? "Version \(id)"
    }
    var label: String {
        if kind == "before" { return title }
        if received == nil { return "\(title) · \(when)" }
        return "\(title) · \(when) · #\(id)"
    }
    var shortLabel: String {
        if kind == "named" || kind == "before" { return title }
        if let received { return "\(title) · \(received.formatted(date: .omitted, time: .standard)) · #\(id)" }
        return "\(title) · \(when)"
    }
    var detail: String {
        guard let path = paths.first else { return "" }
        return fileCount > 1 ? "\(path)  +\(fileCount - 1)" : path
    }
    var beforeLabel: String { kind == "merge" ? "Before merge" : count > 1 ? "Before session" : "Previous version" }
    var previous: ProjectVersion? {
        guard !prior.isEmpty else { return nil }
        return ProjectVersion([
            "seq": -id, "kind": "before", "name": kind == "merge" ? "Before merge · \(when)" : "Before \(title.lowercased()) · \(when)",
            "version": prior,
        ])
    }
}

/// A file can be missing on either side or have a different name. Never
/// compare two unrelated files just because their paths happen to coincide.
struct VersionFile: Identifiable {
    let id: String
    let selected: ProjectFile?
    let reference: ProjectFile?
    var file: ProjectFile { selected ?? reference! }
    var changed: Bool { selected != reference }
    var description: String {
        if selected == nil { return "Only in comparison" }
        if reference == nil { return "Only in version" }
        if selected?.path != reference?.path { return "Renamed" }
        return changed ? "Changed" : ""
    }
}

extension FileRevision {
    var renamed: Bool { !originalPath.isEmpty && originalPath != path && !deleted }
    var externalAction: String {
        if deleted { return "Deleted" }
        if originalPath.isEmpty { return "Added" }
        return renamed ? "Renamed" : "Edited"
    }
}

/// A duration here is the span between recorded changes, never an estimate
/// of time worked. Old journals can have no clock information at all.
enum HistoryTime {
    static func day(_ date: Date?) -> String {
        guard let date else { return "Undated" }
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
    static func span(_ start: Date?, _ end: Date?, precise: Bool = false) -> String? {
        guard let end else { return nil }
        guard !precise, let start, start < end,
            !Calendar.current.isDate(start, equalTo: end, toGranularity: .minute)
        else { return end.formatted(date: .omitted, time: precise ? .standard : .shortened) }
        if Calendar.current.isDate(start, inSameDayAs: end) {
            return (start..<end).formatted(.interval.hour().minute())
        }
        return (start..<end).formatted(.interval.month(.abbreviated).day().hour().minute())
    }

    static let help =
        "Combine consecutive edits by the same writer with no more than ten minutes between edits. Expand a session to see each change."
}

extension FileRevision {
    var eventName: String? {
        if unchangedSince != nil || ["restore", "external", "accept", "merge"].contains(operation) { return label }
        return nil
    }
    func detail(precise: Bool) -> String {
        var fields: [String] = []
        if let time = HistoryTime.span(started, recorded, precise: precise) { fields.append(time) }
        if count > 1 { fields.append("\(count) edits") }
        if fields.isEmpty { fields.append("Revision \(seq)") }
        return fields.joined(separator: " · ")
    }
}

struct HistoryProposal {
    let changes: [SourceEdit]
    let result: String
    static func prepare(_ diff: HistoryDiff, current: String, chosen: Set<Int>) -> HistoryProposal? {
        let edits = diff.changes.filter { chosen.contains($0.id) }.map(\.edit)
        return prepare(edits, current: current)
    }
    static func prepare(_ edits: [SourceEdit], current: String) -> HistoryProposal? {
        guard !edits.isEmpty,
            let plan = SourceEdit.plan(edits, in: current as NSString), !plan.changes.isEmpty
        else { return nil }
        return HistoryProposal(changes: plan.changes, result: plan.result)
    }
    var packet: [JSON] {
        changes.map { ["start": $0.range.location, "delete": $0.range.length, "text": $0.text] }
    }
    var highlights: [NSRange] { HistoryDiff.resultRanges(for: changes) }
}
