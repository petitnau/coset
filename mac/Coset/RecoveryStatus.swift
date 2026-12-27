#if os(macOS)
import AppKit
#endif
import Foundation

/// Snapshot open folder services only. Never launch, attach or scan a
/// closed paper simply to show an account recovery warning.
struct RecoveryStatus: Equatable {
    struct Paper {
        let id: String
        let title: String
        let pending: Int?
        let unsent: Int
        let held: Int
        let confirmed: Bool
        var concern: String? {
            var notes = [String]()
            if let pending, pending > 0 {
                let number = pending > 1000 ? "1,000+" : String(pending)
                notes.append(pending == 1 ? "1 upload pending" : "\(number) uploads pending")
            }
            if unsent > 0 { notes.append(unsent == 1 ? "1 edit still saving" : "\(unsent) edits still saving") }
            if held > 0 { notes.append(held == 1 ? "1 private external save" : "\(held) private external saves") }
            if notes.isEmpty && (pending == nil || !confirmed) { notes.append("upload status unknown") }
            return notes.isEmpty ? nil : title + " — " + notes.joined(separator: ", ")
        }
    }

    let checked: Int
    let concerns: [String]
    let unchecked: [String]
    var closed: Int { unchecked.count }
    var warning: Bool { !concerns.isEmpty || closed > 0 }
    var title: String {
        if !concerns.isEmpty { return "Check these papers before switching computers" }
        if closed > 0 {
            return closed == 1 ? "1 folder hasn’t been checked" : "\(closed) folders haven’t been checked"
        }
        if checked == 0 { return "What to back up separately" }
        return checked == 1 ? "The open shared paper is synced" : "All \(checked) open shared papers are synced"
    }
    init(open: [Paper], saved: [String: String]) {
        checked = open.count
        concerns = open.compactMap(\.concern)
        let known = Set(open.map(\.id))
        unchecked = saved.compactMap { known.contains($0.key) ? nil : $0.value }.sorted()
    }

}

#if os(macOS)
extension RecoveryStatus {
    @MainActor init(library: ProjectLibrary) {
        let papers = CosetApp.shared.windows.compactMap { window -> Paper? in
            let p = window.project
            let room = p.remote?.id ?? p.sync.str("room")
            let owner = p.sync.str("username")
            guard !room.isEmpty, owner == library.username || (owner.isEmpty && library.project(room) != nil)
            else { return nil }
            let pending = p.isConnected ? p.sync["pending"] as? Int : nil
            let ok = p.synced && !p.switchingBranch && !p.switchPending && !p.checkoutBlocked
            return Paper(
                id: room, title: p.name, pending: pending, unsent: p.unsent,
                held: p.reviews.count, confirmed: ok)
        }
        var saved = library.locations.mapValues { URL(fileURLWithPath: $0.path).lastPathComponent }
        for item in library.mine where saved[item.id] != nil { saved[item.id] = item.name }
        self.init(open: papers, saved: saved)
    }
}

extension ProjectLibrary {
    @MainActor func recoveryExclusions() -> Set<RecoveryFile.DirectoryID> {
        var excluded = Set(locations.values.map { RecoveryFile.DirectoryID(volume: $0.volume, inode: $0.inode) })
        let app = CosetApp.shared
        let urls =
            [app.home] + app.windows.map(\.project.root)
            + app.recents.map { URL(fileURLWithPath: $0, isDirectory: true) }
            + locations.values.map { URL(fileURLWithPath: $0.path, isDirectory: true) }
        excluded.formUnion(urls.compactMap { RecoveryFile.DirectoryID($0) })
        return excluded
    }
}
#endif
