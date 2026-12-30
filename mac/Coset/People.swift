import AppKit
import SwiftUI

struct SharePanel: View {
    @ObservedObject var p: Project
    @ObservedObject var library = ProjectLibrary.shared
    var body: some View {
        if !p.shared {
            PublishProjectPanel(project: p, library: library)
        } else if let remote = library.project(p.sync.str("room")) ?? p.remote, !p.computerRemoved {
            PeoplePanel(library: library, project: remote, editor: p) { p.sheet = nil }
        } else {
            VStack(alignment: .leading, spacing: 18) {
                PanelHeading(icon: "folder", title: p.name, detail: "Saved on this Mac")
                Text("Check your account in Projects. Your local copy remains available.")
                .fixedSize(horizontal: false, vertical: true)
                SyncOptions(p: p)
                HStack {
                    Spacer()
                    Button("Close") { p.sheet = nil }.keyboardShortcut(.cancelAction)
                    Button("Show Projects") {
                        p.sheet = nil
                        CosetApp.shared.showProjects(.projects)
                    }
                    .buttonStyle(MainButton())
                }
            }
            .frame(width: 380).padding(24)
        }
    }
}

struct PeoplePanel: View {
    @ObservedObject var library: ProjectLibrary
    let project: WorkspaceProject
    let editor: Project?
    let dismiss: () -> Void
    @State private var members = [Collaborator]()
    @State private var username = ""
    @State private var reviewer = false
    @State private var busy = false
    @State private var error = ""
    @State private var success = ""
    @State private var removing: Collaborator?
    private var access: ProjectAccessUI {
        ProjectAccessUI(project: library.project(project.id) ?? project, viewer: library.username, members: members)
    }
    private var owner: Bool { access.owner }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            PanelHeading(icon: "person.2", title: "People", detail: project.name)
            if access.waitingForUpload {
                Label(ProjectAccessUI.uploadNotice, systemImage: "icloud.and.arrow.up")
                    .font(.callout)
            } else if owner {
                HStack(spacing: 9) {
                    HStack(spacing: 4) {
                        TextField("Username or public ID", text: $username).textFieldStyle(.plain).autocorrectionDisabled()
                            .accessibilityLabel("Invite by username or public ID")
                            .disabled(busy)
                            .onSubmit(invite)
                    }
                    .padding(.horizontal, 10).frame(height: 32)
                    .background(Paint.panel, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Paint.line))
                    if library.projectSupport {
                        Picker("Access", selection: $reviewer) {
                            Text("Editor").tag(false)
                            Text("Reviewer").tag(true)
                        }.labelsHidden().frame(width: 105).accessibilityLabel("Access")
                    }
                    Button("Invite") { invite() }.buttonStyle(MainButton())
                        .disabled(busy || !access.canInvite(username))
                }
                if access.canInvite(username) {
                    Text(ProjectAccessUI.invitation(reviewer: reviewer, target: InvitationTarget(username)))
                        .font(.callout).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Text("Project owner @\(project.owner) can invite other members.").foregroundStyle(Paint.faint)
            }
            if !error.isEmpty {
                Text(error).font(.callout).foregroundStyle(Paint.alert).fixedSize(horizontal: false, vertical: true)
            }
            if !success.isEmpty {
                Label(success, systemImage: "checkmark.circle").font(.callout).foregroundStyle(Paint.accent)
            }
            Rule()
            HStack {
                Subheading("Project members")
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                ToolButton("arrow.clockwise", "Refresh members", small: true) { load() }.disabled(busy)
            }
            if !members.isEmpty {
                ScrollView {
                    VStack(spacing: 9) {
                        ForEach(members) { member in
                            HStack(spacing: 10) {
                                UserBadge(name: member.username)
                                Text("@" + member.username).fontWeight(.medium).lineLimit(1)
                                Spacer()
                                Text(
                                    member.pending
                                        ? (member.reviewer ? "Invited to review" : "Invited") : (member.username == project.owner ? "Owner" : (member.reviewer ? "Reviewer" : "Editor"))
                                )
                                .font(.callout).foregroundStyle(member.pending ? Paint.orange : Paint.faint)
                                if access.canRemove(member.username) {
                                    Button(member.pending ? "Cancel" : "Remove") { removing = member }
                                        .buttonStyle(OutlineButton()).disabled(busy)
                                }
                            }
                            .frame(height: 34)
                        }
                    }
                }
                .frame(height: min(174, CGFloat(members.count) * 43))
            }
            if let editor { SyncOptions(p: editor) }
            HStack {
                if library.projectSupport {
                    AccessActions(library: library, original: project, members: members, dismissed: dismiss) { error = $0 }
                        .disabled(busy)
                }
                Spacer()
                Button("Done", action: dismiss).keyboardShortcut(.cancelAction).buttonStyle(OutlineButton())
                    .disabled(busy)
            }
        }
        .frame(width: 460).padding(24).font(.system(size: 13)).interactiveDismissDisabled(busy || library.busy)
        .task(id: project.uploading) {
            while !Task.isCancelled && library.project(project.id)?.uploading == true {
                try? await Task.sleep(for: .milliseconds(ProjectAccessUI.uploadRefreshMilliseconds))
                if !Task.isCancelled { library.refresh() }
            }
        }
        .onAppear { load() }
        .alert(item: $removing) { member in
            Alert(
                title: Text(
                    member.pending ? "Cancel invitation to @\(member.username)?" : "Remove @\(member.username)?"),
                message: Text(
                    member.pending
                        ? "They will no longer be able to accept."
                        : "Coset will stop syncing this project with them. They keep files and history already downloaded."
                ),
                primaryButton: .destructive(Text(member.pending ? "Cancel Invitation" : "Remove")) {
                    remove(member)
                },
                secondaryButton: .cancel(Text("Keep")))
        }
    }
    private func run(message: String = "", _ work: @escaping (DirectoryClient) async throws -> [Collaborator]) {
        guard !busy, let api = library.client else { return }
        busy = true
        error = ""
        success = ""
        Task { @MainActor in
            defer { busy = false }
            do {
                let data = try await work(api)
                members = data.sorted { a, b in
                    if a.pending != b.pending { return !a.pending }
                    if a.username == project.owner { return b.username != project.owner }
                    if b.username == project.owner { return false }
                    return a.username < b.username
                }
                if !message.isEmpty {
                    username = ""
                    success = message
                }
            } catch { self.error = error.localizedDescription }
        }
    }
    private func load() { run { api in try await api.people(project.id) } }
    private func invite() {
        guard !busy, access.canInvite(username), let target = InvitationTarget(username) else { return }
        let review = reviewer
        run(message: "Invited @" + target.username) { api in
            try await api.invite(target.address, to: project.id, reviewer: review)
        }
    }
    private func remove(_ member: Collaborator) {
        guard !busy, members.contains(member), access.canRemove(member.username) else { return }
        run { api in try await api.remove(member.username, from: project.id) }
    }
}

