import AppKit
import SwiftUI

struct ReviewNotice: View {
    @ObservedObject var p: Project
    let draft: FileRevision
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Paint.orange)
                Text(draft.path).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                Text("An external save could undo newer work. Both copies are on this Mac.")
                    .foregroundStyle(Paint.body)
                Spacer(minLength: 5)
                if Set(p.reviews.map(\.fileID)).count > 1 {
                    Menu("Review Saves (\(p.reviews.count))") {
                        ForEach(Dictionary(grouping: p.reviews, by: \.fileID).keys.sorted(), id: \.self) { id in
                            if let file = p.reviews.first(where: { $0.fileID == id }) {
                                Button(file.path) { p.showHistory(id) }
                            }
                        }
                    }
                    .fixedSize().disabled(!p.isConnected)
                } else {
                    Button("Compare Changes") { p.showHistory(draft.fileID) }
                        .buttonStyle(OutlineButton()).disabled(!p.isConnected)
                }
            }
            .font(.system(size: 12.5)).padding(.horizontal, 16).padding(.vertical, 7)
            .background(Paint.orange.opacity(0.08))
            Rule()
        }
    }
}

struct FileHistoryPanel: View {
    @ObservedObject var p: Project
    @ObservedObject var history: FileHistory
    @StateObject private var totals = SessionChanges()
    private typealias Display = FileHistory.Display
    @State private var confirming = false
    @State private var keepCurrent = false
    @State private var dismissNotice = false
    private var held: Bool { history.comparison?.version.held == true }
    private var compactHeight: CGFloat {
        min(600, max(465, (p.window?.screen?.visibleFrame.height ?? 800) - 155))
    }
    private var title: String { held ? "Apply Selection" : "Restore Selection" }
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                PanelHeading(icon: "clock.arrow.circlepath", title: "File History", detail: history.path)
                #if COSET_NIGHTLY
                    Subheading(Application.nightlyLabel)
                #endif
                if history.copying { ProgressView().controlSize(.small) }
                if let saved = history.saved {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([saved])
                    } label: {
                        Label("Show in Finder", systemImage: "checkmark.circle")
                    }
                    .buttonStyle(OutlineButton()).help(saved.lastPathComponent)
                } else {
                    Button {
                        history.savePrivateCopy()
                    } label: {
                        Label("Save Private Copy", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(OutlineButton())
                    .disabled(history.comparison == nil || history.copying || history.applying)
                    .help("Save the selected version in Recovered Files on this Mac.")
                }
                Button("Done") { p.sheet = nil }.keyboardShortcut(.cancelAction)
                    .buttonStyle(OutlineButton()).disabled(history.applying)
            }
            .padding(.horizontal, 20).padding(.vertical, 15)
            Rule()
            HStack(spacing: 0) {
                sidebar.frame(width: 242).background(Paint.panel)
                Rule(vertical: true)
                VStack(spacing: 0) {
                    if !history.problem.isEmpty || history.changed {
                        notice(history.changed ? "The file changed during review." : history.problem)
                    }
                    if let pair = history.comparison {
                        comparison(pair)
                    } else if history.unreadableSave != nil {
                        VStack(spacing: 12) {
                            Text("Can’t verify the external save").fontWeight(.medium)
                            Text(
                                "If you moved or edited the private copy, check Recovered Files. The current file is unchanged."
                            )
                            .foregroundStyle(Paint.faint).multilineTextAlignment(.center).frame(maxWidth: 380)
                            Button("Show Recovered Files") { p.showRecovery() }.buttonStyle(OutlineButton())
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if history.loading {
                        ProgressView("Reading local history…").controlSize(.small)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        empty(
                            "No version selected",
                            "Choose a revision on the left to see what changed.")
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(Paint.paper)
            }
            Rule()
            actions
        }
        .frame(width: 884, height: compactHeight)
        .font(.system(size: 13)).foregroundStyle(Paint.ink).background(Paint.header)
        .interactiveDismissDisabled(history.applying)
        .alert("Dismiss this notice?", isPresented: $dismissNotice) {
            Button("Cancel", role: .cancel) {}
            Button("Dismiss Notice") { history.dismissUnreadableSave() }
        } message: {
            Text(
                "This only removes the notice from this Mac. The shared text and any recovery copies will stay as they are."
            )
        }
        .alert(
            keepCurrent
                ? "Keep the current file?"
                : "Apply \(history.chosen.count) selected \(history.chosen.count == 1 ? "change" : "changes")?",
            isPresented: $confirming
        ) {
            Button("Cancel", role: .cancel) {}
            Button(keepCurrent ? "Keep Current" : title) { history.apply(keepCurrent: keepCurrent) }
        } message: {
            if keepCurrent {
                Text("The external save will remain in Recovered Files. The shared text will stay as it is.")
            } else {
                Text(
                    (p.shared
                        ? "This creates a new edit that syncs with your coauthors."
                        : "This creates a new revision of the file.")
                        + (held
                            ? " The full external save stays in Recovered Files."
                            : " You can still browse the earlier versions."))
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if history.focusedRevision != nil {
                    Button {
                        history.showAll()
                    } label: {
                        Label("All Versions", systemImage: "chevron.left")
                    }
                    .buttonStyle(HoverButton()).foregroundStyle(Paint.accent)
                    .disabled(history.loading)
                } else {
                    Subheading("On this Mac")
                }
                Spacer()
                ToolButton("arrow.clockwise", "Refresh versions", small: true) { history.load() }
                    .disabled(history.applying || history.loading)
            }
            .padding(.horizontal, 16).frame(height: 43)
            Rule()
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        if history.focusedRevision == nil, !history.pending.isEmpty {
                            ForEach(history.pending) { row in revisionRow(row) }
                            Rule().padding(.vertical, 4)
                        }
                        let rows = history.revisions
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            if index == 0 || HistoryTime.day(rows[index - 1].recorded) != HistoryTime.day(row.recorded) {
                                HistoryDay(row.recorded)
                            }
                            let before = index + 1 < rows.count ? rows[index + 1].seq : nil
                            revisionRow(row, before: before).id(row.id)
                            if history.openGroups.contains(row.id) {
                                ForEach(row.members) { step in
                                    revisionRow(step, nested: true)
                                        .padding(.leading, 18)
                                        .overlay(alignment: .leading) {
                                            Rule(vertical: true).padding(.leading, 12)
                                        }
                                }
                                if row.hasMoreSteps {
                                    Button("Show Earlier Edits") { history.earlierSteps(row) }
                                        .buttonStyle(HoverButton()).foregroundStyle(Color.accentColor)
                                        .padding(.leading, 18)
                                        .disabled(history.readingSteps.contains(row.id))
                                }
                            }
                        }
                        if history.more {
                            Button("Show Older Versions") { history.load(older: true) }
                                .buttonStyle(HoverButton()).foregroundStyle(Paint.accent)
                                .disabled(history.loading)
                        }
                    }
                    .padding(9)
                }
                .onChange(of: history.openGroups) { old, new in
                    if let id = new.subtracting(old).first { reader.scrollTo(id, anchor: .top) }
                }
            }
            Rule()
            Toggle(
                "Group by session", isOn: Binding(get: { !history.expanded }, set: { _ in history.toggleGrouping() })
            )
            .toggleStyle(.switch).controlSize(.small)
            .font(.system(size: 12)).padding(.horizontal, 16).padding(.vertical, 10)
            .disabled(history.loading || history.applying)
            .help(HistoryTime.help)
        }
        .disabled(history.applying)
    }

    private func revisionRow(_ row: FileRevision, nested: Bool = false, before: Int? = nil) -> some View {
        let selected = row.id == history.selection
        let color = row.held ? Paint.orange : (selected ? Paint.accent : Paint.faint)
        let precise = nested || history.expanded
        let open = history.openGroups.contains(row.id)
        return HStack(spacing: 0) {
            if !row.members.isEmpty {
                ToolButton(
                    open ? "chevron.down" : "chevron.right",
                    "\(open ? "Hide" : "Show") \(row.count) edits", small: true
                ) { history.toggleMembers(row) }
            }
            Button {
                history.select(row)
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    if row.members.isEmpty && !nested {
                        Image(systemName: row.symbol).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(color).frame(width: 17, height: 16)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text(row.held ? row.label : row.author.historyLabel(shared: p.shared))
                                .font(.system(size: nested ? 12 : 12.5, weight: .semibold))
                                .foregroundStyle(row.held ? Paint.orange : row.author.historyColor(shared: p.shared))
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            if !row.held, precise {
                                Text("#\(String(row.seq))").font(.system(size: 11, weight: .medium))
                                    .monospacedDigit().foregroundStyle(selected ? Paint.accent : Paint.faint)
                                    .layoutPriority(1)
                            } else if let before, row.unchangedSince == nil {
                                HistoryTotals(changes: totals, project: p, request: .init(
                                    file: history.fileID, branch: p.liveID, before: before, after: row.seq))
                            }
                        }
                        if !row.held, let event = row.eventName {
                            Text(event).font(.system(size: 11.5, weight: .medium)).foregroundStyle(Paint.body)
                        }
                        if !row.held && (!precise || row.recorded != nil) {
                            Text(row.detail(precise: precise))
                                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                .monospacedDigit()
                        }
                        if row.path != history.path {
                            Text(row.path).font(.system(size: 11)).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(Paint.faint)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, nested ? 5 : 8)
                .padding(.horizontal, 5)
            }
            .buttonStyle(HoverButton(selected: selected, compact: true))
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(
                row.held ? "Saved privately on this Mac" : "Revision \(row.seq) · \(row.path)\n\(row.author.help)")
        }
    }

    private func comparisonBar(_ pair: FileHistory.Comparison) -> some View {
        HStack(spacing: 9) {
            Text("Compare with").foregroundStyle(Paint.faint)
            Picker(
                "Compare with",
                selection: Binding(
                    get: { history.basis }, set: { history.compare(with: $0) }
                )
            ) {
                Text(pair.version.count > 1 ? "Before session" : "Previous revision").tag(FileHistory.Basis.previous)
                Text("Current file").tag(FileHistory.Basis.current)
            }
            .labelsHidden().pickerStyle(.segmented).disabled(history.loading || history.applying)
            Spacer(minLength: 4)
            Text(pair.overview).foregroundStyle(Paint.body).monospacedDigit().lineLimit(1)
        }
        .font(.system(size: 12.5)).padding(.horizontal, 16).frame(height: 43).background(Paint.bar)
    }

    @ViewBuilder private func comparison(_ pair: FileHistory.Comparison) -> some View {
        if !pair.version.held {
            comparisonBar(pair)
            Rule()
        }
        if pair.first {
            HistoryText(text: pair.selected).id(pair.version.id)
        } else if pair.missing {
            Text("This file is no longer in the project. Its external save is available below.")
                .foregroundStyle(Paint.orange).padding(14)
            HistoryText(text: pair.selected)
        } else {
            if let previous = pair.previous, previous.path != pair.version.path {
                Label("\(previous.path) → \(pair.version.path)", systemImage: "pencil.line")
                    .font(.callout).foregroundStyle(Paint.faint).lineLimit(2).padding(10)
                Rule()
            }
            HStack(spacing: 8) {
                Picker("Display", selection: $history.display) {
                    Text("Changes").tag(Display.changes)
                    if pair.readOnly {
                        Text("Before").tag(Display.current)
                        Text("After").tag(Display.version)
                    } else {
                        Text(held ? "External save" : "Version").tag(Display.version)
                        Text("Current").tag(Display.current)
                        Text("Result").tag(Display.result)
                    }
                }
                .labelsHidden().pickerStyle(.segmented)
                Spacer()
                if history.display == .changes && !pair.diff.changes.isEmpty {
                    HStack(spacing: 6) {
                        if pair.diff.changes.count > 1 {
                            Text("\(pair.diff.changes.count) changes ·").foregroundStyle(Paint.faint)
                        }
                        if pair.diff.deletions > 0 {
                            Text("−\(pair.diff.deletions)").foregroundStyle(Paint.alert)
                        }
                        if pair.diff.additions > 0 {
                            Text("+\(pair.diff.additions)").foregroundStyle(Paint.accent)
                        }
                        Text(pair.diff.deletions + pair.diff.additions == 1 ? "line" : "lines")
                            .foregroundStyle(Paint.faint)
                    }
                    .help(
                        pair.readOnly
                            ? "Red lines were removed. Green lines were added in this revision."
                            : "Differences from the current file. Result shows only checked changes.")
                } else if history.display == .result && !history.chosen.isEmpty && !history.changed {
                    Text("Preview only").foregroundStyle(Paint.faint)
                }
            }
            .font(.system(size: 12, weight: .medium)).padding(.horizontal, 16).frame(height: 43)
            Rule()
            switch history.display {
            case .result:
                if history.changed {
                    empty("The preview is out of date", "Compare again to build a preview with the latest text.")
                } else if let proposal = history.proposal {
                    HistoryText(text: proposal.result, highlights: proposal.highlights).id(history.chosen)
                } else if history.chosen.isEmpty {
                    VStack(spacing: 12) {
                        Text("Choose the changes to preview").fontWeight(.medium)
                        Button("Show Changes") { history.display = .changes }.buttonStyle(OutlineButton())
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    empty("This selection can’t be applied", "Try fewer changes or save a private copy.")
                }
            case .version:
                HistoryText(text: pair.selected, highlights: pair.readOnly ? pair.diff.afterHighlights : [])
                    .id(pair.version.id)
            case .current:
                HistoryText(
                    text: pair.baseline, highlights: pair.readOnly ? pair.diff.beforeHighlights : [],
                    removal: pair.readOnly
                )
                .id(pair.previous?.seq ?? pair.seq)
            case .changes:
                if pair.diff.tooLarge {
                    empty(
                        "Too many changes for an inline comparison",
                        "View the complete version or save a private copy to inspect it separately.")
                } else if pair.diff.changes.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "equal.circle").font(.system(size: 27)).foregroundStyle(Paint.accent)
                        if let previous = pair.previous, !pair.version.members.isEmpty {
                            Text("No net change").fontWeight(.medium)
                            Text(
                                "Revisions \(String(previous.seq)) and \(String(pair.version.seq)) have identical text."
                            )
                            .foregroundStyle(Paint.faint)
                            Button("Show \(pair.version.count) Edits") { history.inspect(pair.version) }
                                .buttonStyle(OutlineButton())
                        } else {
                            Text(pair.readOnly ? "The file text is unchanged" : "Matches the current file")
                                .fontWeight(.medium)
                            Button("Show Full Text") { history.display = .version }.buttonStyle(OutlineButton())
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            ForEach(pair.diff.changes) { change in
                                HistoryChangeCard(
                                    change: change,
                                    selected: Binding(
                                        get: { history.chosen.contains(change.id) },
                                        set: { item in
                                            if item {
                                                history.chosen.insert(change.id)
                                            } else {
                                                history.chosen.remove(change.id)
                                            }
                                        }), selectable: !pair.readOnly)
                            }
                        }
                        .padding(16).disabled(history.changed || history.applying)
                    }
                    .id(pair.version.id)
                }
            }
        }
    }

    private func notice(_ message: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle")
            Text(message).font(.callout).lineLimit(3)
            Spacer()
            Button("Compare Again") { history.compareAgain() }
                .buttonStyle(OutlineButton()).disabled(history.applying || history.loading)
        }
        .foregroundStyle(Paint.orange).padding(12).background(Paint.orange.opacity(0.08))
    }
    private func empty(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 8) {
            Text(title).fontWeight(.semibold)
            Text(detail).font(.callout).foregroundStyle(Paint.faint).multilineTextAlignment(.center)
        }
        .padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    @ViewBuilder private var actions: some View {
        if let pair = history.comparison, pair.readOnly {
            HStack(spacing: 12) {
                if !pair.version.members.isEmpty && !pair.diff.changes.isEmpty {
                    Button("Show \(pair.version.count) Edits") { history.inspect(pair.version) }
                        .buttonStyle(OutlineButton())
                    Label("Read only", systemImage: "lock").foregroundStyle(Paint.faint)
                } else {
                    Label(
                        pair.first
                            ? "This is the earliest available version."
                            : "Read only. Compare with the current file to restore a passage.", systemImage: "lock"
                    )
                    .foregroundStyle(Paint.faint)
                }
                Spacer()
                Button("Compare with Current File") { history.compare(with: .current) }
                    .buttonStyle(OutlineButton()).disabled(history.applying || history.loading)
                    .help("Review changes you could restore from the selected version.")
            }
            .font(.system(size: 12.5)).padding(.horizontal, 18).frame(height: 58)
        } else {
            restoreActions
        }
    }

    private var restoreActions: some View {
        HStack(spacing: 12) {
            if let pair = history.comparison, !pair.diff.changes.isEmpty, !history.changed {
                Text("\(history.chosen.count) of \(pair.diff.changes.count) selected").fontWeight(.medium)
                if !held && pair.diff.changes.count > 1 {
                    Button(history.chosen.count == pair.diff.changes.count ? "Clear" : "Select All") {
                        history.chosen =
                            history.chosen.count == pair.diff.changes.count
                            ? [] : Set(pair.diff.changes.map(\.id))
                    }
                    .buttonStyle(.plain).foregroundStyle(Paint.accent).disabled(history.applying)
                }
                if held {
                    Text("Only selected changes will be shared.").foregroundStyle(Paint.faint)
                }
            } else {
                Text(held ? "The external save is private." : "Browsing versions leaves your project unchanged.")
                    .foregroundStyle(Paint.faint)
            }
            Spacer()
            if history.unreadableSave != nil {
                Button("Dismiss Notice…") { dismissNotice = true }.buttonStyle(OutlineButton())
                    .disabled(history.applying || !p.isConnected)
            } else if held {
                Button("Keep Current…") {
                    keepCurrent = true
                    confirming = true
                }
                .buttonStyle(OutlineButton()).disabled(history.changed || history.applying || !p.isConnected)
            }
            Button(title + "…") {
                keepCurrent = false
                confirming = true
            }
            .buttonStyle(MainButton()).disabled(!history.canApply)
        }
        .font(.system(size: 12.5)).padding(.horizontal, 18).frame(height: 58)
    }
}

