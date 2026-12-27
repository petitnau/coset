import AppKit

/// Clipped to the viewport, independent of horizontal scrolling and soft
/// wraps. Nothing is attached to NSTextStorage or the user's undo stack.
final class LineAuthorRuler: NSRulerView, NSViewToolTipOwner {
    private weak var source: SourceView?
    private(set) var enabled = false
    private(set) var ready = false
    private var lines = [[Int]]()
    private var revisions = [Int: LineContribution]()
    private var file = ""
    private var marker = ""
    private var rules = ""
    private var through = 0
    private var connected = false
    private var cursorLine = 0
    private var generation = 0
    private var work: DispatchWorkItem?
    private var pending = false
    private var reading = false
    private var retries = 0
    private var problem = ""
    private var trackingToolTip: NSView.ToolTipTag?

    init(scroll: NSScrollView, source: SourceView) {
        self.source = source
        super.init(scrollView: scroll, orientation: .verticalRuler)
        clipsToBounds = true
        clientView = source
        ruleThickness = 113
        reservedThicknessForMarkers = 0
        reservedThicknessForAccessoryView = 0
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp("Inspect the edit that contributed text to the current line.")
        let clip = scroll.contentView
        clip.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(scrollChanged), name: NSView.boundsDidChangeNotification, object: clip)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Line authors require a source view") }
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }
    @objc private func scrollChanged() {
        if enabled { needsDisplay = true }
    }

    func synchronize(visible: Bool) {
        guard let source, let p = source.project else { return }
        guard visible else {
            if enabled {
                enabled = false
                reset()
            }
            return
        }
        let newRules = p.status.str("rules")
        if !enabled || file != source.fileID || rules != newRules || p.isConnected != connected {
            reset()
            file = source.fileID
            enabled = true
            rules = newRules
            connected = p.isConnected
            pending = true
        }
        let newMarker = p.file(file)?.revision ?? ""
        if marker != newMarker {
            marker = newMarker
            invalidate()
        }
        // A receipt can arrive later than the text, for example on reconnect.
        let order = p.sync.int("historyThrough")
        if through != order {
            through = order
            pending = true
        }
        if cursorLine != p.line {
            cursorLine = p.line
            needsDisplay = true
        }
        schedule()
    }

    private func reset() {
        invalidate()
        file = ""
        lines.removeAll()
        revisions.removeAll()
        pending = false
    }

    private func invalidate() {
        generation += 1
        work?.cancel()
        work = nil
        ready = false
        retries = 0
        pending = true
        problem = ""
        needsDisplay = true
    }

    func textChanged(rows: ClosedRange<Int>?) {
        guard enabled, let source else { return }
        invalidate()
        // Keep the surrounding gutter still during typing. Never allow
        // navigation until the service confirms the current file stamp.
        if let rows, file == source.fileID, rows.upperBound < lines.count,
            source.starts.count - lines.count + rows.count > 0
        {
            let count = source.starts.count - lines.count + rows.count
            lines.replaceSubrange(rows, with: repeatElement([], count: count))
        } else {
            lines.removeAll()
            revisions.removeAll()
        }
        synchronize(visible: true)
    }

    private func schedule() {
        guard enabled, connected, pending, !reading, work == nil, !file.isEmpty,
            let p = source?.project, p.activeID == file, p.unsent == 0
        else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.work = nil
            self?.read()
        }
        work = item
        let delay = lines.isEmpty && retries == 0 ? 0.04 : 0.22
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func read() {
        guard enabled, pending, let source, let p = source.project, p.isConnected,
            p.activeID == file, p.editor === source, p.unsent == 0
        else { return }
        let ticket = generation
        pending = false
        reading = true
        p.service.send(["op": "blame", "id": file]) { [weak self, weak p, weak source] reply in
            guard let self else { return }
            self.reading = false
            defer { self.schedule() }
            guard self.enabled, let source, let p, self.generation == ticket, p.editor === source,
                p.activeID == self.file, source.fileID == self.file
            else { return }
            do {
                let result = try reply.get()
                let files = try p.replica.entries(rules: p.status.str("rules"))
                guard p.unsent == 0, self.rules == p.status.str("rules"),
                    files.first(where: { $0.id == self.file })?.revision == result.str("stamp")
                else {
                    self.ready = false
                    self.retries += 1
                    if self.retries > 3 { throw CosetError("The source changed while reading its history.") }
                    self.pending = true
                    return
                }
                guard let approved = result["lines"] as? [[Int]] else {
                    throw CosetError("Line authors are unavailable for this source.")
                }
                let lines = p.activeReview?.approvedLines(approved, starts: source.starts) ?? approved
                guard lines.count == source.starts.count else {
                    throw CosetError("Line authors don’t match the current file.")
                }
                var revisions = [Int: LineContribution]()
                for entry in result.array("revisions") {
                    let credit = LineContribution(entry)
                    revisions[credit.revision] = credit
                }
                self.lines = lines
                self.revisions = revisions
                self.problem = ""
                self.retries = 0
                self.ready = true
            } catch {
                self.lines.removeAll()
                self.problem = error.localizedDescription
                self.ready = false
            }
            self.needsDisplay = true
        }
    }

    func contributions(at row: Int) -> [LineContribution] {
        guard ready, lines.indices.contains(row) else { return [] }
        return lines[row].compactMap { revisions[$0] }
    }

    override func accessibilityLabel() -> String? {
        let names = contributions(at: cursorLine - 1).map { $0.author.title }.joined(separator: ", ")
        return names.isEmpty ? "Line authors" : "Line \(cursorLine), \(names)"
    }

    override func accessibilityPerformPress() -> Bool {
        inspectCurrentLine()
    }

    @discardableResult func inspectCurrentLine() -> Bool {
        guard let source else { return false }
        let row = source.row(containing: source.selectedRange().location)
        guard !contributions(at: row).isEmpty, let rect = source.position(source.starts[row]) else {
            source.project?.notify(ready ? "No recorded author for this line." : "Reading line authors…")
            return false
        }
        let y = min(bounds.maxY - 5, max(bounds.minY + 5, convert(rect, from: source).midY))
        inspect(row: row, at: CGPoint(x: bounds.midX, y: y))
        return true
    }

    private func row(at point: NSPoint) -> Int? {
        guard let source, bounds.contains(point) else { return nil }
        let y = source.convert(point, from: self).y
        guard y >= source.textContainerOrigin.y else { return nil }
        let offset = source.characterIndexForInsertion(at: CGPoint(x: source.textContainerOrigin.x, y: y))
        guard offset != NSNotFound else { return nil }
        let row = source.row(containing: offset)
        guard let r = source.position(source.starts[row]), y >= r.minY,
            row + 1 < source.starts.count || y <= (source.position(source.textStorage?.length ?? 0)?.maxY ?? r.maxY)
        else { return nil }
        return row
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
        if let trackingToolTip { removeToolTip(trackingToolTip) }
        trackingToolTip = addToolTip(bounds, owner: self, userData: nil)
    }

    func view(
        _ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
        userData: UnsafeMutableRawPointer?
    ) -> String {
        if !problem.isEmpty { return problem + " Click to retry." }
        guard ready else { return "Waiting for the local history." }
        guard let row = row(at: point) else { return "" }
        let entries = contributions(at: row)
        if entries.isEmpty { return "No author information for this line." }
        var text = "Text on line \(row + 1)\n" + entries.map(\.title).joined(separator: "\n")
        if entries.contains(where: { $0.author.username.isEmpty }) {
            text += "\nA session identifies edits with no recorded username."
        }
        return text + "\nClick to inspect the edit in File History."
    }

    override func mouseDown(with event: NSEvent) {
        if !problem.isEmpty {
            invalidate()
            schedule()
            return
        }
        let point = convert(event.locationInWindow, from: nil)
        guard let row = row(at: point) else { return }
        inspect(row: row, at: point)
    }

    private func inspect(row: Int, at point: NSPoint) {
        guard let source, let p = source.project, p.activeID == file, p.unsent == 0, ready else { return }
        let entries = contributions(at: row)
        guard let first = entries.first else { return }
        if entries.count == 1 {
            p.showHistory(file, revision: first.revision)
            return
        }
        contributorMenu(row: row).popUp(positioning: nil, at: point, in: self)
    }

    func contributorMenu(row: Int) -> NSMenu {
        let menu = NSMenu(title: "Contributors to line \(row + 1)")
        menu.addItem(withTitle: "Text on line \(row + 1)", action: nil, keyEquivalent: "")
        for entry in contributions(at: row) {
            let item = menu.addItem(withTitle: entry.title, action: #selector(openRevision(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = [generation, entry.revision]
        }
        return menu
    }

    @objc private func openRevision(_ item: NSMenuItem) {
        guard ready, let target = item.representedObject as? [Int], target.count == 2, generation == target[0],
            let p = source?.project, p.activeID == file, p.unsent == 0
        else { return }
        p.showHistory(file, revision: target[1])
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.pair(0xf6f8fa, 0x232932).setFill()
        dirtyRect.intersection(bounds).fill()
        NSColor.separatorColor.withAlphaComponent(0.25).setFill()
        CGRect(x: bounds.maxX - 1, y: bounds.minY, width: 1, height: bounds.height).fill()
        guard enabled, let source else { return }
        if lines.isEmpty {
            let message = problem.isEmpty ? (connected ? "Reading…" : "Waiting…") : "Retry"
            (message as NSString)
                .draw(
                    at: CGPoint(x: 12, y: 20),
                    withAttributes: [
                        .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
                    ])
            return
        }
        var previous = [ChangeAuthor]()
        for i in source.visibleLines() where lines.indices.contains(i) {
            guard let position = source.position(source.starts[i]) else { continue }
            let rect = convert(position, from: source)
            let next = i + 1 < source.starts.count ? source.position(source.starts[i + 1]) : nil
            let lower =
                next.map { convert($0, from: source).minY }
                ?? source.position(source.textStorage?.length ?? 0).map { convert($0, from: source).maxY }
                ?? rect.maxY
            let credits = lines[i].compactMap { revisions[$0]?.author }
            guard let first = credits.first else {
                previous.removeAll()
                continue
            }
            let y = max(bounds.minY, rect.minY)
            guard lower > y, y < bounds.maxY else { continue }
            let ink = first.ink
            ink.withAlphaComponent(0.60).setFill()
            CGRect(x: bounds.maxX - 3, y: y, width: 3, height: lower - y).fill()
            if cursorLine == i + 1 {
                ink.withAlphaComponent(0.08).setFill()
                CGRect(x: 0, y: y, width: bounds.width - 3, height: lower - y).fill()
            }
            guard lower - y >= min(15, rect.height) else { continue }
            let name = credits != previous || cursorLine == i + 1
            previous = credits
            guard name else { continue }
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: ink,
                .paragraphStyle: style,
            ]
            let extra = (credits.count > 1 ? "+\(credits.count - 1)" : "") as NSString
            let size = extra.size(withAttributes: attrs)
            let width = bounds.width - 20 - (extra.length > 0 ? size.width + 6 : 0)
            let title = first.title as NSString
            let top = round(y + (rect.height - title.size(withAttributes: attrs).height) / 2)
            title.draw(in: CGRect(x: 10, y: top, width: width, height: rect.height), withAttributes: attrs)
            if extra.length > 0 {
                extra.draw(at: CGPoint(x: bounds.width - 10 - size.width, y: top), withAttributes: attrs)
            }
        }
    }
}
