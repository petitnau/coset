import AppKit
import SwiftUI

extension Project {
    @MainActor func publishLocal(name: String, using library: ProjectLibrary) async throws {
        guard !shared, isConnected, ready, !joinInProgress, !switchingBranch, !dirty, syncError.isEmpty,
              let api = library.client, library.projectSupport else {
            throw CosetError("Wait for the local save and account connection to finish.")
        }
        let location = try WorkingFolder(root)
        guard !library.locations.values.contains(where: {
            $0.path == location.path || $0.path.hasPrefix(location.path + "/") || location.path.hasPrefix($0.path + "/")
        }) else { throw CosetError("This folder overlaps another shared project.") }
        guard !library.busy else { throw CosetError("Finish the other project operation first.") }
        library.busy = true
        joinInProgress = true
        defer { library.busy = false; joinInProgress = false }
        // A pre-1.0 choice of main file lives in this Mac's preferences.
        // Include that choice with the first published snapshot.
        if let master, try replica.call(["op": "buildSettings"]).str("master").isEmpty {
            try change(["op": "setBuildSettings", "id": master.id, "bibliography": automaticBibTeX])
            _ = try await service.perform(["op": "flush"])
            guard !dirty, syncError.isEmpty else { throw CosetError("Finish saving before sharing this paper.") }
        }
        let seed = try await service.perform(["op": "prepareShare", "username": api.account.username, "name": name])
        let (list, request) = try await api.publish(seed)
        guard api.account.username == library.username, location.url != nil, !shared, !switchingBranch else {
            throw CosetError("The account or working folder changed. Finish sharing from the original folder.")
        }
        _ = try await service.perform(request)
        library.apply(list)
        let room = seed.str("room")
        library.bind(room, username: api.account.username, folder: root)
        remote = library.project(room)
        self.name = seed.str("name")
        announce()
    }

    func finishDisconnect(_ room: String) {
        guard shared, sync.str("room") == room, !computerRemoved else { return }
        service.send(["op": "disconnect", "room": room]) { [weak self] answer in
            guard let self else { return }
            do {
                _ = try answer.get()
                if var record = LocalProjects.record(self.root), record.retiredRoom == room {
                    let before = record
                    record.retiredRoom = nil
                    LocalProjects.update(before, to: record)
                }
                self.remote = nil
                self.peers = []
                self.branchVisitors = [:]
                self.suggesting = self.defaults.bool(forKey: self.projectKey + ".suggesting")
                self.editor?.isEditable = self.canEdit
                self.notify("Disconnected. Your copy is on this Mac.")
            } catch { self.error(error) }
        }
    }
}

extension ProjectLibrary {
    @MainActor func changeProject(_ op: String, project item: WorkspaceProject, fields: JSON = [:]) async throws {
        guard let api = client, projectSupport, !busy else { throw CosetError("Reconnect to your account first.") }
        busy = true
        defer { busy = false }
        guard let current = project(item.id), item.sameAccess(as: current) else {
            throw CosetError("Refresh Projects before continuing.")
        }
        var values = fields
        values["room"] = item.id
        let result: JSON
        if op == "acceptOwnership" {
            result = try await api.takeOwnership(item)
        } else {
            result = try await api.request(op, values)
        }
        guard client?.account == api.account else { throw CosetError("Reconnect to your account first.") }
        apply(result)
    }

    @MainActor func archive(_ item: WorkspaceProject) {
        Task {
            do { try await changeProject("archive", project: item, fields: ["archived": item.archived != true]) }
            catch { issue = error.localizedDescription }
        }
    }
    @MainActor func rename(_ item: WorkspaceProject) {
        let prompt = NSAlert()
        prompt.messageText = "Rename Shared Project"
        prompt.informativeText = "Everyone will see the new name. Local folder names stay the same."
        let field = NSTextField(string: item.name)
        field.frame.size = NSSize(width: 290, height: 24)
        prompt.accessoryView = field
        prompt.window.initialFirstResponder = field
        prompt.addButton(withTitle: "Rename")
        prompt.addButton(withTitle: "Cancel")
        guard prompt.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue
        Task {
            do { try await changeProject("renameProject", project: item, fields: ["name": name]) }
            catch { issue = error.localizedDescription }
        }
    }
}

