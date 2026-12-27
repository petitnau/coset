import Foundation
#if canImport(AppKit)
import AppKit
import SwiftUI
#endif

struct ProjectReplacement {
    struct Query: Equatable {
        var find: String
        var replacement: String
        let label: Bool
        var exact: Bool
        var file: String? = nil
        var title: String {
            if label { return "Rename Label" }
            return file == nil ? ProjectReplacement.projectTitle : ProjectReplacement.fileTitle
        }
    }

    static let projectTitle = "Replace in Project"
    static let fileTitle = "Replace in File"
    struct Document {
        let id: String
        let path: String
        let text: String
        let isTeX: Bool
    }
    struct Row: Identifiable {
        let id: Int
        let file: String
        let path: String
        let line: Int
        let edit: SourceEdit
        let left: String
        let original: String
        let right: String
    }
    let documents: [Document]
    let query: Query
    var rows = [Row]()
    var issue: String?
    var count: Int { Set(rows.map(\.file)).count }
    init(documents: [Document], query: Query) {
        // File scope follows the file identity captured when the command
        // opened. Label renames always include references in other files.
        if !query.label, let id = query.file {
            self.documents = documents.filter { $0.id == id }
        } else {
            self.documents = documents
        }
        self.query = query
        guard !query.find.isEmpty else { return }
        if query.label, let reason = ReferenceIndex.invalidKey(query.replacement) {
            issue = reason
            return
        }
        var definitions = 0
        for document in self.documents {
            if Task.isCancelled { return }
            let ns = document.text as NSString
            var ranges = [NSRange]()
            if query.label {
                guard document.isTeX else { continue }
                let doc = TeXReferences(document.text)
                if !query.find.sameSource(as: query.replacement) &&
                    doc.labels.contains(where: { $0.key.sameSource(as: query.replacement) }) {
                    issue = "Another label already uses this key in \(document.path)."
                    return
                }
                let labels = doc.labels.filter { $0.key.sameSource(as: query.find) }
                definitions += labels.count
                ranges = labels.map(\.range)
                ranges += doc.completeUses.filter {
                    !TeXReferences.citations.contains($0.command) && $0.key.sameSource(as: query.find)
                }.map(\.token)
                ranges.sort { $0.location < $1.location }
            } else {
                var cursor = 0
                let options: NSString.CompareOptions = query.exact ? [.literal] : [.literal, .caseInsensitive]
                while cursor < ns.length {
                    let match = ns.range(of: query.find, options: options,
                                         range: NSRange(location: cursor, length: ns.length - cursor))
                    guard match.location != NSNotFound, match.length > 0 else { break }
                    ranges.append(match)
                    if ranges.count > 1024 || Task.isCancelled { break }
                    cursor = NSMaxRange(match)
                }
            }
            guard ranges.count <= 1024, rows.count + ranges.count <= 4096 else {
                issue = "Narrow your search before replacing this many matches."
                return
            }
            var last = 0, line = 1
            for range in ranges {
                let old = ns.substring(with: range)
                guard !old.sameSource(as: query.replacement) else { continue }
                line += ns.substring(with: NSRange(location: last, length: range.location - last)).utf8.filter { $0 == 10 }.count
                last = range.location
                let end = NSMaxRange(range)
                // A generated .bib or .tex file can contain a single very
                // long line. Bound both the scan and the temporary strings.
                let start = max(0, range.location - 96)
                let left = ns.substring(with: NSRange(location: start, length: range.location - start))
                    .components(separatedBy: .newlines).last ?? ""
                let right = ns.substring(with: NSRange(location: end, length: min(96, ns.length - end)))
                    .components(separatedBy: .newlines).first ?? ""
                rows.append(Row(id: rows.count, file: document.id, path: document.path, line: line,
                                edit: SourceEdit(range, query.replacement), left: String(left.suffix(56)), original: old,
                                right: String(right.prefix(60)).trimmingCharacters(in: .newlines)))
            }
        }
        if query.label && definitions != 1 {
            issue = definitions == 0 ? "This label has no literal definition." : "Resolve duplicate definitions before renaming this label."
        } else if count > 512 || rows.count * query.replacement.utf8.count > 1_048_576 {
            issue = "Narrow the search or use a shorter replacement."
        }
    }

