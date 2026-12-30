import AppKit
import CosetTypeset
import PDFKit
import SwiftUI

extension QA {
    @MainActor private static func checkWorkspaceUI(_ p: Project, _ controller: ProjectWindow) async throws {
        guard let toolbar = controller.window?.toolbar, let bar = NSApp.mainMenu,
            let view = bar.items.compactMap(\.submenu).first(where: { $0.title == "View" }),
            let selector = controller.layoutSelector, let writer = p.editor
        else { throw CosetError("Missing workspace controls") }

        let planned = controller.toolbarDefaultItemIdentifiers(toolbar)
        let installed = toolbar.items.map(\.itemIdentifier)
        try require(planned == installed, "Toolbar order differs from the native plan")
        output("Mac toolbar  " + installed.map(\.rawValue).joined(separator: " "))
        try require(Set(WorkspaceUI.toolbar) == Set(WorkspaceUI.Tool.allCases)
            && WorkspaceUI.toolbar.count == WorkspaceUI.Tool.allCases.count, "Missing or duplicated toolbar item")
        let commands = bar.items.compactMap(\.submenu).flatMap(\.items)
        for (id, shortcut) in [("settings", WorkspaceUI.Shortcut.settings), ("suggest", .writingMode),
                               ("build", .typeset), ("export", .exportPDF)] {
            let item = commands.first { $0.representedObject as? String == id }
            try require(item?.keyEquivalent == shortcut.equivalent && item?.keyEquivalentModifierMask == shortcut.modifiers,
                "Wrong shortcut for \(id)")
        }
        for (i, layout) in WorkspaceMode.allCases.enumerated() {
            guard let item = view.items.first(where: { $0.representedObject as? String == layout.command }),
                let action = item.action else { throw CosetError("Missing layout menu item") }
            try require(item.keyEquivalent == layout.shortcut.equivalent && item.keyEquivalentModifierMask == .command
                && item.title == layout.rawValue && selector.toolTip(forSegment: i)?.contains(layout.shortcut.hint) == true,
                "Menu and segmented control disagree about \(layout.rawValue)")
            try require(NSApp.sendAction(action, to: item.target, from: item), "Can't select \(layout.rawValue)")
            try await wait("menu layout selection") { p.layout == layout && selector.selectedSegment == i }
            try require(CosetApp.shared.validateMenuItem(item) && item.state == .on, "Menu checkmark lost")
        }
        p.chooseLayout(.split)
        try await wait("split editor after layout menu") { p.editor?.window === controller.window && p.preview != nil }

        // Exercise the real SwiftUI form with a disposable settings store.
        let suite = "studio.coset.ui-test." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else { throw CosetError("Missing settings store") }
        let compact = NSHostingView(rootView: AppPreferences(availableHeight: 575).defaultAppStorage(defaults))
        try require(compact.fittingSize.height <= 495, "Preferences taller than the compact display")
        let host = NSHostingView(rootView: AppPreferences(availableHeight: 900).defaultAppStorage(defaults))
        let panel = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = WorkspaceUI.settingsTitle
        panel.contentView = host
        panel.ignoresMouseEvents = true
        panel.alphaValue = 0
        panel.orderBack(nil)
        let previous = p.highlightPairs
        defer {
            panel.orderOut(nil)
            defaults.removePersistentDomain(forName: suite)
            p.highlightPairs = previous
        }
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        capture(host, in: host.bounds, "Preferences")
        let controls = AppPreferences.groups.flatMap(\.rows).map(\.control)
        try require(Set(controls) == Set([.textSize] + WorkspaceUI.Option.allCases.map(WorkspaceUI.Control.toggle))
            && Set(controls).count == controls.count, "Missing or duplicate editor preference")
        let key = WorkspaceUI.Option.highlightPairs.binding.key
        let opening = (writer.string as NSString).range(of: #"\begin{proof}"#)
        let closing = (writer.string as NSString).range(of: #"\end{proof}"#)
        try require(opening.location != NSNotFound && closing.location != NSNotFound, "Missing sample proof")
        let oldRange = writer.selectedRange()
        defer { writer.setSelectedRange(oldRange) }
        writer.setSelectedRange(NSRange(location: opening.location + 2, length: 0))
        defaults.set(false, forKey: key)
        try await wait("disable matching highlights") { !p.highlightPairs && writer.highlightedPair == nil }
        try require(writer.pairs.match(at: opening.location)?.close == closing, "Highlight choice disabled matching")
        defaults.set(true, forKey: key)
        try await wait("restore matching highlights") { p.highlightPairs && writer.highlightedPair?.close == closing }
        guard let jump = commands.first(where: { $0.representedObject as? String == "jumpPair" }),
            let action = jump.action, let backup = commands.first(where: { $0.representedObject as? String == "privateCopy" })
        else { throw CosetError("Missing source or recovery menu command") }
        try require(backup.title == WorkspaceUI.privateCopy && jump.title == ReadingUI.jumpPair, "Wrong command names")
        writer.window?.makeFirstResponder(writer)
        try require(NSApp.sendAction(action, to: jump.target, from: jump) && writer.selectedRange().location == closing.location,
                    "Matching command missed the end of the environment")
        try require(NSApp.sendAction(action, to: jump.target, from: jump) && writer.selectedRange().location == opening.location,
                    "Matching command missed the start of the environment")
        output("PASS  Shared toolbar, View commands, settings, matching jumps and live highlighting")
    }

    /// Exercise the actual AppKit controls and folder service on a disposable
    /// --example. No access to other windows, the clipboard or an account.
    @MainActor static func checkWorkspace(_ p: Project, _ window: NSWindow) async throws {
        guard let controller = window.windowController as? ProjectWindow,
            let toolbar = window.toolbar, let choices = controller.layoutSelector,
            let mode = controller.writingModeItem, let build = controller.typesetItem,
            let share = controller.shareItem
        else { throw CosetError("Missing Mac toolbar") }

        func resize(_ width: CGFloat) async throws {
            window.setFrame(NSRect(x: 0, y: 0, width: width, height: width == 930 ? 575 : 745), display: true)
            try await Task.sleep(for: .milliseconds(260))
            window.contentView?.superview?.layoutSubtreeIfNeeded()
        }
        try await resize(1280)
        try await wait("sample paper and LaTeX numbers", timeout: 25) {
            p.isConnected && p.preview?.document != nil && p.result?.labelNumbers["thm:lagrange"] == "1.5"
                && p.outline.contains { $0.label == "thm:lagrange" }
        }
        try await checkOutsidePrompt(p, window)
        try await checkWorkspaceUI(p, controller)
        try await checkSharedNavigation(p, controller)
        let outline = p.outline.map { $0.displayName(p.result?.labelNumbers ?? [:]) }
        try require(
            outline.contains("Theorem 1.5 (Lagrange)") && outline.contains("Cosets and index")
                && outline.contains("Corollary 1.3") && outline.last == "Bibliography",
            "Outline does not match the compiled example: \(outline)")
        let symbols = (0..<choices.segmentCount).compactMap { choices.image(forSegment: $0) }
        try require(
            symbols.count == 3 && symbols.allSatisfy(\.isTemplate)
                && symbols.map(\.accessibilityDescription) == WorkspaceMode.allCases.map(\.rawValue)
                && choices.selectedSegment == 1, "Missing named layout symbols")
        try require(
            mode.subitems.map(\.label) == ["Editing", "Suggesting"] && mode.selectedIndex == 0,
            "Unexpected pencil mode")
        if #available(macOS 26, *) {
            try require(build.style == .prominent && build.backgroundTintColor == nil, "Custom toolbar tint")
        }
        try require(
            share.menu.items.map(\.title) == ["Export Paper…", "Export PDF…", "Copy PDF", "Print…", "", "Share PDF…"],
            "Share menu does not expose the source archive and every PDF action")
        guard let automatic = build.menu.items.first, let toggle = automatic.action else {
            throw CosetError("Missing automatic typesetting menu")
        }
        try require(
            NSApp.sendAction(toggle, to: automatic.target, from: automatic) && !p.live && automatic.state == .off,
            "Toolbar didn't pause automatic typesetting")
        try require(
            NSApp.sendAction(toggle, to: automatic.target, from: automatic) && p.live && automatic.state == .on,
            "Toolbar didn't resume automatic typesetting")
        for index in [1, 0] {
            mode.selectedIndex = index
            try require(
                NSApp.sendAction(mode.action!, to: mode.target, from: mode) && p.suggesting == (index == 1),
                "Could not switch writing mode")
        }
        for index in [0, 2, 1] {
            choices.selectedSegment = index
            try require(
                choices.sendAction(choices.action, to: choices.target) && p.layout == WorkspaceMode.allCases[index],
                "Could not switch layout")
            try await Task.sleep(for: .milliseconds(120))
        }
        for pane in NavigationPane.allCases {
            p.choosePane(pane)
            try await Task.sleep(for: .milliseconds(85))
            try require(!controller.navigator.isCollapsed && p.pane == pane, "Missing \(pane.title)")
            if pane == .references || pane == .issues {
                try await wait("reference index in \(pane.title)") {
                    p.references.report != nil && !p.references.checking
                }
                if pane == .references {
                    let key = ReferenceKey("thm:lagrange", citation: false)
                    let title = p.references.report?.entries[key]?.title(key, p.result?.labelNumbers ?? [:])
                    try require(title == "Theorem 1.5 (Lagrange)", "Missing printed title in References")
                    let sidebar = NSHostingView(rootView: Sidebar(p: p)
                        .frame(width: 225, height: 610).background(Color(nsColor: .windowBackgroundColor)))
                    let panel = NSWindow(contentRect: NSRect(origin: .zero, size: sidebar.fittingSize),
                                         styleMask: .borderless, backing: .buffered, defer: false)
                    panel.contentView = sidebar
                    panel.ignoresMouseEvents = true
                    panel.alphaValue = 0
                    panel.orderBack(nil)
                    defer { panel.orderOut(nil) }
                    try await Task.sleep(for: .milliseconds(260))
                    capture(sidebar, in: sidebar.bounds, "BrowseReferences")
                    p.references.showReport(for: key)
                    try await Task.sleep(for: .milliseconds(140))
                    capture(sidebar, in: sidebar.bounds, "LagrangeReferences")
                    let partition = ReferenceKey("cor:partition", citation: false)
                    let uses = p.references.report?.entries[partition]?.uses ?? []
                    try require(uses.contains { $0.passage(p.result?.labelNumbers ?? [:]) == "Proof of Theorem 1.5 (Lagrange)" },
                                "Missing cross-file reference in Lagrange's proof")
                    p.references.showReport(for: partition)
                    try await Task.sleep(for: .milliseconds(140))
                    capture(sidebar, in: sidebar.bounds, "PartitionUses")
                    p.references.focus = nil
                }
            }
        }
        func branch(in view: NSView) -> BranchButton? {
            if let button = view as? BranchButton { return button }
            for subview in view.subviews { if let button = branch(in: subview) { return button } }
            return nil
        }
        guard let nav = toolbar.items.first(where: { $0.itemIdentifier.rawValue == "nav" })?.view,
            let button = branch(in: nav) else { throw CosetError("Missing branch switcher") }
        button.rebuild()
        capture(nav, in: nav.bounds, "BranchSwitcher")
        try require(button.item(at: 0)?.title == "main" && button.item(at: 1)?.state == .on
            && button.itemTitles.contains("New Branch…") && button.itemTitles.contains("Manage Branches…"),
            "The live branch menu didn't show the real active branch")
        controller.navigator.isCollapsed = true
        try await wait("sidebar collapsed") { !p.sidebar }
        p.choosePane(.outline)
        try await wait("sidebar and editor restored") {
            !controller.navigator.isCollapsed && p.editor?.window === window && p.preview?.document != nil
        }
        output("PASS  Named controls, seven tabs, on-demand references, automatic typesetting and real outline numbers")

        guard let writer = p.editor, let chapter = p.byPath("sections/counting.tex"),
            let label = p.outline.first(where: { $0.label == "thm:lagrange" })
        else {
            throw CosetError("Missing sample chapter")
        }
        let source = p.activeID
        let here = NSRange(location: 12, length: 0)
        writer.setSelectedRange(here)
        let text = p.sources[chapter.id]! as NSString
        let earlier = text as String
        let edited = earlier.replacingOccurrences(of: "a bijection with inverse", with: "a bijection, with inverse")
            .replacingOccurrences(of: "In particular, the order of $H$ divides the order of $G$.\n", with: "")
        let passages = HistoryDiff(current: earlier, selected: edited)
            .passages(file: chapter, before: earlier, after: edited)
        try require(passages == [0: "Theorem (Lagrange)", 1: "Proof of Theorem (Lagrange)"],
                    "A frozen comparison used the wrong passage or today's theorem numbers")
        let target = text.range(of: "finite group")
        guard target.location != NSNotFound, let mark = p.anchor(chapter.id, target) else {
            throw CosetError("Missing destination mark")
        }
        let peer = Peer(
            id: "qa", name: "Guest", file: chapter.id, mark: mark, seq: 1, seen: Date(), replacing: false)
        p.peers = [peer]
        func avatar(in view: NSView?) -> Avatar? {
            guard let view else { return nil }
            if let person = view as? Avatar, person.person?.id == peer.id { return person }
            for child in view.subviews {
                if let found = avatar(in: child) { return found }
            }
            return nil
        }
        try await wait("presence in toolbar") { avatar(in: controller.authorsItem?.view)?.window === window }
        guard let person = avatar(in: controller.authorsItem?.view) else { throw CosetError("Missing coauthor") }
        try require(person.accessibilityHelp()?.contains("line \(label.line + 1)") == true, "Incorrect hover line")
        person.show()
        try await wait("coauthor hover") { person.tip?.parent === window }
        try require(person.tip?.ignoresMouseEvents == true, "Hover panel intercepts clicks")
        try require(
            person.sendAction(person.action, to: person.target) && person.tip == nil, "Coauthor click failed")
        try await wait("coauthor location") {
            p.activeID == chapter.id && writer.selectedRange().location == target.location
        }
        p.references.back()
        try require(
            p.activeID == source && writer.selectedRange() == here && p.references.hasForward,
            "Back didn't restore the writer's selection")
        p.references.forward()
        try require(
            p.activeID == chapter.id && writer.selectedRange().location == target.location,
            "Forward didn't restore the coauthor's location")
        p.peers = []
        p.references.back()
        p.locate(peer)
        try require(p.activeID == source, "Followed an expired peer")
        p.navigate(chapter.id, line: label.line)
        try require(!p.references.hasForward, "New navigation left an obsolete Forward destination")
        output("PASS  Coauthor hover, jump, Back, Forward and expired presence")

        let initial = writer.string
        let preserved = writer.selectedRange()
        let numbered = writer.starts
        let paper = p.preview
        let bounds = writer.visibleRect.size
        let end = numbered[label.line]
        let normalY = writer.position(end)!.minY
        p.composeComment()
        try await wait("inline comment with the original split") {
            writer.discussion.host?.window === window && p.reviewInputArea?.window === window
                && choices.selectedSegment == 1 && p.preview === paper
        }
        try await Task.sleep(for: .milliseconds(200))
        func verifyGap(_ end: Int, _ name: String) throws {
            let frame = writer.discussion.rect
            let last = writer.position(end - 1)!
            let after = writer.position(end)!
            let field = p.reviewInputArea.map { $0.convert($0.bounds, to: writer) } ?? .zero
            try require(
                frame.minY >= last.maxY && frame.maxY < after.minY && frame.height > 66
                    && !field.isEmpty && frame.contains(field) && writer.visibleRect.contains(frame),
                "\(name) must sit between two source lines, with its input visible. \(frame) \(last) \(after)")
            let down = writer.vimDisplayLine(from: end - 1, direction: 1, count: 1, x: after.minX)
            let up = writer.vimDisplayLine(from: end, direction: -1, count: 1, x: last.minX)
            try require(
                abs((writer.position(down)?.minY ?? -1) - after.minY) < 1
                    && abs((writer.position(up)?.minY ?? -1) - last.minY) < 1,
                "Vim display motions did not cross the inline discussion at \(name): \(up), \(down)")
        }
        capture(window, "InlineComposer")
        try verifyGap(end, "Comment")
        try require(
            writer.selectedRange() == preserved && writer.starts == numbered && writer.string == initial
                && writer.visibleRect.size == bounds && paper?.window === window
                && !paper!.isHiddenOrHasHiddenAncestor,
            "The comment changed the source, numbering, selection or PDF")
        try await resize(930)
        try verifyGap(end, "Narrow comment")
        choices.selectedSegment = 0
        try require(
            choices.sendAction(choices.action, to: choices.target) && p.showsDiscussion && p.layout == .source,
            "Source-only discarded an inline discussion")
        try await Task.sleep(for: .milliseconds(200))
        try verifyGap(end, "Source-only comment")
        p.closeReview()
        choices.selectedSegment = 1
        try require(
            choices.sendAction(choices.action, to: choices.target) && p.suggestionPanel == nil
                && writer.string == initial, "Returning to writing changed the source")
        try await resize(1280)
        try await wait("close removes the gap") {
            writer.discussion.host == nil && abs(writer.position(end)!.minY - normalY) < 1
        }
        let normalHeight = writer.frame.height
        writer.setSelectedRange(NSRange(location: initial.utf16.count, length: 0))
        p.composeComment()
        try await Task.sleep(for: .milliseconds(260))
        try await wait("composer after final newline") {
            !writer.discussion.rect.isEmpty && writer.visibleRect.contains(writer.discussion.rect)
                && writer.discussion.rect.minY >= writer.position(initial.utf16.count)!.maxY
        }
        p.closeReview()
        try await wait("closing the final comment restores document height", timeout: 2) {
            writer.discussion.host == nil && abs(writer.frame.height - normalHeight) < 1
        }
        writer.setSelectedRange(preserved)
        try await resize(930)
        output("PASS  Non-text inline comments, line wrapping, source-only, EOF, collapse and retained PDF")
        let controls = Set((toolbar.visibleItems ?? []).map { $0.itemIdentifier.rawValue })
        try require(
            Set(["nav", "writingMode", "layout", "authors", "tools", "sharePDF"]).isSubset(of: controls),
            "Toolbar overflow at the minimum width: \(controls)")
        let layout = choices.convert(choices.bounds, to: nil)
        let view = writer.visibleRect.size
        let pdf = p.lastPDF
        let at = initial.utf16.count
        writer.replace(NSRange(location: at, length: 0), with: "\n\\cosetUndefinedInstruction\n")
        p.build(full: true)
        try await wait("compile error", timeout: 25) { p.errorCount > 0 && !p.building }
        try await Task.sleep(for: .milliseconds(250))
        try require(
            choices.convert(choices.bounds, to: nil) == layout && writer.visibleRect.size == view
                && pdf == p.lastPDF, "Build error moved controls, resized the source or replaced the last good PDF")
        p.showIssues(jump: true)
        try await wait("jump to issue") {
            p.pane == .issues && p.activeID == chapter.id && p.line == p.result?.problems.first?.line
        }
        writer.replace(NSRange(location: at, length: writer.string.utf16.count - at), with: "")
        p.build(full: true)
        try await wait("error cleared", timeout: 25) { p.errorCount == 0 && !p.building }
        try require(
            choices.convert(choices.bounds, to: nil) == layout && writer.string == initial,
            "Recovery moved controls or lost source")
        output("PASS  Review return, minimum width, error and recovery preserve the workspace")
        try await resize(1280)
        try await checkZoomAndMath(p, writer)
        try await checkDiscussionKeys(p, writer, window)
        try await checkInlineSuggestion(p, writer, window)
        try await checkReviewInPlace(p, writer)
        try await checkSessionHistory(p, writer, window)
        try await checkQueueWriteFailure(p, writer, controller, window)
    }

    @MainActor private static func checkQueueWriteFailure(
        _ p: Project, _ writer: SourceView, _ controller: ProjectWindow, _ window: NSWindow
    ) async throws {
        guard Application.testing, let state = p.state, p.liveID.isEmpty else {
            throw CosetError("Expected the disposable main branch")
        }
        try await wait("ready for interrupted save") { !p.dirty && writer.isEditable && p.sheet == nil }
        let folder = state.appendingPathComponent("Outbox")
        let held = state.appendingPathComponent(UUID().uuidString)
        let before = writer.string
        let insertion = "Saved after recovery\n"
        try FileManager.default.moveItem(at: folder, to: held)
        do {
            defer { try? FileManager.default.moveItem(at: held, to: folder) }
            // Stay on the main thread until the close check, before the
            // folder service can deliver a receipt for this edit.
            writer.replace(NSRange(location: 0, length: 0), with: insertion)
            try require(!p.journalIssue.isEmpty && !p.canEdit && !controller.windowShouldClose(window)
                        && writer.string == insertion + before, "A failed recovery write could lose the edit")
        }
        p.saveNow()
        try await wait("retry local save") {
            p.journalIssue.isEmpty && !p.dirty && p.canEdit && writer.isEditable && writer.string == insertion + before
        }
        try require(controller.windowShouldClose(window), "A protected edit prevented closing")
        output("PASS  A failed journal write holds the window open until the edit is safe")
    }

    @MainActor private static func checkZoomAndMath(_ p: Project, _ writer: SourceView) async throws {
        let start = writer.string
        guard let pdf = p.preview, let data = pdf.displayed else { throw CosetError("Expected PDF") }
        pdf.fit()
        pdf.zoomIn(nil)
        let nativeZoom = pdf.scaleFactor
        let target = (start as NSString).range(of: "finite group")
        writer.replace(target, with: "group of finite order")
        try await wait("native zoom with a replacement PDF", timeout: 25) {
            p.preview?.displayed != nil && p.preview?.displayed != data
        }
        try require(
            p.preview?.reading.fit == false && abs((p.preview?.scaleFactor ?? 0) - nativeZoom) < 0.001,
            "A live build reverted PDFKit's native zoom to Fit Width")
        guard let prior = p.preview, let previous = prior.displayed else { throw CosetError("Lost rebuilt PDF") }
        prior.fit()
        prior.scaleFactor = 1.84
        writer.replace((writer.string as NSString).range(of: "group of finite order"), with: "finite group")
        p.build(full: true)
        try await wait("manual zoom after a full rebuild", timeout: 25) {
            !p.building && p.preview?.displayed != nil && p.preview?.displayed != previous
        }
        try require(
            p.preview?.reading.fit == false && abs((p.preview?.scaleFactor ?? 0) - 1.84) < 0.001,
            "A full build reset manual PDF zoom")
        p.preview?.fit()
        try require(p.preview?.reading.fit == true && writer.string == start, "Fit Width could not be restored")
        let anchor = (start as NSString).range(of: "In particular").location
        writer.setSelectedRange(.init(location: anchor, length: 0))
        writer.insertText("\\", replacementRange: writer.selectedRange())
        writer.insertText("[", replacementRange: writer.selectedRange())
        let literal = (start as NSString)
            .replacingCharacters(
                in: .init(location: anchor, length: 0), with: "\\[")
        try require(
            writer.string == literal && writer.selectedRange().location == anchor + 2,
            "Typing the opening bracket expanded math before Return")
        writer.insertNewline(nil)
        let inserted = "\\[\n  \n\\]\n"
        try require(
            writer.string
                == (start as NSString)
                .replacingCharacters(
                    in: .init(location: anchor, length: 0), with: inserted)
                && writer.selectedRange().location == anchor + 5,
            "Display math absorbed following prose or placed the caret outside")
        writer.history.undo()
        try require(
            writer.string == literal || writer.string == start,
            "Undo left part of the closing delimiter in the file")
        if writer.string != start { writer.history.undo() }
        if writer.string != start { writer.history.undo() }
        try require(writer.string == start, "Undo of display math lost existing text")
        let opening = "\\begin{itemize}"
        writer.setSelectedRange(.init(location: anchor, length: 0))
        writer.insertText(opening, replacementRange: writer.selectedRange())
        writer.insertNewline(nil)
        let block = opening + "\n  \\item \n\\end{itemize}"
        try require(
            writer.string
                == (start as NSString)
                .replacingCharacters(
                    in: .init(location: anchor, length: 0), with: block)
                && writer.selectedRange().location == anchor + (opening + "\n  \\item ").utf16.count,
            "Return after a typed opening moved the existing paragraph off the closing line")
        writer.history.undo()
        if writer.string != start { writer.history.undo() }
        try require(writer.string == start, "Undo of a list before a paragraph changed the paragraph")
        // Finish the source test's queued live work before testing the identity
        // of the PDF view during comment-only changes.
        p.flushDeferred()
        p.build(full: true)
        try await wait("PDF after undo", timeout: 25) {
            !p.building && !p.isPreviewStale && p.lastPDF != nil && p.lastPDF == p.preview?.displayed
        }
        output("PASS  PDFKit zoom through live and full builds, display math and lists before prose, undo")
    }

    @MainActor private static func checkDiscussionKeys(_ p: Project, _ writer: SourceView, _ window: NSWindow)
        async throws
    {
        let start = writer.string
        let paper = p.preview
        let version = p.pageVersion
        p.choosePane(.discussions)
        func send(_ modifiers: NSEvent.ModifierFlags = [], code: UInt16 = 36) throws {
            let text = code == 53 ? "\u{1B}" : "\r"
            guard
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                    keyCode: code)
            else { throw CosetError("Missing discussion key event") }
            if modifiers.contains(.command) { NSApp.sendEvent(event) } else { window.sendEvent(event) }
        }
        func field(_ text: String, line: Int = #line) async throws -> NSTextView {
            let target = p.suggestionPanel?.cardID
            try await wait("focused discussion input at test line \(line)", timeout: 4) {
                guard let input = window.firstResponder as? NSTextView, input !== writer,
                    let host = writer.discussion.host(containing: input) else { return false }
                return input.isEditable && input.string == text && p.suggestionPanel?.cardID == target
                    && p.reviewFields.allObjects.contains { $0.key == target && $0.isDescendant(of: host) }
            }
            return window.firstResponder as! NSTextView
        }
        func draft(_ passage: String, _ text: String) async throws -> CommentDraft {
            window.makeFirstResponder(writer)
            let at = (writer.string as NSString).range(of: passage)
            try require(at.location != NSNotFound, "Missing sample passage")
            writer.setSelectedRange(at)
            p.composeComment()
            guard case .comment(let entry) = p.suggestionPanel else { throw CosetError("No comment") }
            let input = try await field("")
            input.insertText(text, replacementRange: input.selectedRange())
            try await wait("private comment") { entry.text == text }
            return entry
        }
        func frame(_ row: Suggestion) -> NSRect { writer.discussion.frame(for: "thread/" + row.id) ?? .zero }
        _ = try await draft("finite group", "First thought")
        try send()
        try await wait("Return sends exactly one comment") {
            p.openSuggestionsCount == 1 && p.currentSuggestion?.note.text == "First thought"
        }
        let first = p.currentSuggestion!
        _ = try await draft("divides the order", "Another thought")
        try send(.command)
        try await wait("Command-Return sends the second comment") {
            p.openSuggestionsCount == 2 && p.currentSuggestion?.note.text == "Another thought"
        }
        let second = p.currentSuggestion!
        try await wait("two separate visible cards") {
            !frame(first).isEmpty && !frame(second).isEmpty && frame(first).maxY < frame(second).minY
                && writer.discussion.count == 2
        }
        try require(p.reviewNotebook.items(p.liveID).isEmpty, "Posted comment reappeared in Drafts")
        capture(window, "TwoDiscussions")
        try await checkDiscussionSearch(p, first: first, second: second)
        p.setReviewView(.original)
        let line = writer.row(containing: (writer.string as NSString).range(of: "finite group").location)
        guard let marker = writer.reviewMarker(for: line) else { throw CosetError("Missing comment marker") }
        let point = NSPoint(x: marker.midX, y: marker.midY)
        try require(writer.openReviewMarker(at: point), "Hiding suggestions disabled comment navigation")
        try await wait("collapse just the first comment") { frame(first).isEmpty && !frame(second).isEmpty }
        try require(writer.openReviewMarker(at: point), "Could not reopen a comment with suggestions hidden")
        try await wait("comments in the original text") { !frame(first).isEmpty && !frame(second).isEmpty }
        p.setReviewView(.suggestions)
        p.showSuggestion(first)
        p.stepReview(1)
        try require(
            p.currentSuggestion?.id == second.id && p.discussionOpen(first.id) && p.openDiscussions.count == 2,
            "The Review menu must focus the next thread without replacing an open discussion")
        p.showSuggestion(second, focusReply: true)
        let secondInput = try await field("")
        secondInput.insertText("Private reply", replacementRange: secondInput.selectedRange())
        try await wait("only the second reply is private") {
            p.reviewNotebook.find(second.id, p.liveID)?.text == "Private reply"
        }
        p.showSuggestion(first, focusReply: true)
        let firstInput = try await field("")
        firstInput.insertText("Yes.", replacementRange: firstInput.selectedRange())
        try send(.shift)
        try await wait("Shift-Return inserts a newline") { firstInput.string == "Yes.\n" }
        let longReply = Array(repeating: "A long comment.", count: 32).joined(separator: "\n")
        firstInput.insertText(longReply, replacementRange: firstInput.selectedRange())
        try await wait("multiline private reply") {
            p.reviewNotebook.find(first.id, p.liveID)?.text == "Yes.\n" + longReply
                && firstInput.bounds.height > firstInput.visibleRect.height
        }
        try send(.command)
        try await wait("reply only to the focused discussion") {
            p.suggestions.first { $0.id == first.id }?.replies.first?.text == "Yes.\n" + longReply
                && p.reviewNotebook.find(first.id, p.liveID) == nil
        }
        try require(
            p.reviewNotebook.find(second.id, p.liveID)?.text == "Private reply"
                && writer.discussion.count == 2, "Sent or lost a draft on the other thread")
        p.showSuggestion(second, focusReply: true)
        _ = try await field("Private reply")
        // Switch back as soon as the field is ready, before the previous
        // card necessarily redraws. Its next request must still be honored.
        for _ in 0..<4 {
            p.showSuggestion(first, focusReply: true)
            _ = try await field("")
            p.showSuggestion(second, focusReply: true)
            _ = try await field("Private reply")
        }
        writer.restore(.zero)
        try send(code: 53)
        try await wait("Escape collapses just the focused thread") {
            !frame(first).isEmpty && frame(second).isEmpty && window.firstResponder === writer
        }
        guard let saved = p.reviewNotebook.find(second.id, p.liveID) else { throw CosetError("Lost private reply") }
        p.openDraft(saved)
        _ = try await field("Private reply")
        p.discardDraft(saved)
        try await wait("discarding a reply empties its input and removes its draft") {
            p.reviewNotebook.items(p.liveID).isEmpty && (window.firstResponder as? NSTextView)?.string == ""
                && writer.discussion.count == 2
        }
        let extra = try await draft("subgroup of", "Discard this comment")
        try await wait("same-line cards do not overlap") {
            guard let added = writer.discussion.frame(for: "comment/" + extra.id) else { return false }
            return writer.discussion.count == 3 && added.minY > frame(first).maxY && added.maxY < frame(second).minY
        }
        let removed = extra.id
        guard let extraDraft = p.reviewNotebook.find(removed, p.liveID) else { throw CosetError("No second draft") }
        let chapter = p.activeID
        p.select(p.masterID)
        try await wait("hide cards belonging to the other file") { writer.discussion.count == 0 }
        p.openDraft(extraDraft)
        try await wait("restore the stack of cards and focus the selected draft") {
            writer.discussion.count == 3 && p.activeID == chapter
                && (window.firstResponder as? NSTextView)?.string == "Discard this comment"
        }
        try require(p.suggestionPanel?.composer === extra, "Opening an existing draft replaced its editor")
        p.discardDraft(extraDraft)
        try await wait("discard removes only the new draft and its space") {
            writer.discussion.count == 2 && p.reviewNotebook.find(removed, p.liveID) == nil
        }
        try require(p.openSuggestionsCount == 2, "Discard closed another comment")
        try require(writer.string == start, "Review changed the paper")
        try require(p.preview === paper, "Review replaced the preview")
        guard let current = p.suggestions.first(where: { $0.id == first.id }) else {
            throw CosetError("No first comment")
        }
        try p.reviewSuggestion(current, .close)
        try await wait("resolve preserves the other open discussion") {
            frame(first).isEmpty && !frame(second).isEmpty && p.openSuggestionsCount == 1
        }
        try p.reviewSuggestion(second, .close)
        p.closeReview()
        try await wait("all discussions removed") { writer.discussion.count == 0 && p.unsent == 0 }
        try require(p.pageVersion == version && p.preview === paper, "Resolving a comment triggered typesetting")
        try send(.command)
        try require(p.pageVersion > version || p.building, "Command-Return no longer typesets in the source")
        try await wait("new preview after source Command-Return", timeout: 25) {
            !p.building && !p.isPreviewStale && p.lastPDF == p.preview?.displayed
        }
        output(
            "PASS  Independent same-line and multiline discussions, Return, Shift-Return, Command-Return, Escape, reply and discard"
        )
    }

