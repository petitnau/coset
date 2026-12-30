import AppKit
import CosetTypeset
import PDFKit
import SwiftUI

enum QA {
    static var dir: URL { CosetApp.shared.home.appendingPathComponent("Captures") }
    static func output(_ text: String) {
        print(text)
        fflush(stdout)
    }
    /// PDFKit renders in asynchronous tiles that AppKit's cacheDisplay
    /// omits. Draw the actual visible PDF bytes at their measured viewport
    /// rectangles for this window-local capture, without screen access.
    private final class CapturePage: NSView {
        let tile: PageViewport.Tile
        init(_ tile: PageViewport.Tile) {
            self.tile = tile
            super.init(frame: tile.rect)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func draw(_ rect: NSRect) {
            NSGraphicsContext.current?.cgContext.draw(tile.image, in: bounds)
        }
    }
    @MainActor static func captureReading(_ p: Project, _ name: String) throws {
        guard let pdf = p.preview else { throw CosetError("No paper to capture") }
        try captureReading(pdf, name)
    }
    @MainActor static func captureReading(_ pdf: PaperView, _ name: String) throws {
        guard let window = pdf.window, let stack = pdf.superview,
            let bytes = pdf.displayed,
            let viewport = PageViewport(pdf, in: stack, ready: 1...Int.max),
            let tiles = viewport.draw(bytes), !tiles.isEmpty
        else { throw CosetError("No PDF to capture") }
        let pages = tiles.map(CapturePage.init)
        for page in pages { stack.addSubview(page) }
        defer { pages.forEach { $0.removeFromSuperview() } }
        capture(window, name)
        if name == "Project-Local", let controller = window.windowController as? ProjectWindow,
           let body = controller.split.splitViewItems.last?.viewController.view {
            // The product shot uses the native split pane, avoiding any
            // window outside the disposable example and AppKit's glass layer.
            let region = body.visibleRect.intersection(body.safeAreaRect)
            capture(body, in: region, "Writing")
        }
    }

    static func capture(_ w: NSWindow, _ name: String) {
        if let view = w.contentView { capture(view, in: view.bounds, name) }
    }
    static func capture(_ view: NSView, in area: NSRect, _ name: String) {
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: area) else { return }
            view.cacheDisplay(in: area, to: bitmap)
            if let data = bitmap.representation(using: .png, properties: [:]) {
                try data.write(to: dir.appendingPathComponent(name + ".png"))
                output("Captured " + name)
            }
        } catch { output(error.localizedDescription) }
    }
    static func start() {
        if CommandLine.arguments.contains("--stay") { return }
        if CommandLine.arguments.contains("--integration") {
            Task { @MainActor in
                do {
                    if CommandLine.arguments.contains("--desktop-pair") {
                        try await checkDesktopPair()
                        await finish(0)
                        return
                    }
                    if ProcessInfo.processInfo.environment["COSET_QA_PASSWORDS"] == "1" {
                        try await checkPasswordAccount()
                        output("PASS  Mac password account and local folder sign-in")
                        await finish(0)
                        return
                    }
                    if ProcessInfo.processInfo.environment["COSET_QA_PROJECTS_ONLY"] == "1" {
                        try await checkProjectLifecycle()
                        output("PASS  Project lifecycle")
                        await finish(0)
                        return
                    }
                    if let store = ProcessInfo.processInfo.environment["COSET_QA_STORE"], let key = readLine() {
                        try await checkDeviceAccess(key, store: store)
                    }
                    if ProcessInfo.processInfo.environment["COSET_QA_DEVICES_ONLY"] == nil {
                        try await testLibrary()
                    }
                    output("PASS  Mac integration suite")
                } catch {
                    output("FAIL  " + error.localizedDescription)
                    await finish(1)
                }
                await finish(0)
            }
            return
        }
        guard let p = CosetApp.shared.current, let window = p.window else { return }
        if CommandLine.arguments.contains("--workspace") {
            Task { @MainActor in
                do {
                    if CommandLine.arguments.contains("--git") {
                        try await checkGit(p, window)
                    } else {
                        try await checkWorkspace(p, window)
                    }
                    output("PASS  Mac workspace")
                    await finish(0)
                } catch {
                    output("FAIL  " + error.localizedDescription)
                    await finish(1)
                }
            }
            return
        }
        if CommandLine.arguments.contains("--reading") {
            Task { @MainActor in
                do {
                    try await checkReading(p, window)
                    output("PASS  Local reading and navigation")
                    await finish(0)
                } catch {
                    output("FAIL  " + error.localizedDescription)
                    await finish(1)
                }
            }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            output(
                "Opened \(p.files.map(\.path)), \(p.pageCount) pages, \(p.result?.duration ?? -1) ms. \(p.syncError) \(p.issue)"
            )
            if p.lastPDF == nil { output(String((p.result?.log ?? "").suffix(600))) }
            capture(window, "Workspace")
            NSApp.terminate(nil)
        }
    }
}