struct SyncIssue: View {
    @ObservedObject var p: Project
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(p.syncError).foregroundStyle(Paint.alert)
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if p.unsent > 0 {
                Text(
                    p.unsent == 1
                        ? "One edit is waiting on this Mac." : "\(p.unsent) edits are waiting on this Mac."
                )
                .foregroundStyle(Paint.faint)
            }
        }
        .font(.callout)
    }
}

struct SyncOptions: View {
    @ObservedObject var p: Project
    var body: some View {
        Rule()
        HStack(spacing: 8) {
            Image(
                systemName: !p.reviews.isEmpty
                    ? "exclamationmark.triangle"
                    : (p.synced ? "checkmark.icloud" : p.online ? "arrow.triangle.2.circlepath" : "icloud.slash")
            )
            .foregroundStyle(!p.reviews.isEmpty ? Paint.orange : p.online ? Paint.accent : Paint.faint)
            Text(p.saveLabel).fontWeight(.medium)
            Spacer()
            if p.computerRemoved {
                Button("Save Private Copy", action: p.exportPrivateCopy).buttonStyle(OutlineButton())
                    .disabled(p.dirty || !p.isConnected)
            } else {
                Button(p.paused ? "Resume" : "Pause") { p.sharing(["op": p.paused ? "resume" : "pause"]) }
                    .buttonStyle(OutlineButton()).disabled(!p.isConnected)
            }
        }
        if !p.syncError.isEmpty {
            SyncIssue(p: p)
        } else if p.computerRemoved {
            Text("This copy stays on this Mac. Open the shared paper in a new folder after restoring your account.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        } else if !p.sharedGit.error.isEmpty {
            Label(p.sharedGit.error, systemImage: "arrow.triangle.branch")
                .font(.callout).foregroundStyle(Paint.orange).fixedSize(horizontal: false, vertical: true)
        } else if p.sharedGit.busy && !p.sharedGit.data.flag("available") {
            Label(p.sharedGit.activity, systemImage: "arrow.triangle.branch")
                .font(.callout).foregroundStyle(.secondary)
        } else if !p.externalChanges.isEmpty {
            Text("External changes are private until you review them.").font(.callout).foregroundStyle(.secondary)
        } else if let held = p.reviews.first {
            Text("An external save of \(held.path) is private. Compare it in File History.")
                .font(.callout).foregroundStyle(Paint.orange).fixedSize(horizontal: false, vertical: true)
        } else if p.pendingUploads > 0 {
            Text(
                p.pendingUploads == 1
                    ? "One change is saved on this Mac and waiting for server confirmation."
                    : "\(p.uploadCount) changes are saved on this Mac and waiting for server confirmation."
            )
            .font(.callout).foregroundStyle(Paint.faint).fixedSize(horizontal: false, vertical: true)
        } else if let ms = p.sync["lastUpload"] as? Int {
            let date = Date(timeIntervalSince1970: Double(ms) / 1000)
            Text("Last upload confirmed \(date.formatted(date:.abbreviated,time:.standard))")
                .font(.callout).foregroundStyle(Paint.faint)
        }
        if p.syncError.isEmpty && !p.online && !p.paused, let detail = p.sync.array("links").first?.str("note"),
            !detail.isEmpty
        {
            Text(detail).font(.callout).foregroundStyle(Paint.faint).lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
