import Foundation

/// One invitation per batch of *disk* versions in this window. A service
/// reconnect, a coauthor typing or a folder rescan isn't a new invitation.
struct OutsideReviewPrompt {
    static let delayMS = 800
    static let later = "Review Later"
    static let laterHelp = "Leave these changes pending and return to the paper."
    static let reviewHelp = "Compare the files on disk with the live paper. Changes stay private until you decide."

    let rows: [FileRevision]
    let tokens: Set<String>
    let unseen: Set<String>
    let first: FileRevision?

    init(_ pending: [FileRevision], shown: Set<String>, active: String) {
        let ordered = pending.filter { $0.external && $0.held && !$0.fileID.isEmpty }
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        rows = ordered
        tokens = Set(ordered.map(\.token))
        unseen = tokens.subtracting(shown)
        // If a file was deferred, a later save of another file should
        // open that new file. Within a batch prefer the current editor.
        let fresh = ordered.filter { !shown.contains($0.token) }
        let candidates = fresh.isEmpty ? ordered : fresh
        first = candidates.first { $0.fileID == active } ?? candidates.first
    }

    var message: String {
        guard let row = rows.first else { return "" }
        if rows.count > 1 { return "\(rows.count) files changed outside Coset" }
        return Self.title(for: row)
    }

    static func title(for row: FileRevision) -> String {
        if row.deleted { return "\(row.path) was deleted outside Coset" }
        if row.renamed { return "\(row.originalPath) was renamed to \(row.path) outside Coset" }
        if row.originalPath.isEmpty { return "\(row.path) was added outside Coset" }
        return "\(row.path) changed outside Coset"
    }
}

/// A pending disk save and the live version may both advance while comparing.
/// Partial edits carry the reviewed heads so the writer can check the selected
/// passages against intervening edits. Whole-file replacements must be current.
struct OutsideReviewUI {
    enum Decision: String, Identifiable {
        case keep, apply, suggest, file
        var id: String { rawValue }
    }
    let choice: ExternalFileChoice
    let current: Bool
    let reviewer: Bool
    let changedLive: Bool
    let partial: Bool
    let tooLarge: Bool
    let hasSelection: Bool
    let wantsRename: Bool
    var choosing = false

    static func changeNotice(onDisk: Bool, live: Bool, partial: Bool) -> String {
        if onDisk { return "The file changed again outside Coset. Compare the latest copy." }
        guard live else { return "" }
        return partial
            ? "The live text changed. Coset will recheck the passages shown here."
            : "The live file changed. Compare the latest copy."
    }

    // Choosing is a separate, explicit mode. A hidden checkbox must never
    // change what the two actions on the initial screen do.
    var selecting: Bool { partial && choosing }
    var canRename: Bool { selecting && choice.row.renamed && !reviewer }
    var rename: Bool { partial && choice.row.renamed && !reviewer && (!selecting || wantsRename) }
    var showSuggestion: Bool { partial && (reviewer || selecting) }
    var chooseTitle: String { selecting ? "Back" : "Choose Changes…" }
    var applyTitle: String {
        if rename { return "Apply and Rename" }
        return selecting ? "Apply Selection" : "Apply Changes"
    }
    var suggestTitle: String { selecting ? "Suggest Selection" : "Suggest Changes" }
    private var ordinarySave: Bool { partial && !choice.row.renamed }
    var confirmKeep: Bool { !ordinarySave && !choice.alreadyDeleted }
    var keepTitle: String { ordinarySave ? "Ignore Changes" : choice.keep + (confirmKeep ? "…" : "") }
    var applyHelp: String {
        if selecting { return "Apply only checked changes. The full outside copy stays in Recovered Files." }
        if rename { return "Apply all changes and rename this file on the current branch." }
        return "Apply all changes shown for this file to the current branch."
    }
    var suggestHelp: String {
        selecting ? "Suggest only checked changes and keep the live file in this folder."
            : "Suggest all changes shown for this file without changing the live text."
    }

    var offerWholeFile: Bool {
        let row = choice.row
        return !partial && !reviewer && !choice.alreadyDeleted
            && (row.renamed || row.asset || row.deleted || choice.live == nil || tooLarge)
    }

    func allows(_ decision: Decision) -> Bool {
        guard current, choice.row.held, choice.row.external else { return false }
        switch decision {
        case .keep: return !selecting && (!choice.alreadyDeleted || !changedLive)
        case .apply: return !reviewer && partial && (!selecting || hasSelection)
        case .suggest: return showSuggestion && (!selecting || hasSelection) && !rename
        case .file: return offerWholeFile && !changedLive
        }
    }

    /// Validate the complete edit script once, on the comparison worker. Use
    /// the same guarded operations as an explicit selection so later edits
    /// elsewhere in the live file survive and overlaps fail atomically.
    static func savePacket(_ diff: HistoryDiff, live: String, outside: String) -> [JSON] {
        guard !diff.tooLarge, let plan = HistoryProposal.prepare(diff.changes.map(\.edit), current: live),
            plan.result.sameSource(as: outside)
        else { return [] }
        return plan.packet
    }

    func command(_ decision: Decision, version: [String], selection: [JSON], save: [JSON]) -> JSON? {
        guard allows(decision) else { return nil }
        let row = choice.row
        var request: JSON = [
            "op": "resolveExternal", "id": row.fileID, "review": row.token,
            "decision": decision.rawValue, "version": version,
        ]
        switch decision {
        case .apply, .suggest:
            let edits = selecting ? selection : save
            guard !edits.isEmpty else { return nil }
            request["edits"] = edits
            request["rename"] = decision == .apply && rename
        case .file where row.deleted:
            guard let file = choice.live, !file.id.isEmpty else { return nil }
            request["confirmedFile"] = file.id
        default: break
        }
        return request
    }
}