struct PublishProjectPanel: View {
    @ObservedObject var project: Project
    @ObservedObject var library: ProjectLibrary
    @State private var name = ""
    @State private var issue = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            PanelHeading(icon: "person.2", title: "Share Project", detail: library.active ? "@" + library.username : project.name)
            if let _ = library.client, library.projectSupport {
                TextField("Project name", text: $name)
                Text("People you invite can read all branches, past versions, deleted files and published discussions.")
                Text("Private drafts, recovery files and the Git repository stay on this Mac.").foregroundStyle(.secondary)
                if !project.syncError.isEmpty { SyncIssue(p: project) }
                if !issue.isEmpty { Text(issue).foregroundStyle(Paint.alert) }
                HStack {
                    Spacer()
                    Button("Cancel") { project.sheet = nil }.keyboardShortcut(.cancelAction)
                    Button("Share Project") {
                        Task { @MainActor in
                            do { try await project.publishLocal(name: name, using: library) }
                            catch { issue = error.localizedDescription }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              !project.syncError.isEmpty || project.dirty || !project.ready)
                }.disabled(project.joinInProgress)
            } else if !library.loaded && library.issue.isEmpty || library.active && library.refreshing && library.lastUpdate == nil {
                ProgressView().controlSize(.small)
                Button("Cancel") { project.sheet = nil }.keyboardShortcut(.cancelAction)
            } else if library.active {
                Text(library.unavailable.isEmpty ? "Sharing an existing folder needs the new version of the Coset service." : library.unavailable)
                HStack {
                    Button("Try Again") { library.refresh() }
                    Spacer()
                    Button("Done") { project.sheet = nil }.keyboardShortcut(.cancelAction)
                }
            } else {
                Text("Activate an account with an invitation key or restore your account to start sharing.")
                HStack {
                    Button("Cancel") { project.sheet = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if library.canRestore {
                        Button("Restore Account…") {
                            project.sheet = nil
                            CosetApp.shared.showProjects()
                            library.sheet = .recovery(.restore)
                        }
                    }
                    Button("Activate…") {
                        project.sheet = nil
                        CosetApp.shared.showProjects(.invitations)
                    }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .onAppear { name = project.name; library.start() }
        .frame(width: 400).padding(24).interactiveDismissDisabled(project.joinInProgress)
    }
}

struct AccessActions: View {
    @ObservedObject var library: ProjectLibrary
    let original: WorkspaceProject
    let members: [Collaborator]
    let dismissed: () -> Void
    let problem: (String) -> Void
    @State private var choice: ProjectAccessUI.Confirmation?
    private var access: ProjectAccessUI {
        ProjectAccessUI(project: library.project(original.id) ?? original, viewer: library.username, members: members)
    }

    var body: some View {
        let state = access
        VStack(alignment: .leading) {
            if let note = state.notice {
                Text(verbatim: note).font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                ForEach(state.actions, id: \.self) { action in
                    if action == .offer {
                        Menu("Ownership") {
                            transfer(state, leaving: false)
                            transfer(state, leaving: true)
                        }.fixedSize()
                    } else {
                        Button(action.label) { choice = state.confirm(action) }
                    }
                }
            }
        }
        .disabled(library.busy || members.isEmpty)
        .alert(item: $choice) { confirmation in
            let action = confirmation.action
            let confirm: Alert.Button = action.destructive
                ? .destructive(Text(action.button)) { run(confirmation) }
                : .default(Text(action.button)) { run(confirmation) }
            return Alert(title: Text(verbatim: confirmation.title), message: Text(verbatim: confirmation.message),
                         primaryButton: confirm, secondaryButton: .cancel())
        }
    }

    private func transfer(_ state: ProjectAccessUI, leaving: Bool) -> some View {
        Menu(leaving ? "Transfer and Disconnect" : "Transfer and Stay") {
            ForEach(state.editors, id: \.self) { name in
                Button("@\(name)…") { choice = state.confirm(.offer, target: name, leave: leaving) }
            }
        }
    }

    private func run(_ selected: ProjectAccessUI.Confirmation) {
        Task { @MainActor in
            let current = access.confirm(
                selected.action, target: selected.fields.str("target"), leave: selected.fields.flag("leave"))
            guard let current, current.paper.sameAccess(as: selected.paper), current.title == selected.title else {
                problem("Refresh Projects before continuing.")
                return
            }
            do {
                try await library.changeProject(selected.operation, project: selected.paper, fields: selected.fields)
                dismissed()
            } catch { problem(error.localizedDescription) }
        }
    }
}