extension QA {
    @MainActor static func finish(_ code: Int32) async {
        for controller in CosetApp.shared.windows {
            await withCheckedContinuation { continuation in
                controller.project.close { continuation.resume() }
            }
        }
        exit(code)
    }
    static func require(_ condition: Bool, _ what: String) throws {
        if !condition { throw CosetError(what) }
    }
    @MainActor static func wait(_ message: String, timeout: Double = 10, until: @escaping () -> Bool) async throws {
        let start = Date()
        while !until() {
            if Date().timeIntervalSince(start) > timeout {
                let errors = CosetApp.shared.windows.map { "\($0.project.syncError) \($0.project.issue)" }
                throw CosetError("Timeout waiting for \(message) \(errors)")
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
    @MainActor static func logPosition(_ p: Project, _ label: String) {
        if let source = p.editor, let paper = p.preview {
            output(
                "\(label) source \(source.visibleRect) clip \(String(describing:source.enclosingScrollView?.contentView.bounds)) offset \(source.textContainerOrigin) PDF clip \(String(describing:paper.documentView?.enclosingScrollView?.contentView.bounds)) page \(p.page) zoom \(p.zoom)"
            )
        }
    }
    @MainActor static func testLibrary() async throws {
        let app = CosetApp.shared
        try checkIncrementalColor()
        try await checkPaperStack()
        let library = ProjectLibrary.shared
        guard let w = app.libraryWindow, let key = readLine(), let keyB = readLine(),
            let example = Bundle.main.url(forResource: "Example", withExtension: nil)
        else {
            throw CosetError("Expected project selector and disposable activation.")
        }
        try await wait("selector startup") { library.loaded }
        try require(app.windows.isEmpty && !library.active, "Startup opened a project without being asked")
        try await Task.sleep(nanoseconds: 450_000_000)
        capture(w, "Activate")
        var staged = Account()
        staged.pendingKey = key
        library.account = staged
        try await Task.sleep(nanoseconds: 300_000_000)
        capture(w, "Ready")
        try await library.register(name: "@Noether", key: key)
        guard let a = library.client, !library.staged else { throw CosetError("Activation failed") }
        library.refresh()
        try await wait("first project list") { library.lastUpdate != nil }
        try await Task.sleep(nanoseconds: 350_000_000)
        capture(w, "Empty")
        var b = Account()
        b.pendingName = "hilbert"
        b.pendingKey = keyB
        let writer = DirectoryClient(try await DirectoryClient(b).register())
        try await checkAccountRecovery(library, window: w, other: writer.account)
        let title = "Cosets and index"
        let body = try String(contentsOf: example.appendingPathComponent("main.tex"), encoding: .utf8)
        let paper = try await library.create(name: title, body: body)
        _ = try await library.create(name: "Symmetries of a finite group")
        try require(library.mine.count == 2 && library.locations.isEmpty, "Creation depended on local files")
        _ = try await a.invite("Hilbert", to: paper.id)
        _ = try await writer.respond(paper.id, accept: true)
        let access = try await writer.access(paper.id)
        let (other, _) = try await writer.create("An introduction to invariant theory")
        _ = try await writer.invite("noether", to: other)
        library.refresh()
        try await wait("inbox") { library.pending.count == 1 }
        library.section = .invitations
        try await Task.sleep(nanoseconds: 350_000_000)
        capture(w, "Invitations")
        library.respond(library.pending[0], accept: true)
        try await wait("accepted") { library.mine.count == 3 && library.pending.isEmpty && !library.busy }
        library.info = ""
        let path = app.home.appendingPathComponent(title)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let alice = try await library.attach(paper, to: path)
        try await wait("remote starter") {
            alice.synced && alice.byPath("main.tex") != nil && library.locations[paper.id]?.url != nil
        }
        try require(alice.displayName == "noether", "First window lost its username")
        alice.sharing(["op": "pause"])
        try await wait("pause before importing figures") { alice.paused }
        let remaining = try FileManager.default.contentsOfDirectory(at: example, includingPropertiesForKeys: nil)
        for file in remaining where file.lastPathComponent != "main.tex" {
            try FileManager.default.copyItem(at: file, to: path.appendingPathComponent(file.lastPathComponent))
        }
        try await approveOutside(alice, count: 4)
        // The bibliography spills onto a third page with some MacTeX releases.
        try await wait("full sample") { alice.files.count == 5 && (2...3).contains(alice.pageCount)
            && alice.preview?.document?.page(at: 1)?.string?.contains("index of a subgroup") == true }
        try await checkRecoveryUploads(library, project: alice)
        if ProcessInfo.processInfo.environment["COSET_TEST_ACCOUNT_ONLY"] == "1" { return }
        library.refresh()
        try await wait("account refresh") { !library.refreshing }
        try await Task.sleep(nanoseconds: 350_000_000)
        capture(w, "Projects")
        try await checkProjectPicker(w, account: library)
        let duplicate = app.open(path, remote: paper)
        try require(duplicate === alice && app.windows.count == 1, "Folder was opened twice")
        let restored = ProjectLibrary()
        restored.start()
        try await wait("restore account") { restored.active && restored.project(paper.id) != nil }
        try require(restored.locations[paper.id]?.url?.path == path.path, "Lost working folder after relaunch")
        output("PASS  Selector, activation, remote creation, invitations, folder choice, saved locations")
        try await runSuite(alice, access: access)
    }
    @MainActor static func runSuite(_ alice: Project, access: FolderAccess) async throws {
        try await wait("initial PDF") { (2...3).contains(alice.pageCount) && alice.result?.pdf != nil && alice.editor != nil }
        guard let writer = alice.editor, let original = alice.window else { throw CosetError("Missing Mac view") }
        output("Primary PDF ready \(alice.result!.duration) ms")
        logPosition(alice, "First render")
        try require(alice.files.count == 5, "Project should include the graphic and bibliography")
        let samplePages = alice.pageCount
        let head = writer.string
        let phrase = (head as NSString).range(of: "a positive integer")
        let native = FileManager.default.isExecutableFile(
            atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/coset-tex").path)
        if native {
            writer.setSelectedRange(NSRange(location: phrase.location, length: 0))
            alice.cursorChanged(writer.selectedRange())
            try await wait("native page checkpoint") { alice.typesetter.preparedPages?.contains(1) == true }
        }
        try await Task.sleep(nanoseconds: 1_600_000_000)
        let priorPDF = alice.preview?.displayed
        writer.replace(phrase, with: "a natural number")
        if native {
            guard let paper = alice.preview?.superview as? PaperStack else { throw CosetError("Missing surface") }
            try await wait("live page") { paper.surface.presentations > 0 }
            let frame = paper.surface.lastFrame.flatMap { PDFDocument(data: $0.pdf) }
            try require(
                frame?.page(at: 0)?.string?.contains("a natural number") == true
                    && !paper.surface.lastTiles.isEmpty && alice.pageCount == samplePages
                    && paper.surface.documentAtPresentation == priorPDF,
                "A temporary page was stale or became the full document")
            output("PASS  Live page rendered separately in \(alice.pageMilliseconds ?? -1) ms")
        }
        try await wait("verified preview") {
            alice.result?.previewDuration != nil
                && (alice.preview?.document?.page(at: 0)?.string ?? "").contains("a natural number")
        }
        output("PASS  Fast preview at \(alice.result?.previewDuration ?? -1) ms and regular verification")
        if native, let stack = alice.preview?.superview as? PaperStack {
            try require(stack.surface.version == -1, "An old edit covered the settled PDF")
            stack.front.magnify(1.05)
            try await wait("remove stationary raster after zoom") { stack.subviews.count == 1 }
            stack.front.fit()
        }
        let undo = NSMenuItem()
        undo.representedObject = "undo"
        if alice.window?.firstResponder === writer {
            CosetApp.shared.menuAction(undo)
        } else {
            writer.history.undo()
        }
        try await wait("preview edit undo") { writer.string == head && alice.unsent == 0 }
        let loc = (writer.string as NSString).range(of: "Cosets of a subgroup")
        writer.setSelectedRange(loc)
        alice.cursorChanged(loc)
        alice.announce()
        try await wait("room start") { alice.synced }
        try require(alice.sync["background"] == nil, "Obsolete background mode offered")
        output("PASS  Project sync follows the open window")
        let guest =
            (ProcessInfo.processInfo.environment["COSET_QA_GUEST"].map { URL(fileURLWithPath: $0) }
            ?? CosetApp.shared.home)
            .appendingPathComponent("Guest")
        try FileManager.default.createDirectory(at: guest, withIntermediateDirectories: true)
        guard let bob = CosetApp.shared.open(guest, remote: alice.remote, access: access) else {
            throw CosetError("Guest window did not open")
        }
        try await wait("second PDF and presence", timeout: 15) {
            bob.editor != nil && bob.pageCount == samplePages && bob.synced && !bob.peers.isEmpty && alice.peers.count == 1
        }
        guard let guestEditor = bob.editor else { throw CosetError("No second editor") }
        try await wait("live selection") { guestEditor.remoteSelections.first?.1 == loc }
        try require(
            bob.peers.first?.name == "noether" && alice.peers.first?.name == "hilbert", "Mismatched cursor accounts"
        )
        output("PASS  Two native windows with registered names and a live selection")
        if ProcessInfo.processInfo.environment["COSET_TEST_SHARED_GIT"] == "1" {
            try await checkSharedGit(alice, bob, writer, guestEditor)
            return
        }
        if ProcessInfo.processInfo.environment["COSET_TEST_COMPARISON"] == "1" {
            bob.createBranch("proof")
            try await wait("new proof draft") { bob.liveName == "proof" && bob.synced && !bob.switchingBranch }
            try await checkBranchMerges(alice, bob, writer, guestEditor)
            return
        }
        if ProcessInfo.processInfo.environment["COSET_TEST_REFERENCES"] == "1" {
            try await checkReferences(alice, bob, writer, guestEditor)
            return
        }
        capture(original, "Original")
        logPosition(alice, "Prior to edit")
        let before = writer.visibleRect.origin
        let paperOffset = alice.preview?.documentView?.enclosingScrollView?.contentView.bounds.origin.y ?? 0
        let began = Date()
        guestEditor.replace((guestEditor.string as NSString).range(of: "index"), with: "partitions")
        try await wait("PDF with new title") {
            let reader = alice.preview?.document?.page(at: 0)?.string ?? ""
            return reader.contains("Cosets and partitions") && writer.string == guestEditor.string
                && bob.unsent == 0
        }
        output("PASS  Local guest edit to primary PDF in \(Int(Date().timeIntervalSince(began)*1000)) ms")
        if ProcessInfo.processInfo.environment["COSET_TEST_SUGGESTIONS"] == "1" {
            try await checkSuggestions(alice, bob, writer, guestEditor)
            if ProcessInfo.processInfo.environment["COSET_TEST_REVIEW_SCALE"] == "1" {
                try await checkReviewScale(alice, bob, writer, guestEditor)
            }
            return
        }
        logPosition(alice, "After remote edit")
        try require(abs(before.y - writer.visibleRect.minY) < 1.5, "Source scroll jumped after remote change.")
        let paperAfter = alice.preview?.documentView?.enclosingScrollView?.contentView.bounds.origin.y ?? 0
        try require(
            abs(paperOffset - paperAfter) < 1.5,
            "PDF scroll jumped after remote change: \(paperOffset) -> \(paperAfter)")
        try require(
            writer.selectedRange() == (writer.string as NSString).range(of: "Cosets of a subgroup"),
            "Local selection should track edits before it")
        try require(guestEditor.history.canUndo == true, "Undo history empty")
        writer.replace((writer.string as NSString).range(of: "the residue classes"), with: "the congruence classes")
        try await wait("writer's edit") { guestEditor.string.contains("the congruence classes") }
        guestEditor.history.undo()
        try await wait("guest undo") {
            writer.string.contains("Cosets and index") && writer.string.contains("the congruence classes")
        }
        guestEditor.history.redo()
        try await wait("guest redo") {
            writer.string.contains("Cosets and partitions") && writer.string.contains("the congruence classes")
        }
        output("PASS  User-specific undo and redo preserved the other writer’s changes")
        let counting = alice.files.first { $0.path == "sections/counting.tex" }!
        try alice.rename(counting.id, to: "sections/proof.tex")
        try await wait("rename") { bob.file(counting.id)?.path == "sections/proof.tex" }
        try await wait("unlinked chapter left the index") {
            alice.references.index?.definitions("thm:lagrange").isEmpty == true
        }
        try await wait("failed typeset") {
            alice.result?.pdf == nil && alice.result?.problems.isEmpty == false && alice.lastPDF != nil
        }
        try alice.rename(counting.id, to: "sections/counting.tex")
        try await wait("recovered build") { alice.result?.pdf != nil && !alice.building }
        try await wait("relinked chapter returned to index") {
            alice.references.index?.definitions("thm:lagrange").count == 1
        }
        output("PASS  Shared rename, last good PDF during error and live recovery")
        bob.sharing(["op": "pause"])
        try await wait("pause") { bob.paused }
        writer.replace(
            (writer.string as NSString).range(of: "congruence classes"), with: "congruence classes of integers")
        guestEditor.replace((guestEditor.string as NSString).range(of: "same coset"), with: "same left coset")
        try await wait("separate disk writes") {
            alice.unsent == 0 && bob.unsent == 0 && alice.synced && writer.string != guestEditor.string
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        try require(
            !writer.string.contains("same left coset")
                && !guestEditor.string.contains("congruence classes of integers"),
            "Unexpected sync while paused")
        bob.sharing(["op": "resume"])
        try await wait("offline concurrent merge") {
            writer.string.contains("congruence classes of integers") && writer.string.contains("same left coset")
                && writer.string == guestEditor.string && bob.synced
        }
        try await wait("disk convergence") {
            let a = try? String(contentsOf: alice.root.appendingPathComponent("main.tex"), encoding: .utf8)
            let b = try? String(contentsOf: bob.root.appendingPathComponent("main.tex"), encoding: .utf8)
            return a == writer.string && b == a
        }
        output("PASS  Independent offline native edits, live reconciliation and file convergence")
        try bob.makeFile("sections/scratch.tex", text: "A new section.")
        try await wait("new file") { alice.byPath("sections/scratch.tex") != nil }
        try bob.remove(bob.activeID)
        try await wait("delete") { alice.byPath("sections/scratch.tex") == nil }
        try await wait("settled PDF") { (2...3).contains(alice.pageCount) && alice.result?.pdf != nil && !alice.building }
        logPosition(alice, "Final")
        output("PASS  New source, deletion, and project navigation")
        try alice.makeFile("notes/testing.txt", text: "A few words 🌿")
        let scratch = alice.activeID
        try await wait("new note") { bob.file(scratch) != nil }
        writer.replace((writer.string as NSString).range(of: "few"), with: "small")
        try await wait("note edit") { bob.sources[scratch] == "A small words 🌿" }
        writer.setSelectedRange((writer.string as NSString).range(of: "words"))
        alice.select(alice.masterID)
        bob.select(scratch)
        guestEditor.replace(NSRange(location: 0, length: 0), with: "Prefix. ")
        try await wait("hidden note edit") { alice.sources[scratch] == "Prefix. A small words 🌿" }
        alice.select(scratch)
        try require(
            (writer.string as NSString).substring(with: writer.selectedRange()) == "words",
            "Lost an inactive tab selection")
        try require(writer.history.canUndo, "Tab switch cleared the writer's undo history")
        writer.history.undo()
        try await wait("undo across tabs") {
            guestEditor.string == "Prefix. A few words 🌿" && writer.string == guestEditor.string
        }
        output("PASS  Per-tab undo and stable selection through an intervening coauthor edit")
        guard let stack = alice.preview?.superview as? PaperStack else {
            throw CosetError("Missing live preview stack")
        }
        try require(stack.readySwaps > 0 && stack.fallbackSwaps == 0, "Live PDF swaps bypassed rendering")
        output("PASS  \(stack.readySwaps) real PDF replacements after visible tiles finished rendering")
        try await checkHistory(alice, bob, writer, guestEditor)
        alice.select(scratch)
        bob.select(scratch)
        try await checkVim(alice, bob, writer, guestEditor)
        try alice.remove(scratch)
        try await wait("delete note") { bob.file(scratch) == nil }
        try await checkReferences(alice, bob, writer, guestEditor)
        try await checkSuggestions(alice, bob, writer, guestEditor)
        try await checkLiveBranches(alice, bob, writer, guestEditor)
        alice.select(alice.masterID)
        writer.replace(NSRange(location: 0, length: 0), with: "% saved before quitting\n")
        await withCheckedContinuation { continuation in
            alice.close { continuation.resume() }
        }
        let disk = try String(contentsOf: alice.root.appendingPathComponent("main.tex"), encoding: .utf8)
        try require(disk == writer.string, "Closing immediately lost the final edit")
        try require(
            !FileManager.default.fileExists(atPath: alice.typesetter.folder.path),
            "Build cache remained after close")
        output("PASS  Closing immediately flushes the last keystroke and removes temporary build files")
        try await checkUpgrade(alice, bob, disk)
    }
}

extension QA {
    @MainActor static func checkVim(_ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView)
        async throws
    {
        let settings = VimSettings.shared
        for file in settings.files { settings.remove(file) }
        settings.activate(false)
        let fixture = CosetApp.shared.home.appendingPathComponent("My writing.vim")
        try """
        set relativenumber number shiftwidth=4 ignorecase smartcase
        let mapleader = " "
        inoremap jk <Esc>
        nnoremap <leader>j 2j
        nnoremap Q :w<CR>
        call SurroundRegister('g', 'xx', "\\\\emph{\\r}")
        call SurroundRegister('g', 'zz', "\\\\begin{\\1Environment \\1}\\r\\\\end{\\1\\1}")
        """
        .write(to: fixture, atomically: true, encoding: .utf8)
        defer {
            settings.activate(false)
            for file in settings.files { settings.remove(file) }
        }
        let menu = NSMenuItem()
        menu.representedObject = "vim"
        func send(_ token: String) {
            let code =
                ["<Esc>": 53, "<CR>": 36, "<BS>": 51, "<Tab>": 48, "<Left>": 123, "<Right>": 124][token] ?? 0
            let flags: NSEvent.ModifierFlags = token.hasPrefix("<C-") ? .control : []
            let ch = flags.contains(.control) ? String(token.dropFirst(3).first!) : token
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: writer.window?.windowNumber ?? 0, context: nil, characters: ch,
                charactersIgnoringModifiers: ch, isARepeat: false, keyCode: UInt16(code))!
            writer.keyDown(with: event)
        }
        func press(_ input: String) {
            for key in VimConfig.tokens(input, leader: " ")! { send(key) }
        }
        func sel() -> String { (writer.string as NSString).substring(with: writer.selectedRange()) }
        func check(_ actual: String, _ expected: String, _ step: String) throws {
            try require(
                actual == expected,
                "Vim \(step) got \(String(reflecting:actual)) expected \(String(reflecting:expected))")
        }
        func content(_ value: String) {
            writer.replace(
                NSRange(location: 0, length: writer.string.utf16.count), with: value,
                select: NSRange(location: 0, length: 0))
        }
        content("alpha beta gamma\nβγ 🌿\n\\emph{third line}\n")
        try await wait("Vim scratch sync") { guest.string == writer.string && alice.unsent == 0 }
        settings.add([fixture])
        CosetApp.shared.menuAction(menu)
        try require(
            settings.enabled && writer.vim.enabled && guest.vim.enabled, "Vim activation did not reach both windows"
        )
        try require(settings.issues.isEmpty && writer.vim.options.relativeNumber, "Local vimrc not applied")
        try require(
            writer.window?.makeFirstResponder(writer) == true, "The test editor cannot receive keyboard input")
        try await checkReplacementPDF(alice, bob, writer, guest, press)
        press("wviw")
        try check(sel(), "beta", "visual inner word")
        try await wait("Vim highlighted word") { guest.remoteSelections.first?.1 == writer.selectedRange() }
        press("<Esc>0wciw")
        try require(writer.vim.mode == .insert, "ciw did not switch mode")
        press("new")
        try require(
            writer.string.hasPrefix("alpha new gamma"),
            "First insertion did not reach TextKit (focus \(writer.window?.firstResponder === writer), key \(writer.window?.isKeyWindow==true), editable \(writer.isEditable), marked \(writer.hasMarkedText()), mode \(writer.vim.mode.rawValue), input \(alice.vimStatus.input), length \(writer.string.utf16.count))"
        )
        try await Task.sleep(nanoseconds: 90_000_000)
        press("erjk")
        try require(writer.vim.mode == .normal, "jk mapping did not finish insertion")
        try check(writer.string, "alpha newer gamma\nβγ 🌿\n\\emph{third line}\n", "ciw")
        try await wait("Vim change") { guest.string == writer.string && alice.unsent == 0 }
        guest.replace(NSRange(location: 0, length: 0), with: "Prefix. ")
        try await wait("Coauthor intervened") { writer.string.hasPrefix("Prefix. ") }
        press("u")
        try check(
            writer.string, "Prefix. alpha beta gamma\nβγ 🌿\n\\emph{third line}\n",
            "grouped undo after coauthor edit")
        press("<C-r>")
        try check(writer.string, "Prefix. alpha newer gamma\nβγ 🌿\n\\emph{third line}\n", "redo")
        press("gg0<Space>j")
        try require(
            writer.selectedRange().location == (writer.string as NSString).range(of: "\\emph").location,
            "Custom config motion")
        press("f{lci{last<Esc>")
        try require(writer.string.contains("\\emph{last}"), "Change inside TeX braces")
        press("gg/NEWER<CR>")
        try require(writer.selectedRange().location == 0, "smartcase search")
        press("gg/newer<CR>")
        try require(
            writer.selectedRange().location == (writer.string as NSString).range(of: "newer").location, "Search")
        press("Q")
        try await wait("Vim :w") { !alice.dirty && guest.string == writer.string }
        output("PASS  Vim selection, ciw, Insert mapping, per-writer grouped undo and redo with a live coauthor")

        content("one two three\nfour\nfive\n")
        press("2wciwX<Esc>0.")
        try check(writer.string, "X two X\nfour\nfive\n", "dot repeat")
        press("gg0yyGp")
        try check(writer.string, "X two X\nfour\nfive\nX two X\n", "linewise paste")
        press("gg2dd")
        try check(writer.string, "five\nX two X\n", "counted delete")
        press("VjgU")
        try check(writer.string, "FIVE\nX TWO X\n", "visual line uppercase")
        press("gg0dw")
        try check(writer.string, "\nX TWO X\n", "delete word at boundary")
        content("alpha beta gamma")
        press("2dW")
        try check(writer.string, "gamma", "multiple WORDs")
        press("Iabc<Esc>A!<Esc>")
        try check(writer.string, "abcgamma!", "I and A")
        press("oNew<Esc>Oold<Esc>")
        try check(writer.string, "abcgamma!\nold\nNew", "open lines")
        press("ggVj>")
        try check(writer.string, "    abcgamma!\n    old\nNew", "visual indentation")
        press("gggcc")
        try require(writer.string.hasPrefix("    % abcgamma!"), "LaTeX comment")
        press("gggcc")
        try require(writer.string.hasPrefix("    abcgamma!"), "LaTeX uncomment")
        content("👨‍👨‍👧‍👧 β e\u{301}nd")
        press("x")
        try check(writer.string, " β e\u{301}nd", "one composed character")
        press("wve")
        try require(!sel().isEmpty && sel().hasPrefix("β"), "Visual Greek word")
        press("<Esc>gg0ij")
        try await Task.sleep(nanoseconds: 830_000_000)
        try require(writer.string.hasPrefix("j "), "Incomplete insert mapping lost first letter")
        press("<Esc>")
        settings.set(settings.files[0], enabled: false)
        try require(
            !writer.vim.options.relativeNumber && writer.vim.options.shiftWidth == 2,
            "File disable did not restore built-in settings")
        press("gg0ijk<Esc>")
        try require(writer.string.hasPrefix("jkj "), "Disabled mapping still intercepted typing")
        settings.set(settings.files[0], enabled: true)
        content("one\ntwo\nthree\nfour")
        press("qaAq!jk")
        try require(alice.vimStatus.input.contains("recording @a"), "No macro recording indicator")
        press("j0q")
        try check(writer.string, "oneq!\ntwo\nthree\nfour", "macro recording")
        try require(!alice.vimStatus.input.contains("recording"), "Macro recording didn't stop")
        press("2@a")
        try check(writer.string, "oneq!\ntwoq!\nthreeq!\nfour", "counted macro with mapped escape")
        press("u")
        try check(writer.string, "oneq!\ntwo\nthree\nfour", "macro undo group")
        press("ggj0@@")
        try check(writer.string, "oneq!\ntwoq!\nthree\nfour", "repeat macro")
        press("G0@a")
        try check(writer.string, "oneq!\ntwoq!\nthree\nfourq!", "macro stops at end")
        content("a\nb\nc")
        press("qbIβ<Esc>qqBA!<Esc>jq")
        press("0@b")
        try check(writer.string, "βa!\nβb!\nc", "append to macro")
        press("qc@bqgg0@c")
        try check(writer.string, "ββa!!\nβb!\nβc!", "nested macro")
        content("x\ny")
        press("qd@dq@d")
        try check(writer.string, "x\ny", "recursive macro guard")
        press("qeA.<Esc>jqgg09@e")
        try check(writer.string, "x..\ny.", "stop after failed motion")
        try await wait("Macro edits arrive in the remote editor") { guest.string == writer.string }
        try require(bob.vimStatus.input.isEmpty, "A macro leaked to the other writer")
        output("PASS  Vim macros, mapping, literal q, append, counts, repeat, nested playback, guard and undo")
        output(
            "PASS  Vim counts, paste, text objects, search, Unicode, dot repeat, indentation, comments and mapping timeouts"
        )
        if let window = alice.window {
            try await Task.sleep(nanoseconds: 150_000_000)
            capture(window, "VimEditor")
        }
        try await checkVimNavigation(alice, bob, writer, guest, press, content)
        let panel = NSWindow(contentViewController: NSHostingController(rootView: VimConfigurationSheet()))
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        panel.orderBack(nil)
        try await Task.sleep(nanoseconds: 200_000_000)
        capture(panel, "VimConfig")
        panel.orderOut(nil)
        let id = writer.fileID
        press("Ai")
        alice.select(alice.masterID)
        try require(writer.vim.mode == .normal, "Vim insert leaked across files")
        alice.select(id)
        press("gg0i")
        CosetApp.shared.menuAction(menu)
        try require(!writer.vim.enabled && !guest.vim.enabled, "Disabled Vim stayed active")
        let before = writer.string
        press("h")
        try check(writer.string, "h" + before, "ordinary typing after disable")
        try await wait("Vim scratch on both Macs") {
            guest.string == writer.string && alice.unsent == 0 && !bob.dirty
        }
        try require(
            !alice.files.contains(where: { $0.path.hasSuffix(".vim") }),
            "Personal configuration entered the project")
        output("PASS  Vim file switches, personal config isolation and non-modal typing when disabled")
    }
}

extension QA {
    @MainActor static func checkReplacementPDF(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, _ press: (String) -> Void
    ) async throws {
        let previous = alice.activeID
        let previousGuest = bob.activeID
        alice.select(alice.masterID)
        bob.select(bob.masterID)
        let base = writer.string
        let old = "Yellow dots represent the cosets of a subgroup. We count each coset exactly once."
        let new = "Violet dots represent the cosets. Each dot stands for a whole set of group elements."
        let marker = (base as NSString).range(of: "\\chapter{\\topic}")
        try require(marker.location != NSNotFound, "Missing chapter")
        let at = NSMaxRange(marker)
        let original = (base as NSString)
            .replacingCharacters(
                in: NSRange(location: at, length: 0), with: "\n\n" + old + "\n\n")
        writer.replace(NSRange(location: at, length: 0), with: "\n\n" + old + "\n\n")
        func shows(_ p: Project, _ word: String) -> Bool {
            p.preview?.document?.page(at: 0)?.string?.contains(word) == true
        }
        try await wait("two PDFs before a Vim paragraph change", timeout: 15) {
            guest.string == original && shows(alice, "Yellow") && shows(bob, "Yellow")
        }
        var empty = Set<String>()
        func inspect(_ data: Data?, _ writer: String) {
            guard let data, let text = PDFDocument(data: data)?.page(at: 0)?.string else { return }
            if !text.contains("Yellow") && !text.contains("Violet") { empty.insert(writer) }
        }
        let viewA = alice.$lastPDF.sink { inspect($0, "local") }
        let viewB = bob.$lastPDF.sink { inspect($0, "coauthor") }
        writer.setSelectedRange(NSRange(location: at + 2, length: 0))
        let liveEdits = (alice.preview?.superview as? PaperStack)?.surface.presentations
        press("Vc")
        try require(writer.vim.mode == .insert && !writer.string.contains(old), "Vim did not change a line")
        try await wait("coauthor receives the change immediately") { guest.string == writer.string }
        // Wait longer than both preview debounce intervals, then paste and :w.
        try await Task.sleep(nanoseconds: 1_450_000_000)
        try require(
            liveEdits == (alice.preview?.superview as? PaperStack)?.surface.presentations,
            "The live worker exposed a half-finished Vim replacement")
        output(
            "INFO  Vim Vc before paste, visible paragraph on writer \(shows(alice,"Yellow")), peer \(shows(bob,"Yellow"))"
        )
        let paste = NSPasteboard.withUniqueName()
        defer { paste.releaseGlobally() }
        paste.setString(new, forType: .string)
        try require(writer.readSelection(from: paste, type: .string), "Could not paste the replacement")
        press("<Esc>:w<CR>")
        let final = original.replacingOccurrences(of: old, with: new)
        try await wait("two PDFs after replacing a paragraph", timeout: 15) {
            writer.string == final && guest.string == final && shows(alice, "Violet") && shows(bob, "Violet")
        }
        try require(empty.isEmpty, "PDF briefly lost the paragraph on \(empty.sorted().joined(separator:", "))")
        press("u")
        try await wait("Vim replacement undo") {
            writer.string == original && guest.string == original && shows(alice, "Yellow") && shows(bob, "Yellow")
        }
        // A whole-file save from an outside tool should also update in one step.
        let url = alice.root.appendingPathComponent("main.tex")
        try await wait("disk settled before external paragraph save") {
            (try? String(contentsOf: url, encoding: .utf8)) == original && alice.synced
        }
        try final.write(to: url, atomically: true, encoding: .utf8)
        try await approveOutside(alice)
        try await wait("outside replacement in both PDFs", timeout: 25) {
            writer.string == final && guest.string == final && shows(alice, "Violet") && shows(bob, "Violet")
        }
        viewA.cancel()
        viewB.cancel()
        try require(empty.isEmpty, "Paragraph missing during undo or external save")
        writer.setSelectedRange(NSRange(location: at + 2, length: 0))
        press("Vc<Esc>")
        try await wait("change ending with Escape and no paste") {
            !writer.string.contains(new) && writer.string == guest.string
                && shows(alice, "Cosets") && shows(bob, "Cosets") && !shows(alice, "Violet")
                && !shows(bob, "Violet")
        }
        press("u")
        try await wait("undo intentional deletion") { writer.string == final && guest.string == final }
        writer.replace(NSRange(location: at, length: new.utf16.count + 4), with: "")
        try await wait("restore original test paper") { writer.string == base && guest.string == base }
        alice.select(previous)
        bob.select(previousGuest)
        output("PASS  Vim change, delayed paste, :w, undo, external replacement and actual deletion in both PDFs")
    }

    @MainActor static func checkIncrementalColor() throws {
        let project = Project(root: CosetApp.shared.home.appendingPathComponent("Source timing checks"))
        let a = SourceView.make(project)
        let b = SourceView.make(project)
        let view = a.documentView as! SourceView
        let fresh = b.documentView as! SourceView
        let top = "\\section{Maps}\n% a comment\nBefore $x$.\n"
        let bottom = "\n\\begin{proof}\nBy \\ref{lemma}.\n\\end{proof}\n"
        for (i, middle) in ["Text", "Text $a+b$.", "Text\n$a+b$.", "% Text\n$a+b$.", "α🎼\r\n$z$", "", "\n"]
            .enumerated()
        {
            let source = top + middle + bottom
            view.display(id: "test", text: source, selection: nil)
            fresh.display(id: "test-\(i)", text: source, selection: nil)
            try require(view.starts == fresh.starts, "Line offsets diverged on edit \(i)")
            for n in 0..<source.utf16.count {
                func color(_ v: SourceView) -> NSColor? {
                    v.layoutManager?.temporaryAttribute(.foregroundColor, atCharacterIndex: n, effectiveRange: nil)
                        as? NSColor
                }
                try require(color(view) == color(fresh), "Syntax color diverged on edit \(i) at \(n)")
            }
        }
        output("PASS  Incremental syntax, comments, Unicode and line starts agree with a fresh layout")
    }

    @MainActor static func checkPaperStack() async throws {
        var timing = BuildTiming()
        try require(timing.delay(remote: true, now: 0) == 0.62, "Remote build started too quickly")
        try require(timing.delay(remote: true, now: 1.9)! < 0.11, "Remote build starved")
        try require(timing.delay(remote: false, now: 1.92) == 0, "Local edit delayed behind a coauthor")
        try require(timing.delay(remote: true, now: 1.95) == nil, "Incoming edit canceled local timer")
        timing = BuildTiming()
        try require(timing.delay(remote: false, now: 1) == 0.095, "Local preview latency changed")
        timing = BuildTiming()
        try require(
            timing.delay(remote: false, removingPassage: true, now: 1) == 0.62, "No grace for delete and paste")
        try require(timing.delay(remote: false, now: 1.2) == 0.095, "Paste did not release the deferred deletion")
        timing = BuildTiming()
        try require(timing.delay(remote: false, warm: true, now: 1)! < 0.01, "Warm worker was left idle")
        try require(timing.delay(remote: false, warm: true, busy: true, now: 1.2) == 0, "Busy build starved")
        timing = BuildTiming()
        try require(timing.delay(remote: true, warm: true, now: 1) == 0.62, "Warm cache split a remote edit")
        timing = BuildTiming()
        try require(
            timing.delay(remote: false, warm: true, page: true, now: 1) == 0.15, "No full build after a pause")
        try require(
            timing.delay(remote: false, warm: true, page: true, now: 2) == 0, "Full build starved behind pages")
        timing = BuildTiming()
        try require(
            timing.delay(remote: false, warm: true, page: true, resumeNow: true, now: 1) == 0.02,
            "A verified idle checkpoint should start the full document promptly")
        var coverage = PaperTiles()
        let id = ObjectIdentifier(NSApp!)
        let region = CGRect(x: 0, y: 0, width: 400, height: 400)
        coverage.add(id, CGRect(x: 0, y: 0, width: 200, height: 400))
        coverage.add(id, CGRect(x: 200, y: 200, width: 200, height: 200))
        try require(!coverage.covers(id, region), "Missing tile went unnoticed")
        coverage.add(id, CGRect(x: 200, y: 0, width: 200, height: 200))
        try require(coverage.covers(id, region), "Complete tiling was rejected")
        func paper(_ step: Int) -> Data {
            var box = CGRect(x: 0, y: 0, width: 560, height: 760)
            let data = NSMutableData()
            let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
            for page in 0..<4 {
                context.beginPDFPage(nil)
                for i in 1...31 {
                    context.fill(CGRect(x: 40, y: i * 23, width: 430 + (page + i + step) % 45, height: 7))
                }
                context.endPDFPage()
            }
            context.closePDF()
            return data as Data
        }
        let project = Project(root: CosetApp.shared.home.appendingPathComponent("Preview checks"))
        let view = PaperStack(project: project)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 505), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.contentView = view
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        let one = paper(1)
        let two = paper(2)
        let three = paper(3)
        let four = paper(4)
        view.update(one)
        let first = view.front
        try await wait("initial PDF layout") { first.document?.pageCount == 4 && !first.visiblePages.isEmpty }
        for flipped in [true, false] {
            let source = Viewport(CGRect(x: 12, y: 37, width: 430, height: 600), flipped: flipped)
            let paper = Viewport(CGRect(x: 19, y: 112, width: 330, height: 500), flipped: flipped)
            for height: CGFloat in [0.15, 0.50, 0.85] {
                let start = source.coordinate(height)
                let fraction = source.fraction(start)
                let target = paper.origin(851, at: fraction)
                let after = Viewport(CGRect(origin: target, size: paper.rect.size), flipped: flipped)
                try require(abs(after.fraction(851) - height) < 0.0001 && target.x == 19,
                    "Content fraction changed with unequal clip heights or flipped coordinates")
            }
        }
        let gap = CGRect(x: 0, y: 200, width: 450, height: 600)
        let other = CGRect(x: 0, y: 15, width: 390, height: 500)
        let throughGap = ScrollMapping.interpolate([(100, 90), (900, 310)], in: gap, other: other)
        let float = ScrollMapping.interpolate([(260, 490), (530, 260)], in: gap, other: other)
        try require(throughGap?.0 == 200 && throughGap?.1 == 0.5 && float?.0 == 260,
            "Lost correspondence across a comment or interpolated a reversed float")
        try require(ScrollMapping.interpolate([(110, 300)], in: gap, other: other) == nil,
            "An invisible passage moved the other pane")
        for factor in [1.0, 1.65, 0.75] {
            first.magnify(factor)
            for fraction: CGFloat in [0.15, 0.50, 0.85] {
                first.place(.init(page: 2, y: 410, fraction: fraction))
                let point = first.spot(at: fraction)
                try require(point?.page == 2 && abs((point?.y ?? 0) - 410) < 1.5, "PDF clip conversion")
            }
        }
        first.place(.init(page: 1, y: 2, fraction: 0.85))
        let clip = first.readingClip!
        // PDFKit clip coordinates can increase upwards or downwards.
        let towardTop: CGFloat = clip.isFlipped ? -900 : 900
        try require(abs(clip.bounds.minY - clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: towardTop)).minY) < 1,
            "Top edge did not clamp")
        first.place(.init(page: 4, y: 754, fraction: 0.15))
        try require(abs(clip.bounds.minY - clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: -towardTop)).minY) < 1,
            "Bottom edge did not clamp")
        first.fit()
        output("PASS  Independent 15, 50 and 85 percent geometry, scaling, horizontal position and both edges")
        first.magnify(1.7)
        first.align(
            to: .init(origin: CGPoint(x: 38, y: 630), size: first.bounds.size, scale: first.scaleFactor, fit: false)
        )
        view.update(two)
        try require(
            view.front === first && view.staging != nil && first.document != nil,
            "PDF cleared while waiting for tiles")
        first.align(
            to: .init(origin: CGPoint(x: 55, y: 765), size: first.bounds.size, scale: first.scaleFactor, fit: false)
        )
        let reading = first.reading
        try require(first.document?.page(at: 0) is PaperPage, "Detached PDF tiles lack a document guard")
        view.update(three)
        view.update(four)
        try await wait("coalesced PDF replacements", timeout: 7) {
            view.front.displayed == four && view.staging == nil
        }
        let final = view.front.reading
        try require(
            abs(reading.origin.x - final.origin.x) < 1 && abs(reading.origin.y - final.origin.y) < 1
                && abs(reading.scale - final.scale) < 0.001 && !final.fit,
            "Lost scroll or zoom during PDF replacement")
        try require(
            view.readySwaps == 2 && view.fallbackSwaps == 0,
            "Unready PDF swaps, drawn \(view.readySwaps) fallback \(view.fallbackSwaps)")
        view.update(four)
        try require(view.staging == nil, "Same PDF was reloaded")
        let prior = view.front
        let paperBeforeReset = prior.document
        view.update(two)
        let staging = view.staging
        view.update(nil)
        try require(view.front.document == nil && view.staging == nil, "Master reset retained stale pages")
        try require(
            prior !== view.front && prior.superview == nil && prior.document === paperBeforeReset
                && prior.project == nil && staging?.superview == nil && staging?.tileDrawn == nil
                && staging?.document != nil && project.preview === view.front,
            "A pending tile lost its document on reset")
        let empty = view.front
        view.update(nil)
        try require(empty === view.front, "Repeated empty previews allocated another PDF view")
        view.update(one)
        try require(
            view.front.document !== paperBeforeReset && view.front.displayed == one
                && prior.document === paperBeforeReset, "A delayed preview could draw over the new branch")
        let hidden = PaperStack(project: project)
        hidden.update(three)
        let offscreen = hidden.front
        hidden.update(four)
        try require(
            offscreen !== hidden.front && offscreen.displayed == three && hidden.front.displayed == four
                && offscreen.document?.pageCount == 4,
            "An offscreen replacement reused a preview that may have outstanding tiles")
        // Rapidly switch back through many masters. Neither a canceled open
        // nor the first result of the final master may reappear later.
        let rapid = PaperStack(project: project)
        for _ in 0..<20 {
            rapid.update(one)
            rapid.update(nil)
            rapid.update(nil)
            try require(rapid.front.document == nil && rapid.staging == nil, "A reset showed another draft")
        }
        rapid.update(two)
        rapid.update(four)
        try require(rapid.front.document == nil, "A burst of resets kept opening throwaway PDFs")
        try await wait("most recent paper after repeated resets", timeout: 3) {
            rapid.front.displayed == four && rapid.front.document?.pageCount == 4 && rapid.staging == nil
        }
        output("PASS  Rapid master resets open only the latest pending preview")
        output("PASS  Each displayed, staged and offscreen PDF keeps its own document across resets")
        output("PASS  PDF tile coverage, double buffering, zoom, mid-build scrolling and burst coalescing")
    }
}