    @MainActor private static func checkInlineSuggestion(_ p: Project, _ writer: SourceView, _ window: NSWindow)
        async throws
    {
        let start = writer.string
        let target = (start as NSString).range(of: "finite group")
        let proposed = "group of finite order"
        guard target.location != NSNotFound else { throw CosetError("Missing wording") }
        p.setSuggesting(true)
        writer.replace(target, with: proposed)
        try await wait("suggestion recorded") { p.openSuggestionsCount == 1 && p.unsent == 0 }
        guard let row = p.suggestions.first(where: { $0.pending }), let range = p.displayedRange(row) else {
            throw CosetError("Missing proposal")
        }
        try await wait("preview of proposed text", timeout: 25) {
            !p.building && p.pageVersion == p.pdfVersion && p.lastPDF == p.preview?.displayed
        }
        let paper = p.preview
        p.showSuggestion(row)
        let line = writer.row(containing: range.location)
        let end = writer.starts[line + 1]
        try await wait("visible suggestion below its projected line") {
            let frame = writer.discussion.rect
            return !frame.isEmpty && writer.visibleRect.contains(frame) && p.preview === paper
                && frame.minY >= writer.position(end - 1)!.maxY && frame.maxY < writer.position(end)!.minY
        }
        let projected = writer.string
        guard let marker = writer.reviewMarker(for: line) else { throw CosetError("No line marker") }
        let point = NSPoint(x: marker.midX, y: marker.midY)
        try require(writer.openReviewMarker(at: point), "Could not collapse with the gutter")
        try await wait("collapse from the gutter") { writer.discussion.host == nil && !p.showsDiscussion }
        try require(writer.openReviewMarker(at: point), "Could not reopen with the gutter")
        try await wait("reopen the same inline thread") {
            p.currentSuggestion?.id == row.id && writer.discussion.host?.window === window
        }
        try require(
            writer.string == projected && p.sources[p.activeID] == start && p.preview === paper
                && projected == (start as NSString).replacingCharacters(in: target, with: proposed),
            "Reading a suggestion changed the text on disk, the projection or PDF view")
        capture(window, "InlineProposal")
        try p.reviewSuggestion(row, .close)
        p.closeReview()
        p.setSuggesting(false)
        try await wait("return to the original source") {
            p.openSuggestionsCount == 0 && writer.string == start && p.unsent == 0 && writer.discussion.host == nil
        }
        output(
            "PASS  Inline proposal, gutter collapse and reopen, projected text, unchanged PDF view and rejection")
    }

