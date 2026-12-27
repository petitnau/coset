import AppKit
import CosetTypeset
import PDFKit
import SwiftUI

extension QA {
    @MainActor private static func click(_ view: NSView, _ point: NSPoint, twice: Bool = false) {
        let event = NSEvent.mouseEvent(
            with: .leftMouseDown, location: view.convert(point, to: nil),
            modifierFlags: twice ? [] : .command, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: view.window!.windowNumber, context: nil, eventNumber: 1, clickCount: twice ? 2 : 1,
            pressure: 1)!
        view.mouseDown(with: event)
    }

    @MainActor private static func clickPDF(_ pdf: PaperView, _ hit: SyncTeXIndex.Hit, twice: Bool = false) {
        let page = pdf.document!.page(at: hit.page - 1)!
        let point = pdf.convert(NSPoint(x: hit.x + 4, y: page.bounds(for: .mediaBox).maxY - hit.y), from: page)
        click(pdf, point, twice: twice)
    }

    @MainActor private static func completeBuild(_ p: Project, after version: Int) async throws {
        try await wait("current PDF, matching SyncTeX and stable page tiles", timeout: 28) {
            p.pageVersion > version && p.preview?.map?.build.matches(p) == true
                && p.preview?.stack?.staging == nil && p.preview?.stack?.surface.version == -1 && !p.building
        }
    }