extension QA {
    /// Model a 0.2 installation that has stopped between journaling a native
    /// edit and receiving its acknowledgement. The other writer stays online.
    @MainActor static func checkUpgrade(_ closed: Project, _ peer: Project, _ base: String) async throws {
        let id = closed.masterID
        let paper = closed.root.appendingPathComponent("main.tex")
        let peerPaper = peer.root.appendingPathComponent("main.tex")
        guard let state = closed.state, let writer = peer.editor else {
            throw CosetError("Missing upgrade fixture")
        }
        let journal = state.appendingPathComponent("Outbox")
        peer.select(id)
        try await wait("coauthor receives the final edit") { writer.string == base && peer.synced }
        func stopHelper() async throws {
            let proc = Process()
            proc.executableURL = ServiceClient.tool
            proc.arguments = ["stop", closed.root.path]
            proc.standardOutput = FileHandle.nullDevice
            try proc.run()
            try await wait("folder service stopped") { !proc.isRunning }
            try require(proc.terminationStatus == 0, "Could not stop the disposable test service")
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        try await stopHelper()
        let early = "% local change\n"
        let later = "% later proof by second writer\n"
        let outside = base.replacingOccurrences(of: "% saved before quitting", with: "% external save")
        try require(outside != base, "Expected a distinct external save")
        try outside.write(to: paper, atomically: true, encoding: .utf8)
        let insert = (base as NSString).range(of: "\\begin{document}").location
        try require(insert != NSNotFound, "Missing document")
        var saved = [(String, URL)]()
        var at = insert
        for part in ["% local ", "change\n"] {
            let change = try closed.replica.call(["op": "edit", "id": id, "start": at, "delete": 0, "text": part])
            let url = journal.appendingPathComponent(change.str("token") + ".pending")
            saved.append((change.str("data"), url))
            at += part.utf16.count
        }
        for (text, url) in saved.reversed() { try text.write(to: url, atomically: true, encoding: .utf8) }
        writer.replace(NSRange(location: base.utf16.count, length: 0), with: later)
        try await wait("other writer edits a later section") { peer.synced && writer.string == base + later }
        let expected =
            outside.replacingOccurrences(of: "\\begin{document}", with: early + "\\begin{document}") + later
        // Leave an earlier folder service running so the app has to retire it
        // gracefully before it can replay the Swift outbox. The fixture uses
        // only the loopback relay and its own temporary application support.
        var previousPID: Int?
        let helper = ProcessInfo.processInfo.environment["COSET_TEST_082_HELPER"]
        if let legacy = helper ?? ProcessInfo.processInfo.environment["COSET_TEST_OLD_HELPER"] {
            let proc = Process()
            let outputPipe = Pipe()
            proc.executableURL = URL(fileURLWithPath: legacy)
            proc.arguments = ["status", closed.root.path]
            proc.standardOutput = outputPipe
            try proc.run()
            try await wait("earlier agent is ready") { !proc.isRunning }
            let previous = try parseJSON(outputPipe.fileHandleForReading.readDataToEndOfFile())
            try require(proc.terminationStatus == 0 && previous.int("diskVersion") == (helper == nil ? 2 : 8), "Unexpected earlier service")
            previousPID = previous.int("pid")
        }
        for pass in 1...2 {
            let reopened = Project(root: closed.root, remote: closed.remote)
            reopened.live = false
            reopened.start()
            if pass == 1, previousPID == nil {
                try await wait("old outbox and coauthor restored before review", timeout: 18) {
                    reopened.unsent == 0 && reopened.sources[id]?.contains(later) == true
                        && reopened.sources[id]?.contains(early) == true && !reopened.externalChanges.isEmpty
                }
                reopened.showExternalReview()
                guard let comparison = reopened.externalReview else { throw CosetError("Missing upgrade review") }
                try await wait("compare external modification") { comparison.comparison != nil }
                let changes = comparison.comparison!.diff.changes
                comparison.chooseChanges(true)
                comparison.chosen = Set(changes.filter { $0.inserted.contains("% external save") }.map(\.id))
                try require(comparison.proposal?.result == expected, "The upgrade review lost the coauthor or journal")
                comparison.resolve(.apply)
            }
            try await wait("queued changes and concurrent disk edits after upgrade", timeout: 20) {
                guard reopened.synced, reopened.sources[id] == expected, peer.synced,
                    writer.string == expected,
                    saved.allSatisfy({ !FileManager.default.fileExists(atPath: $0.1.path) })
                else { return false }
                return (try? String(contentsOf: paper, encoding: .utf8)) == expected
                    && (try? String(contentsOf: peerPaper, encoding: .utf8)) == expected
            }
            try require(reopened.issue.isEmpty && reopened.syncError.isEmpty, "Unexpected issue during recovery")
            try require(reopened.status.int("diskVersion") >= ServiceClient.minimumDiskVersion, "The new agent did not take over")
            if pass == 1, let previousPID {
                try require(reopened.status.int("pid") != previousPID, "Still using the old folder service")
                output("PASS  New Mac editor replaced an earlier agent and replayed its queued edits")
            }
            await withCheckedContinuation { c in reopened.close { c.resume() } }
            if pass == 1 {
                try await stopHelper()
                // If a quit cut off the ACK, resending the journal is idempotent.
                for (text, url) in saved { try text.write(to: url, atomically: true, encoding: .utf8) }
            }
        }
        output(
            "PASS  Upgrade preserves a second writer, an external save and two pending edits across two launches")
    }
}

extension QA {
    @MainActor static func checkVimNavigation(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView,
        _ press: (String) -> Void, _ content: (String) -> Void
    ) async throws {
        let nested =
            "\\begin{proof}\n  Assume $x \\in H$.\n  \\begin{proof}inner\\end{proof}\n  % \\end{proof}\n\\end{proof}"
        content(nested)
        let proof = nested as NSString
        let outer = proof.range(of: "\\end{proof}", options: .backwards).location
        let inner = proof.range(of: "\\begin{proof}", options: .backwards).location
        let close = proof.range(of: "\\end{proof}").location
        VimSettings.shared.activate(false)
        writer.setSelectedRange(NSRange(location: 7, length: 0))
        try require(writer.highlightedPair?.close.location == outer, "Non-Vim matching command highlight")
        if let location = writer.position(inner + 3) {
            writer.scrollRangeToVisible(NSRange(location: inner + 3, length: 1))
            writer.updatePairHover(at: CGPoint(x: location.minX + 2, y: location.midY))
            try require(writer.highlightedPair?.close.location == close, "Pointer should highlight the inner proof")
            try require(writer.selectedRange().location == 7, "Hover moved the insertion point")
            writer.updatePairHover(at: nil)
            try require(writer.highlightedPair?.close.location == outer, "Pointer exit lost the caret match")
        } else {
            throw CosetError("No glyph for hover")
        }
        VimSettings.shared.activate(true)
        alice.highlightPairs = false
        try require(writer.highlightedPair == nil, "Disabled highlights still show the proof")
        press("%")
        try require(writer.selectedRange().location == outer, "Forward environment % without highlighting")
        press("%")
        try require(writer.selectedRange().location == 0, "Reverse environment % without highlighting")
        alice.highlightPairs = true
        if let w = alice.window { capture(w, "MatchedProof") }
        press("v%")
        try require(
            writer.selectedRange() == NSRange(location: 0, length: proof.length), "v% selected a partial command")
        press("<Esc>gg/inner<CR>vie")
        try require(proof.substring(with: writer.selectedRange()) == "inner", "Inner environment object")
        press("<Esc>ggd%")
        try require(writer.string.isEmpty, "d% left a partial command")
        press("u")
        try require(writer.string == nested, "Undo environment delete")
        output("PASS  Caret and pointer highlights, nested TeX jumps, visual selection and d%")

        let original = "A lemma.\n    Let Ω be a subgroup.\nProof.\n"
        content(original)
        try await wait("marks fixture attached") { writer.string == guest.string && alice.unsent == 0 }
        press("gg/Ω<CR>mamA")
        let scratch = writer.fileID
        let markAt = (original as NSString).range(of: "Ω").location
        try require(alice.vimMarks.get("a", in: alice)?.offset == markAt, "Named mark stored at wrong location")
        let loaded = VimMarks(defaults: alice.defaults, projectKey: alice.projectKey)
        try require(loaded.get("a", in: alice)?.offset == markAt, "Reopening did not restore a mark")
        try require(bob.vimMarks.get("a", in: bob) == nil, "Personal marks leaked to a coauthor")
        guest.replace(NSRange(location: 0, length: 0), with: "Prefix 🧩.\n")
        try await wait("marks move on peer insert") {
            writer.string == guest.string && writer.string.hasPrefix("Prefix")
        }
        let exact = (writer.string as NSString).range(of: "Ω").location
        press("G`a")
        try require(writer.selectedRange().location == exact, "Coauthor insertion broke exact mark")
        press("''")
        try require(
            writer.selectedRange().location == (writer.string as NSString).range(of: "Proof.").location,
            "Return mark")
        press("'a")
        try require(
            writer.selectedRange().location == (writer.string as NSString).range(of: "Let").location,
            "Line mark first nonblank")
        press("mbgg]`")
        try require(
            writer.selectedRange().location == (writer.string as NSString).range(of: "Let").location, "Next mark")
        press("]`")
        try require(writer.selectedRange().location == exact, "Next exact mark on same line")
        alice.select(alice.masterID)
        try require(alice.vimMarks.get("a", in: alice) == nil, "Lowercase mark crossed files")
        press("ggma`A")
        try require(
            writer.fileID == scratch && writer.selectedRange().location == exact,
            "Uppercase mark failed to reopen local file")
        press("``")
        try require(writer.fileID == alice.masterID, "Return mark across files")
        let example = writer.string as NSString
        let opening = example.range(of: #"\begin{proof}"#)
        let closing = example.range(of: #"\end{proof}"#)
        try require(opening.location != NSNotFound && closing.location != NSNotFound, "Missing proof in example")
        writer.setSelectedRange(NSRange(location: opening.location + 3, length: 0))
        press("zzmB")
        try require(writer.highlightedPair?.close == closing, "Matcher on the bundled example")
        if let a = writer.position(opening.location), let z = writer.position(closing.location) {
            let frame = CGRect(
                x: 0, y: a.minY - a.height * 0.8, width: writer.visibleRect.width,
                height: z.maxY - a.minY + a.height * 1.6)
            capture(writer, in: frame.integral.intersection(writer.visibleRect), "ExampleProof")
        }
        press("`A")
        press(":marks<CR>")
        try await wait("marks panel") { alice.window?.attachedSheet != nil }
        if let sheet = alice.window?.attachedSheet { capture(sheet, "VimMarks") }
        alice.sheet = nil
        try await wait("marks panel closes") { alice.window?.attachedSheet == nil }
        press(":delmarks a-b<CR>")
        try require(
            alice.vimMarks.get("a", in: alice) == nil && alice.vimMarks.get("b", in: alice) == nil
                && alice.vimMarks.get("A", in: alice) != nil, "Deleting a range changed other marks")
        press(":delmarks AB<CR>")
        output(
            "PASS  Local and cross-file marks, coauthor insertions, previous jump, persistence, mark list and deletion"
        )

        try await checkVimSurround(alice, bob, writer, guest, press, content)

        let lines = (1...240).map { "Line \($0) — a displayed line." }.joined(separator: "\n")
        writer.window?.orderFront(nil)
        content(lines)
        writer.restore(.zero)
        try await Task.sleep(nanoseconds: 150_000_000)
        let half = max(1, writer.vimVisibleRows / 2)
        press("<C-d>")
        try require(writer.selectedRange().location == writer.starts[half], "Ctrl-D should move half a page")
        let goal = writer.vimScroll.destination
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduce {
            try require(goal != nil && writer.visibleRect.minY < goal!, "Ctrl-D did not start an animation")
            writer.vim.selectionChanged(remote: true)
            try require(writer.vimScroll.destination == goal, "A remote revision interrupted scrolling")
            writer.vimScroll.retarget(to: writer.starts[half + 1])
            try require(
                (writer.vimScroll.destination ?? 0) > goal!, "Scrolling did not track an insertion above it")
            writer.vimScroll.retarget(to: writer.starts[half])
            // Observe the first position the renderer actually applied. A busy
            // main thread can resume this test several frames after that.
            if writer.window?.occlusionState.contains(.visible) == true {
                try await wait("Ctrl-D display callback", timeout: 1) {
                    writer.vimScroll.firstFrameY != nil || writer.vimScroll.destination == nil
                }
            } else {
                writer.vimScroll.sampleOccludedFrame()
                output("INFO  Occluded window. Exercised the Ctrl-D renderer with a deterministic frame.")
            }
            let first = writer.vimScroll.firstFrameY ?? 0
            try require(first > 0 && first < goal! / 2, "Ctrl-D skipped the first half of the scroll")
            output("PASS  Ctrl-D first frame \(Int(first)) of \(Int(goal!)) points")
        }
        press("<C-d>")
        press("<C-u>")
        try await wait("Ctrl-D / Ctrl-U smooth settling") { writer.vimScroll.destination == nil }
        try require(
            writer.selectedRange().location == writer.starts[half], "Reversed half-page scroll lost its target")
        try require(abs(writer.visibleRect.minY - (goal ?? writer.visibleRect.minY)) < 1.5, "Overshoot on reversal")
        press("<C-u>")
        try await wait("top of source") { writer.vimScroll.destination == nil }
        try require(
            writer.visibleRect.minY < 1 && writer.selectedRange().location == 0, "Ctrl-U did not return to top")
        press(":set nosmoothscroll<CR>3<C-d>")
        try require(
            writer.vimScroll.destination == nil && writer.selectedRange().location == writer.starts[3],
            "Counted instantaneous scrolling")
        press(":set smoothscroll<CR>G<C-d>gg")
        try require(
            writer.vimScroll.destination == nil && writer.selectedRange().location == 0, "Interrupted scrolling")
        try await wait("navigation fixture sync") { guest.string == lines && alice.unsent == 0 }
        output("PASS  Smooth half pages, direction reversal, count, cancellation and reduced motion preference")
    }
}

extension QA {
    @MainActor static func checkVimSurround(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView,
        _ press: (String) -> Void, _ content: (String) -> Void
    ) async throws {
        func check(_ input: String, _ expected: String) throws {
            press(input)
            try require(
                writer.string == expected,
                "Surround \(input) produced \(String(reflecting:writer.string)) instead of \(String(reflecting:expected))"
            )
        }
        content("alpha beta")
        try check("ysiw)", "(alpha) beta")
        try check("u", "alpha beta")
        try check("<C-r>", "(alpha) beta")
        try check("cs)[", "[ alpha ] beta")
        try check("ds[", "alpha beta")
        try check("ysw]", "[alpha] beta")
        try check("/beta<CR>.", "[alpha] [beta]")
        try check("cs]\"", "[alpha] \"beta\"")
        try check("ds\"", "[alpha] beta")
        try check("gglds]", "alpha beta")
        try check("ysiwxx", "\\emph{alpha} beta")
        try check("ldsxx", "alpha beta")
        try check("ysiwzzlemma<CR>", "\\begin{lemma}alpha\\end{lemma} beta")
        try check("dszzlemma<CR>", "alpha beta")
        try check("ysiwcfrac<BS><C-u>textit<CR>", "\\textit{alpha} beta")
        try check("csclproof<CR>", "\\begin{proof}alpha\\end{proof} beta")
        try check("cslllemma<CR>", "\\begin{lemma}alpha\\end{lemma} beta")
        try check("dsl", "alpha beta")
        try check("ysiwlproof<Esc>", "alpha beta")
        try check("ysiwfexp<CR>", "exp(alpha) beta")
        try check("dsf", "alpha beta")
        try check("viws$", "$alpha$ beta")
        try check("ds$", "alpha beta")
        try check("ysiw<lt>em class=\"word\">", "<em class=\"word\">alpha</em> beta")
        try check("csttstrong>", "<strong>alpha</strong> beta")
        try check("dst", "alpha beta")
        try check("cswb", "(alpha) beta")
        try check("cs)lproof<CR>", "\\begin{proof}alpha\\end{proof} beta")
        try check("/beta<CR>.", "\\begin{proof}alpha\\end{proof} beta")
        content("((alpha))")
        try check("llds2)", "(alpha)")
        content("  alpha\n  beta\n")
        try check("yssB", "  {alpha}\n  beta\n")
        let proofBlock = "  \\begin{proof}\n      alpha\n      beta\n  \\end{proof}\n"
        try check("u2ySSlproof<CR>", proofBlock)
        try check("dsl", "  alpha\n  beta\n")
        try check("u", proofBlock)
        try check("u", "  alpha\n  beta\n")
        try check("ggVjs]", "  [\n  alpha\n  beta\n  ]\n")
        try check("ugg^viwS}", "  {\n      alpha\n  }\n  beta\n")
        try check("u", "  alpha\n  beta\n")
        content("")
        try check("i<C-s>)x<Esc>", "(x)")
        try check("u", "")
        try check("i<C-g>s$Ω<Esc>", "$Ω$")
        try check("u", "")
        try check("i<C-g>Slproof<CR>Q<Esc>", "\\begin{proof}\n    Q\n\\end{proof}")
        try check("u", "")
        output("PASS  Surround operators, dot, custom templates, tags, TeX, linewise, Visual and Insert")
        let columns = "aα  X\nb🧩  Y\ncΩ  Z"
        content(columns)
        try await wait("block fixture attached") {
            writer.string == guest.string && alice.unsent == 0 && bob.unsent == 0
        }
        press("l<C-v>2j2l")
        try require(
            writer.vim.mode == .visualBlock && writer.selectedRanges.count == 3, "Native multi-line block selection"
        )
        try check("S]", "a[α]  X\nb[🧩]  Y\nc[Ω]  Z")
        try check("u", columns)
        try await wait("block undo") { writer.string == guest.string && alice.unsent == 0 }
        press("gg0l<C-v>2j2l")
        guest.replace(NSRange(location: 0, length: 0), with: "Prefix.\n")
        try await wait("block moves with remote insertion") {
            writer.string == "Prefix.\n" + columns && bob.unsent == 0
        }
        try check("s)", "Prefix.\na(α  )X\nb(🧩  )Y\nc(Ω  )Z")
        try check("u", "Prefix.\n" + columns)
        output("PASS  Block surround, trailing spaces, Unicode columns, grouped undo and remote line insertion")

        content("alpha beta")
        try await wait("surround fixture attached") {
            writer.string == guest.string && alice.unsent == 0 && bob.unsent == 0
        }
        press("ysiwlproof")
        guest.replace(NSRange(location: 2, length: 0), with: "β")
        try await wait("coauthor edit during prompt") { writer.string == "alβpha beta" && bob.unsent == 0 }
        try check("<CR>", "\\begin{proof}alβpha\\end{proof} beta")
        try await wait("wrapped after remote edit") { writer.string == guest.string && alice.unsent == 0 }
        let at = (guest.string as NSString).range(of: "β").location
        guest.replace(NSRange(location: at, length: 0), with: "Ω")
        try await wait("coauthor edit inside new wrapper") { writer.string.contains("Ωβ") && bob.unsent == 0 }
        try check("u", "alΩβpha beta")
        try await wait("undo keeps collaborator's text") { guest.string == writer.string && alice.unsent == 0 }
        try check("<C-r>", "\\begin{proof}alΩβpha\\end{proof} beta")
        try await wait("redo wrapper") { guest.string == writer.string && alice.unsent == 0 }
        press("ggcslllemma")
        guest.replace(NSRange(location: 7, length: 5), with: "theorem")
        try await wait("coauthor changed delimiter") {
            writer.string == guest.string && writer.string.contains("theorem")
        }
        try check("<CR>", "\\begin{theorem}alΩβpha\\end{proof} beta")
        content("alpha")
        try check("ysiw)cs)]", "[alpha]")
        try await wait("two local wraps") { writer.string == guest.string && alice.unsent == 0 }
        guest.replace(NSRange(location: 3, length: 0), with: "β")
        try await wait("coauthor edit after replacement") { writer.string == "[alβpha]" && bob.unsent == 0 }
        try check("u", "(alβpha)")
        try check("u", "alβpha")
        try check("<C-r><C-r>", "[alβpha]")
        try check("xu", "[alβpha]")
        try check("u", "(alβpha)")
        try check("yss)", "((alβpha))")
        try await wait("identical adjacent delimiters") { writer.string == guest.string && alice.unsent == 0 }
        press("ggcs)lproof")
        guest.replace(NSRange(location: 0, length: 1), with: "")
        try await wait("deleted outer opener") { writer.string == "(alβpha))" && bob.unsent == 0 }
        try check("<CR>", "(alβpha))")
        try check("u", "(alβpha))")
        try require(
            writer.string == guest.string && alice.unsent == 0,
            "Undo mistook a neighboring matching delimiter for a deleted one")

        output("PASS  Undo, redo and surround prompts preserve concurrent edits and detect changed delimiters")
    }
}

extension QA {
    @MainActor static func checkHistory(_ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView)
        async throws
    {
        guard let window = alice.window else { throw CosetError("Expected File History host") }
        let name = "sections/quotients.tex"
        let initial = """
            \\section{Quotient groups}
            Let $G$ be a group and let $H$ be a normal subgroup.

            \\begin{lemma}
            The map $g \\mapsto gH$ is a surjective homomorphism.
            \\end{lemma}

            """ + "\n"
        let proof = """
            \\begin{proof}
            For $a,b\\in G$, the product in $G/H$ satisfies
            $(aH)(bH)=(ab)H$. Thus the map is a homomorphism.
            Every coset has a representative in $G$, so it is onto.
            \\end{proof}
            """ + "\n"
        let outside = initial.replacingOccurrences(of: "a group", with: "a finite group")
        let path = alice.root.appendingPathComponent(name)
        try alice.makeFile(name, text: initial)
        let id = alice.activeID
        try await wait("new file before old-buffer test") {
            bob.sources[id] == initial && (try? String(contentsOf: path, encoding: .utf8)) == initial
        }
        bob.select(id)
        guest.replace(NSRange(location: initial.utf16.count, length: 0), with: proof)
        try await wait("proof projected before outside save") {
            (try? String(contentsOf: path, encoding: .utf8)) == initial + proof && writer.string == initial + proof
        }
        try outside.write(to: path, atomically: true, encoding: .utf8)
        try await wait("held external save") {
            alice.reviews.count == 1 && (try? String(contentsOf: path, encoding: .utf8)) == outside
        }
        try require(!alice.synced && alice.saveLabel == "External changes", "Missing review status")
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(nanoseconds: 300_000_000)
        if let view = window.contentView {
            var area = view.bounds
            area.size.height = 140
            if !view.isFlipped { area.origin.y = view.bounds.maxY - area.height }
            capture(view, in: area, "ReviewNotice")
        }
        let switcher = BranchButton()
        switcher.configure(alice)
        switcher.rebuild()
        guard let menu = switcher.menu, let reviewItem = menu.item(withTitle: "Review External Changes…") else {
            throw CosetError("A blocked branch menu must lead to the relevant review")
        }
        try require(reviewItem.isEnabled && menu.item(withTitle: "New Branch…")?.isEnabled == false,
                    "The branch menu allowed switching with a pending outside save")
        menu.performActionForItem(at: menu.index(of: reviewItem))
        guard let browser = alice.externalReview else { throw CosetError("Missing external review") }
        try await wait("review diff") {
            window.attachedSheet != nil && browser.comparison?.diff.changes.count == 2
        }
        let changes = browser.comparison!.diff.changes
        try require(changes[0].edit.text == "finite " && changes[1].inserted.isEmpty, "Unexpected history hunks")
        browser.chooseChanges(true)
        browser.chosen.insert(changes[0].id)
        try require(!browser.changedOnDisk && browser.proposal?.result == outside + proof, "Unexpected review result")
        try await Task.sleep(nanoseconds: 400_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "ReviewSave") }
        browser.display = .result
        func hasResult(_ view: NSView) -> Bool {
            if let text = view as? NSTextView, !text.isEditable, text.string == outside + proof { return true }
            return view.subviews.contains(where: hasResult)
        }
        try await wait("read-only preview of the selected changes") {
            guard let view = window.attachedSheet?.contentView else { return false }
            return hasResult(view)
        }
        try require(
            writer.string == initial + proof && guest.string == initial + proof,
            "Preview committed a change")
        if let sheet = window.attachedSheet { capture(sheet, "ReviewResult") }
        let later = "% Revision by the second writer.\n"
        guest.replace(NSRange(location: 0, length: 0), with: later)
        try await wait("coauthor edit during the fixed comparison") {
            browser.changedLive && writer.string == later + initial + proof
        }
        try require(browser.proposal?.result == outside + proof && !browser.changedOnDisk,
                    "Live edits silently changed the comparison")
        let expected = later + outside + proof
        browser.resolve(.apply)
        try await wait("selective restore") {
            alice.reviews.isEmpty && writer.string == expected && guest.string == expected && alice.synced
                && window.attachedSheet == nil
        }
        // Simulate a deletion that already reached both Macs. A single
        // earlier revision should recover the proof as a new shared edit.
        let missingProof = later + outside
        writer.replace(NSRange(location: missingProof.utf16.count, length: proof.utf16.count), with: "")
        try await wait("accidental deletion synced") { guest.string == missingProof && alice.synced }
        alice.showHistory(id)
        guard let timeline = alice.historyBrowser else { throw CosetError("Missing history view") }
        try await wait("newest change in context") {
            window.attachedSheet != nil && timeline.comparison?.selected == missingProof
                && timeline.comparison?.baseline == expected && !timeline.changed
        }
        guard let pair = timeline.comparison, let prior = pair.previous else {
            throw CosetError("Expected the preceding revision.")
        }
        try require(
            pair.readOnly && pair.diff.changes.count == 1 && pair.diff.changes[0].removed == proof,
            "The default comparison should isolate the accidental deletion.")
        let seq = alice.status.int("seq")
        timeline.chosen = [0]
        timeline.apply()
        try require(
            !timeline.canApply && timeline.proposal == nil && !timeline.applying,
            "A read-only comparison allowed a restore")
        timeline.select(prior)
        try await wait("neighboring revision in history") {
            timeline.comparison?.selected == expected && timeline.comparison?.readOnly == true && !timeline.loading
        }
        timeline.compare(with: .current)
        try await wait("selected version against current file") {
            timeline.comparison?.selected == expected && timeline.comparison?.baseline == missingProof
                && !timeline.changed && timeline.comparison?.readOnly == false
        }
        timeline.savePrivateCopy()
        try await wait("private export") { timeline.saved != nil }
        guard let copy = timeline.saved, let state = alice.state else { throw CosetError("No private copy") }
        let contents = try String(contentsOf: copy, encoding: .utf8)
        let attrs = try FileManager.default.attributesOfItem(atPath: copy.path)
        try require(
            contents == expected
                && copy.deletingLastPathComponent().path == state.appendingPathComponent("Recovered").path
                && (attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600, "Insecure or incorrect copy")
        try require(
            alice.status.int("seq") == seq && guest.string == missingProof,
            "Saving a private copy changed the project")
        try require(
            timeline.comparison?.diff.changes.count == 1
                && timeline.comparison?.diff.changes.first?.edit.text == proof, "Expected only the missing proof")
        timeline.chosen = [0]
        try await Task.sleep(nanoseconds: 300_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "FileHistory") }
        timeline.apply()
        try await wait("restore from ordinary history") {
            window.attachedSheet == nil && writer.string == expected && guest.string == expected && bob.synced
        }
        try initial.write(to: path, atomically: true, encoding: .utf8)
        try await wait("second held save") { alice.externalChanges.count == 1 }
        alice.showExternalReview()
        guard let second = alice.externalReview else { throw CosetError("Missing second comparison") }
        try await wait("load second comparison") { second.comparison != nil }
        let newest = initial + "Local draft.\n"
        try newest.write(to: path, atomically: true, encoding: .utf8)
        try await wait("new outside save invalidates the displayed comparison") { second.changedOnDisk }
        second.resolve(.apply)
        try require(!second.resolving && alice.externalChanges.count == 1, "Applied a superseded outside save")
        second.resolve(.keep)
        try require(!second.resolving && alice.externalChanges.count == 1, "Stale disk approval")
        second.refresh()
        try await wait("see newest draft") { second.comparison?.outside == newest }
        second.resolve(.keep)
        try await wait("keep live") { alice.reviews.isEmpty && window.attachedSheet == nil }
        let recovery = try FileHistory.recoveryFolder(state)
        let draft = recovery.appendingPathComponent("\(Data(newest.utf8).cosetHash.prefix(12))-quotients.tex")
        let preserved = try String(contentsOf: draft, encoding: .utf8)
        try require(writer.string == expected && guest.string == expected && preserved == newest,
                    "Ignore Changes lost either the private copy or the shared paper")

        let isolated = state.appendingPathComponent("private-copy-test")
        let directory = isolated.appendingPathComponent("Recovered")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        _ = try FileHistory.writeCopy("Personal copy.", path: "paper.tex", home: isolated)
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)
        try require((permissions[.posixPermissions] as? NSNumber)?.intValue == 0o700, "Public recovery folder")
        try FileManager.default.moveItem(at: directory, to: isolated.appendingPathComponent("old"))
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: alice.root)
        let leaked = try? FileHistory.writeCopy("Private", path: "private.tex", home: isolated)
        try require(leaked == nil, "Followed a recovery symlink into the shared folder")
        try await checkTimeline(alice, bob, writer, guest, path: path, original: expected)
        try await checkWholeOutsideSave(alice, bob, writer, guest, id: id, path: path)
        try await checkFileSteps(alice, bob, writer, guest)
        try alice.remove(id)
        try await wait("end of history test") { bob.file(id) == nil }
        output("PASS  History, held save, live comparison, private copy and selective restore in two Mac windows")
        output("PASS  Changed external copy refused, latest kept privately and recovery directory checked")
    }