    @MainActor private static func checkReviewInPlace(_ p: Project, _ writer: SourceView) async throws {
        let chapter = p.activeID
        let start = writer.string
        let range = (start as NSString).range(of: "finite group")
        try require(chapter != p.masterID && range.location != NSNotFound, "Missing sample chapter")

        func postComment(_ selection: NSRange) throws -> Suggestion {
            writer.setSelectedRange(selection)
            p.composeComment()
            guard case .comment(let draft) = p.suggestionPanel else { throw CosetError("No comment draft") }
            draft.text = "Check this passage."
            try p.submitComment(draft)
            guard let comment = p.currentSuggestion else { throw CosetError("No posted comment") }
            return comment
        }

        // Keep a pending thread in another file. None of the three decisions
        // should open it or take the reader away from the reviewed passage.
        p.select(p.masterID)
        let other = try postComment(NSRange(location: 0, length: 0))
        p.dismissDiscussion(.thread(other.id))
        p.select(chapter)
        p.choosePane(.outline)
        let filter = p.reviewFilter

        func decide(_ row: Suggestion, _ action: Project.ReviewAction) async throws {
            try await wait("one visible thread") {
                p.currentSuggestion?.id == row.id && writer.discussion.count == 1
                    && !writer.discussion.rect.isEmpty && writer.visibleRect.contains(writer.discussion.rect)
            }
            try p.reviewWithReferences(row, action)
            try await wait("decision collapses just this thread") {
                writer.discussion.count == 0 && p.openDiscussions.isEmpty && p.openSuggestionsCount == 1
            }
            try require(
                p.activeID == chapter && p.currentSuggestion == nil && p.pane == .outline && p.reviewFilter == filter
                    && p.suggestions.contains(where: { $0.id == other.id && $0.pending })
                    && writer.position(range.location).map { writer.visibleRect.intersects($0) } == true,
                "A decision navigated away from the passage, changed the sidebar or affected another thread")
        }
        let comment = try postComment(range)
        try await decide(comment, .close)
        try require(writer.selectedRange() == range && writer.string == start, "Resolve moved the selection")

        let proposed = "group of finite order"
        p.setSuggesting(true)
        for action in [Project.ReviewAction.close, .accept] {
            writer.replace(range, with: proposed)
            try await wait("independent suggestion") { p.openSuggestionsCount == 2 && p.unsent == 0 }
            guard let edit = p.suggestions.first(where: { $0.pending && !$0.isComment }) else {
                throw CosetError("Missing suggestion")
            }
            p.showSuggestion(edit)
            try await decide(edit, action)
            let expected = action == .close ? start : (start as NSString).replacingCharacters(in: range, with: proposed)
            try require(writer.string == expected && p.sources[chapter] == expected, "Wrong decision on the passage")
        }
        p.setSuggesting(false)
        writer.history.undo()
        try await wait("undo acceptance in place") { writer.string == start && p.unsent == 0 }
        p.stepReview(1)
        try require(p.activeID == p.masterID && p.currentSuggestion?.id == other.id, "Explicit navigation failed")
        try p.reviewSuggestion(other, .close)
        p.select(chapter)
        try await wait("review cleanup") { p.openSuggestionsCount == 0 && p.unsent == 0 }
        output("PASS  Resolve, Reject and Accept keep the passage in view until explicit cross-file navigation")
    }

