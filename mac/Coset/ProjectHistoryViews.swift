import AppKit
import SwiftUI

struct ProjectHistoryPanel: View {
    @ObservedObject var p: Project
    @ObservedObject var history: ProjectTimeline
    @State private var naming = false
    @State private var confirming = false
    @State private var reverting = false
    @State private var whole = false
    @State private var name = ""
    @State private var current = false
    private typealias Display = FileHistory.Display
    private var size: CGSize {
        let area = p.window?.screen?.visibleFrame.size ?? CGSize(width: 1280, height: 850)
        return CGSize(width: min(1050, max(890, area.width - 80)), height: min(655, max(465, area.height - 155)))
    }
    private var scope: String {
        if !p.shared { return "On this Mac" }
        return p.online ? "Shared history" : "Offline · Last synced versions"
    }
    var body: some View {
        VStack(spacing: 0) {
            header
            Rule()
            HStack(spacing: 0) {
                versions.frame(width: 240).background(Paint.panel)
                Rule(vertical: true)
                VStack(spacing: 0) {
                    comparisonBar
                    Rule()
                    if history.changed || !history.problem.isEmpty { warning }
                    if history.selected != nil {
                        HStack(spacing: 0) {
                            fileList.frame(width: size.width >= 970 ? 183 : 155).background(Paint.bar)
                            Rule(vertical: true)
                            inspector.frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    } else if history.loading {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if history.namedOnly {
                        empty("bookmark", "No named versions yet", "Name a version to find it quickly later.")
                    } else {
                        empty(
                            "clock", "No versions yet",
                            p.shared
                                ? "Shared versions appear here as changes sync."
                                : "Save your first project file to begin.")
                    }
                }
            }
            Rule()
            footer
        }
        .background(Paint.paper).foregroundStyle(Paint.ink).font(.system(size: 13))
        .frame(width: size.width, height: size.height)
        .interactiveDismissDisabled(history.applying)
        .onChange(of: p.sync.int("historyThrough")) { _, _ in history.historyAdvanced() }
        .onChange(of: history.loading) { _, busy in if !busy { history.historyAdvanced() } }
        .alert(whole ? "Restore this file?" : "Restore the selected changes?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button(whole ? "Restore File" : "Restore Selection") { history.restore(whole: whole) }
                .disabled(!history.canRestoreFile || (!whole && history.proposal == nil))
        } message: {
            Text(confirmation)
        }
        .alert("Revert the merge from \(history.selected?.name ?? "")?", isPresented: $reverting) {
            Button("Cancel", role: .cancel) {}
            Button("Revert Merge", role: .destructive) { history.revertMerge() }
                .disabled(!history.latestMerge || !history.canWrite)
        } message: {
            Text("Restore the files on \(p.liveName) to their state before the merge. This creates a new live version. Git commits stay unchanged.")
        }
    }

    private var confirmation: String {
        guard let entry = history.comparison?.entry else { return "Compare this file again." }
        let path = (entry.reference ?? entry.file).path
        let scope = p.shared ? "This creates a new edit for everyone." : "This creates a new version on this Mac."
        if entry.reference == nil { return "Bring back “\(path)” from the selected version? \(scope)" }
        return whole
            ? "Replace the entire contents of “\(path)”, including later edits? \(scope)"
            : "Apply only the checked changes to “\(path)”? \(scope)"
    }

    private var header: some View {
        HStack(spacing: 10) {
            PanelHeading(icon: "clock.arrow.circlepath", title: "Project History", detail: "\(p.name)  ·  \(scope)")
            if history.applying || history.loading { ProgressView().controlSize(.small) }
            Button {
                name = ""
                current = history.selected == nil
                naming = true
            } label: {
                Label("Name Version…", systemImage: "bookmark")
            }
            .buttonStyle(OutlineButton()).disabled(!history.canWrite)
            .popover(isPresented: $naming, arrowEdge: .bottom) { nameVersion }
            if let folder = history.saved {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([folder])
                } label: {
                    Label("Show in Finder", systemImage: "checkmark.circle")
                }
                .buttonStyle(OutlineButton())
            } else {
                Menu {
                    ForEach(HistoryUI.Export.allCases, id: \.self) { action in
                        Button(action.title) {
                            switch action {
                            case .archive: history.exportPaper()
                            case .folder: history.export()
                            }
                        }
                    }
                } label: {
                    Label("Export", systemImage: "square.and.arrow.down")
                }
                .disabled(!history.canExport)
                .help("Save this version as a ZIP or a private folder.")
            }
            Button("Done") { p.sheet = nil }.keyboardShortcut(.cancelAction)
                .buttonStyle(OutlineButton()).disabled(history.applying)
        }
        .padding(.horizontal, 19).padding(.vertical, 14)
    }

    private var nameVersion: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("Name a version").font(.headline)
            if let selected = history.selected {
                Picker("Version", selection: $current) {
                    Text("Selected version").tag(false)
                    Text("Current project").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
                if !current { Text(selected.label).foregroundStyle(Paint.faint).lineLimit(2) }
            }
            TextField("e.g. Submitted to the journal", text: $name)
                .textFieldStyle(.roundedBorder)
            Text(
                p.shared
                    ? "Everyone in this project will see the name." : "The name stays in this folder’s history."
            )
            .font(.callout).foregroundStyle(Paint.faint)
            HStack {
                Spacer()
                Button("Cancel") { naming = false }.buttonStyle(OutlineButton())
                Button("Save Name") {
                    naming = false
                    history.name(name, current: current)
                }
                .keyboardShortcut(.defaultAction).buttonStyle(MainButton())
                .disabled(
                    name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || name.unicodeScalars.count > 80 || !history.canWrite)
            }
        }
        .padding(18).frame(width: 342).tint(Paint.accent)
    }