    @MainActor private static func checkWholeOutsideSave(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, id: String, path: URL
    ) async throws {
        alice.select(id)
        bob.select(id)
        try await wait("same chapter for the whole-save review") {
            alice.synced && bob.synced && alice.sheet == nil && alice.window?.attachedSheet == nil
                && writer.string == guest.string && writer.string.contains(#"\begin{proof}"#)
                && (try? String(contentsOf: path, encoding: .utf8)) == writer.string
        }
        let current = writer.string
        let first = "% Opening\n", last = "% Closing\n"
        let outside = first + current + last
        func compare(_ text: String) async throws -> ExternalReview {
            try text.write(to: path, atomically: true, encoding: .utf8)
            try await wait("another outside save") { alice.externalChanges.count == 1 }
            alice.showExternalReview()
            try await wait("two reviewed changes") {
                alice.externalReview?.comparison?.outside == text && alice.externalReview?.comparison?.save.count == 2
            }
            guard let review = alice.externalReview else { throw CosetError("Missing review") }
            return review
        }
        let whole = try await compare(outside)
        whole.chooseChanges(true)
        whole.chosen = [0]
        whole.chooseChanges(false)
        let note = "% By the second writer\n"
        let at = (current as NSString).range(of: #"\begin{proof}"#).location
        let insert = NSRange(location: at, length: 0)
        let revised = (current as NSString).replacingCharacters(in: insert, with: note)
        guest.replace(insert, with: note)
        try await wait("new text between the reviewed changes") { whole.changedLive && writer.string == revised }
        whole.resolve(.apply)
        let combined = first + revised + last
        try await wait("both outside edits and intervening live edit") {
            alice.externalChanges.isEmpty && writer.string == combined && guest.string == combined
                && alice.window?.attachedSheet == nil && alice.synced && bob.synced
                && (try? String(contentsOf: path, encoding: .utf8)) == combined
        }
        let overlap = try await compare("% New opening\n" + revised + "% New closing\n")
        let replacement = "% Different ending\n"
        guest.replace(NSRange(location: (first + revised).utf16.count, length: last.utf16.count), with: replacement)
        let kept = first + revised + replacement
        try await wait("live overlap during overview") { overlap.changedLive && writer.string == kept }
        overlap.resolve(.apply)
        try await wait("overlapping edits blocked together") { !overlap.resolving && !overlap.problem.isEmpty }
        try require(writer.string == kept && guest.string == kept && alice.externalChanges.count == 1,
                    "Part of a conflicting save was applied")
        overlap.resolve(.keep)
        try await wait("ignored outside edit leaves both writers intact") {
            alice.externalChanges.isEmpty && alice.window?.attachedSheet == nil && alice.synced && bob.synced
                && (try? String(contentsOf: path, encoding: .utf8)) == kept
        }
        output("PASS  Whole outside save after Back, later coauthor text preserved, overlap refused atomically")
    }
}

extension QA {
    @MainActor static func checkTimeline(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, path: URL, original: String
    ) async throws {
        guard let window = alice.window else { throw CosetError("Expected project history host") }
        let id = alice.activeID
        let chapter = "sections/quotients.tex"
        let name = "Seminar draft"
        // A legitimate outside edit which both writers receive, followed
        // by a new paragraph we must preserve when selectively undoing it.
        let edited = original.replacingOccurrences(of: "a surjective homomorphism", with: "a homomorphism")
        let later = "\nThe kernel of this map is precisely $H$.\n"
        try edited.write(to: path, atomically: true, encoding: .utf8)
        try await approveOutside(alice)
        try await wait("new external save") {
            writer.string == edited && guest.string == edited && alice.synced && bob.synced
        }
        guest.replace(NSRange(location: edited.utf16.count, length: 0), with: later)
        try await wait("new paragraph after an outside save") {
            writer.string == edited + later && guest.string == writer.string && alice.synced && bob.synced
        }
        window.makeKeyAndOrderFront(nil)
        alice.showProjectHistory()
        guard let history = alice.timeline else { throw CosetError("Project History missing") }
        try await wait("shared timeline") {
            window.attachedSheet != nil && !history.loading && !history.versions.isEmpty
        }
        guard let external = history.versions.first(where: { $0.kind == "external" && $0.paths.contains(chapter) }),
            let old = external.previous
        else {
            throw CosetError("Missing version immediately before an external save. \(history.problem)")
        }
        history.select(external)
        history.select(old)
        try await wait("view before a save") {
            history.comparison?.version == original && history.comparison?.reference == edited + later
                && !history.loading
        }
        try require(history.canWrite && history.canChoose && history.canRestoreFile, "Restore unavailable")
        history.name(name)
        try await wait("shared name on writer") {
            !history.loading && history.selected?.name == name && history.comparison?.version == original
        }
        guard let saved = history.selected else { throw CosetError("Missing named version") }
        history.compare(with: external)
        try await wait("past draft comparison") {
            history.comparison?.reference == edited && history.comparison?.version == original && !history.loading
        }
        try require(
            !history.canRestoreFile && !history.canChoose && history.comparison?.diff.changes.count == 1,
            "Historical comparison was writable or compared the wrong versions")
        history.export()
        try await wait("saved project outside workspace") { history.saved != nil }
        guard let folder = history.saved else { throw CosetError("No version folder") }
        let copy = try String(contentsOf: folder.appendingPathComponent(chapter), encoding: .utf8)
        try require(
            copy == original
                && FileManager.default.fileExists(atPath: folder.appendingPathComponent("main.tex").path)
                && !folder.path.hasPrefix(alice.root.path + "/") && guest.string == edited + later,
            "Folder copy should contain the exact earlier version in a separate folder")
        guard let figure = history.files.first(where: { $0.file.path == "figures/cosets.pdf" }) else {
            throw CosetError("Historical figure missing")
        }
        history.open(figure)
        try await wait("embedded PDF preview") {
            history.comparison?.image != nil && history.comparison?.referenceImage != nil && !history.loading
        }
        try require((history.comparison?.image?.width ?? 0) <= 1024, "Unbounded PDF preview")
        try await Task.sleep(nanoseconds: 260_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "ProjectFigure") }
        history.compare(with: nil)
        try await wait("restore from a named draft") {
            history.comparison?.diff.changes.count == 2 && !history.loading && !history.changed
        }
        history.chosen.insert(0)
        let final = "It follows that $G/H$ is the image of $G$.\n"
        guest.replace(NSRange(location: guest.string.utf16.count, length: 0), with: final)
        try await wait("coauthor edit during project comparison") {
            history.changed && writer.string == edited + later + final
        }
        try require(!history.canRestoreFile && history.proposal == nil, "Could restore a stale comparison")
        history.restore(whole: true)
        try require(!history.applying, "A stale full-file restore was submitted")
        history.load()
        try await wait("reloaded timeline") {
            !history.loading && history.versions.contains { $0.id == saved.id && $0.name == name }
        }
        history.select(saved)
        try await wait("latest project comparison") {
            history.comparison?.reference == edited + later + final && !history.loading && !history.changed
        }
        guard let chosen = history.comparison?.diff.changes.first(where: { $0.edit.text == "surjective " }) else {
            throw CosetError("Expected recoverable theorem statement")
        }
        try require(history.fileID == id && history.chosen.isEmpty, "Wrong file or stale check mark")
        history.chosen.insert(chosen.id)
        let wanted = original + later + final
        try require(history.proposal?.result == wanted, "Preview lost a later contribution")
        try await Task.sleep(nanoseconds: 350_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "ProjectHistory") }
        history.display = .result
        try await Task.sleep(nanoseconds: 300_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "ProjectResult") }
        history.restore(whole: false)
        try await wait("shared selective restore preserves later contributions") {
            writer.string == wanted && guest.string == wanted && alice.synced && bob.synced
                && window.attachedSheet == nil
        }
        bob.showProjectHistory()
        guard let peer = bob.timeline else { throw CosetError("Peer history missing") }
        peer.filter(named: true)
        try await wait("shared name on other Mac") {
            !peer.loading && peer.selected?.name == name && peer.comparison?.version == original
                && peer.comparison?.reference == wanted && peer.other == nil
        }
        try require(
            peer.selected?.heads == saved.heads && peer.versions.allSatisfy { $0.kind == "named" },
            "Mismatched shared name")
        bob.sheet = nil
        try await wait("close peer project history") { bob.window?.attachedSheet == nil }
        output("PASS  Project timeline, name on both Macs, older comparisons and private folder export")
        output("PASS  Stale restore blocked, selective undo of external edit keeps both later contributions")
        try await checkCheckout(alice, writer, guest, window)
    }

    @MainActor static func checkSuggestions(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView
    ) async throws {
        alice.select(alice.masterID)
        bob.select(bob.masterID)
        try await wait("review initial state") {
            alice.synced && bob.synced && writer.string == guest.string && !writer.string.isEmpty
        }
        let original = writer.string
        let title = "Cosets and partitions"
        let newTitle = "Cosets, partitions and index"
        let url = alice.root.appendingPathComponent("main.tex")
        let r = (original as NSString).range(of: title)
        try require(r.location != NSNotFound, "Missing title for suggestion")
        let proposed = original.replacingOccurrences(of: title, with: newTitle)
        let otherURL = bob.root.appendingPathComponent("main.tex")
        let name = alice.activeID
        func onDisk(_ value: String) -> Bool {
            (try? String(contentsOf: url, encoding: .utf8)) == value
                && (try? String(contentsOf: otherURL, encoding: .utf8)) == value
        }
        func shot(_ editor: SourceView, _ name: String) {
            guard let scroll = editor.enclosingScrollView, let view = editor.window?.contentView else { return }
            let area = scroll.convert(scroll.bounds, to: view)
            let h = view.bounds.height - 54 - 28
            capture(
                view, in: NSRect(x: area.minX, y: view.isFlipped ? 54 : 28, width: area.width, height: h).integral,
                name)
        }
        func pending(_ p: Project) throws -> Suggestion {
            guard let item = p.suggestions.first(where: \.pending) else {
                throw CosetError("Expected an open suggestion")
            }
            return item
        }
        func toggle(_ p: Project, _ on: Bool) {
            p.setSuggesting(on)
            p.window?.makeFirstResponder(p.editor)
        }
        alice.setReviewView(.suggestions)
        bob.setReviewView(.suggestions)
        toggle(alice, true)
        writer.setSelectedRange(r)
        writer.insertText("Cosets", replacementRange: r)
        try require(
            writer.isEditable && alice.suggestionPanel == nil && alice.suggesting
                && writer.string.contains("{Cosets}"), "No inline editing")
        try await wait("first tracked word visible live") {
            guest.string == writer.string && bob.openSuggestionsCount == 1
        }
        let first = try pending(bob)
        try require(
            bob.unreadReviewIDs.contains(first.id) && !alice.unreadReviewIDs.contains(first.id),
            "Wrong author for the unread indicator")
        bob.showSuggestion(first)
        try require(!bob.unreadReviewIDs.contains(first.id), "Opened review still unread")
        let scope = (bob.remote?.id ?? bob.sync.str("room")) + "/" + bob.liveID
        let restored = ReviewInbox()
        try require(
            restored.refresh([first], scope: scope, viewer: bob.sync.str("username")).isEmpty
                && restored.refresh([first], scope: scope + "other", viewer: bob.sync.str("username")) == [first.id]
                && restored.refresh([first], scope: scope, viewer: "different") == [first.id],
            "Read indicators crossed branches or accounts")
        bob.setReply("Would the shorter title work?", for: first, branch: bob.liveID)
        for c in ", partitions and indox" {
            writer.insertText(String(c), replacementRange: writer.selectedRange())
        }
        let fix = (writer.string as NSString).range(of: "indox")
        try require(fix.location != NSNotFound, "Lost a consecutive replacement")
        writer.replace(NSRange(location: fix.location + 3, length: 1), with: "e")
        try require(
            writer.string == proposed && alice.openSuggestionsCount == 1, "A typing burst must be one replacement")
        try await wait("two proposed previews with accepted files still on disk", timeout: 17) {
            guest.string == proposed && bob.openSuggestionsCount == 1 && bob.synced && alice.synced
                && onDisk(original)
                && alice.preview?.document?.page(at: 0)?.string?.contains(newTitle) == true
                && bob.preview?.document?.page(at: 0)?.string?.contains(newTitle) == true
        }
        let row = try pending(bob)
        try require(
            row.note.author == "@noether" && row.id == first.id && row.replacement == newTitle
                && row.version != first.version && alice.sources[name] == original && bob.sources[name] == original,
            "Thread changed identity")
        var refused = false
        do { try bob.reviewSuggestion(first, .accept) } catch { refused = true }
        try require(refused && onDisk(original), "A stale review accepted the next revision")
        try require(
            bob.reviewChanged(row)
                && bob.reviewNotebook.find(row.id, bob.liveID)?.text == "Would the shorter title work?",
            "A revision silently replaced an actively reviewed draft")
        try require(bob.unreadReviewIDs.contains(row.id), "Missed a live revision")
        bob.confirmReview(row)
        try require(!bob.unreadReviewIDs.contains(row.id), "Review Latest did not clear unread")
        refused = false
        do { try bob.reviewSuggestion(row, .close) } catch { refused = true }
        try require(refused && !bob.reviewChanged(row) && row.replies.isEmpty, "Lost or posted a private reply")
        bob.closeReview()
        guard let unsent = bob.reviewNotebook.find(row.id, bob.liveID) else {
            throw CosetError("Lost a reply on close")
        }
        try checkReviewNotebook(unsent)
        bob.openDraft(unsent)
        try require(
            bob.currentSuggestion?.id == row.id && alice.reviewNotebook.items(alice.liveID).isEmpty,
            "Draft leaked to another writer")
        bob.setReply("", for: row, branch: bob.liveID)
        bob.closeReview()
        output("PASS  Revised wording pauses review and preserves the reviewer’s unsent reply")
        let area = NSRange(location: r.location + 3, length: 4)
        writer.setSelectedRange(area)
        try await wait("presence in tracked text") { guest.remoteSelections.first?.1 == area }
        writer.setSelectedRange(NSRange(location: r.location + newTitle.utf16.count, length: 0))
        writer.restore(.zero)
        guest.restore(.zero)
        try await Task.sleep(nanoseconds: 240_000_000)
        try require(!writer.reviewDrawing.deletedRects.isEmpty, "No struck deletion was laid out")
        shot(writer, "Suggest")
        guard let ghost = guest.reviewDrawing.deletedRects.first,
            guest.reviewHit(at: NSPoint(x: ghost.midX, y: ghost.midY))?.id == row.id
        else { throw CosetError("Deletion cannot be reviewed in place") }
        bob.setReviewView(.original)
        try await wait("independent approved source and PDF") {
            guest.string == original && writer.string == proposed && guest.reviewDrawing.deletedRects.isEmpty
                && bob.preview?.document?.page(at: 0)?.string?.contains(title) == true
        }
        try require(!bob.showsMarker(row) && onDisk(original), "Hidden suggestion left an active marker")
        bob.setReviewView(.suggestions)
        try require(bob.showsMarker(row), "Showing suggestions did not restore the review marker")
        try require(
            guest.string == proposed && !guest.reviewDrawing.deletedRects.isEmpty, "Missing inline deletion")
        guest.replace(area, with: "oops")
        bob.notice = ""
        try require(
            guest.string == proposed && onDisk(original), "Editing mode modified another writer's pending text")
        alice.composeComment()
        guard case .thread(let parent) = alice.suggestionPanel, parent == row.id else {
            throw CosetError("Missing linked comment")
        }
        try await wait("reply shortcut focused the discussion field", timeout: 3) {
            guard let target = alice.window?.firstResponder as? NSTextView else { return false }
            return target !== writer && target.isEditable
        }
        guard let owner = alice.window, let field = owner.firstResponder as? NSTextView,
            let escape = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: owner.windowNumber,
                context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false,
                keyCode: 53)
        else { throw CosetError("Reply field lost focus") }
        let privateText = "Unsent thought"
        field.insertText(privateText, replacementRange: field.selectedRange())
        try await wait("reply typing reached the private notebook", timeout: 3) {
            alice.reviewNotebook.find(row.id, alice.liveID)?.text == privateText
        }
        owner.sendEvent(escape)
        do {
            try await wait("Escape closes the discussion and returns to the source", timeout: 3) {
                alice.suggestionPanel == nil && owner.firstResponder === writer
            }
        } catch {
            output(
                "INFO  After Escape panel open \(alice.suggestionPanel != nil), key \(owner.isKeyWindow), field \(owner.firstResponder === field), source \(owner.firstResponder === writer)"
            )
            shot(writer, "EscapeFocus")
            throw error
        }
        try require(
            alice.reviewNotebook.find(row.id, alice.liveID)?.text == privateText
                && bob.currentSuggestion?.replies.isEmpty != false && writer.string == proposed,
            "Escape posted an unsent reply or changed the source")
        alice.composeComment()
        try await wait("Reply field restores private text", timeout: 3) {
            guard let target = owner.firstResponder as? NSTextView, target !== writer else { return false }
            return target.string == privateText
        }
        try await checkReplyFocus(alice, writer, row, initial: privateText, window: owner, escape: escape)
        alice.setReply("", for: row, branch: alice.liveID)
        output("PASS  Reply focus, native typing, Escape, source focus and private draft restore")
        let choices = await alice.mentionChoices()
        try require(
            choices.verified && choices.names == ["hilbert"], "Mention picker did not match paper membership")
        let tokens = ReviewMention.parse(
            #"(@Hilbert), @ada_1. 🎓 @noether! a@hilbert.io /@noether \@hilbert @@ada @a @ab @noetherλ @noether.edu"#
        )
        try require(
            tokens.map(\.username) == ["hilbert", "ada_1", "noether"]
                && ReviewMention.address("hilbert", in: "Perhaps @") == "Perhaps @hilbert "
                && ReviewMention.address("hilbert", in: "Hi @Hilbert!") == "Hi @Hilbert!",
            "Mentions confused email, a TeX command, Unicode, a partial username or a duplicate")
        let question = ReviewMention.address("hilbert", in: "Could the title mention the index as well?")
        try alice.reviewSuggestion(try pending(alice), .reply, comment: question)
        alice.suggestionPanel = nil
        try await wait("author comment") { bob.suggestions.first(where: \.pending)?.replies.count == 1 }
        let mentions = ReviewFilter(scope: .unread, kind: .mentions)
        try require(
            bob.reviewRows(mentions).map(\.id) == [row.id] && alice.reviewRows(mentions).isEmpty,
            "An incoming mention wasn’t directed to the named coauthor")
        bob.showReviewList(mentions)
        try await Task.sleep(nanoseconds: 240_000_000)
        shot(guest, "Mention")
        bob.showSuggestion(try pending(bob))
        try require(
            bob.revealReplyID == bob.currentSuggestion?.replies.first?.id
                && !bob.unreadReviewIDs.contains(row.id), "Mention did not open on its reply")
        try bob.reviewSuggestion(try pending(bob), .reply, comment: "Yes, that matches the last section.")
        output("PASS  Project member picker, exact @names, personal review filter and jump to a mentioned reply")
        try await wait("reviewer reply") {
            alice.suggestions.first(where: \.pending)?.replies.last?.author == "@hilbert"
        }
        try await Task.sleep(nanoseconds: 320_000_000)
        guest.restore(.zero)
        shot(guest, "Review")
        try await compactReview(bob, "DarkReview")
        if let window = bob.window {
            let frame = window.frame
            let sidebar = bob.sidebar
            bob.sidebar = true
            // macOS may restore a previous QA window at its minimum size.
            // Exercise an actual width change before checking the rewrapped range.
            let minimum = NSSize(width: 930, height: 575)
            window.setFrame(NSRect(origin: frame.origin, size: NSSize(width: 1180, height: 720)), display: true)
            try await wait("wide review layout") { guest.bounds.width > 430 && guest.visibleRect.height > 160 }
            let beforeSelection = guest.selectedRange()
            output(
                "INFO  Editor minimum \(window.minSize), content minimum \(window.contentMinSize), before resize \(window.frame.size)"
            )
            window.setFrame(NSRect(origin: frame.origin, size: minimum), display: true)
            try await wait("compact review layout") { guest.bounds.width > 0 && guest.bounds.width < 430 }
            bob.preview?.goToFirstPage(nil)
            // A remote typeset may still be staging while the window is resized.
            try await wait("proposed title in the visible compact PDF", timeout: 25) {
                bob.preview?.document?.page(at: 0)?.string?.contains(newTitle) == true
            }
            try await wait("wrapped review after the strikeout is laid out") {
                guard let marker = guest.reviewDrawing.deletionRect(row.id), let range = bob.displayedRange(row),
                    let start = guest.position(range.location), let end = guest.position(NSMaxRange(range))
                else { return false }
                return guest.visibleRect.contains(marker.union(start).union(end))
            }
            guard let marker = guest.reviewDrawing.deletionRect(row.id), let visible = bob.displayedRange(row),
                let start = guest.position(visible.location), let end = guest.position(NSMaxRange(visible))
            else {
                throw CosetError("Lost a marked passage after resizing")
            }
            output("INFO  Compact review visible \(guest.visibleRect) start \(start) end \(end) strike \(marker)")
            try verifyReviewPage(bob, expects: newTitle)
            capture(window, "CompactWorkspace")
            shot(guest, "CompactSource")
            try require(
                window.frame.size == minimum && guest.visibleRect.height > 55 && guest.bounds.width > 0
                    && guest.bounds.width < 430 && !guest.reviewDrawing.deletedRects.isEmpty
                    && FileManager.default.fileExists(
                        atPath: dir.appendingPathComponent("CompactWorkspace.png").path),
                "Source review disappeared in a narrow split")
            try require(
                guest.visibleRect.contains(marker) && guest.visibleRect.contains(start)
                    && guest.visibleRect.contains(end) && guest.selectedRange() == beforeSelection,
                "Narrowing the editor hid the current change or moved the caret")
            bob.sidebar = sidebar
            window.setFrame(frame, display: true)
            try await Task.sleep(nanoseconds: 280_000_000)
        }
        let unread = ReviewFilter(scope: .unread)
        try require(
            alice.reviewRows(unread).map(\.id) == [row.id] && bob.unreadReviewIDs.isEmpty,
            "An author missed a reply or received their own reply as unread")
        alice.showReviewList(unread)
        try await Task.sleep(nanoseconds: 240_000_000)
        shot(writer, "Inbox")
        alice.markDiscussionsRead()
        try require(alice.reviewRows(unread).isEmpty, "Mark all read left a discussion unread")
        let older = "The proof already uses this terminology."
        try bob.change([
            "op": "replySuggestion", "id": name, "thread": row.id, "version": row.version,
            "round": row.round, "comment": older, "time": 1,
        ])
        try bob.reloadSuggestions()
        try await wait("late reply visible in Unread") { alice.unreadReviewIDs.contains(row.id) }
        let conversation = try pending(alice)
        let unreadNotes = alice.reviewInbox.newReplies(conversation)
        try require(
            conversation.replies.first?.text == older && unreadNotes.map(\.text) == [older]
                && !unreadNotes[0].id.isEmpty, "An out-of-order reply was hidden by a newer timestamp")
        alice.showSuggestion(conversation)
        try require(
            alice.revealReplyID == unreadNotes[0].id && alice.unreadReviewIDs.isEmpty,
            "The review did not open on the unread reply")
        try await Task.sleep(nanoseconds: 250_000_000)
        alice.closeReview()
        output("PASS  New wording and replies, read state persists on this Mac independently by account and branch")
        guard let plan = ReviewExport(bob) else { throw CosetError("No version choices") }
        let prefix = "% a later change\n"
        guest.replace(NSRange(location: 0, length: 0), with: prefix)
        try await wait("review anchors") {
            row.anchor.range(in: alice)?.location == r.location + prefix.utf16.count
                && writer.string == prefix + proposed
                && onDisk(prefix + original)
        }
        try await checkReviewExport(plan, original: original, proposed: proposed)
        let acceptedVersion = bob.pageVersion
        try bob.reviewSuggestion(try pending(bob), .accept)
        try require(bob.pageVersion == acceptedVersion, "Accept rebuilt an identical preview")
        try await wait("accepted changes on disk") {
            alice.openSuggestionsCount == 0 && writer.string == guest.string && writer.string == prefix + proposed
                && onDisk(prefix + proposed) && writer.reviewDrawing.deletedRects.isEmpty
        }
        guard let approval = alice.suggestions.first(where: { $0.id == row.id }) else {
            throw CosetError("Accepted review disappeared")
        }
        try require(
            approval.decision == "Accepted by @hilbert" && (approval.reviewers.last?.time ?? 0) > 0
                && alice.unreadReviewIDs.contains(row.id) && !bob.unreadReviewIDs.contains(row.id),
            "Missing approval notification or wrong reviewer")
        alice.openSuggestions()
        try require(alice.reviewFilter.scope == .unread, "A new decision led to an empty review list")
        try await Task.sleep(nanoseconds: 230_000_000)
        shot(writer, "Decision")
        alice.showSuggestion(approval)
        let aliceScope = (alice.remote?.id ?? alice.sync.str("room")) + "/" + alice.liveID
        try require(
            ReviewInbox().refresh([approval], scope: aliceScope, viewer: "noether").isEmpty,
            "The same approval was unread again after reopening")
        alice.closeReview()
        alice.showLineAuthors = true
        try await wait("accepted words credited to the proposer") {
            writer.authorRuler?.contributions(at: writer.row(containing: r.location + prefix.utf16.count))
                .contains(where: { $0.author.username == "noether" && $0.operation == "accept" }) == true
        }
        alice.showLineAuthors = false
        toggle(bob, true)
        guest.history.undo()
        try await wait("undo accepted edit while suggesting") {
            guest.string == prefix + original && writer.string == guest.string && onDisk(prefix + original)
                && bob.openSuggestionsCount == 0
        }
        toggle(bob, false)
        guest.history.undo()
        try await wait("undo original edit") { writer.string == original && guest.string == original }
        output(
            "PASS  Live inline suggestions, one thread per replacement, threaded replies, Original, Proposed, two PDFs, presence and approved undo"
        )

        writer.setSelectedRange(r)
        alice.composeComment()
        guard case .comment(let comment) = alice.suggestionPanel else {
            throw CosetError("Missing comment composer")
        }
        comment.text = ReviewMention.address("hilbert", in: "Keep the original title?")
        try await wait("new comment input receives focus", timeout: 3) {
            guard let input = owner.firstResponder as? NSTextView, input !== writer else { return false }
            return input.string == comment.text && input.isEditable
        }
        owner.sendEvent(escape)
        try await wait("Escape saves a new comment and returns to source", timeout: 3) {
            alice.suggestionPanel == nil && owner.firstResponder === writer && writer.selectedRange() == r
        }
        guard let textDraft = alice.reviewNotebook.items(alice.liveID).first else {
            throw CosetError("Missing draft")
        }
        try require(alice.reviewNotebook.persistent, "Signed-in writer's private notebook was temporary")
        let savedBook = ReviewNotebook(
            account: ProjectLibrary.shared.account, scope: (alice.remote?.id ?? "") + "/" + alice.key)
        try require(
            savedBook.find(textDraft.id, alice.liveID) == textDraft,
            "Closing the panel did not save a comment draft")
        alice.showReviewList(ReviewFilter(scope: .drafts))
        try await Task.sleep(nanoseconds: 220_000_000)
        shot(writer, "Drafts")
        alice.openDraft(textDraft)
        guard case .comment(let resumed) = alice.suggestionPanel, resumed.text == comment.text else {
            throw CosetError("Could not resume a comment draft")
        }
        try alice.submitComment(resumed)
        try require(alice.reviewNotebook.items(alice.liveID).isEmpty, "Posted draft still present")
        alice.suggestionPanel = nil
        try await wait("passage comment") {
            bob.openSuggestionsCount == 1 && bob.suggestions.contains { $0.pending && $0.isComment }
        }
        let currentComment = try pending(alice)
        try require(
            bob.reviewRows(mentions).contains { $0.id == currentComment.id }, "Missed a mention on a comment")
        alice.showSuggestion(currentComment)
        alice.setReply("I’d keep it for now.", for: currentComment, branch: alice.liveID)
        // The reply belongs between the same source paragraphs while someone
        // else inserts or removes lines above. All positions are editor points.
        func commentAttached(_ offset: Int) -> Bool {
            guard let item = alice.currentSuggestion, item.id == currentComment.id,
                  let mark = alice.displayedRange(item), mark.location == offset else { return false }
            let line = writer.row(containing: offset)
            guard line + 1 < writer.starts.count else { return false }
            let next = writer.starts[line + 1]
            let card = writer.discussion.rect
            guard let above = writer.position(next - 1), let below = writer.position(next) else { return false }
            return !card.isEmpty && card.minY >= above.maxY && card.maxY < below.minY
                && alice.reviewNotebook.find(item.id, alice.liveID)?.text == "I’d keep it for now."
        }
        try await wait("reply below the title") { commentAttached(r.location) }
        let oldFrame = writer.discussion.rect
        let insertion = "% A coauthor added two lines here.\n% The comment stays with the title.\n"
        guest.replace(NSRange(location: 0, length: 0), with: insertion)
        try await wait("a coauthor moves an open discussion with the passage") {
            writer.string == insertion + original && commentAttached(r.location + insertion.utf16.count)
                && writer.discussion.rect.minY > oldFrame.minY + writer.paragraph.minimumLineHeight
        }
        guest.replace(NSRange(location: 0, length: insertion.utf16.count), with: "")
        try await wait("no residual gap after the peer removes the lines") {
            writer.string == original && onDisk(original) && commentAttached(r.location)
                && abs(writer.discussion.rect.minY - oldFrame.minY) < 1
        }
        output("PASS  An open discussion and unsent reply follow the passage through a coauthor's edits")
        try bob.reviewSuggestion(try pending(bob), .close)
        try await wait("resolved") { alice.openSuggestionsCount == 0 }
        guard let closed = alice.currentSuggestion, closed.state == "closed",
            let saved = alice.reviewNotebook.find(closed.id, alice.liveID)
        else { throw CosetError("Closed draft disappeared") }
        try require(
            closed.replies.isEmpty && saved.text == "I’d keep it for now."
                && closed.decision == "Resolved by @hilbert" && alice.unreadReviewIDs.contains(closed.id),
            "A remote resolve posted or lost a draft")
        try alice.reviewSuggestion(closed, .reopen)
        try await wait("reopened comment") { bob.openSuggestionsCount == 1 }
        let reopened = try pending(bob)
        try require(
            reopened.decision == "Reopened by @noether" && bob.unreadReviewIDs.contains(closed.id),
            "Missing or misattributed reopen")
        bob.readReview(reopened)
        try alice.reviewSuggestion(try pending(alice), .reply, comment: saved.text)
        try await wait("resumed and posted") {
            bob.suggestions.contains { $0.id == closed.id && $0.replies.count == 1 }
        }
        try bob.reviewSuggestion(try pending(bob), .close)
        try await wait("resolved again") { alice.openSuggestionsCount == 0 }
        try require(alice.unreadReviewIDs.contains(closed.id), "A second resolution had no notification")
        output(
            "PASS  Approval, resolution and reopening identify the reviewer without changing the credited author")
        alice.closeReview()
        try require(
            alice.reviewNotebook.items(alice.liveID).isEmpty && onDisk(original), "Reopening rewrote the source")
        output("PASS  Unsent comments, remote resolution, reopening, explicit reply and preserved discussion")
        writer.setSelectedRange(r)
        alice.composeComment()
        guard case .comment(let privateNote) = alice.suggestionPanel else { throw CosetError("Missing new draft") }
        privateNote.text = "Which wording is clearer?"
        let rewritten = "Cosets of a subgroup"
        guest.replace(r, with: rewritten)
        try await wait("rewritten draft passage") {
            writer.string.contains(rewritten) && privateNote.anchor.range(in: alice) == nil
        }
        writer.setSelectedRange(NSRange(location: r.location, length: rewritten.utf16.count))
        try alice.moveDraft(privateNote)
        guard case .comment(let retargeted) = alice.suggestionPanel else {
            throw CosetError("No replacement comment draft")
        }
        try require(
            retargeted.id == privateNote.id && retargeted.text == privateNote.text
                && !bob.suggestions.contains(where: { $0.pending }), "Moving a private draft posted it")
        try alice.submitComment(retargeted)
        try await wait("new comment reaches second Mac") { bob.openSuggestionsCount == 1 }
        let placed = try pending(bob)
        try bob.reviewSuggestion(placed, .reply, comment: "I prefer the earlier heading.")
        guest.history.undo()
        try await wait("passage restored with the comment detached") {
            writer.string == original && placed.anchor.range(in: alice) == nil
                && alice.currentSuggestion?.replies.count == 1
        }
        guard let detached = alice.currentSuggestion else { throw CosetError("Lost comment on rewrite") }
        alice.showSuggestion(detached)
        writer.setSelectedRange(r)
        let location = try alice.selectedCommentTarget(file: name)
        try await Task.sleep(nanoseconds: 240_000_000)
        shot(writer, "Detached")
        try alice.reattach(detached, to: location)
        try await wait("comment reattached with original quotation") {
            bob.suggestions.contains(where: {
                $0.id == placed.id && $0.anchor.range(in: bob) == r && $0.replies.count == 1
                    && $0.originalQuote == rewritten && $0.movedBy?.username == "noether"
            })
        }
        try require(
            onDisk(original) && writer.string == original && guest.string == original,
            "Moving a discussion wrote to TeX")
        try await Task.sleep(nanoseconds: 250_000_000)
        try await wait("source notice clear") { alice.notice.isEmpty }
        shot(writer, "Reattached")
        try alice.reviewSuggestion(try pending(alice), .close)
        alice.closeReview()
        try await wait("resolution after reattaching") { bob.openSuggestionsCount == 0 }
        output(
            "PASS  Private draft reattachment, shared comment reattachment, replies and approved source preserved")
        writer.replace(r, with: "A stale title")
        try await wait("pending text change") { bob.openSuggestionsCount == 1 }
        let toReject = try pending(alice)
        bob.setReviewView(.original)
        guest.replace(r, with: "An independent revision")
        try await wait("stale suggestion") { toReject.anchor.range(in: alice) == nil }
        refused = false
        do { try alice.reviewSuggestion(toReject, .accept) } catch { refused = true }
        try require(refused && writer.string.contains("An independent revision"), "Stale suggestion was accepted")
        try alice.reviewSuggestion(toReject, .close)
        try await wait("rejected") { bob.openSuggestionsCount == 0 && guest.string == writer.string }
        guest.history.undo()
        bob.setReviewView(.suggestions)
        try await wait("only metadata remains") { writer.string == original && guest.string == original }
        output("PASS  Standalone comments, resolution, stale review guard and rejection")
        try await checkTrackedWriting(alice, bob, writer, guest, original: original, title: title, shot: shot)
        bob.sharing(["op": "pause"])
        try await wait("offline before competing proposals") { bob.paused }
        toggle(bob, true)
        writer.replace(r, with: "Translation and cosets")
        guest.replace(r, with: "Cosets of finite groups")
        try require(writer.string != guest.string && onDisk(original), "Offline drafting touched the paper")
        bob.sharing(["op": "resume"])
        try await wait("overlapping alternatives held for discussion") {
            alice.synced && bob.synced && alice.excludedSuggestions == 2 && bob.excludedSuggestions == 2
                && writer.string == original && guest.string == original
        }
        let exactLines = [0] + original.utf16.enumerated().compactMap { $0.element == 10 ? $0.offset + 1 : nil }
        try require(writer.starts == exactLines, "Line offsets changed during merge")
        writer.replace(r, with: "Accidental rewrite")
        try require(writer.starts == exactLines, "Line offsets shifted when an edit was blocked")
        // Simulate a text input method that has already changed storage
        // before reporting the final change to the delegate.
        writer.textStorage?.replaceCharacters(in: r, with: "A transient\nnative change")
        writer.didChangeText()
        try require(writer.starts == exactLines, "Line offsets shifted during a native input rollback")
        try require(
            writer.string == original && alice.openSuggestionsCount == 2,
            "A third edit overwrote overlapping alternatives")
        alice.notice = ""
        alice.openSuggestions()
        try await Task.sleep(nanoseconds: 220_000_000)
        shot(writer, "Alternatives")
        guard let alternative = alice.suggestions.first(where: { $0.pending && $0.note.username == "hilbert" })
        else { throw CosetError("Missing second alternative") }
        alice.showReviewList(ReviewFilter(kind: .held))
        alice.showSuggestion(alternative)
        guard let comparison = alice.comparing(alternative) else { throw CosetError("No direct comparison") }
        try require(
            comparison.original == title && comparison.options.count == 2
                && alice.reviewRows(ReviewFilter(kind: .held)).count == 2,
            "Wrong comparison or held filter")
        try await Task.sleep(nanoseconds: 240_000_000)
        shot(writer, "Compare")
        try await compactReview(alice, "DarkCompare")
        try alice.reviewSuggestion(alternative, .close)
        let remaining = try pending(alice)
        try require(
            alice.currentSuggestion == nil && alice.reviewFilter.kind == .held
                && alice.reviewRows(alice.reviewFilter).isEmpty && remaining.replacement == "Translation and cosets"
                && !alice.held(remaining) && !alice.discussionOpen(remaining.id),
            "Rejecting an alternative changed the filter, opened another discussion or lost the remaining proposal")
        try await wait("show remaining proposal") {
            bob.excludedSuggestions == 0 && guest.string.contains("Translation and cosets")
                && guest.string == writer.string
        }
        try bob.reviewSuggestion(try pending(bob), .close)
        alice.suggestionPanel = nil
        toggle(bob, false)
        try await wait("both alternatives rejected") {
            alice.openSuggestionsCount == 0 && writer.string == original && guest.string == original
                && onDisk(original)
        }
        output("PASS  Overlapping proposals stay separate offline and restore the right draft when reviewed")

        writer.replace(r, with: newTitle)
        try await wait("a second review arrives at both replicas") {
            bob.openSuggestionsCount == 1 && bob.synced && alice.synced
        }
        let edit = try pending(bob)
        bob.sharing(["op": "pause"])
        try await wait("a reviewer offline") { bob.paused }
        guest.replace(NSRange(location: 0, length: 0), with: prefix)
        try bob.reviewSuggestion(edit, .accept)
        try alice.reviewSuggestion(edit, .accept)
        bob.sharing(["op": "resume"])
        let once = prefix + proposed
        try await wait("simultaneous acceptance converges once", timeout: 16) {
            alice.synced && bob.synced && writer.string == once && guest.string == once
                && alice.openSuggestionsCount == 0 && bob.openSuggestionsCount == 0 && onDisk(once)
        }
        try await wait("both offline reviewers credited") {
            [alice, bob]
                .allSatisfy { p in
                    p.suggestions.first(where: { $0.id == edit.id })?.decision == "Accepted by @hilbert, @noether"
                }
        }
        toggle(alice, false)
        writer.replace(NSRange(location: 0, length: once.utf16.count), with: original)
        try await wait("ready to leave review") { writer.string == original && guest.string == original }
        alice.suggestionPanel = nil
        bob.suggestionPanel = nil
        output(
            "PASS  Both writers accepted the same inline suggestion offline with one replacement after reconnect")
    }

    @MainActor static func checkTrackedWriting(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView,
        original: String, title: String, shot: (SourceView, String) -> Void
    ) async throws {
        let home = alice.activeID
        let r = (original as NSString).range(of: "partitions")
        let path = alice.root.appendingPathComponent("main.tex")
        let settings = VimSettings.shared
        settings.activate(true)
        defer { settings.activate(false) }
        guard writer.window?.makeFirstResponder(writer) == true else { throw CosetError("Vim focus") }
        func press(_ input: String) {
            for key in VimConfig.tokens(input, leader: " ")! {
                let ctrl = key.hasPrefix("<C-")
                let text = ctrl ? String(key.dropFirst(3).first!) : key
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: ctrl ? .control : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: writer.window?.windowNumber ?? 0,
                    context: nil,
                    characters: text, charactersIgnoringModifiers: text, isARepeat: false,
                    keyCode: key == "<Esc>" ? 53 : 0)!
                writer.keyDown(with: event)
            }
        }
        writer.setSelectedRange(NSRange(location: r.location, length: 0))
        press("ciwsubgroups<Esc>")
        let v = original.replacingOccurrences(of: title, with: "Cosets and subgroups")
        try require(
            writer.string == v && alice.openSuggestionsCount == 1 && alice.sources[home] == original,
            "Vim change was published or split into multiple suggestions")
        try await wait("Vim tracked word") { guest.string == v && alice.synced && bob.synced }
        press("u")
        try await wait("Vim tracked undo") {
            writer.string == original && guest.string == original && alice.openSuggestionsCount == 0
        }
        press("<C-r>")
        try await wait("Vim tracked redo") {
            writer.string == v && guest.string == v && alice.openSuggestionsCount == 1
        }
        press("u")
        try require(writer.string == original, "Undo tracked redo")
        writer.setSelectedRange(NSRange(location: r.location, length: 0))
        press("qaIzz<Esc>q2@a")
        try require(
            writer.string.contains("zzzzzz") && alice.openSuggestionsCount == 1,
            "Macro didn't amend the same suggestion")
        press("u")
        try require(
            !writer.string.contains("zzzz") && writer.string.contains("zz"),
            "Counted macro undo failed in Suggesting")
        press("u")
        try await wait("macro undo") {
            writer.string == original && guest.string == original && alice.openSuggestionsCount == 0
                && bob.openSuggestionsCount == 0
        }
        writer.setSelectedRange(NSRange(location: r.location, length: 0))
        press("ysiw)")
        try require(
            writer.string.contains("(partitions)") && alice.openSuggestionsCount == 2,
            "Tracked surround did not keep disjoint delimiters")
        press("u")
        try await wait("surround undo") {
            writer.string == original && guest.string == original && alice.openSuggestionsCount == 0
                && bob.openSuggestionsCount == 0
        }
        settings.activate(false)
        output("PASS  Vim ciw, u, redo, macro recording, counted playback, surround and grouped undo in Suggesting")

        let paragraph = (original as NSString).range(of: "Let $m$ be a positive integer.")
        let next = "Fix a positive integer $m$."
        let second = (original as NSString).range(of: "Cosets of a subgroup")
        bob.setSuggesting(true)
        writer.replace(paragraph, with: next)
        guest.replace(second, with: "Left and right cosets")
        let combined = (original as NSString).replacingCharacters(in: paragraph, with: next)
            .replacingOccurrences(of: "Cosets of a subgroup", with: "Left and right cosets")
        try await wait("two writers suggesting") {
            writer.string == combined && guest.string == combined && alice.openSuggestionsCount == 2
                && bob.openSuggestionsCount == 2
        }
        guard let mine = alice.suggestions.first(where: { $0.pending && $0.note.username == "noether" }),
            let theirs = alice.suggestions.first(where: { $0.pending && $0.note.username == "hilbert" }),
            let theirRange = alice.displayedRange(theirs)
        else { throw CosetError("Missing simultaneous authors") }
        writer.replace(theirRange, with: "Unwanted")
        try require(
            writer.string == combined && alice.sources[home] == original, "Edited another writer’s suggestion")
        alice.notice = ""
        writer.restore(.zero)
        guest.setSelectedRange(NSRange(location: 0, length: 0))
        try await Task.sleep(nanoseconds: 270_000_000)
        shot(writer, "Coauthors")
        alice.openSuggestions()
        let order = alice.reviewRows(ReviewFilter())
        try require(
            order.map(\.id) == [mine.id, theirs.id]
                && alice.reviewRows(ReviewFilter(author: "hilbert")).map(\.id) == [theirs.id],
            "Reading order or writer filter")
        try await Task.sleep(nanoseconds: 240_000_000)
        shot(writer, "ReviewList")
        alice.showSuggestion(mine)
        alice.stepReview(1)
        try require(alice.currentSuggestion?.id == theirs.id, "Next discussion")
        alice.dismissDiscussion(.thread(mine.id))
        try alice.reviewSuggestion(theirs, .close)
        try require(
            alice.currentSuggestion == nil && alice.openDiscussions.isEmpty && alice.activeID == home,
            "Rejecting a suggestion reopened a different writer’s thread")
        alice.closeReview()
        try await wait("selective rejection") {
            alice.openSuggestionsCount == 1 && bob.openSuggestionsCount == 1
                && !writer.string.contains("Left and right cosets")
        }
        try require(
            bob.suggestions.first(where: { $0.id == theirs.id })?.decision == "Rejected by @noether"
                && bob.unreadReviewIDs.contains(theirs.id), "The writer missed a rejection")
        bob.setSuggesting(false)
        let prior = writer.string
        alice.setReviewView(.original)
        try require(
            !writer.isEditable && writer.string == original, "Original should be read-only while suggesting")
        alice.setReviewView(.suggestions)
        try require(writer.isEditable && writer.string == prior, "Showing suggestions must restore editing")
        let insert = (prior as NSString).range(of: next)
        writer.replace(NSRange(location: insert.location + 3, length: 0), with: " here")
        try await wait("revision after showing suggestions") {
            guest.string == writer.string && writer.string.contains("Fix here") && alice.openSuggestionsCount == 1
        }
        writer.history.undo()
        try await wait("restored original proposal") { writer.string == prior && guest.string == prior }
        guard let other = alice.byPath("sections/counting.tex") else { throw CosetError("Missing second file") }
        alice.select(other.id)
        let otherSource = writer.string
        let section = (otherSource as NSString).range(of: "The index of a subgroup")
        writer.replace(section, with: "Counting cosets")
        try await wait("included file tracked in preview", timeout: 15) {
            bob.openSuggestionsCount == 2
                && bob.preview?.document?.page(at: 1)?.string?.contains("Counting cosets") == true
        }
        let included = try String(contentsOf: alice.root.appendingPathComponent(other.path), encoding: .utf8)
        try require(
            alice.suggesting && included == otherSource && alice.sources[home] == original,
            "Including a file wrote an unapproved proposal")
        let openedRows = bob.reviewRows(ReviewFilter())
        try require(
            openedRows.count == 2 && openedRows[0].id == mine.id && openedRows[1].anchor.file == other.id,
            "Main file did not lead cross-file review")
        bob.showSuggestion(openedRows[0])
        bob.stepReview(1)
        try require(
            bob.activeID == other.id && bob.reviewLocation(openedRows[1]).contains("counting.tex"),
            "Next file in review")
        bob.stepReview(-1)
        try require(
            bob.currentSuggestion?.id == mine.id && bob.activeID == bob.masterID, "Return to first discussion")
        bob.closeReview()
        output("PASS  Review filters, in-place rejection and explicit navigation between source files")
        writer.history.undo()
        alice.select(home)
        try await wait("only first suggestion remains") {
            writer.string == prior && bob.openSuggestionsCount == 1 && alice.openSuggestionsCount == 1
        }
        guard let updated = bob.suggestions.first(where: { $0.id == mine.id }) else {
            throw CosetError("The thread disappeared")
        }
        try bob.reviewSuggestion(updated, .close)
        try await wait("independent dismissal") { writer.string == original && guest.string == original }
        output(
            "PASS  Simultaneous authors, selective rejection, toggling suggestions and proposed multi-file TeX compilation"
        )

        let alternative = "Fix $m$ as a positive integer."
        writer.replace(paragraph, with: alternative)
        try await wait("two small word changes in one suggestion") {
            guest.string == writer.string && bob.openSuggestionsCount == 1
        }
        guard let wording = bob.suggestions.first(where: { $0.pending && $0.replacement == alternative }) else {
            throw CosetError("Did not preserve a phrase with a formula")
        }
        bob.showSuggestion(wording)
        try await Task.sleep(nanoseconds: 240_000_000)
        try await wait("previous review notice cleared") { bob.notice.isEmpty }
        shot(guest, "Wording")
        bob.closeReview()
        writer.history.undo()
        try await wait("rollback the wording comparison") {
            guest.string == original && writer.string == original && bob.openSuggestionsCount == 0
        }

        let blockStart = (original as NSString).range(of: "Let $m$ be")
        let blockEnd = (original as NSString).range(of: "\\section{Cosets of a subgroup}")
        let block = NSRange(location: blockStart.location, length: blockEnd.location - blockStart.location)
        writer.replace(block, with: "We begin with a subgroup. 🌿\n\n")
        try await wait("multi-line layout") { guest.string == writer.string && bob.openSuggestionsCount == 1 }
        writer.restore(.zero)
        try await Task.sleep(nanoseconds: 220_000_000)
        shot(writer, "Paragraph")
        try require(writer.reviewDrawing.deletedRects.contains { $0.height > 60 }, "Long deletion was not laid out")
        alice.showLineAuthors = true
        try await wait("line authors for a proposed multi-line change") { writer.authorRuler?.ready == true }
        alice.showLineAuthors = false
        writer.history.undo()
        try await wait("paragraph undo") { writer.string == original && guest.string == original }
        writer.replace(NSRange(location: 0, length: 0), with: "% pending\n")
        let modified = writer.string
        alice.setSuggesting(false)
        writer.history.undo()
        try require(
            writer.string == original && alice.openSuggestionsCount == 0,
            "Switching modes redirected a tracked undo to the approved paper")
        writer.history.redo()
        try require(
            writer.string == modified && alice.openSuggestionsCount == 1, "Switching modes lost tracked redo")
        writer.history.undo()
        alice.setSuggesting(true)
        try await wait("no temporary text escaped") {
            (try? String(contentsOf: path, encoding: .utf8)) == original && writer.string == original
                && guest.string == original
                && alice.openSuggestionsCount == 0 && bob.openSuggestionsCount == 0 && alice.synced && bob.synced
        }
        output(
            "PASS  Multiline strikeout, projected line authors, switching modes, protected files and review undo")
    }

    @MainActor static func checkLiveBranches(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView
    ) async throws {
        guard let window = alice.window else { throw CosetError("No branch window") }
        alice.select(alice.masterID)
        bob.select(bob.masterID)
        try await wait("ready to create a branch") {
            alice.synced && bob.synced && writer.string == guest.string && !writer.string.isEmpty
        }
        let git = GitRunner(folder: alice.root)
        func commit(_ message: String) async throws {
            try git.run(["add", "--", "main.tex"])
            try git.run([
                "-c", "core.hooksPath=/dev/null", "-c", "user.name=Test Writer",
                "-c", "user.email=writer@example.invalid", "-c", "commit.gpgSign=false",
                "commit", "-m", message,
            ])
            // A real commit briefly holds index.lock. Wait for the service
            // to process that filesystem event and confirm it's clear.
            var saved = false
            alice.saveNow { saved = true }
            try await wait("checkout clear after commit") {
                saved && !alice.checkoutBlocked && writer.isEditable && alice.synced
            }
        }
        try await commit("Main version")
        let original = writer.string
        let title = "Cosets and partitions"
        let label = "A proof by counting"
        try require(original.contains(title), "Missing example title")
        alice.showLiveBranches()
        try await wait("Mac live branch chooser") { window.attachedSheet != nil && alice.git.state.repository }
        alice.createBranch("proof")
        try await wait("Mac switch to proof") {
            !alice.switchingBranch && alice.liveName == "proof" && writer.isEditable
                && alice.git.state.branch == "proof" && window.attachedSheet == nil
                && bob.liveBranches.contains { $0.id == alice.liveID && $0.author == "noether" }
        }
        let draftID = alice.liveID
        try require(!draftID.isEmpty && bob.liveID.isEmpty && !writer.history.canUndo, "Undo escaped main")
        try require(writer.string == original && guest.string == original, "Missing fork text")
        writer.setSelectedRange((writer.string as NSString).range(of: title))
        alice.composeComment()
        guard case .comment(let suggestion) = alice.suggestionPanel else { throw CosetError("No branch composer") }
        suggestion.text = "Only on the proof branch"
        try alice.submitComment(suggestion)
        alice.suggestionPanel = nil
        writer.replace((writer.string as NSString).range(of: title), with: label)
        guest.replace(NSRange(location: 0, length: 0), with: "% on main\n")
        let main = "% on main\n" + original
        let proof = original.replacingOccurrences(of: title, with: label)
        try await wait("two live branches with separate previews", timeout: 18) {
            alice.synced && bob.synced && alice.peers.isEmpty && bob.peers.isEmpty
                && writer.string == proof && guest.string == main
                && alice.preview?.document?.page(at: 0)?.string?.contains(label) == true
                && bob.preview?.document?.page(at: 0)?.string?.contains(title) == true
        }
        capture(window, "BranchEditor")
        try await wait("coauthors listed on other branches", timeout: 15) {
            alice.writers(on: "").contains("hilbert") && bob.writers(on: draftID).contains("noether")
                && alice.peers.isEmpty && bob.peers.isEmpty
        }
        let switcher = BranchButton()
        switcher.configure(alice)
        switcher.rebuild()
        try require(switcher.item(at: 0)?.title == "proof"
                    && switcher.itemArray.dropFirst().contains(where: { $0.toolTip == "hilbert" && $0.state == .off })
                    && switcher.itemTitles.contains("Merge into main…"),
                    "The switcher lost the active draft, coauthor or destination")
        let list = NSHostingView(rootView: BranchSection(project: alice, git: alice.git)
            .padding(10).frame(width: 247).background(Color(nsColor: .windowBackgroundColor)))
        let preview = NSWindow(contentRect: NSRect(origin: .zero, size: list.fittingSize),
                               styleMask: .borderless, backing: .buffered, defer: false)
        preview.contentView = list
        preview.ignoresMouseEvents = true
        preview.alphaValue = 0
        preview.orderBack(nil)
        try await Task.sleep(for: .milliseconds(200))
        capture(list, in: list.bounds, "BranchList")
        preview.orderOut(nil)
        output("PASS  Switcher and Git sidebar show the other branch's writer without drawing their cursor")
        try require(alice.openSuggestionsCount == 1 && bob.openSuggestionsCount == 0, "Review crossed branches")
        try await commit("An alternative proof")
        let draftReference = "\\label{branch:proof}\\ref{branch:proof}\n"
        let end = (writer.string as NSString).range(of: "\\end{document}").location
        try require(end != NSNotFound, "Missing end of branch sample")
        writer.replace(NSRange(location: end, length: 0), with: draftReference)
        try await wait("reference isolated to live draft") {
            alice.references.index?.definitions("branch:proof").count == 1
                && bob.references.index?.definitions("branch:proof").isEmpty == true
        }
        writer.setSelectedRange(NSRange(location: end + draftReference.utf16.count - 2, length: 0))
        alice.references.definition()
        try await wait("reference history on draft") { alice.references.hasBack }
        writer.replace(NSRange(location: 0, length: 0), with: "% ahead of Git\n")
        alice.showLiveBranches()
        try await wait("live branches visible") { window.attachedSheet != nil && alice.synced }
        try await Task.sleep(nanoseconds: 300_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "LiveBranches") }
        alice.switchBranch(to: "")
        try await wait("coauthors together on original Git branch", timeout: 18) {
            alice.synced && alice.liveID.isEmpty && alice.git.state.branch == "main" && !alice.switchingBranch
                && writer.isEditable && writer.string == main && guest.string == main && !alice.peers.isEmpty
                && alice.preview?.document?.page(at: 0)?.string?.contains(title) == true
        }
        try require(!writer.history.canUndo, "An old undo followed the writer to main")
        bob.switchBranch(to: draftID)
        try await wait("reference history cleared on switch") {
            !alice.references.hasBack && alice.references.index?.definitions("branch:proof").isEmpty == true
        }
        let current =
            "% ahead of Git\n"
            + (proof as NSString)
            .replacingCharacters(
                in: NSRange(location: end, length: 0), with: draftReference)
        try await wait("coauthor on a live branch without local Git") {
            bob.liveID == draftID && bob.synced && guest.string == current && guest.isEditable
        }
        try require(
            alice.openSuggestionsCount == 0 && bob.openSuggestionsCount == 1, "Review did not follow branch")
        guest.replace(NSRange(location: 0, length: 0), with: "% reviewed\n")
        let revised = "% reviewed\n" + current
        try await wait("later proof saved by second writer") {
            alice.synced && bob.synced && guest.string == revised && writer.string == main
        }
        alice.switchBranch(to: draftID)
        try await wait("newer shared version over local proof checkout") {
            alice.liveID == draftID && alice.git.state.branch == "proof" && writer.string == revised
                && writer.isEditable && alice.peers.first?.name == "hilbert"
                && bob.peers.first?.name == "noether"
        }
        try await wait("proof labels after returning to live draft") {
            alice.references.index?.definitions("branch:proof").count == 1
        }
        let head = try git.run(["show", "HEAD:main.tex"], trim: false)
        let disk = try String(contentsOf: alice.root.appendingPathComponent("main.tex"), encoding: .utf8)
        try require(head == proof && disk == revised, "The Git commit or its live overlay was changed")
        alice.switchBranch(to: "")
        bob.switchBranch(to: "")
        try await wait("Mac writers return to main") {
            alice.synced && bob.synced && alice.liveName == "main" && bob.liveName == "main"
                && writer.string == main && guest.string == main && writer.isEditable && guest.isEditable
        }
        try require(alice.issue.isEmpty && bob.issue.isEmpty, "Branch issue \(alice.issue) \(bob.issue)")
        output("PASS  Mac live branches, Git overlays, separate undo, PDFs and cursors, and a guest without Git")
        bob.switchBranch(to: draftID)
        try await wait("proof ready for review") { bob.liveID == draftID && bob.synced && !bob.switchingBranch }
        try await checkBranchMerges(alice, bob, writer, guest)
    }

    @MainActor static func checkCheckout(
        _ p: Project, _ writer: SourceView, _ guest: SourceView, _ window: NSWindow
    ) async throws {
        let git = GitRunner(folder: p.root)
        try git.run(["init", "-b", "main"])
        try git.run([
            "-c", "core.hooksPath=/dev/null", "-c", "user.name=Test Writer",
            "-c", "user.email=writer@example.invalid", "-c", "commit.gpgSign=false",
            "commit", "--allow-empty", "-m", "New draft",
        ])
        var pinned = false
        p.saveNow { pinned = true }
        try await wait("pinned checkout") { pinned && writer.isEditable && p.synced }
        // Simulate an edit that the editor accepts just before the disk scan
        // notices an index lock. The service must publish a retry transition.
        let lock = p.root.appendingPathComponent(".git/index.lock")
        let prior = writer.string
        try Data().write(to: lock, options: .withoutOverwriting)
        writer.replace(NSRange(location: prior.utf16.count, length: 0), with: "% first\n")
        writer.replace(NSRange(location: writer.string.utf16.count, length: 0), with: "% second\n")
        try await wait("outbox paused for Git") { p.unsent == 2 && p.checkoutBlocked && !writer.isEditable }
        try FileManager.default.removeItem(at: lock)
        try await wait("queued changes sent after index unlock") {
            p.synced && p.unsent == 0 && writer.isEditable && p.issue.isEmpty
                && writer.string == prior + "% first\n% second\n" && guest.string == writer.string
        }
        try git.run(["-c", "core.hooksPath=/dev/null", "switch", "-c", "experiment"])
        try await wait("Git switch makes project read only") {
            p.checkoutBlocked && !writer.isEditable && p.syncError.contains("Return to main")
        }
        if let view = window.contentView {
            var area = view.bounds
            area.size.height = 140
            if !view.isFlipped { area.origin.y = view.bounds.maxY - area.height }
            capture(view, in: area, "GitCheckout")
        }
        try git.run(["-c", "core.hooksPath=/dev/null", "switch", "main"])
        try await wait("return to pinned checkout") { !p.checkoutBlocked && writer.isEditable && p.synced }
        output("PASS  Git checkout warning, read-only editor and automatic return to the shared branch")
    }
}

