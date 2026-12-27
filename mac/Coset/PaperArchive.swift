import AppKit
import SwiftUI
import UniformTypeIdentifiers

extension ServiceClient {
    @MainActor func perform(_ command: JSON) async throws -> JSON {
        try await withCheckedThrowingContinuation { continuation in
            send(command) { continuation.resume(with: $0) }
        }
    }
}

private final class ExtraFiles: ObservableObject {
    let names: [String]
    @Published var selection: Set<String>
    init(_ names: [String]) {
        self.names = names
        selection = Set(names.filter(PaperTool.commonInput))
    }
}
private struct ExtraFilePicker: View {
    @ObservedObject var files: ExtraFiles
    @State private var expanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            DisclosureGroup("Additional local files (\(files.selection.count) of \(files.names.count))", isExpanded: $expanded) {
                HStack {
                    Button("Select All") { files.selection = Set(files.names) }
                    Button("Clear") { files.selection.removeAll() }
                }.buttonStyle(.link)
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(files.names, id: \.self) { path in
                            Toggle(path, isOn: Binding(get: { files.selection.contains(path) }, set: {
                                if $0 { files.selection.insert(path) } else { files.selection.remove(path) }
                            })).lineLimit(1).truncationMode(.middle).help(path)
                        }
                    }
                }.frame(height: 110)
            }
        }.frame(width: 350, alignment: .leading).padding(10)
    }
}

extension Project {
    /// Copy the selected version of the active branch. The service reads a
    /// frozen journal position, including saves yet to reach the server.
    @MainActor func stagePaper(_ request: JSON = [:], extras: [String] = []) async throws -> URL {
        guard let state, isConnected, !switchingBranch, !dirty, journalIssue.isEmpty else {
            throw CosetError("Wait for the local save to finish.")
        }
        var packet = request
        packet["op"] = "stagePaper"
        packet["extras"] = extras
        let result = try await service.perform(packet)
        let folder = URL(fileURLWithPath: result.str("folder"), isDirectory: true).standardizedFileURL
        let expected = state.appendingPathComponent("Exports", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL
        guard folder.lastPathComponent.hasPrefix("Coset version "),
              folder.resolvingSymlinksInPath().deletingLastPathComponent().path == expected.path else {
            throw CosetError("Couldn’t prepare this version.")
        }
        return folder
    }
    func exportPaper(version: JSON = [:], duplicate: Bool = false) {
        guard !exporting, ready, !files.isEmpty || !version.isEmpty else { return }
        exporting = true
        let draft = liveID
        Task { @MainActor in
            defer { exporting = false }
            do {
                let extras: [String]
                if version.isEmpty && !checkoutBlocked {
                    extras = try await service.perform(["op": "paperExtras"])["files"] as? [String] ?? []
                } else { extras = [] }
                guard isConnected, liveID == draft else { return }
                let additional = ExtraFiles(extras)
                let panel = NSSavePanel()
                panel.title = duplicate ? "Duplicate Project" : "Export Paper"
                panel.prompt = duplicate ? "Duplicate" : "Export"
                let base = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
                panel.nameFieldStringValue = base + (duplicate ? " Copy" : ".zip")
                if !duplicate { panel.allowedContentTypes = [.zip] }
                let open = suggestions.filter { $0.pending && !$0.isComment }.count
                if open > 0 && version.isEmpty {
                    panel.message = PaperTool.openSuggestions(open)
                }
                if !extras.isEmpty {
                    let view = NSHostingView(rootView: ExtraFilePicker(files: additional))
                    view.sizingOptions = [.intrinsicContentSize]
                    panel.accessoryView = view
                }
                guard panel.runModal() == .OK, let url = panel.url else { return }
                if duplicate { try CosetApp.shared.checkNewFolder(url) }
                guard draft == liveID, isConnected else { throw CosetError("Reopen the original branch and try again.") }
                let snapshot = try await stagePaper(version, extras: additional.selection.sorted())
                try await Task.detached(priority: .userInitiated) {
                    try PaperTool.deliver(snapshot, to: url, duplicate: duplicate)
                }.value
                if duplicate { CosetApp.shared.open(url) } else { notify("Exported \(url.lastPathComponent)") }
            } catch {
                if sheet == .projectHistory { timeline?.exportProblem(error) }
                else { self.error(error) }
            }
        }
    }
}
