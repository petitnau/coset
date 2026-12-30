import AppKit
import Combine
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

@main
enum Application {
    #if COSET_NIGHTLY
        static let nightlyLabel = "Nightly " + (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "")
    #endif
    static var testing: Bool {
        #if COSET_QA
            return CommandLine.arguments.contains { ["--integration", "--reading", "--workspace"].contains($0) }
        #else
            return false
        #endif
    }
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.dropFirst().first == "--store-activation-key" {
            do {
                try AccountStore.provision()
                print("Coset activation is ready in the login Keychain.")
                exit(0)
            } catch {
                fputs(error.localizedDescription + "\n", stderr)
                exit(1)
            }
        }
        let app = NSApplication.shared
        app.setActivationPolicy(testing ? .accessory : .regular)
        app.delegate = CosetApp.shared
        app.run()
    }
}

/// Route only keystrokes inside an inline input. Command-Return normally
/// reaches the Typeset menu before SwiftUI sees it. Composition, Vim, sheets
/// and other fields keep their usual key handling.
private final class EditorWindow: NSWindow {
    fileprivate func reviewKey(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown, attachedSheet == nil,
            event.keyCode == 36 || event.keyCode == 76 || event.keyCode == 53,
            let p = (windowController as? ProjectWindow)?.project,
            let field = firstResponder as? NSTextView, !(field is SourceView), field.window === self,
            field.isEditable, !field.hasMarkedText()
        else { return false }
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // A multiline field editor can be taller than several cards, even
        // though its scroll view only shows four lines. Route by ownership.
        let host = p.editor?.discussion.host(containing: field)
        guard let input = p.reviewFields.allObjects.first(where: { target in
            guard target.window === self, !target.isHiddenOrHasHiddenAncestor, target.submit != nil,
                p.openDiscussions.contains(where: { $0.cardID == target.key }) else { return false }
            if let host { return target.isDescendant(of: host) }
            // Only a thread without a source location uses the sidebar.
            return target.key == p.suggestionPanel?.cardID && p.unplacedDiscussion
                && target.convert(target.bounds, to: nil).intersects(field.convert(field.visibleRect, to: nil))
        }) else { return false }
        if event.keyCode == 53 {
            guard flags.isEmpty else { return false }
            input.dismiss?()
        } else if flags == .shift {
            field.insertNewlineIgnoringFieldEditor(nil)
        } else {
            guard flags.isEmpty || flags == .command else { return false }
            if !event.isARepeat { input.submit?() }
        }
        return true
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            (windowController as? ProjectWindow)?.project.lastInteraction = ProcessInfo.processInfo.systemUptime
        default: break
        }
        if event.type == .otherMouseDown, attachedSheet == nil,
            let p = (windowController as? ProjectWindow)?.project
        {
            if event.buttonNumber == 3 { p.references.back(); return }
            if event.buttonNumber == 4 { p.references.forward(); return }
        }
        if reviewKey(event) { return }
        super.sendEvent(event)
    }
}

final class ProjectWindow: NSWindowController, NSWindowDelegate {
    let project: Project
    let split = NSSplitViewController()
    var navigator: NSSplitViewItem!
    var collapseObservation: NSKeyValueObservation?
    var observations = Set<AnyCancellable>()
    var writingModeItem: NSToolbarItemGroup?
    var layoutSelector: NSSegmentedControl?
    var typesetItem: NSMenuToolbarItem?
    var shareItem: NSMenuToolbarItem?
    var authorsItem: NSToolbarItem?
    init(_ p: Project) {
        project = p
        let size = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1440, height: 900)
        let w = EditorWindow(
            contentRect: NSRect(
                x: 0, y: 0, width: min(1540, max(960, size.width - 78)),
                height: min(1040, max(610, size.height - 64))),
            styleMask: [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered,
            defer: false)
        super.init(window: w)
        #if COSET_NIGHTLY
            w.title = p.name + " — Coset " + Application.nightlyLabel
        #else
            w.title = p.name + " — Coset"
        #endif
        w.titleVisibility = .hidden
        w.toolbarStyle = .unified
        w.acceptsMouseMovedEvents = true
        w.isReleasedWhenClosed = false
        w.isMovableByWindowBackground = false
        w.tabbingMode = .disallowed
        w.delegate = self
        let initialFrame = w.frame
        p.window = w
        p.$name.dropFirst().sink { [weak w] title in
            #if COSET_NIGHTLY
            w?.title = title + " — Coset " + Application.nightlyLabel
            #else
            w?.title = title + " — Coset"
            #endif
        }.store(in: &observations)
        installWorkspace(in: w)
        w.minSize = NSSize(width: 930, height: 575)
        w.setFrame(initialFrame, display: false)
        w.center()
        if !Application.testing { w.setFrameAutosaveName("Coset editor") }
        split.splitView.setPosition(222, ofDividerAt: 0)
        p.start()
    }
    required init?(coder: NSCoder) { fatalError("No storyboard") }
    func windowDidBecomeKey(_ notification: Notification) {
        project.editorWindowIsKey = true
        project.git.refresh()
    }
    func windowDidResignKey(_ notification: Notification) { project.editorWindowIsKey = false }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        project.editor?.vim.flushMapping()
        guard project.protectLocalEdits() else { return false }
        guard !project.exporting && !project.joinInProgress else {
            project.notify("Wait for the current operation to finish.")
            return false
        }
        return true
    }
    func windowWillClose(_ notification: Notification) {
        observations.removeAll()
        collapseObservation = nil
        CosetApp.shared.close(project)
        CosetApp.shared.closed(self)
    }
}