extension QA {
    @MainActor static func checkFileSteps(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView
    )
        async throws
    {
        guard let window = alice.window else { throw CosetError("No history window") }
        let start = (1...1248).map { "% Paragraph \($0).\n" }.joined() + "\\section{Group actions}\n\n"
        let lemma = "The orbit of $x$ is in bijection with $G/G_x$.\n"
        let proof = "\\begin{proof}\nThe map $gG_x \\mapsto gx$ is well defined and bijective.\n\\end{proof}\n"
        try alice.makeFile("sections/orbits.tex", text: start)
        let id = alice.activeID
        try await wait("long source ready") { bob.sources[id] == start && alice.synced }
        bob.select(id)
        writer.replace(NSRange(location: start.utf16.count, length: 0), with: lemma)
        try await wait("first orbit revision") { guest.string == start + lemma && alice.synced }
        // Another file changes between these two revisions. A project
        // sequence minus one would pick the wrong baseline.
        try bob.makeFile("notes/revision.txt", text: "Check the orbit notation.")
        let note = bob.activeID
        try await wait("interleaved event") { alice.file(note) != nil && bob.synced }
        bob.select(id)
        let before = start + lemma
        writer.replace(NSRange(location: before.utf16.count, length: 0), with: proof)
        let after = before + proof
        for n in 1...78 {
            writer.replace(NSRange(location: writer.string.utf16.count, length: 0), with: "% \(n)\n")
        }
        // Every older comparison with today's file will start with the
        // same new title. Step-by-step browsing must show only the proof.
        writer.replace((writer.string as NSString).range(of: "Group actions"), with: "Orbits and stabilizers")
        let live = writer.string
        try await wait("82 revisions settled", timeout: 20) { guest.string == live && alice.synced && bob.synced }
        alice.showHistory(id)
        guard let browser = alice.historyBrowser else { throw CosetError("Missing File History browser") }
        try await wait("grouped typing starts at its predecessor") {
            !browser.loading && browser.comparison?.readOnly == true && browser.comparison?.selected == live
        }
        try require(
            browser.comparison?.baseline == start && browser.comparison?.version.count == 81,
            "Grouped comparison missed the beginning of a typing burst")
        guard let burst = browser.revisions.first, let firstStep = burst.members.last else {
            throw CosetError("Missing steps in a grouped revision")
        }
        try require(burst.members.count == 81, "A group was cut at the 80-row page boundary")
        try require(
            burst.author.username == "noether" && burst.members.allSatisfy { $0.author.username == "noether" },
            "The group and its individual edits should show the same writer")
        browser.inspect(burst)
        try await wait("group and final step use distinct baselines") {
            !browser.loading && browser.comparison?.version.id == burst.members.first?.id
                && browser.comparison?.diff.changes.first?.line == 1249
                && browser.comparison?.selected == live && browser.comparison?.baseline != start
        }
        browser.select(firstStep)
        try await wait("first step in group") {
            !browser.loading && browser.comparison?.baseline == start && browser.comparison?.selected == before
        }
        browser.toggleMembers(burst)
        try await wait("collapse returns to net change") {
            !browser.loading && browser.selection == burst.id && browser.openGroups.isEmpty
                && browser.comparison?.baseline == start && browser.comparison?.selected == live
        }
        browser.toggleGrouping()
        try await wait("unfolded first page") {
            !browser.loading && browser.more && browser.revisions.count == 80 && browser.comparison != nil
        }
        let edge = browser.revisions.last!
        browser.select(edge)
        try await wait("predecessor across page boundary") {
            browser.comparison?.version.id == edge.id && browser.comparison?.selected == after
                && browser.comparison?.baseline == before && !browser.loading
        }
        guard let pair = browser.comparison, let prior = pair.previous else {
            throw CosetError("No preceding page")
        }
        try require(
            edge.seq - prior.seq > 1 && pair.diff.changes.count == 1
                && pair.diff.changes[0].inserted == proof && pair.diff.changes[0].line == 1252
                && browser.revisions.count == 80 && browser.more, "Wrong change or pagination jump")
        browser.load(older: true)
        try await wait("older entries") { !browser.loading && browser.revisions.count == 82 && !browser.more }
        browser.select(browser.revisions.last!)
        try await wait("first available version") {
            browser.comparison?.first == true && browser.display == .version
                && browser.comparison?.selected == start
        }
        browser.select(browser.revisions[2])
        browser.select(browser.revisions[1])
        browser.select(edge)
        try await wait("latest click wins") {
            browser.comparison?.version.id == edge.id && browser.comparison?.baseline == before
                && browser.comparison?.selected == after && !browser.loading
        }
        guest.replace(NSRange(location: 0, length: 0), with: "% Coauthor note.\n")
        try await wait("live typing leaves earlier comparison intact") {
            writer.string == "% Coauthor note.\n" + live && !browser.changed
                && browser.comparison?.baseline == before
        }
        browser.compare(with: .current)
        try await wait("compare with current uses latest text") {
            browser.comparison?.selected == after && browser.comparison?.baseline == writer.string
                && browser.comparison?.readOnly == false && !browser.changed
        }
        try require((browser.comparison?.diff.changes.count ?? 0) > 1, "Missing current differences")
        browser.chosen.insert(0)
        browser.compare(with: .previous)
        try await wait("switch clears proposal") {
            browser.comparison?.readOnly == true && browser.chosen.isEmpty && browser.comparison?.selected == after
        }
        // Capture the newest two steps near the top of the list.
        browser.select(browser.revisions.first!)
        try await wait("latest title change") {
            browser.comparison?.selected == live && browser.comparison?.diff.changes.first?.line == 1249
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "RevisionChanges") }
        browser.display = .version
        try await Task.sleep(nanoseconds: 300_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "RevisionAfter") }
        alice.sheet = nil
        try await wait("close revision browser") { window.attachedSheet == nil }
        // Recreate a series of delete/paste and undo/redo operations. Every
        // draft must remain readable and recoverable without a live edit.
        let unchanged = writer.string
        let title = "Orbits and stabilizers"
        let alternate = "An orbit of a group action"
        let offset = (unchanged as NSString).range(of: title).location
        let draft = unchanged.replacingOccurrences(of: title, with: alternate)
        let blank = unchanged.replacingOccurrences(of: title, with: "")
        writer.history.beginUndoGrouping()
        writer.replace(NSRange(location: offset, length: title.utf16.count), with: "")
        writer.replace(NSRange(location: offset, length: 0), with: alternate)
        writer.history.endUndoGrouping()
        for i in 0..<4 {
            if i > 0 { writer.history.redo() }
            try require(writer.string == draft, "A grouped edit lost text")
            writer.history.undo()
            try require(writer.string == unchanged, "Undo did not put the entire title back")
        }
        try await wait("cancelled edits synced") {
            alice.unsent == 0 && guest.string == unchanged && alice.synced && bob.synced
        }
        alice.showHistory(id)
        guard let folded = alice.historyBrowser else { throw CosetError("Missing grouped history") }
        try await wait("a cancelled group and its predecessor") {
            window.attachedSheet != nil && !folded.loading && folded.revisions.count > 1
                && folded.comparison?.version.id == folded.revisions[1].id
        }
        let cycle = folded.revisions[0]
        try require(
            cycle.members.count == 16 && cycle.unchangedSince == folded.revisions[1].seq,
            "Lost a draft or folded a change by another writer")
        folded.select(cycle)
        try await wait("read-only net effect of the cycle") {
            !folded.loading && folded.comparison?.baseline == unchanged
                && folded.comparison?.selected == unchanged && folded.comparison?.diff.changes.isEmpty == true
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "HistoryGrouped") }
        folded.inspect(cycle)
        try await wait("latest step in the cycle") { !folded.loading && folded.comparison?.baseline == blank }
        folded.select(cycle.members[2])
        try await wait("intermediate draft in a cancelled group") {
            !folded.loading && folded.comparison?.baseline == blank && folded.comparison?.selected == draft
                && folded.comparison?.readOnly == true
        }
        try await Task.sleep(nanoseconds: 200_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "HistorySteps") }
        folded.compare(with: .current)
        try await wait("preview one intermediate version") {
            !folded.loading && folded.comparison?.baseline == unchanged && folded.comparison?.selected == draft
        }
        folded.chosen = [0]
        try require(folded.canApply && folded.proposal?.result == draft, "Could not recover a cancelled draft")
        folded.toggleMembers(cycle)
        try await wait("collapse cancels the proposal") {
            !folded.loading && folded.selection == cycle.id && folded.chosen.isEmpty && !folded.canApply
        }
        try require(guest.string == unchanged && writer.string == unchanged, "Reading a group edited the paper")
        alice.sheet = nil
        try await wait("close grouped history") { window.attachedSheet == nil }
        output("PASS  Net changes, individual edits, cancelled drafts and selective recovery preview")
        try await checkEditOrigin(alice, bob, writer, guest, id: id, other: note)
        try await checkAuthors(alice, bob, writer, guest, id: id, other: note)
        try alice.remove(id)
        try alice.remove(note)
        try await wait("discard isolated revision example") { bob.file(id) == nil && bob.file(note) == nil }
        output(
            "PASS  Individual and grouped revisions, previous page, unrelated files, live edits and guarded restore"
        )
    }

    @MainActor static func checkAuthors(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, id: String, other: String
    ) async throws {
        guard let window = alice.window, let scroll = writer.enclosingScrollView else {
            throw CosetError("No editor for line authors")
        }
        func click(_ row: Int, in ruler: LineAuthorRuler, continuation: Bool = false) throws {
            guard let line = writer.position(writer.starts[row]) else { throw CosetError("Missing source line") }
            let rect = ruler.convert(line, from: writer)
            let point = CGPoint(x: ruler.bounds.midX, y: rect.midY + (continuation ? line.height : 0))
            try require(ruler.bounds.contains(point), "Attribution outside the viewport")
            try require(
                ruler.view(ruler, stringForToolTip: 0, point: point, userData: nil).contains("line \(row + 1)\n"),
                "The author tooltip does not match the visible line")
            guard
                let event = NSEvent.mouseEvent(
                    with: .leftMouseDown, location: ruler.convert(point, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
            else { throw CosetError("Missing click event") }
            ruler.mouseDown(with: event)
        }
        let initial = writer.string
        let mode = alice.layout
        alice.layout = .source
        writer.restore(.zero)
        alice.showLineAuthors = true
        try await wait("authors for a long paper") {
            writer.authorRuler?.ready == true && scroll.rulersVisible && writer.authorRuler?.window === window
        }
        let paragraph = (initial as NSString).range(of: "% Paragraph 1.")
        try require(paragraph.location != NSNotFound, "Missing first paragraph")
        let earlyLine = writer.row(containing: paragraph.location)
        guard let ruler = writer.authorRuler, let early = ruler.contributions(at: earlyLine).first else {
            throw CosetError("First revision did not get a link.")
        }
        writer.restore(.zero)
        try require(ruler.bounds.width > 80 && ruler.clipsToBounds, "Missing author gutter \(ruler.bounds)")
        try require(
            early.author.username == "noether" && ruler.contributions(at: 1).first?.author.username == "hilbert",
            "The coauthor's inserted note shifted the original attribution")
        try click(earlyLine, in: ruler)
        try await wait("first revision outside the newest 80") {
            window.attachedSheet != nil && alice.historyBrowser?.comparison?.version.seq == early.revision
        }
        try require(
            alice.historyBrowser?.comparison?.first == true && alice.historyBrowser?.listCurrent == false,
            "A link to the first revision should not claim it's the latest")
        alice.sheet = nil
        try await wait("close first linked edit") { window.attachedSheet == nil }
        try require(writer.string == initial && initial == guest.string, "Inspecting a line wrote to the paper")
        let start = #"""
            \section{Cosets and orbits}
            Let $G$ act on a set $X$ and let $x\in X$.
            Write $G_x$ for the stabilizer of $x$.

            \begin{proposition}
            The orbit of $x$ is in bijection with $G/G_x$.
            \end{proposition}

            """# + "\n"
        let proof = #"""
            \begin{proof}
            Send a coset $gG_x$ to the point $gx$.
            Two elements $g,h\in G$ have the same image precisely when $h^{-1}g\in G_x$.
            Hence the map is well defined and injective.
            Every point of the orbit has this form.
            \end{proof}
            """# + "\n"
        writer.replace(NSRange(location: 0, length: initial.utf16.count), with: start)
        try require(ruler.contributions(at: 1).isEmpty, "A pending rewrite reused stale attribution")
        try await wait("short author example") { guest.string == start && alice.synced && ruler.ready }
        guest.replace(NSRange(location: start.utf16.count, length: 0), with: proof)
        try await wait("shared proof attribution") {
            writer.string == start + proof && bob.synced
                && ruler.contributions(at: 9).first?.author.username == "hilbert"
        }
        let addition = "left "
        let pos = (writer.string as NSString).range(of: "coset $gG_x$").location
        writer.replace(NSRange(location: pos, length: 0), with: addition)
        let result = (start + proof).replacingOccurrences(of: "a coset", with: "a left coset")
        try await wait("shared line with two contributors") {
            guest.string == result && alice.synced && bob.synced
                && ruler.contributions(at: 9).map { $0.author.username } == ["noether", "hilbert"]
        }
        try require(ruler.contributions(at: 8).first?.author.username == "hilbert", "Lost the proof author")
        writer.restore(.zero)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(writer)
        try await Task.sleep(nanoseconds: 260_000_000)
        capture(window, "LineAuthors")
        alice.layout = .split
        try await Task.sleep(nanoseconds: 260_000_000)
        capture(scroll, in: scroll.bounds, "AuthorMargin")
        guard let wrapped = writer.position(writer.starts[10]), let next = writer.position(writer.starts[11]) else {
            throw CosetError("Missing wrapped line in split editor")
        }
        try require(next.minY > wrapped.maxY, "Expected a wrapped line in the split editor")
        let menu = ruler.contributorMenu(row: 9)
        try require(
            menu.items.count == 3 && menu.items[1].title.hasPrefix("@noether")
                && menu.items[2].title.hasPrefix("@hilbert"), "Missing contributor menu")
        menu.performActionForItem(at: 2)
        try await wait("click through to the exact proof addition") {
            guard let pair = alice.historyBrowser?.comparison else { return false }
            return window.attachedSheet != nil && pair.version.author.username == "hilbert"
                && pair.baseline == start && pair.selected == start + proof && pair.readOnly
        }
        try await Task.sleep(nanoseconds: 230_000_000)
        if let sheet = window.attachedSheet { capture(sheet, "AuthorHistory") }
        alice.historyBrowser?.showAll()
        try await wait("return to all versions") {
            alice.historyBrowser?.focusedRevision == nil && alice.historyBrowser?.comparison?.selected == result
                && alice.historyBrowser?.comparison?.version.author.username == "noether"
        }
        alice.sheet = nil
        try await wait("dismiss author history") { window.attachedSheet == nil }
        try click(10, in: ruler, continuation: true)
        try await wait("click on wrapped continuation") {
            window.attachedSheet != nil && alice.historyBrowser?.comparison?.selected == start + proof
        }
        alice.sheet = nil
        try await wait("dismiss wrapped line author") { window.attachedSheet == nil }
        alice.select(other)
        try await wait("switch author tabs") {
            writer.fileID == other && ruler.contributions(at: 0).first?.author.username == "hilbert"
        }
        menu.performActionForItem(at: 1)
        try require(alice.historyBrowser == nil, "An old contributor link crossed tabs")
        alice.select(id)
        try await wait("restore attribution after tab switch") {
            writer.fileID == id && ruler.contributions(at: 9).count == 2
        }
        alice.showLineAuthors = false
        alice.layout = mode
        try await wait("disable line authors") { !scroll.rulersVisible && !ruler.ready }
        try require(writer.string == result && guest.string == result, "The author gutter changed the text")
        output(
            "PASS  Mac line authors, mixed lines, exact edit links across pages, tab isolation and no stale clicks")
    }

    @MainActor static func checkEditOrigin(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, id: String, other: String
    ) async throws {
        func request(_ p: Project, _ body: JSON) async throws -> JSON {
            try await withCheckedThrowingContinuation { continuation in
                p.service.send(body) { continuation.resume(with: $0) }
            }
        }
        func positions(_ p: Project) async throws -> [Int] {
            let result = try await request(p, ["op": "history", "id": id, "expanded": true])
            return result.array("revisions").map { $0.int("seq") }
        }
        let part = String(repeating: "A distinct lemma.\n", count: 59) + "End of lemma"
        let paragraph = String(repeating: "The stabilizer fixes the base point.\n", count: 22) + "QED."
        let footer = "\nSome later text by the coauthor.\n"
        let base = writer.string + part + footer
        writer.replace(NSRange(location: writer.string.utf16.count, length: 0), with: part + footer)
        try await wait("new passage settled") {
            guest.string == base && alice.unsent == 0 && alice.synced && bob.synced
        }
        let oldA = try await positions(alice)
        let oldB = try await positions(bob)
        let note = "% Earlier note.\n"
        guest.setSelectedRange((guest.string as NSString).range(of: part))
        writer.replace(NSRange(location: 0, length: 0), with: note)
        try await wait("shifted remote selection") { guest.string == note + base && alice.synced && bob.synced }
        try require(
            guest.selectedRange() == (guest.string as NSString).range(of: part),
            "Selection moved to a different passage")
        // Use a private pasteboard. Never touch the user's clipboard.
        let paste = NSPasteboard.withUniqueName()
        defer { paste.releaseGlobally() }
        paste.setString(paragraph, forType: .string)
        let accepted = guest.readSelection(from: paste, type: .string)
        let final = note + base.replacingOccurrences(of: part, with: paragraph)
        try require(accepted && guest.string == final, "AppKit replaced a different passage")
        try await wait("selection replacement synced") {
            writer.string == final && guest.string == final && bob.unsent == 0 && alice.synced && bob.synced
        }
        let editsA = try await positions(alice)
        let editsB = try await positions(bob)
        let n = editsA.prefix { $0 > oldA[0] }.count
        let m = editsB.prefix { $0 > oldB[0] }.count
        output("INFO  One coauthor insertion plus one native selection paste produced \(n) and \(m) records")
        try require(n == m && (2...3).contains(n), "Unexpected number of writes from an insertion and paste")

        bob.sharing(["op": "pause"])
        try await wait("pause for echo test") { bob.paused }
        for p in [alice, bob] {
            p.select(other)
            p.select(id)
            _ = try await request(p, ["op": "flush"])
        }
        bob.sharing(["op": "resume"])
        try await wait("resume for echo test") { !bob.paused && bob.synced && alice.synced }
        for _ in 0..<3 {
            for p in [alice, bob] {
                _ = try await request(p, ["op": "flush"])
                _ = try await request(p, ["op": "history", "id": id, "members": true])
            }
        }
        let afterA = try await positions(alice)
        let afterB = try await positions(bob)
        try require(
            editsA == afterA && editsB == afterB && guest.string == final && writer.string == final,
            "Redisplay, projection, history or reconnection created an unrequested edit")
        output(
            "PASS  Remote selection, native paste, tab changes, saves, reconnect and history generated no extra edits"
        )
    }
}

extension QA {
    @MainActor static func checkReplyFocus(
        _ project: Project, _ editor: SourceView, _ row: Suggestion, initial: String,
        window: NSWindow, escape: NSEvent
    ) async throws {
        let amount = ProcessInfo.processInfo.environment["COSET_TEST_REVIEW_FOCUS"] == "1" ? 60 : 4
        var draft = initial
        let text = editor.string
        let selection = editor.selectedRange()
        for i in 1...amount {
            guard let field = window.firstResponder as? NSTextView, field !== editor else {
                throw CosetError("Expected the reply field on cycle \(i)")
            }
            field.insertText("!", replacementRange: NSRange(location: draft.utf16.count, length: 0))
            draft += "!"
            try await wait("reply text saved \(i)", timeout: 2) {
                project.reviewNotebook.find(row.id, project.liveID)?.text == draft
            }
            if i % 4 != 0 { try await Task.sleep(nanoseconds: UInt64(i % 4) * 9_000_000) }
            window.sendEvent(escape)
            try await Task.sleep(nanoseconds: 40_000_000)
            try require(
                project.suggestionPanel == nil && window.firstResponder === editor
                    && project.reviewNotebook.find(row.id, project.liveID)?.text == draft
                    && editor.string == text && editor.selectedRange() == selection,
                "Escape cycle \(i), panel \(project.suggestionPanel != nil), key \(window.isKeyWindow), field \(window.firstResponder === field), source \(window.firstResponder === editor)"
            )
            project.composeComment()
            try await wait("reply restored \(i)", timeout: 2) {
                guard let target = window.firstResponder as? NSTextView, target !== editor else { return false }
                return target.string == draft
            }
        }
        output("PASS  \(amount) repeated reply, Escape, source focus and draft reopen cycles")
    }

    @MainActor static func checkReviewNotebook(_ draft: ReviewDraft) throws {
        let suite = "studio.coset.check.review." + UUID().uuidString
        guard let prefs = UserDefaults(suiteName: suite) else {
            throw CosetError("Missing review test preferences")
        }
        defer { prefs.removePersistentDomain(forName: suite) }
        var a = Account()
        a.username = "noether"
        var b = Account()
        b.username = "noether"
        let one = ReviewNotebook(account: a, scope: "example", defaults: prefs)
        var secret = draft
        secret.text = "Private reply " + UUID().uuidString
        one.put(secret)
        one.flush()
        let store = prefs.persistentDomain(forName: suite) ?? [:]
        let records = store.values.compactMap { $0 as? Data }
        try require(
            one.persistent && records.count == 1 && records[0].range(of: Data(secret.text.utf8)) == nil,
            "Unsent draft stored in the clear")
        let same = ReviewNotebook(account: a, scope: "example", defaults: prefs)
        let other = ReviewNotebook(account: a, scope: "other", defaults: prefs)
        let wrong = ReviewNotebook(account: b, scope: "example", defaults: prefs)
        try require(
            same.find(secret.id, secret.branch) == secret && same.find(secret.id, secret.branch + ".fork") == nil
                && other.notes.isEmpty && wrong.notes.isEmpty && !wrong.persistent, "Private draft scope mismatch")
        same.forget(secret.id, secret.branch)
        let clear = ReviewNotebook(account: a, scope: "example", defaults: prefs)
        try require(clear.notes.isEmpty && clear.persistent, "Draft survived publication")
        output(
            "PASS  Private drafts restored by the same account only, isolated by project and live branch, deleted after posting"
        )
    }
    @MainActor static func checkReviewExport(_ plan: ReviewExport, original: String, proposed: String) async throws
    {
        try require(
            plan.initial == .proposed && plan.included == 1 && plan.held == 0
                && plan.input(.original).source["main.tex"] == Data(original.utf8)
                && plan.input(.proposed).source["main.tex"] == Data(proposed.utf8),
            "Save panel snapshot changed during a live edit")
        let result =
            await Task.detached {
                [PDFEdition.original, .proposed]
                    .map { edition -> Data? in
                        let t = Typesetter(assetDigest: { $0.cosetHash })
                        return t.build(plan.input(edition)).pdf
                    }
            }
            .value
        guard let a = result[0].flatMap(PDFDocument.init(data:))?.page(at: 0)?.string,
            let b = result[1].flatMap(PDFDocument.init(data:))?.page(at: 0)?.string
        else { throw CosetError("Review export failed") }
        try require(
            a.contains("Cosets and partitions") && !a.contains("Cosets, partitions and index")
                && b.contains("Cosets, partitions and index"), "Original or Proposed exported the wrong PDF")
        let choice = PDFExportChoice(plan)
        let host = NSHostingView(rootView: PDFExportOptions(choice: choice).background(Paint.bar))
        host.frame = NSRect(x: 0, y: 0, width: 384, height: 94)
        let sample = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        sample.contentView = host
        sample.setFrameOrigin(NSPoint(x: 80, y: 60))
        sample.orderFront(nil)
        try await Task.sleep(nanoseconds: 180_000_000)
        host.layoutSubtreeIfNeeded()
        capture(host, in: host.bounds, "ExportChoice")
        sample.orderOut(nil)
        output("PASS  Frozen Original and Proposed export snapshots, both typeset and verified after later changes")
    }
}

extension QA {
    /// A view-caching capture omits PDFKit's asynchronously composited tiles.
    /// Draw the active PDF page through the same page class and verify its ink.
    @MainActor static func verifyReviewPage(_ project: Project, expects: String) throws {
        guard let doc = project.preview?.document, let page = doc.page(at: 0),
            page.string?.contains(expects) == true,
            let context = CGContext(
                data: nil, width: 640, height: 900, bitsPerComponent: 8, bytesPerRow: 640,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else {
            throw CosetError("Missing proposed PDF in narrow review")
        }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 640, height: 900))
        page.draw(with: .mediaBox, to: context)
        guard let data = context.data, let rendered = context.makeImage() else {
            throw CosetError("No review page image")
        }
        let bytes = UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: 640 * 900)
        try require(bytes.filter { $0 < 200 }.count > 500, "Review page rendered without ink")
        let image = NSBitmapImageRep(cgImage: rendered)
        try image.representation(using: .png, properties: [:])?
            .write(to: dir.appendingPathComponent("ProposedPage.png"))
        output("PASS  Compact PDF page contains the proposed title and rendered text")
    }

    @MainActor static func compactReview(_ p: Project, _ name: String) async throws {
        guard let panel = p.suggestionPanel else { throw CosetError("Missing discussion") }
        let host = NSHostingView(rootView: DiscussionPane(p: p, panel: panel).frame(width: 310, height: 480))
        host.frame = NSRect(x: 0, y: 0, width: 310, height: 480)
        let sample = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        sample.appearance = NSAppearance(named: .darkAqua)
        sample.setFrameOrigin(NSPoint(x: 100, y: 100))
        sample.contentView = host
        sample.orderFront(nil)
        try await Task.sleep(nanoseconds: 180_000_000)
        host.layoutSubtreeIfNeeded()
        capture(host, in: host.bounds, name)
        sample.orderOut(nil)
    }
    @MainActor static func checkReviewScale(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView
    ) async throws {
        let line = "A normal subgroup gives a quotient group and a short exact sequence.\n"
        let text =
            String(repeating: line, count: 1799)
            + "A normal subgroup gives a quotient group and α short exact sequence.\n"
        alice.live = false
        bob.live = false
        try alice.makeFile("scale.tex", text: text)
        let id = alice.activeID
        try await wait("two long source buffers", timeout: 20) {
            bob.sources[id] == text && alice.synced && bob.synced
        }
        bob.select(id)
        alice.setSuggesting(true)
        alice.window?.makeFirstResponder(writer)
        for total in [1, 100, 250] {
            var commands = [JSON]()
            let before = alice.openSuggestionsCount
            for i in before..<total {
                let r = NSRange(location: i * line.utf16.count * 6 + 2, length: 6)
                guard let m = alice.replica.anchor(id, r) else { throw CosetError("Long document mark") }
                commands.append(["a": m.a, "b": m.b, "original": "normal", "replacement": "proper"])
            }
            _ = try alice.writeProposals(commands, preview: nil, deleting: false)
            writer.display(
                id: id, text: alice.activeText, selection: NSRange(location: 8, length: 0),
                selectEvenIfUnchanged: true)
            writer.updateReviewDecorations()
            try await wait("long paper arrived", timeout: 20) {
                bob.openSuggestionsCount == total && writer.string == guest.string
            }
            writer.setSelectedRange(NSRange(location: 8, length: 0))
            writer.restore(.zero)
            var samples = [Double]()
            for _ in 1...12 {
                let t = Date()
                writer.insertText("x", replacementRange: writer.selectedRange())
                writer.displayIfNeeded()
                samples.append(Date().timeIntervalSince(t) * 1000)
            }
            if total == 250 {
                let prior = writer.reviewDrawing.deletedRects
                writer.insertText(String(repeating: "word ", count: 28), replacementRange: writer.selectedRange())
                let adjusted = writer.reviewDrawing.deletedRects
                writer.updateReviewDecorations()
                let rebuilt = writer.reviewDrawing.deletedRects
                try require(
                    adjusted.count == total && prior.count == total && adjusted == rebuilt
                        && adjusted[1].minY > prior[1].minY, "Wrapped suggestions drifted from their full layout")
                writer.deleteBackward(nil)
                let shorter = writer.reviewDrawing.deletedRects
                writer.updateReviewDecorations()
                try require(
                    shorter == writer.reviewDrawing.deletedRects, "Deletion misaligned the next review mark")
                output("PASS  Insert, wrap and backspace preserved all 250 deletion positions to the pixel")
            }
            try await wait("long paper and draft revisions converge", timeout: 30) {
                guest.string == writer.string && alice.synced && bob.synced
            }
            let median = samples.sorted()[samples.count / 2]
            output(
                "INFO  Native review \(total) changes across \(text.utf16.count) characters, input and layout median \(Int(median)) ms, max \(Int(samples.max()!)) ms"
            )
            try require(
                alice.openSuggestionsCount == total && bob.openSuggestionsCount == total
                    && alice.sources[id] == text && bob.sources[id] == text
                    && writer.string.hasPrefix("A proper" + String(repeating: "x", count: 12)),
                "Scale typing altered approved data")
        }
        output("PASS  Long-paper suggestions converged, approved source unchanged with 250 open changes")
    }
}

extension QA {
    @MainActor static func checkBranchMerges(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView
    ) async throws {
        let path = "sections/counting.tex"
        guard let window = alice.window, let id = alice.byPath(path)?.id, let original = alice.sources[id],
            let start = original.range(of: "\\begin{proof}\n")?.upperBound,
            let end = original.range(of: "\n\\end{proof}")?.lowerBound, start < end else {
            throw CosetError("The example proof is missing")
        }
        let frame = window.frame
        window.setFrame(NSRect(origin: frame.origin, size: NSSize(width: 1180, height: 720)), display: true)
        defer { window.setFrame(frame, display: true) }
        let proof = String(original[start..<end])
        let shorter = """
        Left translation gives a bijection
        \\[ H \\longrightarrow aH, \\qquad h \\longmapsto ah. \\]
        The cosets partition $G$, so counting gives the formula.
        """
        let exercise = "Prove that $aH$"
        let branch = bob.liveID
        let disk = alice.root.appendingPathComponent(path)
        func saved(_ text: String) -> Bool { (try? String(contentsOf: disk, encoding: .utf8)) == text }
        func change(_ view: SourceView, _ old: String, _ new: String) throws {
            let range = (view.string as NSString).range(of: old)
            try require(range.location != NSNotFound, "Missing passage \(old)")
            view.replace(range, with: new)
        }
        func shot(_ name: String) async throws {
            try await Task.sleep(nanoseconds: 450_000_000)
            guard let sheet = window.attachedSheet else { throw CosetError("Lost comparison sheet") }
            try require(sheet.frame.width <= 1180 && sheet.frame.height <= 704, "Review does not fit a laptop")
            capture(sheet, name)
        }
        alice.setSuggesting(false)
        bob.setSuggesting(false)
        alice.setReviewView(.original)
        bob.setReviewView(.suggestions)
        alice.closeReview()
        bob.closeReview()
        bob.select(id)
        try change(guest, proof, shorter)
        try change(guest, exercise, "Determine whether $aH$")
        alice.select(id)
        let intro = "We begin by counting translates.\nEach element belongs to one coset.\n% 🌿 e\u{301}\n"
        try change(writer, "The number of distinct", intro + "The number of distinct")
        let main = writer.string
        alice.select(alice.masterID)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(writer)
        let caret = (writer.string as NSString).range(of: "Cosets of a subgroup")
        writer.setSelectedRange(caret)
        writer.restore(CGPoint(x: 0, y: 100))
        try await wait("approved introduction and proof", timeout: 20) {
            alice.synced && bob.synced && saved(main) && !alice.building && alice.result?.pdf != nil
                && alice.liveBranches.contains(where: { $0.id == branch })
        }
        try await Task.sleep(nanoseconds: 800_000_000)
        let paper = alice.preview?.reading
        let y = writer.visibleRect.minY
        let approvedPDF = alice.lastPDF
        guard let child = alice.liveBranches.first(where: { $0.id == branch }) else {
            throw CosetError("Missing proof")
        }
        let proposed = main.replacingOccurrences(of: proof, with: shorter)
            .replacingOccurrences(of: exercise, with: "Determine whether $aH$")
        func show() async throws -> BranchMerge {
            alice.reviewMerge(child, intoCurrent: true)
            guard let review = alice.branchMerge else { throw CosetError("Merge didn't open") }
            try await wait("review of both versions", timeout: 20) {
                window.attachedSheet != nil && !review.loading
            }
            try require(review.problem.isEmpty, review.problem)
            guard let file = review.paper.files.first(where: { $0.id == id }) else {
                throw CosetError("Missing proof in \(review.paper.files.map(\.path))")
            }
            review.choose(file)
            return review
        }
        let comments = (alice.openSuggestionsCount, bob.openSuggestionsCount)
        alice.showLiveBranches()
        try await wait("branch picker") { window.attachedSheet != nil && !alice.git.busy }
        try await shot("MergeBranches")
        let first = try await show()
        try require(first.selection?.result?.text == proposed && !first.includeGit,
            "The review missed edits or selected Git without a request")
        try await shot("MergeClean")
        first.display = .result
        first.togglePDF()
        try await wait("private merged PDF", timeout: 30) {
            first.preview.pdf != nil || !first.preview.problem.isEmpty
        }
        try require(first.preview.pdf != nil, first.preview.problem)
        try await wait("SyncTeX location for the changed proof") { first.preview.location?.hit.path == path }
        func mergePDF(in view: NSView?) -> PaperView? {
            if let pdf = view as? PaperView { return pdf }
            for child in view?.subviews ?? [] {
                if let pdf = mergePDF(in: child) { return pdf }
            }
            return nil
        }
        func proofPDF(_ review: BranchMerge, _ name: String) throws -> PaperView {
            guard let hit = review.preview.location?.hit,
                let pdf = mergePDF(in: window.attachedSheet?.contentView),
                pdf.displayed == review.preview.pdf,
                let page = pdf.document?.page(at: hit.page - 1), pdf.visiblePages.contains(page)
            else { throw CosetError("Missing review PDF view or proof page") }
            let point = pdf.convert(CGPoint(x: hit.x, y: page.bounds(for: .mediaBox).maxY - hit.y), from: page)
            let visible = pdf.bounds.intersection(pdf.visibleRect)
            output("Merge target \(hit.path), line \(hit.line), page \(hit.page), view point \(point), visible \(visible)")
            try require(hit.page > 1 && visible.contains(point), "The PDF opened away from the changed proof")
            try captureReading(pdf, name)
            return pdf
        }
        try await Task.sleep(nanoseconds: 450_000_000)
        _ = try proofPDF(first, "MergePDF")
        first.cancel()
        try await wait("back at the editor") { window.attachedSheet == nil }
        try require(alice.activeID == alice.masterID && writer.selectedRange() == caret
            && abs(writer.visibleRect.minY-y) < 2 && alice.preview?.reading == paper && alice.lastPDF == approvedPDF
            && alice.liveID.isEmpty && bob.liveID == branch && saved(main),
            "Preview changed an active draft, caret or PDF")

        let late = "% Written after the review opened\n"
        let review = try await show()
        review.reverse()
        try await wait("reverse direction") { !review.loading && review.target == child && review.problem.isEmpty }
        review.reverse()
        try await wait("forward direction") { !review.loading && review.target.id.isEmpty && review.problem.isEmpty }
        // The full integration fixture also has concurrent title-page
        // insertions. Resolve those before testing an unrelated late edit.
        for key in review.paper.keys { review.decide(key, .ours) }
        let kept = review.liveAnswers
        try await wait("first merge ready") { review.canApply }
        guest.replace(NSRange(location: 0, length: 0), with: late)
        try await wait("late incoming source") {
            bob.synced && alice.synced && alice.status.int("seq") > review.sequence
        }
        review.submit()
        try await wait("changed source refused") { !review.submitting && !review.problem.isEmpty }
        try require(saved(main) && alice.branchMerge === review, "Stale merge leaked into main")
        review.refresh()
        try await wait("refreshed source") {
            !review.loading && review.problem.isEmpty
                && review.paper.files.first(where: { $0.id == id })?.result?.text == late + proposed
        }
        try require(review.liveAnswers == kept, "Unrelated edits dropped a safe resolution")
        if review.git.available {
            review.localGit(true)
            try require(review.showingGit && review.git.fastForward, "Expected committed proof")
            try await shot("MergeGit")
            review.localGit(false)
            try require(!review.showingGit && !review.includeGit, "Could not omit Git")
            review.localGit(true)
            review.selectLayer(git: false)
        }
        for key in review.paper.keys { review.decide(key, .ours) }
        try await wait("merge ready") { review.canApply }
        review.submit()
        try await wait("merged into main", timeout: 18) {
            window.attachedSheet == nil && alice.synced && bob.synced && saved(late + proposed)
                && alice.sources[id] == late + proposed
        }
        try require(bob.liveID == branch && alice.liveID.isEmpty && !guest.string.contains(intro)
            && alice.openSuggestionsCount == comments.0 && bob.openSuggestionsCount == comments.1,
            "Merging switched a coauthor or copied a review thread")
        if review.includeGit {
            let git = GitRunner(folder: alice.root)
            let hash = try git.run(["rev-parse", "HEAD"])
            let staged = try git.run(["diff", "--cached"])
            let changes = try git.run(["diff", "--", "main.tex"])
            try require(hash == review.git.from && staged.isEmpty && changes.contains("% on main"),
                        "The Git fast-forward committed or staged live text")
        }
        alice.select(id)
        try change(writer, "Left translation", "Multiplication on the left")
        try change(guest, "Left translation", "Translation on the left")
        try await wait("two later versions") { alice.synced && bob.synced }
        try await Task.sleep(nanoseconds: 350_000_000)
        let conflict = try await show()
        guard let file = conflict.selection, let part = file.conflicts.first else {
            throw CosetError("The later versions need an explicit resolution")
        }
        try require(!conflict.canApply && part.base.contains("Left translation")
            && part.theirs.contains("Translation on the left")
            && part.ours.contains("Multiplication on the left"), "Incorrect merge ancestor")
        try await shot("MergeConflict")
        conflict.togglePDF()
        try await wait("preview of unresolved proof", timeout: 30) {
            conflict.preview.location?.hit.path == path && mergePDF(in: window.attachedSheet?.contentView)?.displayed != nil
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        let unresolved = try proofPDF(conflict, "MergeConflictPDF")
        unresolved.magnify(1.15)
        let scale = unresolved.scaleFactor
        let joint = part.ours.replacingOccurrences(of: "Multiplication on the left", with: "Left multiplication")
        conflict.decide(part.id, .draft(joint))
        try require(!conflict.canApply && conflict.remaining > 0, "Draft approved without confirmation")
        conflict.decide(part.id, .edit(joint))
        try await wait("edited preview", timeout: 30) {
            guard !conflict.preview.building, let pdf = mergePDF(in: window.attachedSheet?.contentView),
                pdf !== unresolved, pdf.displayed == conflict.preview.pdf else { return false }
            return pdf.document?.string?.contains("Left multiplication") == true
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        let edited = try proofPDF(conflict, "MergeEditPDF")
        try require(abs(edited.scaleFactor - scale) < 0.001, "PDF zoom changed while resolving the proof")
        conflict.togglePDF()
        try await shot("MergeEdit")
        let target = writer.string.replacingOccurrences(of: "Multiplication on the left", with: "Left multiplication")
        try require(file.resolved(conflict.liveAnswers)?.text == target, "Resolution lost clean edits")
        try await wait("second merge ready") { conflict.canApply }
        conflict.submit()
        try await wait("approved resolution") { writer.string == target && saved(target) && alice.synced
            && window.attachedSheet == nil && bob.synced && guest.string.contains("Translation on the left") }
        alice.showProjectHistory()
        try await wait("recorded merge") { alice.timeline?.latestMerge == true && alice.timeline?.comparison != nil }
        try require(alice.timeline?.selected?.title == "Merged proof" && alice.timeline?.comparingPrevious == true,
            "The merge is missing its original version")
        if let sheet = window.attachedSheet { capture(sheet, "MergeHistory") }
        alice.sheet = nil
        try await wait("history closed") { window.attachedSheet == nil }
        bob.switchBranch(to: "")
        try await wait("second writer chooses main") {
            !bob.switchingBranch && bob.liveID.isEmpty && bob.synced && bob.sources[id] == target
        }
        alice.setReviewView(.suggestions)
        alice.select(alice.masterID)
        bob.select(bob.masterID)
        output("PASS  Private merge PDF, review cancellation, stale input, protected discussions and repeated conflict resolution")
    }
}