    @MainActor private static func checkSessionHistory(_ p: Project, _ writer: SourceView, _ window: NSWindow)
        async throws
    {
        let original = "A single paragraph.\n"
        try p.makeFile("sessions.txt", text: original)
        let file = p.activeID
        try await wait("first session version") { writer.string == original && p.unsent == 0 }
        var recent = [FileRevision]()
        p.onRecentEdits = { id, rows in if id == file { recent = rows } }
        defer { p.onRecentEdits = nil }
        p.choosePane(.history)
        try await wait("initial history while the sidebar is open") { recent.count == 1 }
        let scope = PaperCatchUp.scope(p)
        p.defaults.removeObject(forKey: scope)
        defer { p.defaults.removeObject(forKey: scope) }
        p.showCatchUp()
        try await wait("first review") { p.catchUp?.through != nil && p.catchUp?.busy == false }
        try require(p.defaults.data(forKey: scope) == nil, "Opening a review must not mark anything")
        let first = p.catchUp?.through
        p.catchUp?.mark()
        try await wait("save a private marker") { window.attachedSheet == nil && p.sheet == nil }
        var snapshots = [original]
        for n in 1...185 {
            let text = "Edit \(n)\n"
            writer.replace(NSRange(location: writer.string.utf16.count, length: 0), with: text)
            snapshots.append(snapshots.last! + text)
        }
        try await wait("all edits stored", timeout: 20) { p.unsent == 0 && writer.string == snapshots.last }
        try await wait("the open history sidebar follows local typing after it settles", timeout: 5) {
            recent.count == 2 && recent.first?.count == 185
        }
        capture(window, "RecentSessions")
        p.showHistory(file)
        guard let browser = p.historyBrowser else { throw CosetError("Missing file history") }
        try await wait("file session") {
            !browser.loading && browser.comparison?.selected == snapshots.last && window.attachedSheet != nil
        }
        guard let group = browser.revisions.first, group.count == 185, group.members.count == 100,
            group.hasMoreSteps, let edge = group.members.last, let prior = browser.comparison?.previous,
            browser.comparison?.baseline == original, browser.comparison?.diff.additions == 185
        else {
            throw CosetError("Incorrect session or net line count: \(browser.revisions.prefix(3).map(\.count))")
        }
        let counts = SessionChanges()
        let key = SessionChanges.Request(file: file, branch: p.liveID, before: prior.seq, after: group.seq)
        counts.enqueue(key, project: p)
        try await wait("net line counts") { counts.totals[key] == .init(added: 185, removed: 0) }
        if let sheet = window.attachedSheet { capture(sheet, "FileSession") }
        browser.toggleMembers(group)
        browser.select(edge)
        try await wait("the last visible step has the correct unseen predecessor") {
            !browser.loading && browser.comparison?.selected == snapshots[86]
                && browser.comparison?.baseline == snapshots[85]
        }
        for size in [180, 185] {
            browser.earlierSteps(browser.revisions[0])
            try await wait("expand the next edits") { browser.revisions[0].members.count == size }
        }
        let complete = browser.revisions[0]
        try require(
            !complete.hasMoreSteps && Set(complete.members.map(\.seq)).count == 185, "Lost individual edits")
        browser.select(complete.members.last!)
        try await wait("session first step") {
            browser.comparison?.baseline == original && browser.comparison?.selected == snapshots[1]
        }
        browser.toggleMembers(complete)
        try await wait("collapsed cumulative comparison") {
            browser.comparison?.baseline == original && browser.comparison?.selected == snapshots.last
        }
        p.sheet = nil
        try await wait("close file session") { window.attachedSheet == nil }
        p.showHistory(file, session: group.seq)
        try await wait("sidebar opens the session, not a single keystroke") {
            window.attachedSheet != nil && p.historyBrowser?.comparison?.version.count == 185
                && p.historyBrowser?.comparison?.baseline == original
        }
        p.sheet = nil
        try await wait("close focused session") { window.attachedSheet == nil }
        p.showProjectHistory()
        guard let timeline = p.timeline else { throw CosetError("Missing project history") }
        try await wait("project session") {
            window.attachedSheet != nil && !timeline.loading && timeline.comparison != nil
        }
        guard let session = timeline.selected, session.count == 185, timeline.comparingPrevious,
            timeline.comparison?.version == snapshots.last, timeline.comparison?.reference == original,
            !timeline.canChoose && !timeline.canRestoreFile
        else {
            throw CosetError(
                "Wrong project comparison: \(timeline.versions.prefix(3).map(\.count)), \(timeline.problem)")
        }
        if let sheet = window.attachedSheet { capture(sheet, "ProjectSession") }
        timeline.toggleMembers(session)
        for size in [60, 120, 180, 185] {
            if size > 60 { timeline.earlierSteps(session) }
            try await wait("page of project edits") { timeline.details[session.id]?.count == size }
        }
        let steps = timeline.details[session.id]!
        timeline.select(steps.first!)
        try await wait("last project edit is different from the session") {
            !timeline.loading && timeline.comparison?.reference == snapshots[184]
                && timeline.comparison?.version == snapshots.last
        }
        timeline.select(steps.last!)
        try await wait("first project edit") {
            !timeline.loading && timeline.comparison?.reference == original
                && timeline.comparison?.version == snapshots[1]
        }
        timeline.toggleMembers(session)
        try await wait("close project disclosure") {
            timeline.details.isEmpty && timeline.comparison?.version == snapshots.last && timeline.comparingPrevious
        }
        p.sheet = nil
        try await wait("return from project sessions") { window.attachedSheet == nil }
        try require(writer.string == snapshots.last, "History changed the editor")
        output("PASS  File and project editing sessions, net line count, focused session and all 185 exact changes")
        p.showCatchUp()
        guard let read = p.catchUp else { throw CosetError("Missing Since Last Review") }
        try await wait("net changes from the private marker") { read.pair?.item.id == file }
        try require(read.from == first && read.pair?.old == original && read.pair?.new == snapshots.last
            && read.pair?.diff.additions == 185, "Catch-up changed the starting point")
        if let sheet = window.attachedSheet { capture(sheet, "SinceLastReview") }
        let displayed = read.through
        writer.replace(NSRange(location: writer.string.utf16.count, length: 0), with: "Late edit.\n")
        try await wait("a later edit leaves the comparison pinned") { read.newer && p.unsent == 0 }
        try require(read.through == displayed && read.pair?.new == snapshots.last, "A late edit moved the comparison")
        read.mark()
        try await wait("mark only the displayed version") { window.attachedSheet == nil && p.sheet == nil }
        p.showCatchUp()
        try await wait("the late edit still needs review") { p.catchUp?.pair?.diff.additions == 1 }
        try require(p.catchUp?.from == displayed, "Marked an unseen edit as read")
        p.catchUp?.mark()
        try await wait("return to writing from catch up") { window.attachedSheet == nil && p.sheet == nil }
        output("PASS  Private review snapshot, 185 net edits, and a late edit held for the next comparison")
        guard let chapter = p.byPath("sections/counting.tex") else { throw CosetError("Missing TeX file") }
        p.select(chapter.id)
        try await wait("the example chapter") { writer.fileID == chapter.id && writer.string.contains("Lagrange") }
        func replace(_ prior: String, _ replacement: String) throws {
            let range = (writer.string as NSString).range(of: prior)
            try require(range.location != NSNotFound, "Missing sample passage " + prior)
            writer.replace(range, with: replacement)
        }
        try replace("In particular, the order of $H$ divides the order of $G$.", "In particular, $|H|$ divides $|G|$.")
        try replace("each of cardinality $|H|$.", "each of cardinality $|H|$.\nTaking cardinalities gives the formula.")
        try await wait("store two direct changes") { p.unsent == 0 }
        p.setSuggesting(true)
        try replace("finite group", "group of finite order")
        try await wait("proposed wording") { p.openSuggestionsCount == 1 && p.unsent == 0 }
        p.setSuggesting(false)
        let marker = p.defaults.data(forKey: scope)
        p.showCatchUp()
        try await wait("frozen TeX review and pending alternative") {
            p.catchUp?.pair?.item.id == chapter.id && p.catchUp?.conversations.count == 1 && window.attachedSheet != nil
        }
        guard let session = p.catchUp, let pair = session.pair else { throw CosetError("Missing TeX comparison") }
        try require(!pair.new.contains("group of finite order") && session.conversations.first?.replacement == "group of finite order"
                    && pair.passages == [0: "Theorem (Lagrange)", 1: "Proof of Theorem (Lagrange)"],
                    "A proposal entered the comparison or a change lost its location")
        try await Task.sleep(for: .milliseconds(350))
        if let sheet = window.attachedSheet { capture(sheet, "ReviewPaper") }
        let destination = (writer.string as NSString).range(of: "Taking cardinalities gives the formula.")
        guard let last = pair.diff.changes.last, let newRange = pair.destinations(in: p)[last.id] else {
            throw CosetError("A proposal hid an unrelated passage")
        }
        try require(NSIntersectionRange(newRange, destination) == destination, "A proposal offset the review jump")
        session.visit(last)
        try await wait("jump through an earlier suggestion") {
            p.sheet == nil && window.attachedSheet == nil
                && writer.selectedRange() == NSRange(location: newRange.location, length: 0)
        }
        p.showCatchUp()
        try await wait("reopen the comparison for history") {
            p.catchUp?.pair?.item.id == chapter.id && window.attachedSheet != nil
        }
        p.catchUp?.history(pair.item)
        try await wait("inspect this file’s history") {
            p.sheet == .history && p.historyBrowser?.comparison != nil && window.attachedSheet != nil
        }
        p.sheet = nil
        try await wait("close inspected history") { window.attachedSheet == nil }
        try require(p.defaults.data(forKey: scope) == marker && p.openSuggestionsCount == 1, "History changed review state")
        p.showCatchUp()
        try await wait("reopen the comparison") { p.catchUp?.pair != nil && window.attachedSheet != nil }
        guard let row = p.catchUp?.conversations.first else { throw CosetError("No outstanding suggestion") }
        p.catchUp?.visit(row)
        try await wait("visit a proposal from the review") {
            window.attachedSheet == nil && p.discussionOpen(row.id) && p.currentSuggestion?.id == row.id
        }
        try require(p.defaults.data(forKey: scope) == marker && p.openSuggestionsCount == 1,
                    "Following a discussion moved the reading point or decided it")
        output("PASS  Theorem, proof, separate suggestion, file history and private return from review")
    }
}

