import Foundation

/// Both desktop toolkits use the same commands and the same disclosure
/// before a local repository joins a shared paper.
struct SharedGitUI {
    let data: JSON
    let localHead: String
    let reviewer: Bool
    var indexReview = ""

    var enabled: Bool { data.flag("enabled") }
    var busy: Bool { data.flag("busy") || data.flag("queued") }
    var error: String { data.str("error") }
    var waiting: Bool { data.flag("following") }
    var savedMessage: String {
        let draft = data.obj("draft")
        guard !busy, !waiting, enabled, !reviewer, !indexReview.isEmpty,
              indexReview == draft.str("index"), localHead == data.str("head") else { return "" }
        return draft.str("message")
    }
    var needsCommitReview: Bool {
        enabled && !busy && !waiting && !localHead.isEmpty && localHead != data.str("head")
    }

    var commitHold: String? {
        guard enabled else { return nil }
        if reviewer { return "Only editors can share commits." }
        if !error.isEmpty { return error }
        if busy || waiting { return "Wait for Git to finish syncing." }
        if needsCommitReview { return "Review local commits before committing again." }
        return nil
    }
    var action: String {
        if data.flag("busy") { return "" }
        if waiting && data.flag("review") { return "previewGitUpdate" }
        if !error.isEmpty { return "retryGit" }
        if busy || waiting { return "" }
        if data.flag("available") && !enabled { return "followGit" }
        if !reviewer && !localHead.isEmpty && (data.flag("canShare") || needsCommitReview) {
            return "previewGitShare"
        }
        return ""
    }
    var title: String {
        switch action {
        case "previewGitUpdate": return "Review Incoming…"
        case "retryGit": return "Retry Git Sync"
        case "followGit": return "Get Shared History…"
        case "previewGitShare": return enabled ? "Share Local Commits…" : "Share Git History…"
        default: return ""
        }
    }
    var activity: String {
        if !error.isEmpty { return error }
        if data.flag("busy") { return "Syncing commits…" }
        if data.flag("queued") { return "Waiting to share commits…" }
        if !savedMessage.isEmpty { return "Another commit arrived first. Review your staged changes to commit again." }
        return ""
    }
    var commitTitle: String { enabled ? "Commit and Share" : "Commit Staged" }
    static let help = "Commits on live branches sync through Coset. Push sends them to a separate Git remote."
    static let pullInfo = "This shares the incoming commits and the updated paper with your coauthors."
    static func historyNotice(branchCount: Int) -> String {
        let subject = branchCount == 1 ? "this branch" : "these branches"
        return "The full Git history of \(subject) will be shared, including deleted files."
    }
    static let followInfo = "Download the shared branches and their commits. Coset keeps independent staged changes and asks you to review overlaps. Your working files stay in place."
    static func confirmation(_ plan: JSON) -> String {
        let rows = plan.array("branches").map { "\($0.str("name"))  ·  \($0.str("commit").prefix(8))" }
        let notice = historyNotice(branchCount: rows.count)
        return rows.joined(separator: "\n") + "\n\n" + notice + " Future Coset commits sync automatically."
    }
}

/// One review on all desktops. The service binds the approval to both
/// commits, the original private index, and the proposed result.
struct IncomingGitUI {
    let plan: JSON
    var backup: String { plan.str("backup") }
    private var divergent: Bool { plan.flag("diverged") }
    var title: String { (divergent ? "Separate Histories" : "Incoming Commit") + " · " + plan.str("branch") }
    var accept: String {
        if !backup.isEmpty { return "Save Branch and Continue" }
        return plan.str("keptDiff").isEmpty ? "Use Shared Commit" : "Keep Staged Changes"
    }
    var commits: [String] {
        ["local", "shared"].map { key in
            let label = key == "local" ? "Local" : "Shared"
            return "\(label)   \(plan.str(key).prefix(8))   \(plan.str(key + "Title"))"
        }
    }
    var detail: String {
        let branch = plan.str("branch")
        let kept = !plan.str("keptDiff").isEmpty
        let unchanged = "Working files stay unchanged."
        if divergent {
            let copy = plan.str("stagedDiff").isEmpty ? "local commits" : "local commits and staging"
            return "Save your \(copy) on \(backup), then move \(branch) to the shared commit. \(unchanged)"
        }
        if !backup.isEmpty {
            let count = plan.int("savedCount")
            let paths = plan["saved"] as? [String] ?? []
            let subject = count == 1 && !paths.isEmpty ? String(paths[0].prefix(96)) : "\(count) files"
            let others = kept ? " Other changes stay staged." : ""
            return "Save your original staging on \(backup) and use the shared version for \(subject).\(others) \(unchanged)"
        }
        return (kept ? "Apply the shared commit and keep the remaining edits staged for your next commit. "
                     : "The shared commit already includes your staged edits. ") + unchanged
    }
    var tabs: [JSON] {
        var tabs: [JSON] = [["key": "incomingDiff", "title": divergent ? "Local → Shared" : "Incoming"]]
        if !plan.str("stagedDiff").isEmpty {
            tabs.append(["key": "stagedDiff", "title": "Your Staging"])
            tabs.append(["key": "keptDiff", "title": "Staged After Update"])
        }
        return tabs
    }
    func patch(_ key: String) -> String {
        let text = plan.str(key)
        if !text.isEmpty { return text }
        return key == "keptDiff" ? "No changes will remain staged." : "Both commits have the same files."
    }
    var command: JSON { ["op": "applyGitUpdate", "token": plan.str("token")] }
    var description: JSON {
        ["title": title, "commits": commits, "detail": detail, "accept": accept, "command": command,
         "tabs": tabs.map { ["title": $0.str("title"), "patch": patch($0.str("key"))] }]
    }
}

/// Only state used to decide what may run. Remote URLs, local paths and the
/// actual index stay with the Git controller. GitState checks the refs and
/// index again when the action is performed.
struct GitUI {
    let busy: Bool
    let switching: Bool
    let saved: Bool
    let outside: Bool
    let blocked: String?
    var collaboration: SharedGitUI? = nil
    var locked: Bool { busy || switching }
    var changeIndex: Bool { !locked && blocked == nil }
    func transfer(hasHead: Bool, hasRemote: Bool) -> Bool {
        changeIndex && hasHead && hasRemote && collaboration?.busy != true && collaboration?.waiting != true
    }

    var commitHold: String? {
        if let blocked { return blocked }
        if let reason = collaboration?.commitHold { return reason }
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
        if let reason = collaboration?.commitHold { return reason }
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
