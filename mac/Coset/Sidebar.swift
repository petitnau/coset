import AppKit
import SwiftUI

extension NavigationPane {
    var icon: String {
        switch self {
        case .files: return "folder"
        case .outline: return "list.bullet.indent"
        case .search: return "magnifyingglass"
        case .references: return "link"
        case .issues: return "exclamationmark.triangle"
        case .discussions: return "bubble.left.and.bubble.right"
        case .history: return "clock.arrow.circlepath"
        case .git: return "arrow.triangle.branch"
        }
    }
}

struct Sidebar: View {
    @ObservedObject var p: Project
    @State private var closed = Set<String>()
    @State private var folded = Set<String>()
    @State private var hover: String?
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(NavigationPane.allCases, id: \.self) { pane in
                    tab(pane)
                }
            }
            .frame(maxWidth: 250).padding(.horizontal, 6).frame(height: 38)
            Divider().padding(.horizontal, 11)
            Group {
                switch p.pane {
                case .files: browser
                case .outline: OutlinePane(p: p, folded: $folded)
                case .search: search
                case .references: ReferencePane(p: p, navigation: p.references)
                case .issues: IssuePane(p: p, navigation: p.references)
                case .discussions:
                    if p.unplacedDiscussion, let panel = p.suggestionPanel {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                Button("All Discussions") { p.showReviewList(p.reviewFilter) }
                                    .buttonStyle(.plain).foregroundStyle(Color.accentColor)
                                Text("Original passage unavailable").font(.caption).foregroundStyle(.secondary)
                                DiscussionPane(p: p, panel: panel)
                            }.padding(9)
                        }
                    } else {
                        SuggestionList(p: p, book: p.reviewNotebook).padding(.horizontal, 9).padding(.vertical, 10)
                            .font(.system(size: 12.5))
                    }
                case .history: HistoryPane(p: p)
                case .git: GitPane(project: p, git: p.git)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .font(.system(size: 13)).foregroundStyle(Paint.ink).tint(.accentColor).padding(.bottom, 5)
    }
    private func tab(_ pane: NavigationPane) -> some View {
        let on = p.pane == pane
        let indicator = pane.indicator(
            open: pane == .discussions ? p.openSuggestionsCount : 0,
            unread: p.unreadReviewIDs.count, errors: p.errorCount)
        let label = indicator.label
        return Button {
            p.choosePane(pane)
            if pane == .search { searching = true }
        } label: {
            Image(systemName: pane.icon).font(.system(size: 13.5, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? Paint.accent : Paint.body)
                .frame(maxWidth: .infinity, minHeight: 27)
                .contentShape(Rectangle())
                .background(
                    on ? Paint.selected : hover == pane.title ? Paint.hover : .clear,
                    in: RoundedRectangle(cornerRadius: 7)
                )
                .overlay(alignment: .topTrailing) {
                    if !on && indicator.badge != .none {
                        Circle().fill(indicator.badge == .error ? Color.red : Color.accentColor)
                            .frame(width: 6, height: 6).allowsHitTesting(false)
                    }
                }
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 ? pane.title : nil }
        .help(label + "  ⌥⌘\(pane.shortcut)").accessibilityLabel(label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
    private var browser: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        // Lazy rows may outlive a file list change. Read their indices
                        // against the same snapshot used to build the tree.
                        let files = p.files
                        ForEach(SidebarUI.visible(p.fileTree, collapsed: closed)) { node in
                            row(node, file: node.fileIndex.map { files[$0] }).id(node.id)
                        }
                        if p.files.isEmpty && p.ready && !p.reviewer && !p.shared {
                            Button("New File…") {
                                p.targetID = ""
                                p.sheet = .newFile
                            }
                            .padding(14)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 9)
                }
                .onChange(of: p.activeID, initial: true) { _, new in
                    if let f = p.file(new) { closed = closed.filter { !f.path.hasPrefix($0 + "/") } }
                    DispatchQueue.main.async { reader.scrollTo(new) }
                }
            }
            Divider().padding(.horizontal, 12)
            HStack(spacing: 4) {
                Spacer()
                ForEach(SidebarUI.FileTool.allCases, id: \.self) { action in
                    switch action {
                    case .history:
                        Glyph("clock.arrow.circlepath", action.title + "  ⇧⌘H", false, 14) { p.showProjectHistory() }
                            .disabled(!p.isConnected || p.switchingBranch)
                    case .settings:
                        Glyph("gearshape", action.title, false, 14) { p.sheet = .settings }
                    case .add:
                        Menu {
                            Button("New File…") {
                                p.targetID = ""
                                p.sheet = .newFile
                            }
                            .disabled(p.reviewer || p.checkoutBlocked)
                            Button("Add Files…") { CosetApp.shared.addFiles(p) }
                                .disabled(p.reviewer || p.checkoutBlocked)
                            Divider()
                            Button("Show Folder in Finder") { p.reveal() }
                        } label: {
                            Image(systemName: "plus").font(.system(size: 14)).frame(width: 28, height: 27)
                        }
                        .quietMenu().help(action.title).accessibilityLabel(action.title)
                    }
                }
            }
            .padding(.horizontal, 10).frame(height: 36)
        }
    }
    @ViewBuilder private func row(_ node: SidebarUI.FileNode, file: ProjectFile?) -> some View {
        let selected = node.id == p.activeID
        Button {
            if let file {
                p.visitFile(file.id)
            } else if closed.contains(node.path) {
                closed.remove(node.path)
            } else {
                closed.insert(node.path)
            }
        } label: {
            HStack(spacing: 5) {
                if let f = file {
                    FileIcon(file: f, selected: selected).padding(.leading, 14)
                } else {
                    Image(systemName: closed.contains(node.path) ? "chevron.right" : "chevron.down")
                        .foregroundStyle(Paint.faint).font(.system(size: 9, weight: .semibold)).frame(width: 9)
                    Image(systemName: "folder.fill").font(.system(size: 14))
                        .foregroundStyle(Paint.subtle.opacity(0.86)).frame(width: 17)
                }
                Text(node.name).font(.system(size: 13, weight: selected ? .medium : .regular))
                    .foregroundStyle(selected ? Paint.accent : Paint.body).lineLimit(1).truncationMode(.middle)
                    .padding(.leading, 1)
                Spacer(minLength: 0)
                if let f = file {
                    ForEach(p.presentPeers.filter { $0.file == f.id }.prefix(3)) { peer in
                        Circle().fill(Color(nsColor: peer.nsColor)).frame(width: 6, height: 6).help(peer.name)
                    }
                    if f.conflicted {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Paint.orange)
                            .font(.system(size: 10)).help("Review conflict")
                    } else if f.id == p.masterID {
                        Image(systemName: "star.fill").font(.system(size: 9))
                            .foregroundStyle(Paint.accent.opacity(0.75)).help("Main document")
                    }
                }
            }
            .frame(height: 30).padding(.leading, 6 + CGFloat(min(node.level, 7)) * 13).padding(.trailing, 9)
            .background(
                selected ? Paint.selected : (hover == node.id ? Paint.hover : Color.clear),
                in: RoundedRectangle(cornerRadius: 6)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { over in hover = over ? node.id : nil }
        .contextMenu {
            if let file {
                let branch = p.liveID
                ForEach(fileMenu(file)) { item in
                    if item.separator { Divider() }
                    Button(item.id.title(.mac), role: item.id == .delete ? .destructive : nil) {
                        perform(item.id, file: file, branch: branch)
                    }.disabled(!item.enabled)
                }
            } else {
                Button("New File in \(node.name)…") {
                    p.targetID = node.path + "/"
                    p.sheet = .newFile
                }.disabled(p.reviewer || p.checkoutBlocked)
                Button("Open in Finder") { NSWorkspace.shared.open(p.root.appendingPathComponent(node.path)) }
            }
        }
        .help(node.path)
    }
    private func fileMenu(_ file: ProjectFile) -> [SidebarUI.FileItem] {
        SidebarUI.fileMenu(
            file, master: p.masterID, reviewer: p.reviewer, available: p.isConnected && !p.switchingBranch,
            editable: !p.checkoutBlocked)
    }

    private func perform(_ action: SidebarUI.FileAction, file: ProjectFile, branch: String) {
        guard p.liveID == branch, let current = p.file(file.id), current.path == file.path,
            fileMenu(current).contains(where: { $0.id == action && $0.enabled })
        else { return }
        switch action {
        case .open: p.visitFile(current.id)
        case .history: p.showHistory(current.id)
        case .main: p.setMaster(current)
        case .reveal: p.reveal(current)
        case .rename, .delete:
            p.targetID = current.id
            p.sheet = action == .rename ? .rename : .delete
        }
    }

    var search: some View {
        VStack(alignment: .leading, spacing: 9) {
            TextField("Search project", text: $p.search)
                .textFieldStyle(.roundedBorder).focused($searching)
                .onSubmit { if let match = p.matches.first { p.navigate(match.file, line: match.line) } }
                .onExitCommand { p.window?.makeFirstResponder(p.editor) }
                .onChange(of: p.search) { _, _ in p.searchAll() }
            if !p.search.isEmpty {
                HStack {
                    Text("\(p.matches.count)\(p.matches.count==300 ? "+":"") matching lines")
                        .foregroundStyle(Paint.faint).font(.caption)
                    Spacer(minLength: 0)
                    Button("Replace…") { p.showReplacement() }.buttonStyle(.link)
                        .disabled(!p.canEdit || p.matches.isEmpty)
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    ForEach(p.matches) { match in
                        Button {
                            p.navigate(match.file, line: match.line)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(p.file(match.file)?.name ?? "") · \(match.line)").font(.caption)
                                    .foregroundStyle(Paint.accent)
                                Text(match.title).font(.system(size: 12)).foregroundStyle(Paint.body).lineLimit(3)
                                    .multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                        }
                        .buttonStyle(HoverButton())
                    }
                }
            }
        }
        .padding(11).onAppear { searching = true }
    }
}