    /// Check the exact visible edition right before committing. Re-running
    /// the search silently could include a coauthor's brand new sentence.
    func plan(_ selection: Set<Int>, current: [Document]) throws -> [(file: String, changes: [SourceEdit])] {
        let chosen = rows.filter { selection.contains($0.id) }
        guard issue == nil, !chosen.isEmpty, !query.label || chosen.count == rows.count else {
            throw CosetError("Check the selected changes.")
        }
        let visible = Dictionary(current.map { ($0.id,$0) }, uniquingKeysWith: { first,_ in first })
        let groups = Dictionary(grouping: chosen, by: \.file)
        var edits = [(file: String, changes: [SourceEdit])]()
        if query.label && Set(documents.filter(\.isTeX).map(\.id)) != Set(current.filter(\.isTeX).map(\.id)) {
            throw CosetError("The project changed. Refresh the preview.")
        }
        for document in self.documents {
            guard groups[document.id] != nil || query.label && document.isTeX else { continue }
            guard visible[document.id]?.path == document.path, visible[document.id]?.text.sameSource(as: document.text) == true else {
                throw CosetError("\(document.path) changed. Refresh the preview.")
            }
            if let items = groups[document.id] { edits.append((document.id, items.map(\.edit))) }
        }
        return edits
    }
}

#if canImport(AppKit)
extension ProjectReplacement {
    func apply(_ selection: Set<Int>, to p: Project) throws {
        guard let editor = p.editor, !p.switchingBranch, p.canEdit else { throw CosetError("Check the selected changes.") }
        let edits = try plan(selection, current: p.replacementFiles)
        try editor.applyLinked(edits, action: query.title)
    }
}

extension Project {
    var replacementFiles: [ProjectReplacement.Document] {
        let visible = visibleSources
        return files.compactMap { file in
            guard let text = visible[file.id] else { return nil }
            return .init(id:file.id, path:file.path, text:text, isTeX:file.isTeX)
        }
    }
    func showReplacement(label: String? = nil, inFile: Bool = false) {
        guard sheet == nil, ready, !switchingBranch, canEdit, editor?.hasMarkedText() != true else { return }
        editor?.vim.flushMapping()
        references.dismiss()
        replacementLabel = label
        replacementFile = inFile && label == nil ? activeID : nil
        sheet = .replaceProject
    }
    func renameLabelAtCursor() {
        guard let editor, let key = references.index?.symbol(in: activeID, at: editor.selectedRange().location),
              !key.citation else {
            notify("Place the cursor on a label or reference.")
            return
        }
        showReplacement(label: key.name)
    }
}

