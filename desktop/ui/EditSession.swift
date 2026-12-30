import Foundation

/// Cross-platform decisions about the checkout and the displayed source.
/// A paused network connection is independent of permission to write locally.
struct EditSession {
    let ready: Bool
    let switching: Bool
    let pending: Bool
    let blocked: Bool

    var canAct: Bool { ready && !switching && !pending && !blocked }
    func canEdit(suggesting: Bool, visible: Bool) -> Bool { canAct && (!suggesting || visible) }

    static func accessEnded(_ sync: JSON) -> Bool {
        if sync.flag("removed") { return true }
        let reason = sync.array("links").first?.str("note") ?? ""
        return reason.contains("access has ended") || reason.contains("no longer has access")
    }

    static func uploadCount(_ count: Int) -> String { count > 1000 ? "1,000+" : String(count) }

    /// Keep the status action tied to what actually won the priority
    /// order. A Git hold or lost device can coexist with a private save.
    enum Status: Equatable {
        case details(String)
        case review
        case signIn, removed

        var label: String {
            switch self {
            case .details(let title): return title
            case .review: return "External changes"
            case .signIn: return "Sign in to sync"
            case .removed: return "Access removed"
            }
        }
    }

    func status(
        sync: JSON, opening: Bool, stopped: Bool, journalIssue: Bool, error: Bool, outside: Bool,
        saving: Bool, hidden: Bool, platform: WorkspaceUI.Platform
    ) -> Status {
        if journalIssue { return .details("Check local edits") }
        if stopped { return .details("Needs attention") }
        if switching { return .details("Switching branch…") }
        if pending { return .details("Finish branch switch") }
        if blocked { return .details("Waiting for Git") }
        if !ready { return .details(opening ? "Opening project…" : "Reconnecting…") }
        if error { return .details("Folder sync issue") }
        if sync.flag("removed") { return .removed }
        if outside { return .review }
        if sync.flag("signInRequired") { return .signIn }
        if saving { return .details("Saving…") }
        if hidden { return .details("Read only · Suggestions hidden") }
        if sync.str("mode").isEmpty || sync.str("mode") == "local" {
            return .details(platform == .mac ? "Saved on Mac" : "Saved")
        }
        let uploads = sync.int("pending")
        let count = Self.uploadCount(uploads)
        if sync.flag("paused") { return .details(uploads > 0 ? "Paused · \(count) pending" : "Sync paused") }
        if Self.accessEnded(sync) { return .details("Access ended · saved locally") }
        if !sync.flag("online") { return .details(uploads > 0 ? "Offline · \(count) pending" : "Offline · saved") }
        if uploads > 0 { return .details("Syncing \(count)…") }
        return .details(sync.flag("synced") ? "Up to date" : "Syncing…")
    }
}