extension QA {
    @MainActor private static func checkOutsidePrompt(_ p: Project, _ window: NSWindow) async throws {
        guard let file = p.active, let writer = p.editor, let controller = window.windowController as? ProjectWindow
        else { throw CosetError("Missing source editor") }
        // The invisible QA app never activates over the user's work. Feed
        // its window delegate the same transitions as AppKit would send.
        func focus(_ active: Bool) {
            if active {
                controller.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
            } else {
                controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: window))
            }
        }
        let wasKey = p.editorWindowIsKey
        defer { focus(wasKey) }
        let url = p.root.appendingPathComponent(file.path)
        let live = writer.string
        let first = live
            .replacingOccurrences(of: #"\begin{proposition}"#, with: #"\begin{proposition}[Equality of cosets]"#)
            .replacingOccurrences(of: "Now $b", with: "Conversely, $b")
            .replacingOccurrences(of: "The distinct left cosets", with: "The left cosets")
        let second = "% Another save\n" + live
        let quiet = OutsideReviewPrompt.delayMS
        try await wait("saved example for outside edits") { !p.dirty && p.sheet == nil }
        focus(true)
        p.sheet = .log
        try await wait("existing sheet before outside edit") { window.attachedSheet != nil }
        try first.write(to: url, atomically: true, encoding: .utf8)
        try await wait("pending review behind build log") { p.externalChanges.count == 1 }
        try await Task.sleep(for: .milliseconds(quiet + 200))
        try require(p.sheet == .log && p.externalReview == nil && p.outsidePrompt.unseen.count == 1,
                    "An automatic review displaced a sheet or consumed a hidden save")
        focus(false)
        p.sheet = nil
        try await wait("build log dismissed") { window.attachedSheet == nil }
        try await Task.sleep(for: .milliseconds(quiet + 200))
        try require(p.externalReview == nil && !p.outsidePrompt.unseen.isEmpty,
                    "An inactive paper opened an outside review")
        focus(true)
        try await Task.sleep(for: .milliseconds(quiet / 2))
        p.lastInteraction = ProcessInfo.processInfo.systemUptime
        try await Task.sleep(for: .milliseconds(quiet * 3 / 4))
        try require(p.sheet == nil, "An outside review interrupted typing")
        try await wait("automatic outside comparison") {
            window.attachedSheet != nil && p.externalReview?.comparison?.outside == first
        }
        try require(p.externalReview?.chosen.isEmpty == true && writer.string == live, "Automatic review edited text")
        guard let automatic = p.externalReview, let whole = automatic.comparison else {
            throw CosetError("Missing automatic comparison")
        }
        try require(!automatic.choosing && whole.save.count == 3 && automatic.actions(whole).allows(.apply)
            && !automatic.actions(whole).confirmKeep, "The whole save needs a selection or confirmation")
        try await Task.sleep(for: .milliseconds(270))
        if let sheet = window.attachedSheet { capture(sheet, "Outside-Automatic") }
        p.sheet = nil
        try await wait("defer outside save") { window.attachedSheet == nil }
        focus(true)
        p.saveNow()
        try await Task.sleep(for: .milliseconds(quiet * 2))
        try require(p.sheet == nil && p.externalChanges.count == 1 && p.outsidePrompt.unseen.isEmpty
            && writer.string == live && (try? String(contentsOf: url, encoding: .utf8)) == first,
            "Review Later reopened, applied or discarded a save")
        capture(window, "Outside-Later")
        try require(p.saveStatus == .review && !p.notice.hasPrefix("Saved to "),
                    "The save indicator lost a deferred outside change")
        p.showSaveDetails()
        try await wait("status opens the pending comparison") {
            window.attachedSheet != nil && p.externalReview?.comparison?.outside == first
        }
        let previous = p.externalReview
        p.sheet = nil
        try await wait("defer manual comparison") { window.attachedSheet == nil }
        focus(true)
        try second.write(to: url, atomically: true, encoding: .utf8)
        try await wait("new disk version reopens review") { p.externalReview?.comparison?.outside == second }
        guard let review = p.externalReview, let change = review.comparison?.diff.changes.first else {
            throw CosetError("Missing second comparison")
        }
        previous?.refresh()
        try require(p.externalReview === review && p.sheet == .external, "A deferred comparison displaced a newer one")
        review.chooseChanges(true)
        review.chosen = [change.id]
        let addition = p.root.appendingPathComponent("aaa-other.tex")
        try "% Also external\n".write(to: addition, atomically: true, encoding: .utf8)
        try await wait("another file joins same comparison") {
            p.externalChanges.count == 2 && p.outsidePrompt.unseen.isEmpty
        }
        try require(p.externalReview === review && review.row?.fileID == file.id && review.chosen == [change.id],
                    "A second file stole the comparison or cleared a selection")
        try await Task.sleep(for: .milliseconds(150))
        if let sheet = window.attachedSheet { capture(sheet, "Outside-Several") }
        try first.write(to: url, atomically: true, encoding: .utf8)
        try await wait("saved again during comparison") { review.changedOnDisk }
        review.resolve(.apply)
        try require(!review.resolving && writer.string == live, "A stale selection went to the service")
        review.refresh()
        try await wait("latest disk version") { review.comparison?.outside == first && review.chosen.isEmpty }
        review.resolve(.keep)
        try await wait("advance to the next outside file") {
            review.comparison?.row.path == addition.lastPathComponent && !review.resolving
        }
        review.resolve(.keep)
        try await wait("all decisions complete") {
            p.externalChanges.isEmpty && p.sheet == nil && window.attachedSheet == nil
                && !FileManager.default.fileExists(atPath: addition.path)
                && (try? String(contentsOf: url, encoding: .utf8)) == live
        }
        output("PASS  Automatic external changes, deferral, fresh save, file queue and stale selection")
    }

    @MainActor static func approveOutside(_ p: Project, count: Int = 1) async throws {
        p.saveNow()
        try await wait("new external changes", timeout: 10) {
            p.externalChanges.count == count && p.unsent == 0
        }
        p.showExternalReview()
        guard let browser = p.externalReview else { throw CosetError("Missing external review") }
        for left in (1...count).reversed() {
            try await wait("load external comparison") {
                browser.comparison != nil && p.externalChanges.count == left && !browser.busy && !browser.resolving
            }
            if let pair = browser.comparison, pair.selectable {
                try require(browser.chosen.isEmpty && !browser.choosing, "Expected whole-save review")
                browser.resolve(.apply)
            } else {
                browser.resolve(.file)
            }
            try await wait("external review decision") {
                (!browser.resolving && !browser.problem.isEmpty) || p.externalChanges.count < left
            }
            try require(browser.problem.isEmpty, browser.problem)
        }
        try await wait("finish external review") {
            p.externalChanges.isEmpty && p.sheet == nil && p.window?.attachedSheet == nil
        }
    }
}