    private var versions: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 7) {
                Picker(
                    "Versions", selection: Binding(get: { history.namedOnly }, set: { history.filter(named: $0) })
                ) {
                    Text("All").tag(false)
                    Text("Named").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden()
                Spacer(minLength: 0)
                ToolButton("arrow.clockwise", "Refresh versions", small: true) { history.load() }
                    .disabled(history.loading)
            }
            .padding(.horizontal, 12).frame(height: 44)
            Rule()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if history.newerAvailable && !history.loading {
                        Button("Show New Versions") { history.load() }
                            .buttonStyle(HoverButton()).foregroundStyle(Paint.accent)
                    }
                    let rows = history.versions
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if index == 0 || HistoryTime.day(rows[index - 1].received) != HistoryTime.day(row.received) {
                            HistoryDay(row.received)
                        }
                        versionRow(row)
                        if let members = history.details[row.id] {
                            ForEach(members) { step in
                                versionRow(step, nested: true)
                                    .padding(.leading, 24)
                                    .overlay(alignment: .leading) { Rule(vertical: true).padding(.leading, 12) }
                            }
                            if members.count < row.count {
                                Button("Show Earlier Edits") { history.earlierSteps(row) }
                                    .buttonStyle(HoverButton()).foregroundStyle(Color.accentColor)
                                    .padding(.leading, 18)
                                    .disabled(history.readingSteps.contains(row.id))
                            }
                        }
                    }
                    if history.more {
                        Button("Show Older Versions") { history.load(older: true) }
                            .buttonStyle(HoverButton()).foregroundStyle(Paint.accent).disabled(history.loading)
                    }
                }
                .padding(8)
            }
            Rule()
            Toggle(
                "Group by session", isOn: Binding(get: { !history.expanded }, set: { _ in history.toggleGrouping() })
            )
            .toggleStyle(.switch).controlSize(.small).font(.system(size: 12))
            .padding(.horizontal, 16).padding(.vertical, 10)
            .disabled(history.loading || history.namedOnly)
            .help(HistoryTime.help)
        }
        .disabled(history.applying)
    }

    private func versionRow(_ row: ProjectVersion, nested: Bool = false) -> some View {
        let on = history.selected?.id == row.id && history.selected?.first == row.first
        let open = history.details[row.id] != nil
        let time = HistoryTime.span(row.started, row.received, precise: nested || history.expanded)
        return HStack(spacing: 0) {
            if row.count > 1 {
                ToolButton(
                    open ? "chevron.down" : "chevron.right", "\(open ? "Hide" : "Show") \(row.count) edits", small: true
                ) { history.toggleMembers(row) }
            }
            Button {
                history.select(row)
            } label: {
                HStack(alignment: .top, spacing: 8) {
                    if row.count <= 1 && !nested {
                        Image(systemName: row.symbol).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(on || !row.name.isEmpty ? Paint.accent : Paint.faint)
                            .frame(width: 16, height: 16)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        if !nested {
                            Text(row.title).font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(on ? Paint.accent : Paint.ink)
                                .lineLimit(2).multilineTextAlignment(.leading)
                        }
                        HStack(spacing: 4) {
                            Text(row.author.historyLabel(shared: p.shared)).foregroundStyle(row.author.historyColor(shared: p.shared)).lineLimit(1)
                                .help(row.author.help)
                            Spacer(minLength: 0)
                            if nested || history.expanded || time == nil {
                                Text("#\(String(row.id))").monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        if let time {
                            Text(time).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                        }
                        if !row.detail.isEmpty {
                            Text(row.detail).lineLimit(1).truncationMode(.middle).foregroundStyle(Paint.body)
                        }
                    }
                    .font(.system(size: 11.5)).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 3).padding(.vertical, nested ? 5 : 8)
            }
            .buttonStyle(HoverButton(selected: on, compact: true))
            .accessibilityAddTraits(on ? .isSelected : [])
            .help(row.label + "\n" + row.author.help)
            .contextMenu {
                if let before = row.previous {
                    Button("View Version Before This Change") { history.select(before) }
                }
                Button("Compare Against This Version") { history.compare(with: row) }.disabled(on)
            }
        }
    }

    private var comparisonBar: some View {
        HStack(spacing: 9) {
            Text("Compare with").foregroundStyle(Paint.faint)
            Menu {
                if let version = history.selected, let prior = version.previous {
                    Button(version.beforeLabel) { history.compare(with: prior) }
                }
                Button("Current project") { history.compare(with: nil) }
                Divider()
                ForEach(history.versions) { row in
                    Button(row.label) { history.compare(with: row) }.disabled(history.selected?.id == row.id)
                }
            } label: {
                Text(history.comparingPrevious ? history.selected?.beforeLabel ?? "Previous version" : history.other?.shortLabel ?? "Current project")
                    .lineLimit(1).truncationMode(.middle)
            }
            .frame(maxWidth: 268, alignment: .leading)
            .help(history.other?.label ?? "Compare with an earlier version")
            .disabled(history.selected == nil || history.applying)
            Spacer(minLength: 0)
            if let version = history.selected, let prior = version.previous, ["external", "merge"].contains(version.kind) {
                Button(version.kind == "merge" ? "Before This Merge" : "Before This Save") { history.select(prior) }
                    .buttonStyle(HoverButton()).foregroundStyle(Paint.accent)
                    .disabled(history.applying)
            } else if let selected = history.selected {
                Text(selected.name.isEmpty && selected.kind != "before" ? selected.when : selected.title)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(Paint.faint)
            }
        }
        .font(.system(size: 12.5)).padding(.horizontal, 14).frame(height: 44)
    }

    private var warning: some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
            Text(history.changed ? "The file changed during review." : history.problem)
                .font(.callout).lineLimit(3).textSelection(.enabled)
            Spacer()
            Button("Compare Again") {
                if history.selected != nil { history.compare(with: history.other) } else { history.load() }
            }
            .buttonStyle(OutlineButton()).disabled(history.applying || history.loading)
        }
        .foregroundStyle(Paint.orange).padding(10).background(Paint.orange.opacity(0.08))
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Subheading("Files")
                Spacer()
                Text("\(history.files.count)").font(.caption).foregroundStyle(Paint.faint)
            }
            .padding(.horizontal, 14).frame(height: 42)
            Rule()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    ForEach(history.files) { entry in
                        let on = history.fileID == entry.id
                        Button {
                            history.open(entry)
                        } label: {
                            HStack(alignment: .top, spacing: 6) {
                                FileIcon(file: entry.file, selected: on).frame(height: 16)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.file.path).font(.system(size: 12.5, weight: on ? .medium : .regular))
                                        .lineLimit(1).truncationMode(.middle)
                                    if entry.changed {
                                        Text(entry.description).font(.system(size: 11)).foregroundStyle(Paint.faint)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.vertical, 7).foregroundStyle(on ? Paint.accent : Paint.body)
                        }
                        .buttonStyle(HoverButton(selected: on, compact: true))
                        .help(entry.file.path)
                    }
                }
                .padding(7)
            }
        }
        .disabled(history.applying)
    }

    @ViewBuilder private var inspector: some View {
        if let pair = history.comparison {
            VStack(spacing: 0) {
                if let path = pair.entry.reference?.path, let old = pair.entry.selected?.path, path != old {
                    Text("“\(old)” is now “\(path)” in the comparison. Restoring keeps the current path.")
                        .font(.callout).foregroundStyle(Paint.faint).padding(10)
                    Rule()
                }
                if pair.entry.file.isSource {
                    HStack {
                        Picker("View", selection: $history.display) {
                            if pair.entry.selected != nil && pair.entry.reference != nil {
                                Text("Changes").tag(Display.changes)
                            }
                            if history.comparingPrevious {
                                if pair.entry.reference != nil { Text("Before").tag(Display.current) }
                                if pair.entry.selected != nil { Text("After").tag(Display.version) }
                            } else {
                                if pair.entry.selected != nil { Text("Version").tag(Display.version) }
                                if pair.entry.reference != nil {
                                    Text(history.other == nil ? "Current" : "Other").tag(Display.current)
                                }
                            }
                            if history.canChoose && !pair.diff.tooLarge && !pair.diff.changes.isEmpty {
                                Text("Result").tag(Display.result)
                            }
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(maxWidth: 322)
                        Spacer(minLength: 0)
                        if history.display == .changes && !pair.diff.tooLarge {
                            if pair.diff.deletions > 0 {
                                Text("−\(pair.diff.deletions)").foregroundStyle(Paint.alert)
                            }
                            if pair.diff.additions > 0 {
                                Text("+\(pair.diff.additions)").foregroundStyle(Paint.accent)
                            }
                        }
                    }
                    .font(.system(size: 12, weight: .medium)).padding(.horizontal, 14).frame(height: 42)
                    Rule()
                    source(pair)
                } else {
                    asset(pair)
                }
            }
        } else if history.loading {
            ProgressView().controlSize(.small)
        } else if history.files.isEmpty {
            empty("folder", "No files in this version", "Choose another version to view its files.")
        } else {
            empty("doc", "Choose a file", "Select a file to compare its contents.")
        }
    }

    @ViewBuilder private func source(_ pair: ProjectTimeline.Comparison) -> some View {
        switch history.display {
        case .version: HistoryText(text: pair.version).id(history.selected?.id)
        case .current: HistoryText(text: pair.reference).id(pair.seq)
        case .result:
            if let plan = history.proposal {
                HistoryText(text: plan.result, highlights: plan.highlights).id(history.chosen)
            } else {
                empty("checklist", "No preview yet", "Select changes to preview the result.")
            }
        case .changes:
            if pair.diff.tooLarge {
                empty(
                    "doc.on.doc", "Too many changes to display",
                    "Use the full text views or save a private folder copy.")
            } else if pair.diff.changes.isEmpty {
                empty("equal.circle", "The text matches", "Open Version to read the complete file.")
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(pair.diff.changes) { change in
                            HistoryChangeCard(
                                change: change,
                                selected: Binding(
                                    get: { history.chosen.contains(change.id) },
                                    set: { toggle in
                                        if toggle {
                                            history.chosen.insert(change.id)
                                        } else {
                                            history.chosen.remove(change.id)
                                        }
                                    }), selectable: history.canChoose)
                        }
                    }
                    .padding(14).disabled(history.changed || history.applying)
                }
                .id(pair.entry.id)
            }
        }
    }

    private func asset(_ pair: ProjectTimeline.Comparison) -> some View {
        VStack(spacing: 13) {
            Text(pair.entry.file.path).font(.headline).textSelection(.enabled)
            if pair.entry.selected?.asset == pair.entry.reference?.asset, let file = pair.entry.selected {
                figure("Same in both versions", file, pair.image)
            } else {
                HStack(spacing: 16) {
                    if let old = pair.entry.selected { figure("Version", old, pair.image) }
                    if let new = pair.entry.reference {
                        figure(history.other == nil ? "Current" : "Other", new, pair.referenceImage)
                    }
                }
            }
            Text("Save a folder copy to open the original file on this Mac.")
                .multilineTextAlignment(.center).font(.callout).foregroundStyle(Paint.faint)
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func figure(_ name: String, _ file: ProjectFile, _ thumbnail: CGImage?) -> some View {
        VStack(spacing: 9) {
            Text(name).font(.system(size: 12.5, weight: .medium))
            if let thumbnail {
                Image(decorative: thumbnail, scale: 2)
                    .resizable().scaledToFit().padding(10)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Paint.line))
                if file.ext == "pdf" { Text("First page").foregroundStyle(Paint.faint) }
            } else {
                Image(systemName: file.icon).font(.system(size: 34)).foregroundStyle(Paint.accent)
                Text("Preview unavailable").foregroundStyle(Paint.faint)
            }
            Text(String(file.asset.prefix(12))).monospaced().textSelection(.enabled).foregroundStyle(Paint.faint)
        }
        .font(.system(size: 12)).help(file.asset).frame(maxWidth: .infinity)
    }

    private func empty(_ symbol: String, _ title: String, _ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 26)).foregroundStyle(Paint.accent)
            Text(title).fontWeight(.semibold)
            Text(text).font(.callout).foregroundStyle(Paint.faint).multilineTextAlignment(.center)
        }
        .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 12) {
            if history.other != nil {
                if history.latestMerge {
                    Button("Revert Merge…") { reverting = true }
                        .buttonStyle(OutlineButton()).disabled(!history.canWrite || (p.shared && !p.synced))
                } else {
                    Label("Comparing two past versions", systemImage: "lock")
                }
                Spacer()
                Button("Compare with Current Project") { history.compare(with: nil) }
                    .buttonStyle(OutlineButton()).disabled(history.applying)
            } else {
                Group {
                    if !history.chosen.isEmpty {
                        Text(
                            "\(history.chosen.count) of \(history.comparison?.diff.changes.count ?? 0) changes selected"
                        )
                        .foregroundStyle(Paint.accent).fontWeight(.medium)
                    } else if !history.notice.isEmpty {
                        Text(history.notice)
                    } else if history.comparison?.entry.selected == nil && history.comparison != nil {
                        Text("This file is absent from the selected version.")
                    } else if history.comparison?.entry.reference == nil && history.comparison != nil {
                        Text("Restore this file at its original path.")
                    } else if history.canChoose && history.comparison?.different == true {
                        Text("Select changes to preview the result.")
                    } else {
                        Text(
                            p.shared
                                ? "Restores sync as new edits for everyone."
                                : "Restores create a new version on this Mac.")
                    }
                }
                .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                Button("Restore File…") {
                    whole = true
                    confirming = true
                }
                .buttonStyle(OutlineButton()).disabled(!history.canRestoreFile)
                if history.canChoose {
                    Button("Restore Selection…") {
                        whole = false
                        confirming = true
                    }
                    .buttonStyle(MainButton()).disabled(!history.canRestoreFile || history.proposal == nil)
                }
            }
        }
        .foregroundStyle(Paint.faint).font(.system(size: 12.5))
        .padding(.horizontal, 17).frame(height: 57).background(Paint.header)
    }
}