struct HistoryChangeCard: View {
    let change: HistoryDiff.Change
    @Binding var selected: Bool
    var selectable = true
    var passage: String?
    var compact = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Group {
                    if selectable {
                        Toggle("Line \(String(change.line))", isOn: $selected).toggleStyle(.checkbox)
                    } else {
                        Text("Line \(String(change.line))")
                    }
                }
                .font(.system(size: 12, weight: .medium))
                if let passage {
                    Text(verbatim: passage).font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary).lineLimit(1).help(passage)
                }
                Spacer()
                if !compact {
                    Text(selectable ? change.action : change.summary)
                        .font(.system(size: 11.5)).foregroundStyle(Paint.faint).fixedSize()
                }
            }
            .padding(.horizontal, 12).frame(height: compact ? 28 : 32).background(selected ? Paint.selected : Paint.bar)
            Rule()
            if !change.before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                line(change.before, "", Paint.faint)
            }
            if !change.removed.isEmpty { line(change.removed, "−", Paint.alert) }
            if !change.inserted.isEmpty { line(change.inserted, "+", Paint.accent) }
            if !change.after.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                line(change.after, "", Paint.faint)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(selected ? Paint.accent.opacity(0.65) : Paint.line))
    }
    private func line(_ value: String, _ sign: String, _ color: Color) -> some View {
        let context = sign.isEmpty
        var text = context ? String(value.prefix(200)) : value
        if let last = text.last, last.isNewline { text.removeLast() }
        // Expose changes to line endings even when the words match.
        if !context
            && change.removed.trimmingCharacters(in: .newlines) == change.inserted.trimmingCharacters(in: .newlines)
        {
            text += value.hasSuffix("\r\n") ? "  ␍␊" : value.hasSuffix("\n") ? "  ␊" : "  ⟨end⟩"
        }
        var styled = AttributedString(text.isEmpty ? " " : text)
        if !context && !change.removed.isEmpty && !change.inserted.isEmpty {
            let length = sign == "+" ? change.edit.text.utf16.count : change.edit.range.length
            let range = NSRange(location: change.unchangedPrefix, length: length)
            if length > 0, length < text.utf16.count, let marked = Range(range, in: styled) {
                styled[marked].backgroundColor = color.opacity(0.20)
                styled[marked].inlinePresentationIntent = .stronglyEmphasized
            }
        }
        return HStack(alignment: .top, spacing: 9) {
            Text(sign).fontWeight(.semibold).foregroundStyle(color).frame(width: 12)
            Text(styled).foregroundStyle(context ? Paint.faint : Paint.ink)
                .textSelection(.enabled).lineSpacing(3).lineLimit(context ? 1 : nil)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.system(size: 12.5, design: .monospaced)).padding(.horizontal, 12)
        .padding(.vertical, compact ? (context ? 3 : 4) : 6)
        .background(context ? Color.clear : color.opacity(0.09))
    }
}

/// A selectable, read-only view with the native Find panel for long sources.
struct HistoryText: NSViewRepresentable {
    let text: String
    var highlights = [NSRange]()
    var removal = false
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasHorizontalScroller = false
        scroll.drawsBackground = false
        if let v = scroll.documentView as? NSTextView {
            v.isEditable = false
            v.isSelectable = true
            v.isRichText = false
            v.drawsBackground = false
            v.usesFindBar = true
            v.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
            v.textContainerInset = NSSize(width: 16, height: 14)
            v.textContainer?.widthTracksTextView = true
            v.string = text
            for range in highlights where range.length > 0 {
                v.textStorage?
                    .addAttribute(
                        .backgroundColor,
                        value: (removal ? NSColor.systemRed : NSColor.coset).withAlphaComponent(0.15), range: range)
            }
            if let first = highlights.first {
                DispatchQueue.main.async { [weak v] in v?.scrollRangeToVisible(first) }
            }
        }
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let v = scroll.documentView as? NSTextView, !v.string.utf8.elementsEqual(text.utf8) else { return }
        v.string = text
    }
}