    // SwiftUI can construct the preview with no window or size, and attach
    // it several run loops later. Exercise that order deterministically.
    @MainActor private static func checkLateLayout(_ data: Data) async throws {
        let project = Project(root: CosetApp.shared.home.appendingPathComponent("Delayed layout"))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 505),
            styleMask: [.borderless], backing: .buffered, defer: false)
        let initial = PaperStack(project: project)
        window.contentView = initial
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        initial.update(data)
        try await wait("first visible page") { !initial.front.visiblePages.isEmpty }
        try require(initial.front.spot(at: 0.1)?.page == 1, "Fresh preview opened at the end of the document")
        initial.front.magnify(1.5)
        initial.front.place(.init(page: 2, y: 270, fraction: 0.5))
        let reading = initial.front.reading
        project.layout = .source
        window.contentView = NSView()
        project.layout = .split
        let resumed = PaperStack(project: project)
        resumed.update(data)
        try await Task.sleep(nanoseconds: 120_000_000)
        try require(resumed.window == nil && resumed.bounds.isEmpty, "Expected a detached preview")
        window.contentView = resumed
        window.contentView?.layoutSubtreeIfNeeded()
        try await wait("zoom and position after a detached PDF is laid out", timeout: 2) {
            let front = resumed.front
            let spot = front.spot(at: 0.5)
            return !front.reading.fit && abs(front.scaleFactor - reading.scale) < 0.001
                && spot?.page == 2 && abs((spot?.y ?? 0) - 270) < 2
        }
        output("PASS  Delayed PDF attachment retains manual zoom and page position")
        let fresh = PaperStack(project: project)
        fresh.update(data)
        window.contentView = fresh
        fresh.layoutSubtreeIfNeeded()
        try await wait("first page after detached startup", timeout: 2) {
            fresh.front.spot(at: 0.1)?.page == 1
        }
        let source = SourceScrollView(frame: .zero)
        source.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 410, height: 900))
        var placements = 0
        source.whenAttached { placements += 1 }
        fresh.addSubview(source)
        try await Task.sleep(nanoseconds: 80_000_000)
        try require(placements == 0, "Restored a jump into an empty source pane")
        source.setFrameSize(NSSize(width: 410, height: 400))
        try await wait("attached source editor") { placements == 1 }
        source.setFrameSize(NSSize(width: 430, height: 395))
        try await Task.sleep(nanoseconds: 80_000_000)
        try require(placements == 1, "Replayed a source jump after a later resize")
        output("PASS  Fresh PDF starts on page one and source jump waits for a usable viewport")

        // SwiftUI may also construct the PDF search field before the split
        // view joins its window. Its first focus request must survive that.
        project.findingPDF = true
        let search = project.searchPDF
        let bar = NSHostingView(rootView: PaperSearchBar(search: search))
        bar.frame = CGRect(x: 0, y: 0, width: 400, height: 36)
        bar.layoutSubtreeIfNeeded()
        try await wait("detached search field", timeout: 2) { search.field != nil }
        try await Task.sleep(for: .milliseconds(90))
        try require(search.field?.window == nil, "Search field unexpectedly attached")
        window.contentView = bar
        try await wait("PDF search focus after late attachment", timeout: 2) { search.hasFocus }
        search.close()
        output("PASS  PDF search receives focus after delayed attachment")
    }

    @MainActor private static func checkPDFFind(_ p: Project, _ window: NSWindow, _ pdf: PaperView) async throws {
        guard let editor = p.editor, let menu = NSApp.mainMenu?.items.compactMap(\.submenu).first(where: { $0.title == "Edit" }),
              let find = menu.items.first(where: { $0.representedObject as? String == "findPDF" })
        else { throw CosetError("Missing Find in PDF menu") }
        let source = editor.string
        let caret = editor.selectedRange()
        let zoom = pdf.scaleFactor
        let project = CosetApp.shared
        try require(project.validateMenuItem(find), "PDF search unavailable on rendered paper")
        project.menuAction(find)
        let search = p.searchPDF
        try await wait("PDF search field", timeout: 3) {
            search.field?.window === window && p.findingPDF && search.hasFocus
        }
        func key(_ code: UInt16) throws {
            let text = code == 53 ? "\u{1B}" : "\r"
            guard let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: text, charactersIgnoringModifiers: text,
                isARepeat: false, keyCode: code)
            else { throw CosetError("Missing PDF search key event") }
            window.sendEvent(event)
        }
        func type(_ text: String) throws {
            guard let input = search.field?.currentEditor() as? NSTextView, input !== editor else {
                throw CosetError("Find in PDF lost keyboard focus")
            }
            input.insertText(text, replacementRange: NSRange(location: 0, length: input.string.utf16.count))
        }
        func seek(_ text: String, on page: Int, backward: Bool = false) async throws {
            try type(text)
            if backward { search.step(backward: true) } else { try key(36) }
            try await wait("PDF search match for \(text)", timeout: 3) {
                guard let selection = pdf.currentSelection, let first = selection.pages.first,
                      let selected = selection.string?.lowercased()
                else { return false }
                let visible = pdf.convert(selection.bounds(for: first), from: first).intersects(pdf.visibleRect)
                return visible && pdf.document?.index(for: first) == page - 1 && selected.contains(text.lowercased())
            }
        }
        try await seek("LAGRANGE", on: 2)
        try await seek("integers", on: 1)
        try await seek("Lagrange", on: 2, backward: true)
        try await Task.sleep(for: .milliseconds(300))
        capture(window, "FindInPDF")
        try type("no such passage qqq")
        try key(36)
        try key(53)
        try await wait("closed PDF find bar", timeout: 3) { search.field?.window == nil && !p.findingPDF }
        try require(pdf.currentSelection?.string?.isEmpty != false && source == editor.string && editor.selectedRange() == caret,
                    "Closing PDF Find moved or edited the source")
        try require(abs(pdf.scaleFactor - zoom) < 0.001, "PDF Find reset the zoom")
        pdf.turn(to: 1)
        output("PASS  PDF Find, forward and backward wrap, cancellation, unchanged source and zoom")
    }

    @MainActor static func checkReading(_ p: Project, _ window: NSWindow) async throws {
        window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 1200, height: 740)), display: true)
        p.sidebar = false
        let path = "sections/counting.tex"
        try await wait("example, source, references and mapped PDF", timeout: 25) {
            p.preview?.document?.pageCount ?? 0 >= 2 && p.editor != nil && p.references.index != nil
                && p.preview?.map?.build.matches(p) == true
        }
        guard let editor = p.editor, let pdf = p.preview, let chapter = p.byPath(path)?.id,
            let map = pdf.map, let proof = map.index.forward(path, line: 37),
            let corollary = map.index.forward("main.tex", line: 47)
        else { throw CosetError("No split view or proof") }
        guard let sample = p.lastPDF else { throw CosetError("Missing complete paper") }
        try require(pdf.spot(at: 0.1)?.page == 1, "Launched at the end of the paper")
        try await checkLateLayout(sample)
        try await checkPDFFind(p, window, pdf)
        p.select(chapter)
        window.makeFirstResponder(editor)
        try await Task.sleep(nanoseconds: 350_000_000)
        try require(!p.linkScrolling, "Fresh paper should have independent panes")
        let line = (editor.string as NSString).range(of: "For each").location
        guard let rect = editor.position(line) else { throw CosetError("Missing proof") }
        let reference = (editor.string as NSString).range(of: "cor:partition")
        // Start with a real command-click. Reposition even if already visible.
        editor.place(.init(offset: line, fraction: 0.85))
        let source = editor.visibleRect
        let initial = pdf.reading
        pdf.place(.init(page: proof.page, y: proof.y, fraction: 0.5))
        click(editor, CGPoint(x: rect.midX, y: rect.midY))
        try await Task.sleep(nanoseconds: 260_000_000)
        output("85% jump from \(editor.passage(at: line)?.fraction ?? -1) to \(pdf.fraction(proof) ?? -1)")
        try require(
            abs((pdf.fraction(proof) ?? -1) - 0.85) < 0.012 && editor.visibleRect == source,
            "Command-click lost visible height or moved source")
        try require(
            initial.fit == pdf.reading.fit && initial.scale == pdf.scaleFactor
                && abs(initial.origin.x - pdf.reading.origin.x) < 1, "A jump changed zoom or x")
        try captureReading(p, "Jump85")
        let missing = try await checkDisplayJumps(p, editor: editor, pdf: pdf, path: path)
        for failure in missing { output("Missed jump: " + failure) }

        // On a two-page build the proof is close to the document end.
        // Leave enough room below it to align the caret at 50%. The long
        // fixture checks the remaining positions, including 15%.
        let previousScale = pdf.scaleFactor
        pdf.magnify(1.35)
        for height: CGFloat in [0.50, 0.85] {
            editor.place(.init(offset: line, fraction: height))
            editor.setSelectedRange(.init(location: line, length: 0))
            let actual = editor.passage(at: line)!.fraction
            p.jumpToPDF()
            try await Task.sleep(nanoseconds: 150_000_000)
            try require(abs((pdf.fraction(proof) ?? -1) - actual) < 0.01, "Keyboard jump did not use the caret")
            p.select(p.masterID)
            let before = pdf.reading
            clickPDF(pdf, proof, twice: height == 0.50)
            try await Task.sleep(nanoseconds: 250_000_000)
            try require(
                editor.fileID == chapter && editor.row(containing: editor.selectedRange().location) == 36,
                "Cross-file reverse jump")
            try require(
                abs((editor.passage(at: editor.selectedRange().location)?.fraction ?? -1) - actual) < 0.035
                    && pdf.reading == before, "Reverse jump moved the PDF or lost height")
        }
        if initial.fit { pdf.fit() } else { pdf.magnify(previousScale / pdf.scaleFactor) }
        output("PASS  Visible destination, keyboard caret, command-click and cross-file double-click")

        try await wait("reference index") { p.references.index != nil }
        editor.setSelectedRange(NSRange(location: reference.location + 3, length: 0))
        editor.place(.init(offset: reference.location + 3, fraction: 0.66))
        p.references.definition()
        try await wait("source definition") { p.activeID == p.masterID }
        p.references.back()
        try await wait("Go Back to counting") { editor.fileID == chapter && p.references.index != nil }
        try require(editor.selectedRange().location == reference.location + 3, "Go Back moved the caret")
        p.reading.toggleLink()
        let selection = editor.selectedRange()
        let origin = editor.visibleRect
        let focus = window.firstResponder
        try require(p.references.menuPDFDefinition(at: selection.location) != nil, "Missing reference menu")
        p.references.definitionInPDF()
        try await Task.sleep(nanoseconds: 450_000_000)
        try require(
            !p.linkScrolling && pdf.fraction(corollary) != nil && p.defaults.bool(forKey: p.linkScrollingKey),
            "Show Definition did not hold the corollary")
        try require(
            editor.fileID == chapter && editor.selectedRange() == selection && editor.visibleRect == origin
                && window.firstResponder === focus, "Consultation moved the writer")
        try captureReading(p, "HeldCorollary")
        let held = pdf.fraction(corollary)!
        pdf.magnify(1.16)
        try await Task.sleep(nanoseconds: 160_000_000)
        try require(abs((pdf.fraction(corollary) ?? -1) - held) < 0.025, "Zoom lost the held passage")
        pdf.fit()
        try await Task.sleep(nanoseconds: 160_000_000)
        try require(abs((pdf.fraction(corollary) ?? -1) - held) < 0.025, "Fit lost the held passage")
        p.openSuggestions()
        try await Task.sleep(nanoseconds: 280_000_000)
        try require(
            abs((editor.passage(at: selection.location)?.fraction ?? -1) - 0.66) < 0.04
                && p.pane == .discussions && p.sidebar && editor.visibleRect.width < origin.width - 50
                && abs(editor.visibleRect.height - origin.height) < 3 && p.preview === pdf,
            "The discussion sidebar moved the held reference or replaced the PDF")
        p.jumpToPDF()
        try await Task.sleep(nanoseconds: 180_000_000)
        let printed = map.index.forward(path, line: 39)!
        try require(
            abs((pdf.fraction(printed) ?? -1) - 0.66) < 0.04 && !p.linkScrolling,
            "Jump on a reference followed its definition or ignored the discussion sidebar")
        p.closeReview()
        p.sidebar = false
        try await Task.sleep(nanoseconds: 240_000_000)
        try await wait("index before consulting a theorem") { p.references.index != nil }
        p.references.definitionInPDF()
        try await Task.sleep(nanoseconds: 200_000_000)
        let frame = window.frame
        window.setFrame(NSRect(origin: frame.origin, size: NSSize(width: 960, height: 640)), display: true)
        try await Task.sleep(nanoseconds: 350_000_000)
        try require(
            abs((pdf.fraction(corollary) ?? -1) - held) < 0.025
                && abs((editor.passage(at: selection.location)?.fraction ?? -1) - 0.66) < 0.05,
            "Window resize or rewrapping moved a reading position")
        window.setFrame(frame, display: true)
        try await Task.sleep(nanoseconds: 260_000_000)
        output("PASS  Discussion sidebar, unequal content areas, narrow split and printed reference while held")
        let version = p.pageVersion
        let change = (editor.string as NSString).range(of: "For each")
        editor.replace(change, with: "For every")
        try await completeBuild(p, after: version)
        try require(
            abs((p.preview?.fraction(corollary) ?? -1) - held) < 0.025,
            "Typing moved the held PDF")
        try await wait("saved local proof") { !p.dirty && p.isConnected }
        let beforeReflow = p.pageVersion
        let main = p.root.appendingPathComponent("main.tex")
        let prior = try String(contentsOf: main, encoding: .utf8)
        let text = prior.replacingOccurrences(
            of: "\\begin{corollary}\\label{cor:partition}",
            with: "\\newpage\n\\vspace*{120pt}\n\\begin{corollary}\\label{cor:partition}")
        try text.write(to: main, atomically: true, encoding: .utf8)
        p.saveNow()
        try await wait("the page break is private") { p.externalChanges.count == 1 }
        try require(p.pageVersion == beforeReflow && p.sources[p.masterID] == prior
                    && abs((p.preview?.fraction(corollary) ?? -1) - held) < 0.025,
                    "Unreviewed source changed the preview or moved its reading position")
        try await approveOutside(p)
        try await completeBuild(p, after: beforeReflow)
        guard let next = p.preview, let index = next.map?.index,
            let reflowed = index.forward("main.tex", line: 49), let moved = next.fraction(reflowed)
        else { throw CosetError("Held corollary disappeared after an external edit") }
        output("Corollary moved from page \(corollary.page) to \(reflowed.page), fractions \(held), \(moved)")
        try require(
            reflowed.page > corollary.page && abs(moved - held) < 0.025,
            "Held statement moved after a page break")
        p.reading.toggleLink()
        try await Task.sleep(nanoseconds: 180_000_000)
        guard let updated = index.forward(path, line: 37),
            let at = editor.passage(at: editor.selectedRange().location)
        else { throw CosetError("Updated proof not found") }
        try require(
            p.linkScrolling && abs((next.fraction(updated) ?? -1) - at.fraction) < 0.03,
            "Relinking lost the updated argument or the link choice")
        output("PASS  Definition, source Back, typing, fit, zoom, reflow and relinking")
        let reversals = try await checkLongReading(p, window, chapter: chapter)
        try require((missing + reversals).isEmpty, (missing + reversals).joined(separator: "\n"))
    }

    // Explicit jumps should keep working where the glyph index has no row.
    // Use the previous live SyncTeX lookup as an independent reference, on
    // a stable completed build. Never require that scrolling launch a tool.
    @MainActor private static func checkDisplayJumps(
        _ p: Project, editor: SourceView, pdf: PaperView, path: String
    ) async throws -> [String] {
        guard let file = p.result?.pdfFile, let clip = pdf.readingClip else {
            throw CosetError("Missing complete example PDF")
        }
        var failures = [String]()
        for token in ["(13)H=", "\\includegraphics"] {
            let offset = (editor.string as NSString).range(of: token).location
            try require(offset != NSNotFound, "Missing sample token \(token)")
            let line = editor.row(containing: offset) + 1
            let info: [String: String] = await withCheckedContinuation { resume in
                p.typesetter.synctex(
                    ["view", "-i", "\(line):5:./\(path)", "-o", file.lastPathComponent],
                    in: file.deletingLastPathComponent()
                ) { resume.resume(returning: $0) }
            }
            guard let page = Int(info["Page"] ?? ""), let y = Double(info["y"] ?? ""),
                let box = editor.position(offset)
            else { throw CosetError("No reference location for \(token)") }
            editor.place(.init(offset: offset, fraction: 0.50))
            pdf.place(.init(page: 1, y: 120, fraction: 0.25))
            let point = CGPoint(x: box.midX, y: box.midY)
            let fraction = editor.visibleFraction(at: point)
            p.notice = ""
            click(editor, point)
            do {
                try await wait("alignment of \(token)", timeout: 2) {
                    guard let target = pdf.coordinate(page: page, y: y) else { return false }
                    return abs(target - Viewport(clip).coordinate(fraction)) * pdf.scaleFactor < 18
                }
            } catch {
                failures.append("\(path):\(line) expected page \(page), y \(y). \(p.notice)")
            }
        }
        return failures
    }

    /// Advance the same frame callback used by the display link, with exact
    /// two-point input in each direction. Native scroll notifications and
    /// display timing are exercised separately in checkLongReading.
    @MainActor private static func checkScrollMotion(
        _ p: Project, editor: SourceView, pdf: PaperView, map: ReadingMap, path: String, anchor: Int
    ) async throws {
        let sample = (editor.string as NSString).range(of: "Observation 5.").location
        guard let source = editor.readingClip, let paper = pdf.readingClip,
            let sampleBox = editor.position(sample), let box = editor.position(anchor),
            let sampleHit = map.index.forward(path, line: editor.row(containing: sample) + 1),
            let samplePDF = pdf.coordinate(page: sampleHit.page, y: sampleHit.y)
        else { throw CosetError("No matching paragraph for linked scroll") }
        for side in [ReadingCoordinator.Side.source, .pdf] {
            let (driver, follower) = side == .source ? (source, paper) : (paper, source)
            let begin =
                (side == .source ? source.convert(sampleBox, from: editor).midY : samplePDF)
                - driver.bounds.height / 2
            let step = (driver.isFlipped ? 2 : -2) * driver.bounds.height / driver.frame.height
            let scale = (follower.isFlipped ? 1 : -1) * follower.frame.height / follower.bounds.height
            func move(to y: CGFloat) -> CGFloat {
                p.reading.input(side)
                driver.scroll(to: CGPoint(x: driver.bounds.minX, y: y))
                p.reading.moved(side)
                p.reading.drainFollowFrame()
                return follower.bounds.minY * scale
            }
            let start = ProcessInfo.processInfo.systemUptime
            let points = (0...850).map { move(to: begin + CGFloat($0) * step) }
            let motion = zip(points.dropFirst(), points).map { $0 - $1 }
            let backwards = (0...850).reversed().map { move(to: begin + CGFloat($0) * step) }
            let returning = zip(backwards, backwards.dropFirst()).map { $0 - $1 }
            let delta = zip(backwards.reversed(), points).map { abs($0 - $1) }.max()!
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            let both = motion + returning
            let reversals = both.filter { $0 < -0.5 }.count
            output(
                "Motion from \(side) in \(elapsed)s, \(both.count) steps, total \(motion.reduce(0, +)), "
                    + "worst \(both.min()!) ... \(both.max()!), backwards \(reversals), retrace error \(delta)")
            try require(
                motion.reduce(0, +) > 400 && both.min()! >= -0.5 && both.max()! < 9 && delta < 1.5,
                "Linked scroll jumped, reversed or drifted across wraps or page boundaries from \(side)")

            editor.place(.init(offset: anchor, fraction: 0.85))
            click(editor, CGPoint(x: box.midX, y: box.midY))
            try await Task.sleep(nanoseconds: 120_000_000)
            let y = follower.bounds.minY * scale
            let movement = move(to: driver.bounds.minY + step) - y
            output("Motion from \(side) immediately after 85% jump was \(movement) points")
            try require(movement >= -0.5 && movement < 9, "Recentred abruptly after an explicit jump")
        }
        try checkZoomedPageGap(p, editor: editor, pdf: pdf, map: map, path: path, from: sampleHit.line)
    }

    @MainActor private static func checkZoomedPageGap(
        _ p: Project, editor: SourceView, pdf: PaperView, map: ReadingMap, path: String, from line: Int
    ) throws {
        let rows = map.index.scrollRows(path)
        let saved = pdf.reading
        p.reading.cancel()
        defer {
            p.reading.cancel()
            pdf.align(to: saved)
        }
        pdf.magnify(5.5 / pdf.scaleFactor)
        guard let source = editor.readingClip, let paper = pdf.readingClip,
            let pair = zip(rows, rows.dropFirst()).first(where: { $0.line >= line && $0.page < $1.page }),
            let a = pdf.coordinate(page: pair.0.page, y: pair.0.y),
            let b = pdf.coordinate(page: pair.1.page, y: pair.1.y)
        else { throw CosetError("No page gap to test") }
        let step = (paper.isFlipped ? 2 : -2) * paper.bounds.height / paper.frame.height
        let paperOffset = Viewport(paper).coordinate(p.reading.followFraction) - paper.bounds.minY
        let steps = Int((b - a) / step)
        try require(steps > 200, "Zoomed page break should span hundreds of points")
        var previous: CGFloat?
        var largest: CGFloat = 0
        var stalled = 0
        var longest = 0
        for i in -10...steps + 10 {
            p.reading.input(.pdf)
            paper.scroll(to: .init(x: paper.bounds.minX, y: a - paperOffset + CGFloat(i) * step))
            p.reading.moved(.pdf)
            p.reading.drainFollowFrame()
            let now = source.bounds.minY * (source.isFlipped ? 1 : -1)
            if let previous {
                largest = max(largest, abs(now - previous))
                stalled = abs(now - previous) < 0.01 ? stalled + 1 : 0
                longest = max(longest, stalled)
            }
            previous = now
        }
        output("PDF page gap at 550% over \(steps) steps, longest pause \(longest), largest change \(largest)")
        try require(largest < 9 && longest < 20, "Lost the source in a zoomed page margin")
    }

    @MainActor private static func checkLongReading(_ p: Project, _ window: NSWindow, chapter: String)
        async throws -> [String]
    {
        guard let editor = p.editor, let path = p.file(chapter)?.path else { throw CosetError("No editor") }
        let long = (1...300)
            .map { i in
                i == 150
                    ? "Calculation 150. " + String(repeating: "Take another left coset of $H$ in $G$. ", count: 6)
                    : "Calculation \(i). The cosets are disjoint."
            }
            .joined(separator: "\n\n")
        let version = p.pageVersion
        let labels = "\n\\label{qa:double}\\label{qa:double}\n\\ref{qa:double} and \\ref{qa:missing}.\n"
        let prose = (1...30)
            .map { i in
                let body = String(
                    repeating: "Each element belongs to exactly one left coset of $H$ in $G$. ", count: i % 6 + 1)
                return "Observation \(i). " + body + "\nThe claim follows.\nSo does the converse.\n"
                    + (i % 4 == 0 ? "\\[ xH = yH \\iff x^{-1}y \\in H. \\]\n% A note for the author.\n" : "")
            }
            .joined(separator: "\n")
        editor.replace(
            NSRange(location: editor.string.utf16.count, length: 0), with: "\n\n" + long + labels + "\n" + prose)
        try await completeBuild(p, after: version)
        guard let pdf = p.preview, let map = pdf.map, let clip = pdf.readingClip,
            let source = editor.readingClip
        else { throw CosetError("Long paper has no map") }
        try await wait("duplicate reference index") { p.references.index?.definitions("qa:double").count == 2 }
        let viewBefore = pdf.reading
        for label in ["qa:double", "qa:missing"] {
            let argument = (editor.string as NSString).range(of: label, options: .backwards)
            p.references.definitionInPDF(at: argument.location + 3)
            try require(
                p.linkScrolling && pdf.reading == viewBefore && p.notice.contains(label),
                "Guessed a location for \(label)")
        }
        p.notice = ""
        let at = (editor.string as NSString).range(of: "Calculation 145.").location
        let row = editor.row(containing: at) + 1
        guard let hit = map.index.forward(path, line: row), let box = editor.position(at),
            let other = map.index.forward(path, line: row + 60)
        else { throw CosetError("Missing calculation") }
        try require(map.index.pageCount > 8, "The long fixture is too short")
        p.reading.toggleLink()
        for height: CGFloat in [0.15, 0.50, 0.85] {
            pdf.magnify(1.07)
            editor.place(.init(offset: at, fraction: height))
            click(editor, CGPoint(x: box.midX, y: box.midY))
            try await Task.sleep(nanoseconds: 120_000_000)
            let forward = pdf.fraction(hit) ?? -1
            try require(abs(forward - height) < 0.015, "Forward \(height) became \(forward)")
            editor.place(.init(offset: at, fraction: 1 - height))
            clickPDF(pdf, hit)
            try await Task.sleep(nanoseconds: 130_000_000)
            let reverse = editor.passage(at: editor.selectedRange().location)?.fraction ?? -1
            try require(abs(reverse - height) < 0.025, "Reverse \(height) became \(reverse)")
            output("Placement \(height), forward \(forward), reverse \(reverse)")
        }
        let wrapped = (editor.string as NSString).range(of: "Calculation 150.").location + 175
        editor.place(.init(offset: wrapped, fraction: 0.69))
        editor.setSelectedRange(.init(location: wrapped, length: 0))
        let longRow = editor.row(containing: wrapped) + 1
        let span = map.index.range(path, line: longRow)!
        let progress = Double(wrapped - span.location) / Double(span.length)
        guard let wrappedHit = map.index.forward(path, line: longRow, progress: progress),
            let first = map.index.forward(path, line: longRow)
        else { throw CosetError("Wrapped row missing") }
        p.jumpToPDF()
        try await Task.sleep(nanoseconds: 150_000_000)
        try require(
            wrappedHit.y != first.y && abs((pdf.fraction(wrappedHit) ?? -1) - 0.69) < 0.02,
            "Jumped to the first fragment of a wrapped line")

        var deliveries = [() -> Void]()
        p.reading.deferJump = { deliveries.append($0) }
        p.reading.toPDF(offset: at, fraction: 0.16)
        let otherOffset = map.index.range(path, line: other.line)!.location
        p.reading.toPDF(offset: otherOffset, fraction: 0.78)
        p.reading.deferJump = nil
        try require(deliveries.count == 2, "Jump was not deferred")
        deliveries[1]()
        let latest = pdf.reading
        deliveries[0]()
        try require(pdf.reading == latest && abs((pdf.fraction(other) ?? -1) - 0.78) < 0.025, "Late jump won")
        p.reading.toggleLink()
        // Send ordinary Page Down and Page Up through this app's own event
        // queue. The scroll view can handle these before NSTextView does.
        window.makeFirstResponder(editor)
        editor.setSelectedRange(.init(location: at, length: 0))
        editor.place(.init(offset: at, fraction: 0.5))
        pdf.reveal(hit, at: 0.5)
        for (key, code, sign) in [("\u{f72d}", UInt16(121), 1.0), ("\u{f72c}", UInt16(116), -1.0)] {
            let from = source.bounds.minY
            let pageFrom = clip.bounds.minY
            let pageSign = clip.isFlipped ? sign : -sign
            let count = p.reading.followCount
            let inputs = p.reading.inputCount
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .function,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code)!
            NSApp.postEvent(event, atStart: false)
            do {
                try await wait("keyboard paging in both panes") {
                    (source.bounds.minY - from) * sign > 120 && (clip.bounds.minY - pageFrom) * pageSign > 10
                        && p.reading.inputCount > inputs && p.reading.followCount > count && p.reading.leader == .source
                }
            } catch {
                output("Page key \(code), window key \(window.isKeyWindow), editor focused \(window.firstResponder === editor), "
                       + "link \(p.linkScrolling), vim \(editor.vim.enabled), "
                       + "source \(source.bounds.minY - from) at \(from), height \(editor.frame.height), "
                       + "PDF \(clip.bounds.minY - pageFrom), inputs \(p.reading.inputCount - inputs), "
                       + "follows \(p.reading.followCount - count), source leads \(p.reading.leader == .source)")
                throw error
            }
            try await Task.sleep(nanoseconds: 420_000_000)
            try require(window.firstResponder === editor, "Keyboard paging moved focus out of the source")
        }
        output("PASS  Page Down and Page Up lead from source")
        let settings = VimSettings.shared
        let prior = settings.enabled
        defer { settings.activate(prior) }
        settings.activate(true)
        try await Task.sleep(nanoseconds: 100_000_000)
        window.makeFirstResponder(editor)
        editor.setSelectedRange(.init(location: at, length: 0))
        editor.place(.init(offset: at, fraction: 0.5))
        let start = source.bounds.minY
        let beforeVim = p.reading.followCount
        func pressControl(_ key: String) {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .control,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0)!
            editor.keyDown(with: event)
        }
        pressControl("d")
        try await Task.sleep(nanoseconds: 550_000_000)
        try require(
            source.bounds.minY > start + 100 && p.reading.followCount > beforeVim,
            "Ctrl-D did not move both panes")
        pressControl("u")
        try await Task.sleep(nanoseconds: 550_000_000)
        try require(
            abs(source.bounds.minY - start) < 40 && p.reading.leader == .source,
            "Ctrl-U did not return to the calculation")
        let ref = (editor.string as NSString).range(of: "cor:partition")
        editor.setSelectedRange(.init(location: ref.location + 2, length: 0))
        let priorMode = editor.vim.mode
        let priorSelection = editor.selectedRange()
        p.references.definitionInPDF()
        try await Task.sleep(nanoseconds: 240_000_000)
        try require(
            !p.linkScrolling && editor.vim.mode == priorMode && editor.selectedRange() == priorSelection,
            "Consultation changed Vim mode or insertion point")
        p.reading.toggleLink()
        settings.activate(prior)
        try await Task.sleep(nanoseconds: 250_000_000)
        output("PASS  Missing and ambiguous labels, Vim Ctrl-D/Ctrl-U, held definition preserves Normal mode")
        let selection = editor.selectedRange()
        window.makeFirstResponder(editor)
        let focus = window.firstResponder
        let before = p.reading.followCount
        let inputs = p.reading.inputCount
        func scroll(_ side: ReadingCoordinator.Side, to y: CGFloat) {
            let view = side == .source ? source : clip
            let scroll = view.enclosingScrollView!
            NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
            view.scroll(to: CGPoint(x: view.bounds.minX, y: y))
            scroll.reflectScrolledClipView(view)
            NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        }
        for i in 0..<60 { scroll(.source, to: box.midY - source.bounds.height * 0.5 - Double(59 - i)) }
        try await Task.sleep(nanoseconds: 180_000_000)
        try require(
            abs((pdf.fraction(hit) ?? -1) - 0.5) < 0.06 && p.reading.followCount == before + 1
                && p.reading.inputCount >= inputs + 60,
            "Burst was not coalesced or the PDF did not follow source")
        let destination = pdf.coordinate(page: other.page, y: other.y)! - clip.bounds.height * 0.5
        scroll(.pdf, to: destination)
        try require(!p.reading.input(.source, momentum: true), "Old momentum took over")
        try await Task.sleep(nanoseconds: 220_000_000)
        try require(
            abs((editor.passage(at: otherOffset)?.fraction ?? -1) - 0.5) < 0.07,
            "Source did not follow the PDF")
        try require(
            window.firstResponder === focus && editor.selectedRange() == selection
                && p.reading.followCount == before + 2 && p.reading.leader == .pdf,
            "Echo, focus or selection change")
        // A series of small downward movements within the same paragraph
        // must never scroll the other pane backwards. Compare visual motion
        // in each clip's own coordinates. Allow a point of rounding.
        let initialY = clip.bounds.minY
        let firstSourceY = source.bounds.minY
        var priorY: CGFloat = 0
        var reversals = [String]()
        for delta: CGFloat in [3, 6, 9, 12, 15, 18, 21, 24] {
            let count = p.reading.followCount
            scroll(.pdf, to: initialY + delta * (clip.isFlipped ? 1 : -1))
            try await wait("follow small forward scroll") { p.reading.followCount > count }
            let movement = (source.bounds.minY - firstSourceY) * (source.isFlipped ? 1 : -1)
            if movement < priorY - 1 {
                reversals.append("PDF down \(delta), source reversed from \(priorY) to \(movement)")
            }
            priorY = movement
        }
        try require(priorY > 1, "Source did not follow forward PDF motion.")
        for failure in reversals { output(failure) }
        let count = p.reading.followCount
        let startY = source.bounds.minY
        let tick = ProcessInfo.processInfo.systemUptime
        for i in 1...64 {
            scroll(.source, to: startY + CGFloat(i) * 2)
            try await Task.sleep(nanoseconds: 7_000_000)
        }
        let duration = ProcessInfo.processInfo.systemUptime - tick
        try await Task.sleep(nanoseconds: 170_000_000)
        let frames = p.reading.followCount - count
        output("Delivered \(frames) linked frames for 64 events over \(duration)s")
        try require(frames > 0 && frames <= 64 && p.reading.leader == .source, "Frame loss or echo")
        try await checkScrollMotion(p, editor: editor, pdf: pdf, map: map, path: path, anchor: at)
        // Use the short, evenly spaced paragraphs well beyond the clicked
        // page. Recentring instead of following the clicked height puts the
        // opposite pane several lines away at this source/PDF scale.
        for height: CGFloat in [0.2, 0.8] {
            if height < 0.5 {
                editor.place(.init(offset: at, fraction: height))
                click(editor, CGPoint(x: box.midX, y: box.midY))
            } else {
                pdf.reveal(hit, at: height)
                clickPDF(pdf, hit)
            }
            try await wait("use the clicked height for following") { abs(p.reading.followFraction - height) < 0.02 }
            let chosen = p.reading.followFraction
            let originalSelection = editor.selectedRange()
            scroll(.source, to: box.midY - source.bounds.height * height + source.bounds.height)
            try await Task.sleep(nanoseconds: 200_000_000)
            guard let target = editor.position(otherOffset), let point = pdf.coordinate(page: hit.page, y: hit.y)
            else { throw CosetError("Lost target for linked scrolling") }
            scroll(.source, to: target.midY - source.bounds.height * chosen)
            p.reading.drainFollowFrame()
            let forward = pdf.fraction(other) ?? -1
            let goal = Viewport(clip).origin(point, at: chosen)
            scroll(.pdf, to: goal.y)
            p.reading.drainFollowFrame()
            let reverse = editor.passage(at: at)?.fraction ?? -1
            output("Linked at \(chosen) beyond clicked page, forward \(forward), reverse \(reverse)")
            try require(
                abs(forward - chosen) < 0.05 && abs(reverse - chosen) < 0.05
                    && editor.selectedRange() == originalSelection,
                "Scrolling lost the chosen height or moved the caret")
        }
        let unchanged = editor.visibleRect
        let top =
            clip.constrainBoundsRect(
                clip.bounds.offsetBy(dx: 0, dy: clip.isFlipped ? -1_000_000 : 1_000_000)
            )
            .minY
        scroll(.pdf, to: top)
        try await Task.sleep(nanoseconds: 160_000_000)
        try require(editor.fileID == chapter && editor.visibleRect == unchanged, "Following crossed into main.tex")
        p.reading.toggleLink()
        scroll(.source, to: box.midY - source.bounds.height * 0.5)
        try await Task.sleep(nanoseconds: 100_000_000)
        try require(
            abs(pdf.reading.origin.y - top) < 2 && !p.linkScrolling && p.reading.followFraction == 0.5
                && !p.defaults.bool(forKey: p.linkScrollingKey),
            "Unlinking moved the PDF or kept an old follow height")
        click(editor, CGPoint(x: box.midX, y: box.midY))
        try await Task.sleep(nanoseconds: 150_000_000)
        try require(!p.linkScrolling && pdf.fraction(hit) != nil, "Explicit jump ignored while held")
        editor.setSelectedRange(.init(location: 0, length: 0))
        editor.place(.init(offset: otherOffset, fraction: 0.5))
        p.reading.toggleLink()
        try await Task.sleep(nanoseconds: 150_000_000)
        try require(
            p.linkScrolling && abs((pdf.fraction(other) ?? -1) - 0.5) < 0.06,
            "Relinking followed an invisible caret")
        var delayed: (() -> Void)?
        p.reading.deferJump = { delayed = $0 }
        let stable = pdf.reading
        p.reading.toPDF(offset: at, fraction: 0.33)
        p.setReviewView(.original)
        delayed?()
        try require(pdf.reading == stable, "Delayed jump crossed editions")
        p.setReviewView(.suggestions)
        p.reading.toPDF(offset: at, fraction: 0.33)
        p.select(p.masterID)
        delayed?()
        try require(pdf.reading == stable, "Delayed jump crossed source files")
        p.select(chapter)
        p.reading.deferJump = nil
        editor.place(.init(offset: otherOffset, fraction: 0.5))
        let pair = (pdf.reading, editor.visibleRect)
        p.reading.toggleLink()
        try require(pdf.reading == pair.0 && editor.visibleRect == pair.1, "Unlink moved a viewport")
        output(
            "PASS  \(map.index.pageCount) pages, wrapping, out-of-order jumps, 60:1 scroll coalescing, takeover, no echo or focus change"
        )

        p.layout = .source
        try await Task.sleep(nanoseconds: 300_000_000)
        p.layout = .split
        try await wait("restored PDF") { p.preview?.document != nil && p.preview?.window != nil }
        try await Task.sleep(nanoseconds: 260_000_000)
        output(
            "Restored split, expected \(pair.0), got \(String(describing: p.preview?.reading)), fraction \(p.preview?.fraction(other) ?? -1)"
        )
        try require(abs((p.preview?.fraction(other) ?? -1) - 0.5) < 0.07, "Split view lost PDF position")
        p.layout = .paper
        try await Task.sleep(nanoseconds: 300_000_000)
        p.layout = .split
        try await Task.sleep(nanoseconds: 420_000_000)
        guard let current = p.editor, let visible = p.preview else { throw CosetError("Missing panes") }
        try require(
            current.fileID == chapter && current.passage(at: otherOffset) != nil,
            "Split view lost the visible source passage")
        let oldVersion = p.pageVersion
        let endBefore = current.string.utf16.count
        // Change the end of the paper, then deliberately scroll after
        // staging has begun. The old PDF must remain usable throughout.
        var latestFront: PaperView.Reading?
        visible.stack?.onStage = { front in
            front.stack?.onStage = nil
            front.place(.init(page: hit.page, y: hit.y, fraction: 0.38))
            latestFront = front.reading
        }
        current.replace(.init(location: endBefore, length: 0), with: "\nA final observation.\n")
        try await completeBuild(p, after: oldVersion)
        guard let fresh = p.preview, let finalReading = latestFront else {
            throw CosetError("No live PDF after staging")
        }
        try require(
            abs((fresh.fraction(hit) ?? -1) - 0.38) < 0.025
                && abs(fresh.reading.origin.x - finalReading.origin.x) < 1.5,
            "Late PDF swap overrode the most recent reading position")
        output("PASS  Scrolled the front PDF during a staged replacement")
        let good = fresh.reading
        let last = fresh.displayed
        let end = current.string.utf16.count
        let bad = "\\unknownCosetTestCommand\n"
        current.replace(.init(location: end, length: 0), with: bad)
        try await wait("failed build", timeout: 24) { !p.building && p.result?.pdf == nil && p.result != nil }
        try require(
            p.preview === fresh && fresh.displayed == last && fresh.reading == good,
            "Failed build discarded the previous view")
        let failed = p.pageVersion
        current.replace(.init(location: end, length: bad.utf16.count), with: "")
        try await completeBuild(p, after: failed)
        try require(p.preview?.fraction(hit) != nil, "Recovery did not preserve the visible page")
        guard let recovered = p.preview, let restoredMap = recovered.map,
            let pausedTarget = restoredMap.index.forward(path, line: row + 60)
        else {
            throw CosetError("No map after recovery")
        }
        p.toggleLive()
        try require(!p.live && restoredMap.build.matches(p), "Pausing an unchanged PDF invalidated its map")
        p.reading.toPDF(offset: otherOffset, fraction: 0.45)
        try await Task.sleep(nanoseconds: 230_000_000)
        try require(
            abs((recovered.fraction(pausedTarget) ?? -1) - 0.45) < 0.025,
            "Could not jump in a current paused PDF")
        // A newly constructed editor can have zero bounds for several
        // run loops. Check that the gesture survives that interval and that
        // an older saved position never comes back over the explicit jump.
        for height: CGFloat in [0.45, 0.78, 0.20] {
            p.layout = .paper
            try await Task.sleep(nanoseconds: 320_000_000)
            recovered.reveal(pausedTarget, at: height)
            let seen = recovered.fraction(pausedTarget) ?? -1
            clickPDF(recovered, pausedTarget)
            try await wait("explicit reverse jump from PDF-only mode at \(height)") {
                guard p.layout == .split, let target = p.editor, target.window != nil else { return false }
                return target.row(containing: target.selectedRange().location) + 1 == pausedTarget.line
                    && abs((target.passage(at: target.selectedRange().location)?.fraction ?? -1) - seen) < 0.025
            }
            try await Task.sleep(nanoseconds: 130_000_000)
            guard let target = p.editor, let place = target.passage(at: target.selectedRange().location) else {
                throw CosetError("Lost reverse jump after source layout")
            }
            try require(abs(place.fraction - seen) < 0.025, "Late source layout changed the jump height")
        }
        output(
            "PASS  Split, source-only and PDF-only, stale file and edition lookups, paused PDF, failure and recovery"
        )
        return reversals
    }
}
