import Foundation

/// One confirmation covers both histories. The opaque token binds the
/// disclosure to this folder, account, live branch and exact Git tips.
struct ProjectShareUI {
    let token: String
    let commits: Int
    let branches: [String]
    let enclosing: Bool

    init(_ plan: JSON) throws {
        token = plan.str("token")
        commits = plan["commits"] as? Int ?? -1
        branches = plan.array("branches").map { $0.str("name") }
        enclosing = plan.flag("enclosing")
        guard !token.isEmpty, commits >= 0, (commits == 0) == branches.isEmpty,
              branches.allSatisfy({ !$0.isEmpty }), !enclosing || branches.isEmpty else {
            throw CosetError("Couldn’t check the project’s Git history. Reopen the paper and try again.")
        }
    }

    static let checking = "Checking Git history…"
    static let duplicateHint = "To share only the current files, choose File → Duplicate Project and share the copy."
    var notice: String {
        branches.isEmpty
            ? "Project history will be shared, including deleted files."
            : "Git history will be shared, including deleted files."
    }
}

/// A pending invitation does not confer ownership. A joined reviewer is a
/// member, but only a joined editor can take over a project.
struct ProjectAccessUI {
    let project: WorkspaceProject
    let viewer: String
    let members: [Collaborator]

    var owner: Bool { !viewer.isEmpty && project.owner == viewer && !project.pending }
    static let uploadNotice = "Uploading the project before invitations can be sent."
    static let uploadRefreshMilliseconds = 1500
    var waitingForUpload: Bool { owner && project.uploading == true }
    var invite: Bool { owner && !waitingForUpload }
    var editors: [String] {
        members.filter { !$0.pending && !$0.reviewer && $0.username != project.owner }.map(\.username).sorted()
    }

    func canInvite(_ username: String) -> Bool {
        guard let name = InvitationTarget(username)?.username else { return false }
        return invite && name != viewer && !members.contains { $0.username == name }
    }

    func canRemove(_ name: String) -> Bool {
        owner && name != viewer && members.contains { $0.username == name }
    }

    static func invitation(reviewer: Bool, target: InvitationTarget? = nil) -> String {
        let access =
            reviewer
            ? "Reviewers can comment and suggest edits. Everyone on this project will need Coset 1.0 or later."
            : "Editors can change files and review suggestions."
        let identity: String
        if let target, target.fingerprint != nil {
            identity = "Coset will check @\(target.username)’s public ID before sharing. "
        } else {
            identity = ""
        }
        return identity + "Members can read all branches, history, deleted files and published discussions. " + access
    }

    enum Action: String {
        case offer, cancel, accept, decline, leave, delete
        var button: String {
            switch self {
            case .offer: return "Send Request"
            case .cancel: return "Cancel Request"
            case .accept: return "Accept Ownership"
            case .decline: return "Decline"
            case .leave: return "Disconnect"
            case .delete: return "Delete Shared Copy"
            }
        }
        var label: String {
            switch self {
            case .offer: return "Transfer Ownership…"
            case .leave, .delete: return "Disconnect Project…"
            default: return button + "…"
            }
        }
        var destructive: Bool { self == .leave || self == .delete }
    }

    var actions: [Action] {
        guard !members.isEmpty, !project.pending, !viewer.isEmpty else { return [] }
        if project.successor == viewer { return [.accept, .decline] }
        if !owner { return [.leave] }
        if !(project.successor ?? "").isEmpty { return [.cancel] }
        if !members.contains(where: { !$0.pending && $0.username != project.owner }) { return [.delete] }
        return editors.isEmpty ? [] : [.offer]
    }

    var notice: String? {
        guard !members.isEmpty, !project.pending else { return nil }
        if project.successor == viewer { return "@\(project.owner) wants to transfer ownership to you." }
        if owner, let next = project.successor, !next.isEmpty { return "Waiting for @\(next) to accept ownership." }
        if owner && actions.isEmpty { return "Invite an editor to take ownership before you leave." }
        return nil
    }

    struct Confirmation: Identifiable {
        let action: Action
        let paper: WorkspaceProject
        let operation: String
        let fields: JSON
        let title: String
        let message: String
        var id: String { action.rawValue + ":" + paper.id + ":" + fields.str("target") }
    }

    func confirm(_ action: Action, target: String = "", leave: Bool = false) -> Confirmation? {
        guard actions.contains(action) else { return nil }
        func request(_ op: String, _ fields: JSON, _ title: String, _ message: String) -> Confirmation {
            Confirmation(
                action: action, paper: project, operation: op, fields: fields, title: title, message: message)
        }
        switch action {
        case .offer:
            guard editors.contains(target) else { return nil }
            return request(
                "offerOwnership", ["target": target, "leave": leave],
                "Transfer “\(project.name)” to @\(target)?",
                leave
                    ? "You’ll remain owner until they accept. Then you’ll leave the shared project and keep your local files and history."
                    : "Once they accept, you’ll stay as an editor. The new owner will manage invitations.")
        case .accept:
            return request(
                "acceptOwnership", [:], "Become the owner of “\(project.name)”?",
                project.leaving == true
                    ? "@\(project.owner) will leave the shared project. You’ll manage access."
                    : "@\(project.owner) will stay as an editor. You’ll manage access.")
        case .cancel, .decline:
            guard let offer = project.offer, !offer.isEmpty else { return nil }
            return request(
                "cancelOwnership", ["offer": offer], action.button + "?", "@\(project.owner) will keep ownership.")
        case .leave:
            return request(
                "leave", [:], "Leave “\(project.name)” on all your devices?",
                "You’ll keep downloaded files and history. Unsent changes will stay local. You’ll need another invitation to rejoin."
            )
        case .delete:
            return request(
                "deleteProject", ["confirmRoom": project.id], "Delete the shared copy of “\(project.name)”?",
                "You’re the last member. This deletes the project and its history from the server and cancels outstanding invitations. Downloaded copies stay on each computer."
            )
        }
    }
}

extension WorkspaceProject {
    /// An owner or offer may change while a native confirmation is open.
    func sameAccess(as newer: WorkspaceProject) -> Bool {
        id == newer.id && owner == newer.owner && pending == newer.pending && offer == newer.offer
            && successor == newer.successor && leaving == newer.leaving && reviewer == newer.reviewer
    }
}
