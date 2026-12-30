import AppKit
import SwiftUI

extension QA {
    // Capture SwiftUI surfaces in a real window. The usual window snapshot
    // excludes AppKit's vibrancy layers, including a split view's sidebar.
    @MainActor static func captureSurface<Content: View>(
        _ name: String, width: CGFloat, height: CGFloat, @ViewBuilder content: () -> Content
    ) async throws {
        let host = NSHostingView(
            rootView: content()
                .frame(width: width, height: height)
                .background(Color(nsColor: .windowBackgroundColor)))
        let frame = NSRect(x: 0, y: 0, width: width, height: height)
        let panel = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(260))
        host.layoutSubtreeIfNeeded()
        capture(host, in: host.bounds, name)
    }

    private static func checkDesktopQueue() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let edit = Data("Pending edit".utf8)
        let token = edit.cosetHash
        do {
            let queue = EditQueue(branch: "proof")
            try require(try queue.open(home).isEmpty, "A new outbox must be empty")
            try queue.remember(edit.web64, token: token, branch: "proof")
            var rejected = false
            do { try queue.acknowledge(token, branch: "") }
            catch { rejected = true }
            try require(rejected, "A stale receipt may not clear another branch")
        }
        let reopened = EditQueue(branch: "proof")
        let restored = try reopened.open(home)
        try require(restored.count == 1 && restored.first?.str("data") == edit.web64, "Queued edit lost on reopen")
        try reopened.acknowledge(token, branch: "proof")
        try reopened.acknowledge(token, branch: "proof")
        try require(try EditQueue(branch: "proof").open(home).isEmpty, "An acknowledged edit was replayed")
    }

    @MainActor static func checkSharedNavigation(_ p: Project, _ controller: ProjectWindow) async throws {
        let checks = try DesktopParity.run()
        try require(!checks.isEmpty, "Missing shared desktop checks")
        for check in checks { print("Shared desktop check \(check)") }
        try checkDesktopQueue()
        guard let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "View" }),
            let nav = menu.items.first(where: { $0.title == SidebarUI.title })?.submenu
        else { throw CosetError("Missing Navigator menu") }
        try require(nav.items.map(\.title) == NavigationPane.allCases.map(\.title), "Wrong Navigator order")
        try require(
            NavigationPane.tabs == [.files, .outline, .search, .issues, .discussions, .history, .git]
                && NavigationPane.references.shortcut == "4", "References should be available on demand")
        for (pane, item) in zip(NavigationPane.allCases, nav.items) {
            try require(
                item.keyEquivalent == pane.shortcut && item.tag == pane.rawValue && item.image != nil,
                "Wrong shortcut or symbol for \(pane.title)")
        }
        try require(
            NavigationPane.discussions.indicator(open: 3, unread: 2).badge == .unread
                && NavigationPane.issues.indicator(errors: 1).badge == .error, "Missing navigator indicator")
        let nodes = ["z.tex", "paper/section10.tex", "paper/section2.tex", "paper/main.tex", "assets/a.pdf"]
            .map { ProjectFile(["id": $0, "path": $0]) }
        let tree = SidebarUI.tree(nodes, master: "paper/main.tex")
        try require(
            tree.map(\.name) == ["paper", "main.tex", "section2.tex", "section10.tex", "assets", "a.pdf", "z.tex"],
            "Nested main, folders and numbered sections lost natural order")
        try require(
            SidebarUI.visible(tree, collapsed: ["paper"]).map(\.name) == ["paper", "assets", "a.pdf", "z.tex"],
            "Folding a folder changed its siblings")
        func fileMenu(_ file: ProjectFile, reviewer: Bool = false, editable: Bool = true) -> [SidebarUI.FileItem] {
            SidebarUI.fileMenu(
                file, master: "paper/main.tex", reviewer: reviewer, available: true, editable: editable)
        }
        let figure = ProjectFile(["id": "f", "path": "fig.pdf", "blob": "pdf"])
        try require(
            fileMenu(nodes[0]).map(\.id) == [.open, .history, .main, .reveal, .rename, .delete]
                && !fileMenu(nodes[3]).contains { $0.id == .main }
                && fileMenu(figure).map(\.id) == [.open, .reveal, .rename, .delete]
                && fileMenu(nodes[0], reviewer: true).map(\.id) == [.open, .history, .reveal]
                && fileMenu(nodes[0], editable: false).allSatisfy { !$0.id.changesProject || !$0.enabled },
            "File actions did not respect document type or role")
        let headings = [0, 1, 2, 1, 0].enumerated()
            .map { index, level in
                OutlineLocation(
                    id: "\(index)", file: "a", line: index + 1, title: "", level: level, kind: nil, label: nil)
            }
        let hierarchy = SidebarUI.headings(headings)
        let folded = SidebarUI.outline(hierarchy, folded: ["0", "1"], file: "a", line: 3)
        try require(
            hierarchy.map(\.parentID) == [nil, "0", "1", "0", nil] && folded.visible.map(\.entry.id) == ["0", "4"]
                && folded.selection == "0",
            "Collapsed outline lost the current section")
        try require(
            ReadingUI.ranges(0).isEmpty && ReadingUI.ranges(41) == [1...40, 41...41]
                && ReadingUI.ranges(120).flatMap(Array.init) == Array(1...120), "Missing or duplicate PDF pages")
        try require(
            ReadingUI.page("1", count: 2) == 1 && ReadingUI.page("0", count: 2) == nil
                && ReadingUI.page("3", count: 2) == nil && ReadingUI.page("bad", count: 2) == nil,
            "Invalid page accepted")
        guard
            let item = NSApp.mainMenu?.items.compactMap(\.submenu).flatMap(\.items)
                .first(where: { $0.representedObject as? String == "page" }),
            let selector = item.action
        else { throw CosetError("Missing Go to Page") }
        try require(
            item.keyEquivalent == ReadingUI.pageShortcut.equivalent
                && item.keyEquivalentModifierMask == ReadingUI.pageShortcut.modifiers,
            "Go to Page shortcut mismatch")
        try require(NSApp.sendAction(selector, to: item.target, from: item), "Go to Page action was not sent")
        try await wait("Go to Page opened") { p.goToPage }
        p.goToPage = false
        let prior = p.pane
        defer { p.pane = prior }
        p.pane = .files
        try await captureSurface("FilesSidebar", width: 246, height: 525) { Sidebar(p: p) }
        p.pane = .outline
        try await captureSurface("OutlineSidebar", width: 246, height: 530) { Sidebar(p: p) }
        output("PASS  Shared navigator, main file ordering, folded outline and page menu")
    }

    @MainActor static func checkDiscussionSearch(_ p: Project, first: Suggestion, second: Suggestion) async throws {
        let prior = p.reviewFilter
        let pane = p.pane
        defer {
            p.reviewFilter = prior
            p.pane = pane
        }
        let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first { $0.title == DiscussionUI.menuTitle }
        let commands = menu?.items.filter { !$0.isSeparatorItem } ?? []
        try require(
            commands.compactMap { $0.representedObject as? String } == DiscussionUI.Command.allCases.map(\.rawValue)
                && commands.first { $0.representedObject as? String == "suggestions" }?.keyEquivalent == "d",
            "Review menu and shortcuts do not match the discussion controls")
        let long = String(repeating: "🙂", count: 2048)
        try require(
            DiscussionUI.Composer.canSend(long) && !DiscussionUI.Composer.canSend(long + "!")
                && !DiscussionUI.Composer.canSend("\n \t"), "Comment size must match the engine's UTF-8 limit")
        let query = ReviewFilter(query: "  COUNTING.tex   FIRST  ")
        try require(p.reviewRows(query).map(\.id) == [first.id], "Search by file and text")
        try require(
            p.reviewRows(ReviewFilter(query: "another THOUGHT")).map(\.id) == [second.id],
            "Search by second message")
        try require(
            p.reviewRows(query.matching(.edits)).isEmpty && query.switching(to: .closed).query == query.query
                && query.switching(to: .drafts).query.isEmpty,
            "Hidden filters leaked into another tab")
        let author = ReviewNote(["author": "zoe", "text": "@noether please check the quotient"])
        let preview = DiscussionUI.Preview(
            first, viewer: "noether", unread: true, incoming: [author],
            mentions: true, search: DesktopSearch(""))
        try require(
            preview.direct && preview.isReply && preview.snippet.contains("quotient"),
            "Mentioned reply was hidden")
        let thread = Suggestion([
            "replies": [
                ["text": "This uses a résumé", "author": "zoe"], ["text": "unrelated", "author": "zoe"],
            ]
        ])
        let hit = DiscussionUI.Preview(
            thread, viewer: "", unread: false, incoming: [], mentions: false,
            search: DesktopSearch("counting.tex @ZOE resume"))
        try require(hit.isReply && hit.snippet.contains("résumé"), "Search result hid the matching reply")
        func actions(
            _ row: Suggestion, reviewer: Bool = false, changed: Bool = false,
            stale: Bool = false, comparing: Bool = false, held: Bool = false
        ) -> [DiscussionUI.Button] {
            DiscussionUI.actions(
                row, reviewer: reviewer, changed: changed, stale: stale, comparing: comparing,
                held: held, active: true, available: true)
        }
        let edit = Suggestion(["state": "open", "proposal": ["original": "a", "replacement": "b"]])
        try require(
            actions(edit, reviewer: true).isEmpty && actions(edit, changed: true).map(\.action) == [.latest]
                && actions(edit, comparing: true).map(\.action) == [.rejectVersion]
                && actions(edit, held: true).last?.enabled == false
                && actions(edit, stale: true).last?.enabled == false && actions(edit).last?.action == .accept
                && actions(edit).last?.enabled == true
                && actions(first, stale: true).map(\.action) == [.reattach, .resolve], "Unsafe review action")
        p.pane = .discussions
        p.reviewFilter = ReviewFilter()
        try await captureSurface("DiscussionsSidebar", width: 246, height: 460) { Sidebar(p: p) }
        p.reviewFilter = query
        try await captureSurface("DiscussionsCompact", width: 212, height: 365) { Sidebar(p: p) }
        output("PASS  Discussion search, mentions, private draft isolation and review actions")
    }

    @MainActor static func checkProjectPicker(_ w: NSWindow, account: ProjectLibrary) async throws {
        guard let window = w.windowController as? ProjectsWindow else {
            throw CosetError("Missing Projects controller")
        }
        let catalog = window.catalog
        let prior = account.section
        let selected = catalog.selection
        defer {
            account.section = prior
            account.search = ""
            catalog.selection = selected
        }
        try await wait("Projects reads the three papers") { catalog.items.filter { $0.remote != nil }.count == 3 }
        try require(
            w.toolbar?.items.contains(where: { $0.itemIdentifier.rawValue == "refresh" }) == true,
            "No refresh action in Projects")
        account.section = .shared
        try require(catalog.visible.count == 3, "Shared filter missed a paper or duplicated a linked folder")
        account.search = " invariant  @Hilbert "
        let hits = catalog.visible
        try require(
            hits.count == 1 && hits[0].name == "An introduction to invariant theory", "Match owner and name")
        try require(
            hits[0].presentation(viewer: account.username).primary(account.picker).action == .download,
            "A new shared paper needs a folder")
        account.section = .local
        try require(
            account.search.isEmpty && catalog.visible.contains { $0.name == "Cosets and index" },
            "Downloaded project hidden on Mac")
        account.section = .projects
        let pinned = hits[0]
        catalog.toggleFavorite(pinned)
        defer { if catalog.favorites.contains(pinned.id) { catalog.toggleFavorite(pinned) } }
        try await captureSurface("ProjectPicker", width: 905, height: 498) {
            HStack(spacing: 0) {
                LibrarySidebar(library: account, catalog: catalog).frame(width: 198)
                Divider()
                LibraryView(library: account, catalog: catalog)
            }
        }
        try await captureSurface("NewProject", width: 400, height: 210) {
            NewProjectSheet(library: account, destination: .local)
        }
        try require(
            ProjectPicker.Template.blank.source(name: "Small").contains("\\begin{document}")
                && !ProjectPicker.Template.blank.source(name: "Small").contains("Cosets of a subgroup")
                && ProjectPicker.Template.cosets.source(name: "Demo").contains("Cosets of a subgroup"),
            "Local and shared project templates disagree")
        let offline = ProjectPicker.Context(viewer: "me", online: false, canManage: false)
        let missing = ProjectPicker.Paper(
            id: "m", name: "Missing", owner: "other", path: "/missing",
            folder: .missing, modified: 1)
        var firstUpload = pinned.presentation(viewer: account.username)
        firstUpload.uploading = true
        try require(!firstUpload.primary(account.picker).enabled, "Downloading an unfinished project was allowed")
        let bound = ProjectPicker.Paper(
            id: "b", name: "Bound", owner: "me", path: "/kept",
            folder: .available, modified: 1, uploading: true)
        try require(bound.primary(offline).enabled, "The original folder cannot resume sharing")
        try require(
            missing.primary(offline).action == .locate
                && !missing.menu(offline, favorite: false).contains { $0.action == .rename }
                && !pinned.presentation(viewer: account.username).primary(offline).enabled,
            "Offline or non-owner project action escaped its guard")
        output("PASS  Native Projects, shared and downloaded papers, owner search, favorites and templates")
    }
}