final class CosetApp: NSObject, NSApplicationDelegate {
    static let shared = CosetApp()
    private(set) var windows = [ProjectWindow]()
    var current: Project? {
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            return (window.windowController as? ProjectWindow)?.project
        }
        #if COSET_QA
            // The headless integration windows are deliberately never made key.
            return windows.last?.project
        #else
            return nil
        #endif
    }
    private var settingsWindow: NSWindow?
    @MainActor func showSettings() {
        if settingsWindow == nil {
            let win = NSWindow(contentViewController: NSHostingController(rootView: AppPreferences()))
            win.title = WorkspaceUI.settingsTitle
            win.styleMask = [.titled, .closable, .miniaturizable]
            win.isReleasedWhenClosed = false
            win.tabbingMode = .disallowed
            win.center()
            settingsWindow = win
        }
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private var prepared = false
    private weak var vimMenuItem: NSMenuItem?
    @objc private func updateVimItem() { vimMenuItem?.state = VimSettings.shared.enabled ? .on : .off }
    private var quitting = false
    private var projectSelector: ProjectsWindow?
    var libraryWindow: NSWindow? { projectSelector?.window }
    @MainActor func showProjects(_ section: LibrarySection? = nil) {
        let library = ProjectLibrary.shared
        if let section { library.section = section }
        library.start()
        if projectSelector == nil { projectSelector = ProjectsWindow(library: library) }
        projectSelector?.catalog.refresh()
        if Application.testing {
            libraryWindow?.alphaValue = 0
            libraryWindow?.ignoresMouseEvents = true
            libraryWindow?.orderBack(nil)
        } else {
            libraryWindow?.makeKeyAndOrderFront(nil)
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) {
        if prepared && !Application.testing {
            ProjectLibrary.shared.refresh()
            VimSettings.shared.reload()
            for w in windows where w.project.needsTeX { w.project.retryTeX(automatically: true) }
        }
    }

    private var pendingOpen = [URL]()
    private var reportWindow: NSWindow?
    @MainActor func showReport() {
        let project = current
        Task { @MainActor in
            let git = await Task.detached(priority: .userInitiated) { GitRunner.installed }.value
            let report = ProblemReport(project, git: git)
            let win = reportWindow ?? NSWindow()
            win.isReleasedWhenClosed = false
            win.styleMask = [.titled, .closable, .miniaturizable]
            win.title = "Report a Problem"
            win.tabbingMode = .disallowed
            let view = NSHostingView(rootView: ReportProblemView(report: report))
            win.contentView = view
            win.setContentSize(view.fittingSize)
            if reportWindow == nil { win.center() }
            reportWindow = win
            win.makeKeyAndOrderFront(nil)
        }
    }
    private var guideWindow: NSWindow?
    func showGuide() {
        if guideWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 725, height: 530),
                styleMask: [.titled, .resizable, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = "Coset Guide"
            window.minSize = NSSize(width: 660, height: 475)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: Guide())
            window.center()
            guideWindow = window
        }
        guideWindow?.makeKeyAndOrderFront(nil)
    }
    var home: URL {
        if let custom = ProcessInfo.processInfo.environment["COSET_HOME"] { return URL(fileURLWithPath: custom) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
            "Library/Application Support/Coset", isDirectory: true)
    }
    var recents: [String] { LocalProjects.recents }
    private var reviewKeyMonitor: Any?
    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
        // The main menu gets command equivalents before NSWindow.sendEvent.
        // A local monitor can give just this shortcut to the focused field.
        reviewKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.modifierFlags.contains(.command), event.keyCode == 36 || event.keyCode == 76,
                  let window = (event.window ?? NSApp.keyWindow) as? EditorWindow, window.reviewKey(event)
            else { return event }
            return nil
        }
        Updates.shared.canRestart = { [weak self] in
            guard let self else { return false }
            if ProjectLibrary.shared.busy || ProjectLibrary.shared.recovering {
                self.libraryWindow?.makeKeyAndOrderFront(nil)
                return false
            }
            if let p = self.windows.map(\.project)
                .first(where: {
                    $0.dirty || $0.exporting || $0.git.busy || $0.switchingBranch || $0.joinInProgress
                        || $0.editor?.hasMarkedText() == true
                        || !$0.syncError.isEmpty
                })
            {
                p.window?.makeKeyAndOrderFront(nil)
                p.notify("Finish saving or exporting before restarting Coset.")
                return false
            }
            return true
        }
        Updates.shared.start()
        // Only the regular app owns the old menu setting. Trying Nightly
        // alongside it must leave the regular app's other folders alone.
        if Bundle.main.bundleIdentifier == "studio.coset.editor" {
            DispatchQueue.global(qos: .utility).async { try? PaperTool.run(["retire-legacy"]) }
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        prepared = true
        if !pendingOpen.isEmpty {
            for url in pendingOpen { handleURL(url) }
        } else if let i = CommandLine.arguments.firstIndex(of: "--project"), i + 1 < CommandLine.arguments.count {
            handleURL(URL(fileURLWithPath: CommandLine.arguments[i + 1]))
        } else if CommandLine.arguments.contains("--example") {
            example()
        } else {
            showProjects()
        }
        // The local example can be explored without a Keychain prompt.
        if !windows.isEmpty && !CommandLine.arguments.contains("--example") { ProjectLibrary.shared.start() }
        if !Application.testing { NSApp.activate(ignoringOtherApps: true) }
        #if COSET_QA
            QA.start()
        #endif
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if prepared { handleURL(url) } else { pendingOpen.append(url) }
        }
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showProjects()
        }
        return true
    }
    private let closing = DispatchGroup()
    func close(_ p: Project) {
        closing.enter()
        p.close { self.closing.leave() }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for window in windows {
            window.project.editor?.vim.flushMapping()
            guard window.project.protectLocalEdits() else {
                window.window?.makeKeyAndOrderFront(nil)
                return .terminateCancel
            }
        }
        if let busy = windows.first(where: { $0.project.joinInProgress || $0.project.exporting || $0.project.switchingBranch || $0.project.git.busy }) {
            busy.window?.makeKeyAndOrderFront(nil)
            busy.project.notify("Wait for the current operation to finish before quitting.")
            return .terminateCancel
        }
        if let session = ProjectLibrary.shared.recoverySession, session.deferQuit() {
            if !Application.testing { libraryWindow?.makeKeyAndOrderFront(nil) }
            return .terminateCancel
        }
        quitting = true
        for w in windows { close(w.project) }
        closing.notify(queue: .main) { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    @MainActor func closed(_ window: ProjectWindow) {
        windows.removeAll { $0 === window }
        if windows.isEmpty && !quitting && !Application.testing { showProjects() }
    }
    func example() {
        do {
            guard let example = Bundle.main.url(forResource: "Example", withExtension: nil) else {
                throw CosetError("The example is missing from this app bundle.")
            }
            let folder = home.appendingPathComponent("Examples/Cosets and Index")
            let fm = FileManager.default
            if !fm.fileExists(atPath: folder.path) {
                try fm.createDirectory(at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: example, to: folder)
            }
            open(folder)
        } catch { report(error) }
    }
    private func handleURL(_ url: URL) {
        guard url.isFileURL else { return }
        if url.pathExtension.lowercased() == "zip" && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
            importArchive(url)
            return
        }
        let route = LocalProjects.resolve(url, roots: knownRoots)
        open(route.folder, file: route.file)
    }
    @discardableResult
    func open(_ folder: URL, file: String? = nil, remote: WorkspaceProject? = nil, access: FolderAccess? = nil)
        -> Project?
    {
        let dir = folder.standardizedFileURL.resolvingSymlinksInPath()
        guard dir.isFileURL, !LocalProjects.broadFolder(dir), (try? WorkingFolder(dir)) != nil
        else {
            report(CosetError("Choose a folder for this paper. Put individual files in their own folder before opening them."))
            return nil
        }
        if remote == nil, access == nil,
           let inside = knownRoots.filter({ dir.path.hasPrefix($0.path + "/") }).max(by: { $0.path.count < $1.path.count }),
           !knownRoots.contains(where: { $0.path == dir.path }) {
            let prefix = String(dir.path.dropFirst(inside.path.count + 1))
            return open(inside, file: file.map { prefix + "/" + $0 })
        }
        guard !knownRoots.contains(where: { $0.path.hasPrefix(dir.path + "/") }) else {
            report(CosetError("This folder contains another Coset project. Open the paper’s own folder instead."))
            return nil
        }
        if let existing = windows.first(where: { $0.project.root.path == dir.path }) {
            guard access == nil else { return nil }
            if !Application.testing {
                existing.showWindow(nil)
                if !ProjectLibrary.shared.recovering { libraryWindow?.orderOut(nil) }
            }
            if let file { existing.project.openFile(file) }
            return existing.project
        }
        let library = ProjectLibrary.shared
        if let location = try? WorkingFolder(dir),
           let old = (Array(library.locations.values) + LocalProjects.entries.map(\.location)).first(where: {
               $0.volume == location.volume && $0.inode == location.inode && $0.path != location.path && $0.url == nil
           }) {
            let item = library.mine.first { library.locations[$0.id] == old }
            relink(old, to: dir, project: item ?? remote, file: file)
            return nil
        }
        LocalProjects.remember(dir)
        let entry = remote ?? library.project(at: dir)
        let p = Project(root: dir, initialFile: file, remote: entry, access: access)
        let controller = ProjectWindow(p)
        windows.append(controller)
        if windows.count > 1, let w = controller.window, let prev = windows.dropLast().last?.window {
            w.cascadeTopLeft(from: NSPoint(x: prev.frame.minX + 24, y: prev.frame.maxY - 24))
        }
        if Application.testing {
            controller.window?.alphaValue = 0
            controller.window?.ignoresMouseEvents = true
            controller.window?.orderBack(nil)
        } else {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
            if !ProjectLibrary.shared.recovering { libraryWindow?.orderOut(nil) }
        }
        return p
    }
    func report(_ e: Error) {
        #if COSET_QA
        if Application.testing {
            ProjectLibrary.shared.issue = e.localizedDescription
            print("Project issue", e.localizedDescription)
            fflush(stdout)
            return
        }
        #endif
        let alert = NSAlert(error: e)
        alert.runModal()
    }
    func createFolder(title: String, name: String) throws -> URL? {
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = name
        panel.prompt = "Create"
        panel.canCreateDirectories = true
        panel.message = "Choose where to keep your working folder. Coset remembers this location for offline use."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        try checkNewFolder(url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    @MainActor @objc func newProject() {
        let library = ProjectLibrary.shared
        guard library.sheet == nil, !library.busy else { return }
        showProjects()
        library.sheet = .new(.local)
    }
    @MainActor @objc func newSharedProject() {
        showProjects(.projects)
        ProjectLibrary.shared.requestNew()
    }
    @objc func openProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.folder, .zip, .plainText, UTType(filenameExtension: "tex") ?? .data, UTType(filenameExtension: "bib") ?? .data]
        panel.title = "Open Project"
        panel.message =
            "Choose a folder, a .tex or .bib file, or a ZIP archive."
        panel.prompt = "Open"
        if panel.runModal() == .OK, let url = panel.url { handleURL(url) }
    }
    func addFiles(_ p: Project) {
        guard !p.reviewer else { return }
        guard !p.checkoutBlocked else {
            p.notify(p.syncError)
            return
        }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.prompt = "Add Files"
        guard panel.runModal() == .OK, !p.checkoutBlocked else { return }
        do {
            for url in panel.urls {
                let name = url.lastPathComponent
                let asset = "pdf png jpg jpeg eps svg webp gif tif tiff otf ttf".split(separator: " ")
                    .contains(Substring(url.pathExtension.lowercased()))
                try p.validateName(name, source: !asset)
                let meta = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                guard meta.isRegularFile == true, meta.isSymbolicLink != true,
                    (meta.fileSize ?? 0) <= (asset ? 24 : 4) * 1024 * 1024
                else { throw CosetError("Check file type and size for " + name) }
                let data = try Data(contentsOf: url)
                let encoded = data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
                p.service.send(["op": "addSelected", "path": name, "data": encoded]) { [weak p] response in
                    if case .failure(let error) = response { p?.error(error) }
                }
            }
            p.saveNow()
        } catch { report(error) }
    }
    func find(_ project: Project, action: NSTextFinder.Action = .showFindInterface) {
        guard let editor = project.editor else { return }
        editor.window?.makeFirstResponder(editor)
        let menu = NSMenuItem()
        menu.tag = action.rawValue
        editor.performTextFinderAction(menu)
    }
    @MainActor @objc func menuAction(_ item: NSMenuItem) {
        guard let action = item.representedObject as? String else { return }
        switch action {
        case "new": newProject()
        case "open": openProject()
        case "library": showProjects(.projects)
        case "invitations": showProjects(.invitations)
        case "newShared": newSharedProject()
        case "importPaper": importPaper()
        case "settings": showSettings()
        case "account":
            showProjects()
            if ProjectLibrary.shared.sheet == nil { ProjectLibrary.shared.sheet = .account }
        case "refreshLibrary":
            ProjectLibrary.shared.refresh()
            projectSelector?.catalog.refresh()
        case "find" where NSApp.mainWindow == libraryWindow: projectSelector?.focusSearch()
        case "closeTab" where current == nil: NSApp.keyWindow?.performClose(self)
        case "undo" where current == nil, "redo" where current == nil:
            if action == "undo" {
                NSApp.keyWindow?.firstResponder?.undoManager?.undo()
            } else {
                NSApp.keyWindow?.firstResponder?.undoManager?.redo()
            }
        case "guide": showGuide()
        case "report": showReport()
        case "getTeX": NSWorkspace.shared.open(TeXSetup.download)
        case "about":
            NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: Bundle.main.cosetDisplayVersion])
        case "updates": Updates.shared.check()
        case "vim": VimSettings.shared.activate(!VimSettings.shared.enabled)
        case "example": example()
        case "recent": if let path = item.toolTip { open(URL(fileURLWithPath: path)) }
        default:
            guard let p = current else { return }
            guard !p.switchingBranch else { return }
            if let input = p.window?.firstResponder as? NSTextView,
                !(input is SourceView),
                ["comment", "bold", "emph", "math", "complete", "definition", "pdfDefinition", "uses", "jumpPair", "referenceBack", "referenceForward", "reviewComment"]
                    .contains(action)
            {
                // Never send a formatting shortcut from a proposed edit to the live paper.
                p.notify("Focus the source first")
                return
            }
            if let layout = WorkspaceMode.forCommand(action) {
                p.chooseLayout(layout)
                return
            }
            switch action {
            case "newFile":
                p.targetID = ""
                p.sheet = .newFile
            case "add": addFiles(p)
            case "finder": p.reveal()
            case "save": p.saveNow()
            case "privateCopy": p.exportPrivateCopy()
            case "jumpPair": p.editor?.jumpToMatchingDelimiter()
            case "history": p.showHistory(p.activeID)
            case "lineAuthors":
                p.showLineAuthors.toggle()
                if p.showLineAuthors && p.layout == .paper { p.layout = .split }
            case "inspectLine": p.editor?.authorRuler?.inspectCurrentLine()
            case "timeline": p.showProjectHistory()
            case "catchUp": p.showCatchUp()
            case "branches": p.showLiveBranches()
            case "export": p.export()
            case "share": p.sheet = .share
            case "projectSettings": p.sheet = .settings
            case "recovered": p.showRecovery()
            case "undo", "redo":
                let responder = (NSApp.keyWindow ?? p.window)?.firstResponder
                if let source = responder as? SourceView, source.vim.enabled { source.vim.leaveFocus() }
                let manager = (responder as? SourceView)?.history ?? responder?.undoManager
                if action == "undo" { manager?.undo() } else { manager?.redo() }
            case "find": p.focusInPDF ? p.searchPDF.present() : find(p)
            case "findPDF": p.searchPDF.present()
            case "nextMatch", "previousMatch":
                let backwards = action == "previousMatch"
                if p.focusInPDF {
                    if p.findingPDF { p.searchPDF.step(backward: backwards) }
                    else { p.searchPDF.present() }
                } else {
                    find(p, action: backwards ? .previousMatch : .nextMatch)
                }
            case "replaceFile": p.showReplacement(inFile: true)
            case "nextTab", "previousTab": p.adjacentTab(backward: action == "previousTab")
            case "outside": p.showExternalReview()
            case "vimMarks":
                p.vimMarks.filter = ""
                p.sheet = .marks
            case "search": p.choosePane(.search)
            case "replaceProject": p.showReplacement()
            case "renameLabel": p.renameLabelAtCursor()
            case "comment": p.editor?.toggleComment()
            case "suggest": p.setSuggesting(!p.suggesting)
            case "reviewComment": p.composeComment()
            case "suggestions": p.openSuggestions()
            case "collapseDiscussions": p.closeReview()
            case "nextSuggestion": p.stepReview(1)
            case "previousSuggestion": p.stepReview(-1)
            case "readDiscussions": p.markDiscussionsRead()
            case "emph": p.editor?.wrap("emph")
            case "bold": p.editor?.wrap("textbf")
            case "math": p.editor?.wrap("$")
            case "complete": p.editor?.complete(nil)
            case "definition": p.references.definition()
            case "pdfDefinition": p.references.definitionInPDF()
            case "linkScrolling": p.reading.toggleLink()
            case "uses": p.references.findUses()
            case "references": p.references.showReport()
            case "referenceBack": p.references.back()
            case "referenceForward": p.references.forward()
            case "line": p.goToLine = true
            case "page": p.promptForPage()
            case "issues": p.showIssues()
            case "copyPDF": p.outputPDF(.copy)
            case "sharePDF": p.outputPDF(.share)
            case "exportPaper": p.exportPaper()
            case "duplicate": p.exportPaper(duplicate: true)
            case "build": p.build(full: true)
            case "live": p.toggleLive()
            case "jump": p.jumpToPDF()
            case "log": p.sheet = .log
            case "increase":
                p.fontSize = min(Double(WorkspaceUI.textSizes.upperBound), p.fontSize + 1)
                p.defaults.set(p.fontSize, forKey: WorkspaceUI.macTextSizeKey)
            case "decrease":
                p.fontSize = max(Double(WorkspaceUI.textSizes.lowerBound), p.fontSize - 1)
                p.defaults.set(p.fontSize, forKey: WorkspaceUI.macTextSizeKey)
            case "sidebar": p.sidebar.toggle()
            case "git": p.choosePane(.git)
            case "print": p.outputPDF(.printPDF)
            case "pane":
                if let pane = NavigationPane(rawValue: item.tag) { p.choosePane(pane) }
            case "closeTab": if p.openIDs.count > 1 { p.closeTab(p.activeID) } else { p.window?.performClose(self) }
            default: break
            }
        }
    }
    func installMenus() {
        let bar = NSMenu()
        func menu(_ name: String) -> NSMenu {
            let item = NSMenuItem()
            let m = NSMenu(title: name)
            item.submenu = m
            bar.addItem(item)
            return m
        }
        func add(
            _ menu: NSMenu, _ title: String, _ action: String, _ key: String = "",
            _ mods: NSEvent.ModifierFlags = .command
        ) {
            let item = NSMenuItem(title: title, action: #selector(menuAction(_:)), keyEquivalent: key)
            item.target = self
            item.keyEquivalentModifierMask = mods
            item.representedObject = action
            menu.addItem(item)
        }
        func command(_ menu: NSMenu, _ title: String, _ action: String, _ shortcut: WorkspaceUI.Shortcut) {
            add(menu, title, action, shortcut.equivalent, shortcut.modifiers)
        }
        func system(_ menu: NSMenu, _ title: String, _ action: String, _ key: String = "") {
            menu.addItem(withTitle: title, action: NSSelectorFromString(action), keyEquivalent: key)
        }
        let app = menu("Coset")
        add(app, "About Coset", "about")
        if Updates.shared.enabled { add(app, "Check for Updates…", "updates") }
        command(app, WorkspaceUI.settingsTitle + "…", "settings", .settings)
        add(app, "Account Settings…", "account")
        app.addItem(.separator())
        system(app, "Hide Coset", "hide:", "h")
        system(app, "Show All", "unhideAllApplications:")
        app.addItem(.separator())
        system(app, "Quit Coset", "terminate:", "q")
        let file = menu("File")
        add(file, "New Project…", "new", "n", [.command, .shift])
        add(file, "New File…", "newFile", "n")
        add(file, "Show Projects", "library", "o")
        add(file, "Invitations", "invitations", "i", [.command, .option])
        file.addItem(.separator())
        add(file, "Open Project…", "open", "o", [.command, .option])
        add(file, "Import Project from ZIP…", "importPaper")
        add(file, "New Shared Project…", "newShared")
        let recent = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Open Recent")
        submenu.delegate = self
        recent.submenu = submenu
        file.addItem(recent)
        add(file, "Refresh Projects", "refreshLibrary", "r")
        add(file, "Add Files…", "add")
        add(file, "Show in Finder", "finder")
        file.addItem(.separator())
        add(file, "Close Tab", "closeTab", "w")
        system(file, "Close Window", "performClose:", "W")
        add(file, "Save", "save", "s")
        file.addItem(.separator())
        add(file, "Duplicate Project…", "duplicate")
        add(file, WorkspaceUI.privateCopy, "privateCopy")
        file.items.last?.toolTip = WorkspaceUI.privateCopyHelp
        add(file, "Export Paper…", "exportPaper")
        command(file, WorkspaceUI.exportPDF, "export", .exportPDF)
        add(file, "Copy PDF", "copyPDF")
        add(file, "Share PDF…", "sharePDF")
        add(file, "Print…", "print", "p")
        let edit = menu("Edit")
        add(edit, "Undo", "undo", "z")
        add(edit, "Redo", "redo", "z", [.command, .shift])
        edit.addItem(.separator())
        for (title, action, key) in [
            ("Cut", "cut:", "x"), ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
            ("Select All", "selectAll:", "a"),
        ] {
            system(edit, title, action, key)
        }
        edit.addItem(.separator())
        add(edit, "Find…", "find", "f")
        add(edit, ReadingUI.findNext, "nextMatch", "g")
        add(edit, ReadingUI.findPrevious, "previousMatch", "g", [.command, .shift])
        add(edit, ProjectReplacement.fileTitle + "…", "replaceFile", "f", [.command, .option])
        add(edit, ReadingUI.searchPDF + "…", "findPDF")
        add(edit, "Find in Project…", "search", "f", [.command, .shift])
        add(edit, ProjectReplacement.projectTitle + "…", "replaceProject", "f", [.command, .option, .shift])
        add(edit, "Rename Label…", "renameLabel")
        edit.addItem(.separator())
        system(edit, "Check Spelling While Typing", "toggleContinuousSpellChecking:")
        add(edit, "Complete", "complete", " ", [.control, .option])
        add(edit, "Comment Out Lines", "comment", "/")
        add(edit, "Bold", "bold", "b")
        add(edit, "Emphasis", "emph", "i")
        add(edit, "Inline Math", "math", "m", [.option, .command])
        edit.addItem(.separator())
        add(edit, "Vim Mode", "vim")
        vimMenuItem = edit.items.last
        add(edit, "Vim Marks…", "vimMarks")
        updateVimItem()
        NotificationCenter.default.addObserver(
            self, selector: #selector(updateVimItem), name: VimSettings.changed, object: nil)
        let view = menu("View")
        view.delegate = self
        add(view, "Toggle Sidebar", "sidebar", "s", [.command, .option])
        let panes = NSMenu(title: SidebarUI.title)
        let nav = NSMenuItem(title: SidebarUI.title, action: nil, keyEquivalent: "")
        nav.submenu = panes
        for pane in NavigationPane.allCases {
            add(panes, pane.title, "pane", pane.shortcut, [.command, .option])
            panes.items.last?.tag = pane.rawValue
            panes.items.last?.image = NSImage(systemSymbolName: pane.icon, accessibilityDescription: nil)
        }
        view.addItem(nav)
        view.addItem(.separator())
        for layout in WorkspaceMode.allCases {
            command(view, layout.rawValue, layout.command, layout.shortcut)
        }
        add(view, ReadingUI.link, "linkScrolling", "l", [.control, .command])
        view.addItem(.separator())
        add(view, "Show Line Authors", "lineAuthors", "a", [.control, .command])
        add(view, "Inspect Line Changes…", "inspectLine", "i", [.control, .command])
        add(view, "Larger Text", "increase", "=")
        add(view, "Smaller Text", "decrease", "-")
        let go = menu("Go")
        add(go, "Back", "referenceBack", "[")
        add(go, "Forward", "referenceForward", "]")
        add(go, ReadingUI.previousTab, "previousTab", "[", [.shift, .command])
        add(go, ReadingUI.nextTab, "nextTab", "]", [.shift, .command])
        go.addItem(.separator())
        command(go, ReadingUI.goToLine, "line", ReadingUI.lineShortcut)
        command(go, ReadingUI.goToPage, "page", ReadingUI.pageShortcut)
        go.addItem(.separator())
        add(go, ReadingUI.jumpPair, "jumpPair", "m", [.control, .shift])
        add(go, "Go to Definition", "definition", "j", [.control, .command])
        add(go, "Show Definition in PDF", "pdfDefinition", "j", [.control, .option, .command])
        add(go, "Find All References", "uses", "r", [.control, .command])
        command(go, ReadingUI.jump, "jump", ReadingUI.jumpShortcut)
        let project = menu("Project")
        add(project, "Project Settings…", "projectSettings")
        add(project, "People and Sync…", "share", "s", [.command, .shift])
        add(project, "Live Branches…", "branches")
        add(project, NavigationPane.git.title, "git", "g", [.control, .command])
        project.addItem(.separator())
        add(project, "File History…", "history")
        add(project, "Since Last Review…", "catchUp")
        add(project, "Project History…", "timeline", "h", [.command, .shift])
        add(project, "Review External Changes…", "outside")
        add(project, "Show Recovered Files", "recovered")
        project.addItem(.separator())
        add(project, "Browse References", "references")
        let review = menu(DiscussionUI.menuTitle)
        for action in DiscussionUI.Command.allCases {
            if action.separator { review.addItem(.separator()) }
            let key = action.rawValue, title = action.title
            switch action {
            case .suggest: command(review, title, key, .writingMode)
            case .reviewComment: add(review, title, key, "k", [.command, .option])
            case .suggestions: command(review, title, key, DiscussionUI.showShortcut)
            case .nextSuggestion: add(review, title, key, "\u{f701}", [.control, .command])
            case .previousSuggestion: add(review, title, key, "\u{f700}", [.control, .command])
            case .collapseDiscussions, .readDiscussions: add(review, title, key)
            }
        }
        let build = menu(WorkspaceUI.typeset)
        command(build, WorkspaceUI.fullBuild, "build", .typeset)
        add(build, "Typeset Automatically", "live", "l", [.command, .option])
        build.addItem(.separator())
        add(build, "Show Issues", "issues")
        add(build, "Show Build Log", "log", "l", [.command, .shift])
        let window = menu("Window")
        system(window, "Minimize", "performMiniaturize:", "m")
        system(window, "Zoom", "performZoom:")
        NSApp.windowsMenu = window
        let help = menu("Help")
        add(help, "Coset Guide", "guide", "?", [.command])
        add(help, "Open Example Paper", "example")
        add(help, "Get MacTeX…", "getTeX")
        help.addItem(.separator())
        add(help, "Report a Problem…", "report")
        NSApp.mainMenu = bar
    }
}
extension CosetApp: NSMenuItemValidation {
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.representedObject as? String else { return true }
        let responder = NSApp.keyWindow?.firstResponder
        let textInput = (responder is NSTextView) && !(responder is SourceView)
        switch action {
        case "undo", "redo":
            let manager = (responder as? SourceView)?.history ?? responder?.undoManager
            return (action == "undo" ? manager?.canUndo : manager?.canRedo) == true
        case "closeTab":
            item.title = (current?.openIDs.count ?? 0) > 1 ? "Close Tab" : "Close Window"
            return NSApp.keyWindow?.styleMask.contains(.closable) == true
        case "guide", "about", "updates", "getTeX", "report": return true
        default: break
        }
        guard NSApp.keyWindow?.sheetParent == nil, NSApp.keyWindow?.attachedSheet == nil else { return false }
        switch action {
        case "new", "open", "newShared", "importPaper", "library", "example", "recent", "invitations", "settings", "account", "vim":
            return true
        case "refreshLibrary": return libraryWindow != nil && NSApp.mainWindow == libraryWindow
        case "find" where libraryWindow != nil && NSApp.mainWindow == libraryWindow: return true
        default: break
        }
        guard let p = current, p.sheet == nil, !p.switchingBranch else { return false }
        let source = p.active?.isSource == true && p.layout != .paper
        if let layout = WorkspaceMode.forCommand(action) {
            item.state = p.layout == layout ? .on : .off
            return true
        }
        switch action {
        case "pane": item.state = p.sidebar && p.pane.rawValue == item.tag ? .on : .off
        case "sidebar": item.title = p.sidebar ? "Hide Sidebar" : "Show Sidebar"
        case "live": item.state = p.live ? .on : .off
        case "suggest":
            item.state = p.suggesting ? .on : .off
            let available = WorkspaceUI.Availability(
                switching: p.switchingBranch, canChange: p.ready && !p.checkoutBlocked && !p.switchPending,
                reviewer: p.reviewer)
            return available.writingMode && !textInput
        case "collapseDiscussions": return !p.openDiscussions.isEmpty
        case "readDiscussions": return !p.unreadReviewIDs.isEmpty
        case "build": return p.master != nil
        case "privateCopy": return p.canSavePrivateCopy
        case "duplicate", "exportPaper": return p.ready && p.isConnected && !p.files.isEmpty && !p.exporting
        case "export", "print", "copyPDF", "sharePDF": return p.master != nil && !p.exporting && !p.needsTeX
        case "newFile", "add": return !p.checkoutBlocked && !p.reviewer
        case "history": return p.active?.isSource == true && p.isConnected
        case "timeline", "catchUp": return p.isConnected && !p.switchingBranch
        case "referenceBack": return !textInput && p.references.hasBack
        case "referenceForward": return !textInput && p.references.hasForward
        case "reviewComment", "complete", "comment", "math", "bold", "emph":
            return source && !textInput && !p.checkoutBlocked
        case "vimMarks": return source && VimSettings.shared.enabled && !textInput
        case "outside": return p.isConnected && !p.checkoutBlocked && !p.externalChanges.isEmpty
        case "previousTab", "nextTab": return p.openIDs.count > 1 && !textInput
        case "renameLabel", "replaceProject", "replaceFile": return source && p.canEdit && !textInput
        case "findPDF": return p.lastPDF != nil
        case "nextMatch", "previousMatch", "find": return p.focusInPDF ? p.lastPDF != nil : source && !textInput
        case "line", "definition", "pdfDefinition", "uses", "jump", "jumpPair": return source && !textInput
        case "lineAuthors", "inspectLine": return p.active?.isSource == true
        case "page": return p.lastPDF != nil
        default: break
        }
        return true
    }
}

extension CosetApp: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        if let item = menu.items.first(where: { $0.representedObject as? String == "lineAuthors" }) {
            let link = menu.items.first { $0.representedObject as? String == "linkScrolling" }
            link?.state = current?.linkScrolling == true ? .on : .off
            item.title = current?.showLineAuthors == true ? "Hide Line Authors" : "Show Line Authors"
            let inspect = menu.items.first { $0.representedObject as? String == "inspectLine" }
            inspect?.isHidden = current?.showLineAuthors != true || current?.active?.isSource != true
            return
        }
        menu.removeAllItems()
        for path in recents {
            let item = NSMenuItem(
                title: (path as NSString).lastPathComponent, action: #selector(menuAction(_:)), keyEquivalent: "")
            item.representedObject = "recent"
            item.toolTip = path
            item.target = self
            menu.addItem(item)
        }
    }
}