struct ReplacementPanel: View {
    @ObservedObject var project: Project
    @State private var draft: ProjectReplacement.Query
    @State private var preview: ProjectReplacement?
    @State private var selected = Set<Int>()
    @State private var error = ""
    @State private var refresh = UUID()
    @FocusState private var focus: Field?
    private enum Field { case find, replace }
    private struct Ticket: Equatable { let query: ProjectReplacement.Query; let id: UUID }
    init(project p: Project) {
        project = p
        let key = p.replacementLabel
        let selected = p.editor?.selectedRange() ?? NSRange()
        let current = p.activeText as NSString
        let term = selected.length > 0 && selected.length < 512 && NSMaxRange(selected) <= current.length
            ? current.substring(with: selected) : ""
        _draft = State(initialValue: .init(find: key ?? (p.pane == .search || term.isEmpty ? p.search : term),
                                          replacement: key ?? "", label: key != nil, exact: key != nil,
                                          file: p.replacementFile))
    }
    private var title: String { draft.title }
    private var action: String {
        if project.suggesting { return "Suggest Changes" }
        if draft.label { return "Rename" }
        return selected.count == preview?.rows.count ? "Replace All" : "Replace Selected"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if !draft.label { Toggle("Match case", isOn: $draft.exact) }
            }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 7) {
                GridRow {
                    Text(draft.label ? "Label" : "Find")
                    if draft.label { Text(draft.find).font(.body.monospaced()).textSelection(.enabled) }
                    else { TextField("Find", text: $draft.find).focused($focus, equals: .find) }
                }
                GridRow {
                    Text(draft.label ? "New key" : "Replace")
                    TextField(draft.label ? "New label" : "Replace with", text: $draft.replacement)
                        .focused($focus, equals: .replace)
                }
            }.textFieldStyle(.roundedBorder).autocorrectionDisabled()
            Group {
                if let result = preview, result.query == draft {
                    if let issue = result.issue {
                        Text(issue).foregroundStyle(.secondary)
                    } else if result.rows.isEmpty {
                        Text(draft.find.isEmpty ? "Enter text to find." : "No changes").foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(result.rows) { row in
                                    if row.id == 0 || result.rows[row.id - 1].file != row.file {
                                        Text(row.path).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                                            .padding(.top, 12).padding(.bottom, 6)
                                    }
                                    item(row)
                                }
                            }.padding(.horizontal, 12).padding(.bottom, 10)
                        }
                    }
                } else { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.quaternary))
            if !error.isEmpty { Text(error).font(.callout).foregroundStyle(Paint.alert) }
            HStack {
                if let result = preview, result.issue == nil, !result.rows.isEmpty {
                    Text("\(selected.count) selected").font(.callout).foregroundStyle(.secondary)
                    if !draft.label {
                        Button(selected.isEmpty ? "Select All" : "Clear") {
                            selected = selected.isEmpty ? Set(result.rows.map(\.id)) : []
                        }.buttonStyle(.link)
                    }
                }
                Button { refresh = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless).help("Refresh Preview").accessibilityLabel("Refresh Preview")
                Spacer()
                Button("Cancel") { project.sheet = nil }.keyboardShortcut(.cancelAction)
                Button(action) { apply() }.keyboardShortcut(.defaultAction)
                    .disabled(preview?.query != draft || preview?.issue != nil || selected.isEmpty || !project.canEdit)
            }
        }
        .padding(22).frame(width: 650, height: 480)
        .onAppear { focus = draft.label || !draft.find.isEmpty ? .replace : .find }
        .task(id: Ticket(query: draft, id: refresh)) {
            let query = draft
            error = ""
            preview = nil
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let files = project.replacementFiles
            let job = Task.detached(priority: .userInitiated) { ProjectReplacement(documents: files, query: query) }
            let result = await withTaskCancellationHandler(operation: { await job.value }, onCancel: { job.cancel() })
            guard !Task.isCancelled else { return }
            preview = result
            selected = Set(result.rows.map(\.id))
        }
    }
    private func item(_ row: ProjectReplacement.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            if !draft.label {
                Toggle("Line \(row.line)", isOn: Binding(get: { selected.contains(row.id) }, set: {
                    if $0 { selected.insert(row.id) } else { selected.remove(row.id) }
                })).labelsHidden().accessibilityLabel("Line \(row.line) in \(row.path)")
            }
            Text(String(row.line)).foregroundStyle(.tertiary).frame(width: 35, alignment: .trailing)
            Group {
                Text(row.left)
                + Text(row.original).strikethrough().foregroundColor(.red)
                + Text(row.edit.text).foregroundColor(.green).bold()
                + Text(row.right)
            }
            .textSelection(.enabled).lineLimit(3).truncationMode(.middle)
        }.font(.system(size: 12, design: .monospaced)).padding(.vertical, 4)
    }
    private func apply() {
        guard let preview, preview.query == draft else { return }
        do {
            try preview.apply(selected, to: project)
            project.sheet = nil
            project.window?.makeFirstResponder(project.editor)
            if draft.label { project.references.showReport(for: ReferenceKey(draft.replacement, citation: false)) }
        } catch { self.error = error.localizedDescription }
    }
}
#endif
