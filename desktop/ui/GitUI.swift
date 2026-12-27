import Foundation

/// Only state used to decide what may run. Remote URLs, local paths and the
/// actual index stay with the Git controller. GitState checks the refs and
/// index again when the action is performed.
struct GitUI {
    let busy: Bool
    let switching: Bool
    let saved: Bool
    let outside: Bool
    let blocked: String?
    var locked: Bool { busy || switching }
    var changeIndex: Bool { !locked && blocked == nil }
    func transfer(hasHead: Bool, hasRemote: Bool) -> Bool { changeIndex && hasHead && hasRemote }

    var commitHold: String? {
        if let blocked { return blocked }
        if switching { return "Finish switching branches first." }
        if outside { return "Review outside changes before committing." }
        if !saved { return "Wait for the project to save." }
        return nil
    }
    func canCommit(staged: Bool, message: String) -> Bool {
        !busy && commitHold == nil && staged && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// An outside edit to another file must not prevent staging the file
    /// being reviewed. Unstaging does not read working-folder contents.
    static func indexHold(
        staging: Bool, outsidePaths: Set<String>, selected: [String], sameDraft: Bool,
        sameSequence: Bool
    ) -> String? {
        if staging && !outsidePaths.isDisjoint(with: selected) {
            return "Review outside changes to these files before staging them."
        }
        if !sameDraft || (staging && !sameSequence) { return "The paper changed. Review Git before staging again." }
        return nil
    }

    func pullHold(
        incoming: Int, diverged: Bool, packet: Bool, reviewer: Bool, current: Bool, clean: Bool,
        warnings: Bool, synced: Bool
    ) -> String? {
        if diverged { return "The branches have diverged. Pull can only fast-forward." }
        if incoming == 0 { return "No incoming commits." }
        if !packet { return "Fetch and compare again." }
        if reviewer { return "Only editors can apply a pull to the shared paper." }
        if let blocked { return blocked }
        if !current { return "The project changed. Fetch again to refresh the comparison." }
        if switching { return "Finish switching branches first." }
        if busy || !saved { return "Wait for the project to save." }
        if outside || warnings { return "Review outside changes and file warnings first." }
        if !clean { return "Commit or move local changes before pulling." }
        if !synced { return "Wait for the live branch to finish syncing." }
        return nil
    }
}

struct LiveBranch: Identifiable, Equatable {
    let id: String
    let name: String
    let parent: String
    let author: String

    init(_ data: JSON) {
        id = data.str("id")
        name = data.str("name")
        parent = data.str("parent")
        author = data.str("author")
    }

    func title(in branches: [LiveBranch]) -> String {
        if name.isEmpty { return id.isEmpty ? "main" : String(id.prefix(6)) }
        let duplicate = branches.contains { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return duplicate && !id.isEmpty ? "\(name) · \(id.prefix(6))" : name
    }

    struct Actions {
        let working: Bool
        let pending: Bool
        let blocked: Bool
        let reviewer: Bool
        var retry: Bool { !working && pending }
        var choose: Bool { !working && !pending && !blocked }
        var create: Bool { choose && !reviewer }
        func canSwitch(to id: String, from current: String) -> Bool { choose && id != current }
        func canMerge(from: String, to: String, current: String) -> Bool {
            create && from != to && (current == from || current == to)
        }
    }

    static func change(_ op: String, _ value: String = "") -> JSON? {
        switch op {
        case "retryBranch": return ["op": op]
        case "switchBranch": return ["op": op, "to": value]
        case "createBranch":
            let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : ["op": op, "name": name]
        default: return nil
        }
    }
}
