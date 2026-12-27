import AppKit
import SwiftUI

extension NSColor {
    convenience init(hex: Int, alpha: CGFloat = 1) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }
    static func pair(_ day: Int, _ night: Int) -> NSColor {
        NSColor(name: nil) { look in
            look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? NSColor(hex: night) : NSColor(hex: day)
        }
    }
    static let editorPaper = pair(0xffffff, 0x1e2228)
    static let sourceInk = pair(0x263344, 0xe2e6ef)
    static let numberInk = pair(0x95a0ad, 0x798497)
    static let coset = pair(0x10736e, 0x71d5c7)
}
extension Peer {
    private static let shades: [NSColor] = [
        .pair(0x8150bc, 0xc0a1ff), .pair(0x2466c7, 0x81b3ff), .pair(0xb9561c, 0xffac78),
        .pair(0xaf4880, 0xec99c0), .pair(0xb24b46, 0xff9a95), .pair(0x187852, 0x61d7a3),
    ]
    static func ink(for key: String) -> NSColor {
        let hash = key.utf8.reduce(UInt32(2_166_136_261)) { ($0 ^ UInt32($1)) &* 16_777_619 }
        return shades[Int(hash) % shades.count]
    }
    var nsColor: NSColor { Self.ink(for: name) }
}

/// A plain AppKit text view with TextKit decorations. Syntax and coauthor
/// highlights are drawing attributes only, never part of document content.
final class SourceView: NSTextView, NSTextViewDelegate {
    weak var project: Project?
    private(set) var fileID = ""
    private var applying = false
    private var prose: TeXProse?
    private var modelText = "" { didSet { prose = nil } }
    func textView(_ textView: NSTextView, shouldSetSpellingState value: Int, range affectedCharRange: NSRange) -> Int {
        guard value != 0, isContinuousSpellCheckingEnabled, let file = project?.file(fileID) else { return 0 }
        if ["md", "markdown", "txt"].contains(file.ext) { return value }
        guard file.isTeX, !applying, !hasMarkedText(), textStorage?.length == modelText.utf16.count else { return 0 }
        if prose == nil { prose = TeXProse(modelText, pairs: pairs) }
        return prose?.contains(affectedCharRange) == true ? value : 0
    }

    override func toggleContinuousSpellChecking(_ sender: Any?) {
        let value = !isContinuousSpellCheckingEnabled
        UserDefaults.standard.set(value, forKey: WorkspaceUI.Option.spelling.binding.key)
        for window in CosetApp.shared.windows { window.project.spelling = value }
    }
    func matchesSource(_ text: String) -> Bool { !applying && modelText.sameSource(as: text) }
    let reviewDrawing = ReviewDrawing()
    let discussion = InlineDiscussion()
    private(set) var codeFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
    private(set) var paragraph = NSMutableParagraphStyle()
    private let fallbackHistory = UndoManager()
    var history: UndoManager { project?.history(for: fileID) ?? fallbackHistory }
    private var announcedEdit: (NSRange, String)?
    private var cachedSize: Double = 0
    private var numbered = true
    private(set) var wrapping = true
    private(set) var starts = [0]
    private(set) weak var authorRuler: LineAuthorRuler?
    private var relativeNumbers = false
    private var tabWidth = 4
    private(set) lazy var vim = VimSession(self)
    private(set) lazy var vimScroll = VimScroll(self)
    private var pairWork: DispatchWorkItem?
    private var pairRevision = 0
    private let pairQueue = DispatchQueue(label: "studio.coset.matching", qos: .userInitiated)
    private var pairCache: TeXPairs?
    private var environmentLink: EnvironmentLink?
    private var completionFields = [CompletionFields]()
    func clearFields() { completionFields.removeAll() }
    private func fieldsChanged(_ edits: [SourceEdit]) {
        guard !completionFields.isEmpty else { return }
        guard edits.count == 1 else {
            clearFields()
            return
        }
        for i in completionFields.indices {
            if !completionFields[i].apply(edits[0]) {
                clearFields()
                return
            }
        }
    }
    @discardableResult func stepField(back: Bool, replay: Bool = false) -> Bool {
        guard !completionFields.isEmpty, !hasMarkedText(), isEditable else { return false }
        let i = completionFields.count - 1
        guard completionFields[i].contains(selectedRange()),
            let step = completionFields[i].step(back: back), step.position <= (textStorage?.length ?? 0)
        else {
            clearFields()
            return false
        }
        if step.finished { completionFields.removeLast() }
        let position = NSRange(location: step.position, length: 0)
        setSelectedRange(position)
        scrollRangeToVisible(position)
        if vim.enabled && !replay { vim.recordField(back: back) }
        return true
    }
    func expansion(_ slot: CommandSlot, choice: CommandChoice) -> CommandSlot.Expansion {
        slot.expansion(choice, indent: vim.enabled && !vim.options.autoIndent ? "" : indentUnit)
    }
    func insertCompletion(_ slot: CommandSlot, choice: CommandChoice, replay: Bool = false) -> Bool {
        let insertion = expansion(slot, choice: choice)
        guard applyEdits([insertion.edit], cursor: insertion.caret) else { return false }
        if !insertion.fields.isEmpty { completionFields.append(CompletionFields(insertion.fields)) }
        let caret = NSRange(location: insertion.caret, length: 0)
        setSelectedRange(caret)
        scrollRangeToVisible(caret)
        if vim.enabled { vim.completedCommand(slot, choice: choice, insertion: insertion, replay: replay) }
        if !replay && insertion.handoff { _ = project?.references.complete(in: self) }
        project?.flushDeferred()
        return true
    }

    func linkedEnvironment(at start: Int) -> EnvironmentLink? {
        guard project?.linkEnvironments == true else { return nil }
        if let link = environmentLink, link.open.location == start { return link }
        return nil
    }
    private func environmentUpdate(_ edit: SourceEdit) -> EnvironmentLink.Update? {
        guard let p = project, p.linkEnvironments, p.active?.isTeX == true,
            p.activeID == fileID, !applying, !hasMarkedText()
        else { return nil }
        return EnvironmentLink.update(edit, in: modelText as NSString, continuing: environmentLink, pairs: pairs)
    }
    private var tracking: NSTrackingArea?
    private var hovered: TeXPairs.Pair?
    private var hoverOrigin: CGPoint?
    var pairs: TeXPairs {
        if let pairCache { return pairCache }
        let result = TeXPairs(modelText)
        pairCache = result
        return result
    }
    var highlightedPair: TeXPairs.Pair? {
        guard project?.highlightPairs != false, !applying, !hasMarkedText(), let pairCache else { return nil }
        if let hovered, hoverOrigin == visibleRect.origin { return hovered }
        let selection = selectedRange()
        guard selection.length == 0, selection.location != NSNotFound else { return nil }
        if let exact = pairCache.match(at: selection.location) { return exact }
        if selection.location > 0, !vim.enabled || vim.mode == .insert {
            return pairCache.match(at: selection.location - 1)
        }
        return nil
    }
    var remoteSelections: [(Peer, NSRange)] = [] { didSet { needsDisplay = true } }
    // Never return this private history as NSTextView.undoManager. AppKit's
    // shouldChangeText can register a second, absolute range-based undo.
    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    private struct Syntax {
        let regex: NSRegularExpression
        let color: NSColor
        init(_ pattern: String, _ day: Int, _ night: Int) {
            regex = try! NSRegularExpression(pattern: pattern)
            color = .pair(day, night)
        }
    }
    private static let rules = [
        Syntax(#"[{}\[\]]"#, 0x738095, 0x919fb2),
        Syntax(#"\\(?:[a-zA-Z@]+\*?|.)"#, 0x7143aa, 0xc89af4),
        Syntax(#"(?<=\\begin\{)[^}\n]+|(?<=\\end\{)[^}\n]+|(?<=\\documentclass\{)[^}\n]+"#, 0x14648b, 0x8bc4ef),
        Syntax(
            #"(?<=\\(?:ref|eqref|[cC]ref|[aA]utoref|nameref|pageref|label|[cC]ite[tp]?|nocite|citeauthor|citeyear|parencite|textcite|autocite|input|bibliography|addbibresource)\{)[^}\n]+"#,
            0x087873, 0x66cbbe),
        Syntax(#"(?<!\\)\${1,2}[^$\n]+?\${1,2}|\\\([^\n]+?\\\)"#, 0xa04d1a, 0xf5ae74),
        Syntax(#"(?m)(?<!\\)%[^\n]*"#, 0x54825e, 0x84b98a),
    ]
    static func make(_ project: Project) -> NSScrollView {
        let scroll = SourceScrollView()
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsets()
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .editorPaper
        scroll.borderType = .noBorder
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        layout.allowsNonContiguousLayout = false
        let container = NSTextContainer(size: NSSize(width: 600, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout)
        layout.addTextContainer(container)
        let v = SourceView(frame: NSRect(x: 0, y: 0, width: 600, height: 600), textContainer: container)
        v.project = project
        NotificationCenter.default.addObserver(
            v, selector: #selector(vimSettingsChanged), name: VimSettings.changed, object: nil)
        v.minSize = NSSize(width: 0, height: 0)
        v.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        v.isVerticallyResizable = true
        v.isHorizontallyResizable = false
        v.autoresizingMask = [.width]
        v.backgroundColor = .editorPaper
        v.insertionPointColor = .coset
        v.textColor = .sourceInk
        v.isRichText = false
        v.importsGraphics = false
        v.isAutomaticTextReplacementEnabled = false
        v.isAutomaticDashSubstitutionEnabled = false
        v.isAutomaticQuoteSubstitutionEnabled = false
        v.isAutomaticSpellingCorrectionEnabled = false
        v.isAutomaticDataDetectionEnabled = false
        v.isAutomaticLinkDetectionEnabled = false
        v.isAutomaticTextCompletionEnabled = false
        v.isContinuousSpellCheckingEnabled = project.spelling
        v.smartInsertDeleteEnabled = false
        v.usesFindBar = true
        v.isIncrementalSearchingEnabled = true
        v.allowsUndo = false
        v.delegate = v
        v.setAccessibilityLabel("LaTeX source")
        v.setAccessibilityIdentifier("coset.source")
        scroll.documentView = v
        project.editor = v
        v.configure()
        v.display(
            id: project.activeID, text: project.activeText, selection: project.savedPosition(project.activeID))
        v.configureLineAuthors(in: scroll)
        project.redrawPeers()
        scroll.whenAttached { [weak v, weak project] in
            guard let v, let project, project.editor === v else { return }
            if let window = v.window, window.firstResponder === window, project.sheet == nil, project.pane == .files
            {
                window.makeFirstResponder(v)
            }
            if let container = v.textContainer { v.layoutManager?.ensureLayout(for: container) }
            v.restore(project.scrollPositions[v.fileID] ?? .zero)
            project.reading.sourceReady(v)
            v.discussion.refresh(v, reveal: true)
        }
        return scroll
    }

    override func setFrameSize(_ newSize: NSSize) {
        let previous = frame.size.width
        super.setFrameSize(NSSize(width: newSize.width, height: max(discussion.minimumHeight, newSize.height)))
        if newSize.width != previous && project != nil {
            if project?.editor === self { project?.references.dismiss() }
            reviewDrawing.resized(self)
            discussion.refresh(self)
        }
    }
    func updateReviewDecorations(change: SourceEdit? = nil, ifNeeded: Bool = false) {
        let wasApplying = applying
        applying = true
        reviewDrawing.update(self, change: change, ifNeeded: ifNeeded)
        discussion.refresh(self)
        typingAttributes = standard
        applying = wasApplying
        needsDisplay = true
    }
    func configureLineAuthors(in scroll: NSScrollView) {
        guard let project else { return }
        let visible = project.showLineAuthors && project.active?.isSource == true
        if visible && authorRuler == nil {
            let ruler = LineAuthorRuler(scroll: scroll, source: self)
            scroll.verticalRulerView = ruler
            scroll.hasHorizontalRuler = false
            scroll.hasVerticalRuler = true
            authorRuler = ruler
        }
        guard let authorRuler else { return }
        if visible != scroll.rulersVisible {
            // Text rewraps when a ruler takes space. Keep the same paragraph
            // under the user's eyes, including far down a long paper.
            let first = visibleLines().lowerBound
            let origin = visibleRect.origin
            let prior = position(starts[first])?.minY
            scroll.rulersVisible = visible
            scroll.tile()
            if let prior, let now = position(starts[first])?.minY {
                restore(CGPoint(x: origin.x, y: origin.y + now - prior))
            }
        }
        authorRuler.synchronize(visible: visible)
    }
    @objc private func vimSettingsChanged() {
        vimScroll.stop(finish: true)
        vim.configure()
        configure()
        needsDisplay = true
    }
    var resizePassage: Passage? {
        guard !applying, !fileID.isEmpty, project?.editor === self, window != nil, visibleRect.height > 40,
            vimScroll.destination == nil else { return nil }
        return visiblePassage(caret: true)
    }

    func configure() {
        guard let project else { return }
        let options = VimSettings.shared.enabled ? vim.options : VimOptions()
        let lines = options.number ?? project.lineNumbers
        let wrap = options.wrap ?? project.softWrap
        if cachedSize == project.fontSize && numbered == lines && wrapping == wrap
            && relativeNumbers == options.relativeNumber && tabWidth == options.tabStop
        {
            return
        }
        let place = resizePassage
        project.references.dismiss()
        cachedSize = project.fontSize
        numbered = lines
        relativeNumbers = options.relativeNumber
        tabWidth = options.tabStop
        wrapping = wrap
        applying = true
        codeFont = NSFont.monospacedSystemFont(ofSize: cachedSize, weight: .regular)
        let lineHeight = ceil(cachedSize * 1.57)
        paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = lineHeight
        paragraph.maximumLineHeight = lineHeight
        paragraph.tabStops = []
        paragraph.defaultTabInterval =
            (String(repeating: " ", count: tabWidth) as NSString).size(withAttributes: [.font: codeFont]).width
        paragraph.lineBreakMode = wrapping ? .byWordWrapping : .byClipping
        paragraph.headIndent = ceil(cachedSize * 1.2)
        defaultParagraphStyle = paragraph
        textContainerInset = NSSize(width: numbered || relativeNumbers ? 48 : 20, height: 17)
        if let c = textContainer {
            c.widthTracksTextView = wrapping
            if !wrapping {
                c.containerSize = NSSize(width: 10_000_000, height: CGFloat.greatestFiniteMagnitude)
            } else if let s = enclosingScrollView {
                frame.size.width = s.contentSize.width
                c.containerSize = NSSize(
                    width: max(1, s.contentSize.width - 2 * textContainerInset.width),
                    height: CGFloat.greatestFiniteMagnitude)
            }
        }
        isHorizontallyResizable = !wrapping
        enclosingScrollView?.hasHorizontalScroller = !wrapping
        autoresizingMask = wrapping ? [.width] : []
        font = codeFont
        if let storage = textStorage {
            storage.setAttributes(standard, range: NSRange(location: 0, length: storage.length))
        }
        typingAttributes = standard
        applying = false
        highlight()
        updateReviewDecorations()
        if let place { self.place(place) }
    }
    private var standard: [NSAttributedString.Key: Any] {
        [.font: codeFont, .foregroundColor: NSColor.sourceInk, .paragraphStyle: paragraph, .ligature: 0]
    }
    func display(id: String, text: String, selection: NSRange?, selectEvenIfUnchanged: Bool = false) {
        let switched = fileID != id
        if !switched && modelText.sameSource(as: text) && string.sameSource(as: text) {
            if selectEvenIfUnchanged, let selection, NSMaxRange(selection) <= text.utf16.count {
                setSelectedRange(selection)
            }
            return
        }
        clearFields()
        if switched { project?.references.dismiss() }
        if switched || selection == nil || !vim.enabled { vimScroll.stop(finish: !switched) }
        if switched && VimSettings.shared.enabled { vim.reset() }
        let origin = enclosingScrollView?.contentView.bounds.origin ?? visibleRect.origin
        let passage = !switched && origin.y > 1 ? resizePassage : nil
        applying = true
        fileID = id
        announcedEdit = nil
        let sel = selection ?? NSRange(location: 0, length: 0)
        let ns = text as NSString
        var replaced: NSRange?
        var inserted: String?
        // AppKit may have inserted provisional text before we rejected an
        // edit. The line index still describes modelText, so a diff against
        // the transient native buffer would shift subsequent rows twice.
        if switched || !modelText.sameSource(as: string) {
            textStorage?.setAttributedString(NSAttributedString(string: text, attributes: standard))
        } else {
            let (r, s) = Self.diff(string as NSString, ns)
            replaced = r
            inserted = s
            textStorage?.replaceCharacters(in: r, with: NSAttributedString(string: s, attributes: standard))
        }
        modelText = text
        typingAttributes = standard
        isEditable = !id.isEmpty && project?.canEdit == true
        let n = min(sel.location, ns.length)
        setSelectedRange(NSRange(location: n, length: min(sel.length, ns.length - n)))
        indexLines(replacing: replaced, inserted: inserted)
        highlight(change: replaced.map { NSRange(location: $0.location, length: inserted?.utf16.count ?? 0) })
        updateReviewDecorations(change: replaced.map { SourceEdit($0, inserted ?? "") })
        layoutManager?.ensureLayout(for: textContainer!)
        let target = switched ? (project?.scrollPositions[id] ?? .zero) : origin
        if let passage, let replaced, let inserted, NSMaxRange(replaced) <= passage.offset {
            let offset = passage.offset - replaced.length + inserted.utf16.count
            place(.init(offset: offset, fraction: passage.fraction))
        } else {
            restore(target)
        }
        applying = false
        if vim.enabled { vim.selectionChanged(remote: !switched) }
        if let project {
            DispatchQueue.main.async { [weak self, weak project] in
                guard let self, project?.activeID == id else { return }
                project?.cursorChanged(self.selectedRange())
            }
        }
    }
    func restore(_ target: CGPoint) {
        guard let scroll = enclosingScrollView else { return }
        let clip = scroll.contentView
        clip.scroll(to: clip.constrainBoundsRect(CGRect(origin: target, size: clip.bounds.size)).origin)
        scroll.reflectScrolledClipView(clip)
    }
    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?)
        -> Bool
    {
        announcedEdit = nil
        guard let value = replacementString else { return true }
        guard affectedCharRange.location != NSNotFound, NSMaxRange(affectedCharRange) <= (textStorage?.length ?? 0)
        else { return false }
        if value.utf8.contains(0)
            || string.utf8.count + value.utf8.count > 4 * 1024 * 1024
                && string.utf8.count + value.utf8.count
                    - (string as NSString).substring(with: affectedCharRange).utf8.count > 4 * 1024 * 1024
        {
            project?.notify("Source files can contain up to 4 MiB of UTF-8 text without null characters.")
            return false
        }
        if !applying, let project, let view = project.activeReview,
            !hasMarkedText(), NSMaxRange(affectedCharRange) <= view.text.utf16.count
        {
            do {
                let edit = SourceEdit(affectedCharRange, value)
                if project.suggesting { _ = try view.track([edit]) } else { _ = try view.approvedEdits([edit]) }
            } catch {
                project.notify(error.localizedDescription)
                return false
            }
        }
        announcedEdit = (affectedCharRange, value)
        return true
    }
    func textDidChange(_ notification: Notification) {
        guard !applying, !hasMarkedText(), let project, fileID == project.activeID else { return }
        vimScroll.stop(finish: true)
        let old = modelText as NSString
        // NSTextView.string can be a proxy that walks the storage on
        // every comparison. Take one immutable snapshot for this edit.
        let text = textStorage?.sourceSnapshot ?? string
        let new = text as NSString
        let (r, s): (NSRange, String)
        let localReplacement: Bool
        if let (range, replacement) = announcedEdit, NSMaxRange(range) <= old.length,
            old.replacingCharacters(in: range, with: replacement).sameSource(as: text)
        {
            (r, s) = (range, replacement)
            localReplacement = true
        } else {
            // A diff of a bulk replacement is not evidence that the author
            // specifically edited an opening tag.
            (r, s) = Self.diff(old, new)
            localReplacement = false
        }
        announcedEdit = nil
        guard r.length != 0 || !s.isEmpty else { return }
        if old.substring(with: r).sameSource(as: s) {
            typingAttributes = standard
            updateReviewDecorations()
            return
        }
        let edit = SourceEdit(r, s)
        let linked = localReplacement ? environmentUpdate(edit) : nil
        let result: String
        do {
            if let linked {
                guard let plan = SourceEdit.plan([edit, linked.mirror], in: old), plan.changes.count == 2 else {
                    throw CosetError("The pair changed or the new text exceeds the source size limit.")
                }
                result = plan.result
                try commitSource(plan.changes, resulting: result, action: "Rename Environment")
            } else {
                result = text
                try commitSource([edit], resulting: text)
            }
        } catch {
            // AppKit has already transcribed the input. Restore our replica,
            // including the caret, instead of leaving unsynced text on screen.
            display(id: fileID, text: project.activeText, selection: r)
            project.notify(error.localizedDescription)
            return
        }
        if vim.enabled { vim.didEdit(range: r, replacement: s) }
        guard project.activeText.sameSource(as: result) else {
            display(id: fileID, text: project.activeText, selection: selectedRange())
            return
        }
        if let linked {
            // AppKit already applied the opening edit. Publish both changes
            // as one transaction and only transcribe the second one here.
            let mirror = linked.mirror
            var range = mirror.range
            range.location += s.utf16.count - r.length
            applying = true
            textStorage?
                .replaceCharacters(in: range, with: NSAttributedString(string: mirror.text, attributes: standard))
            applying = false
        }
        fieldsChanged(linked.map { [edit, $0.mirror] } ?? [edit])
        modelText = result
        typingAttributes = standard
        if let linked {
            indexLines(replacing: NSUnionRange(r, linked.mirror.range))
            environmentLink = linked.next
        } else {
            indexLines(replacing: r, inserted: s)
        }
        highlight(change: NSRange(location: r.location, length: s.utf16.count), second: linked?.next.close)
        updateReviewDecorations(change: linked == nil ? edit : nil)
        project.references.typed(in: self, at: r.location + s.utf16.count)
        project.cursorChanged(selectedRange())
        DispatchQueue.main.async { [weak project] in project?.flushDeferred() }
    }
    static func diff(_ old: NSString, _ new: NSString) -> (NSRange, String) {
        let a = old.length
        let b = new.length
        var start = 0
        var end = 0
        while start < min(a, b) && old.character(at: start) == new.character(at: start) { start += 1 }
        if start > 0 && start < a && UTF16.isTrailSurrogate(old.character(at: start)) { start -= 1 }
        while end < min(a, b) - start && old.character(at: a - end - 1) == new.character(at: b - end - 1) {
            end += 1
        }
        if end > 0 && UTF16.isTrailSurrogate(old.character(at: a - end)) { end -= 1 }
        return (
            NSRange(location: start, length: a - start - end),
            new.substring(with: NSRange(location: start, length: b - start - end))
        )
    }
    func textViewDidChangeSelection(_ notification: Notification) {
        guard !applying, let project, project.activeID == fileID else { return }
        hovered = nil
        // TextKit moves the caret *before* it announces a local edit.
        // Keep the existing list on screen until typed(in:at:) refreshes
        // or dismisses it. Explicit movement still closes it immediately.
        let selection = selectedRange()
        let typing =
            announcedEdit.map { range, text in
                selection.length == 0 && selection.location == range.location + text.utf16.count
                    && textStorage?.length == modelText.utf16.count - range.length + text.utf16.count
            } ?? false
        if !typing { project.references.moved(to: selection) }
        if vim.enabled { vim.selectionChanged() }
        project.cursorChanged(selectedRange())
        needsDisplay = true
    }
    func replace(_ range: NSRange, with text: String, select replacement: NSRange? = nil) {
        guard isEditable, NSMaxRange(range) <= (string as NSString).length,
            shouldChangeText(in: range, replacementString: text)
        else { return }
        textStorage?.replaceCharacters(in: range, with: NSAttributedString(string: text, attributes: standard))
        didChangeText()
        let sel = replacement ?? NSRange(location: range.location + (text as NSString).length, length: 0)
        guard NSMaxRange(sel) <= (textStorage?.length ?? 0) else { return }
        setSelectedRange(sel)
        scrollRangeToVisible(sel)
    }
    /// Keep disjoint changes disjoint all the way through TextKit and sync.
    @discardableResult func applyEdits(_ edits: [SourceEdit], cursor: Int) -> Bool {
        guard isEditable, !hasMarkedText(), let storage = textStorage, let project, project.activeID == fileID,
            project.activeText.sameSource(as: modelText)
        else { return false }
        let original = modelText as NSString
        let linked = edits.count == 1 ? environmentUpdate(edits[0]) : nil
        let actual = linked.map { edits + [$0.mirror] } ?? edits
        guard let plan = SourceEdit.plan(actual, in: original), cursor >= 0, cursor <= plan.result.utf16.count
        else {
            project.notify("The selected text changed or the edit exceeds the source size limit.")
            return false
        }
        guard let first = plan.changes.first, let last = plan.changes.last else { return true }
        guard
            shouldChangeText(
                inRanges: plan.changes.map { NSValue(range: $0.range) },
                replacementStrings: plan.changes.map(\.text))
        else { return false }
        announcedEdit = nil
        do {
            try commitSource(
                plan.changes, resulting: plan.result, action: linked == nil ? nil : "Rename Environment")
        } catch {
            project.notify(error.localizedDescription)
            return false
        }
        guard project.activeText.sameSource(as: plan.result) else {
            display(id: fileID, text: project.activeText, selection: selectedRange())
            return false
        }
        let offset = plan.result.utf16.count - original.length
        applying = true
        storage.beginEditing()
        for item in plan.changes.reversed() {
            storage.replaceCharacters(
                in: item.range, with: NSAttributedString(string: item.text, attributes: standard))
        }
        storage.endEditing()
        fieldsChanged(plan.changes)
        modelText = plan.result
        typingAttributes = standard
        indexLines(replacing: NSUnionRange(first.range, last.range))
        if let linked {
            environmentLink = linked.next
            highlight(change: linked.next.open, second: linked.next.close)
        } else {
            let changed = NSUnionRange(first.range, last.range)
            highlight(change: NSRange(location: changed.location, length: changed.length + offset))
        }
        updateReviewDecorations(change: plan.changes.count == 1 ? first : nil)
        didChangeText()
        let caret = NSRange(location: cursor, length: 0)
        setSelectedRange(caret)
        applying = false
        scrollRangeToVisible(caret)
        project.cursorChanged(caret)
        return true
    }
    func wrap(_ command: String) {
        guard let plan = SourceFormat.plan(command, in: string, at: selectedRange()) else { return }
        replace(plan.edit.range, with: plan.edit.text, select: plan.selection)
    }
    func toggleComment() { wrap("comment") }
    override func keyDown(with event: NSEvent) {
        hovered = nil
        if hasMarkedText() {
            project?.references.dismiss()
            clearFields()
        }
        if event.keyCode == 53 { clearFields() }
        if vim.handle(event) { return }
        if !vim.enabled, project?.references.handle(event) == true { return }
        if !vim.enabled, !hasMarkedText(), Self.plainReturn(event) {
            insertSourceLine(plain: true)
            return
        }
        if !vim.enabled && handleField(event) { return }
        super.keyDown(with: event)
    }
    func handleField(_ event: NSEvent) -> Bool {
        guard event.keyCode == 48, event.modifierFlags.intersection([.command, .option, .control]).isEmpty else {
            return false
        }
        return stepField(back: event.modifierFlags.contains(.shift))
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        project?.references.dismiss()
        let menu = super.menu(for: event) ?? NSMenu()
        guard let project, !project.checkoutBlocked, !project.switchingBranch else { return menu }
        let item = NSMenuItem(title: "Add Comment…", action: #selector(startComment), keyEquivalent: "")
        item.target = self
        menu.insertItem(.separator(), at: 0)
        menu.insertItem(item, at: 0)
        if let row = reviewHit(at: convert(event.locationInWindow, from: nil)) {
            item.title = "View Discussion…"
            item.action = #selector(viewDiscussion(_:))
            item.representedObject = row
            if !project.reviewer && !row.isComment && !row.diverged && !project.held(row) && row.anchor.range(in: project) != nil {
                let accept = NSMenuItem(
                    title: "Accept Suggestion", action: #selector(acceptInline(_:)), keyEquivalent: "")
                accept.target = self
                accept.representedObject = row
                menu.insertItem(accept, at: 0)
            }
            let close = NSMenuItem(
                title: row.isComment ? "Resolve Comment" : "Reject Suggestion", action: #selector(rejectInline(_:)),
                keyEquivalent: "")
            close.target = self
            close.representedObject = row
            menu.insertItem(close, at: 0)
        }
        let offset = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        if offset != NSNotFound, let uses = project.references.menuUses(at: offset) {
            menu.insertItem(uses, at: 0)
        }
        if offset != NSNotFound, let pdf = project.references.menuPDFDefinition(at: offset) {
            menu.insertItem(pdf, at: 0)
        }
        if offset != NSNotFound, let jump = project.references.menuDefinition(at: offset) {
            menu.insertItem(jump, at: 0)
        }
        if project.references.hasBack {
            let back = NSMenuItem(title: "Go Back", action: #selector(returnToReference), keyEquivalent: "")
            back.target = self
            menu.insertItem(back, at: 0)
        }
        return menu
    }
    @objc private func returnToReference() { project?.references.back() }
    @objc private func viewDiscussion(_ item: NSMenuItem) {
        if let row = item.representedObject as? Suggestion { project?.showSuggestion(row) }
    }
    @objc private func acceptInline(_ item: NSMenuItem) { reviewAction(item, .accept) }
    @objc private func rejectInline(_ item: NSMenuItem) { reviewAction(item, .close) }
    private func reviewAction(_ item: NSMenuItem, _ action: Project.ReviewAction) {
        guard let row = item.representedObject as? Suggestion else { return }
        do { try project?.reviewWithReferences(row, action) } catch { project?.notify(error.localizedDescription) }
    }
    @objc private func startComment() { project?.composeComment() }
    override func resignFirstResponder() -> Bool {
        clearFields()
        project?.references.dismiss()
        vimScroll.stop(finish: true)
        if vim.enabled && project?.sheet != .addLabel { vim.leaveFocus() }
        return super.resignFirstResponder()
    }
    private var indentUnit: String { vim.enabled ? vim.options.indent : "  " }
    static func plainReturn(_ event: NSEvent) -> Bool {
        (event.keyCode == 36 || event.keyCode == 76)
            && event.modifierFlags.intersection([.command, .option, .control, .shift]) == .shift
    }
    override func insertNewline(_ sender: Any?) { insertSourceLine(plain: false) }

    private func blockOnReturn(_ project: Project, at caret: Int, indent: String, newline: String)
        -> LaTeXList.Insertion?
    {
        let cached = project.references.index?.documents[fileID]
        if project.automaticCommands {
            if let display = BlockLayout.display(in: modelText, at: caret, indent: indent, cached: pairCache) {
                return display
            }
            if let environment = CommandSlot.afterOpening(
                in: modelText, at: caret, indent: indent, lists: project.continueLists, cached: cached)
            {
                return environment
            }
        }
        guard project.continueLists else { return nil }
        return LaTeXList.insertion(in: modelText, at: caret, indent: indent, newline: newline, cached: cached)
    }

    func insertSourceLine(plain: Bool) {
        guard isEditable else { return }
        project?.references.dismiss()
        let text = string as NSString
        let sel = selectedRange()
        let separator = VimText(text: text, starts: starts).newline
        let autoIndent = !vim.enabled || vim.options.autoIndent
        if !plain, !hasMarkedText(), sel.length == 0, let project,
            project.active?.isTeX == true, project.activeID == fileID, !vim.enabled || vim.mode == .insert,
            let next = blockOnReturn(project, at: sel.location, indent: autoIndent ? indentUnit : "", newline: separator)
        {
            guard applyEdits([next.edit], cursor: next.caret) else { return }
            if next.edit.range.length == 0 && next.edit.text.isEmpty {
                // Return after a description term can simply step past
                // the existing "] ". No edit or undo event is needed.
                clearFields()
                setSelectedRange(NSRange(location: next.caret, length: 0))
                scrollRangeToVisible(selectedRange())
                return
            }
            if !next.fields.isEmpty { completionFields.append(CompletionFields(next.fields)) }
            if vim.enabled {
                vim.didEdit(range: next.edit.range, replacement: next.edit.text)
                vim.selectionChanged()
            }
            project.flushDeferred()
            return
        }
        let start = text.lineRange(for: sel).location
        let prior = text.substring(with: NSRange(location: start, length: sel.location - start))
        var space = String(prior.prefix(while: { $0 == " " || $0 == "\t" }))
        if prior.trimmingCharacters(in: .whitespaces).hasPrefix("\\begin{") && !prior.contains("{document}") {
            space += indentUnit
        }
        if !autoIndent { space = "" }
        replace(sel, with: separator + space)
    }
    override func insertTab(_ sender: Any?) { replace(selectedRange(), with: indentUnit) }
    override func complete(_ sender: Any?) {
        guard !hasMarkedText() else { return }
        if project?.references.complete(in: self) != true { super.complete(sender) }
    }
    func completeCommand() { super.complete(nil) }
    override func completions(
        forPartialWordRange charRange: NSRange, indexOfSelectedItem index: UnsafeMutablePointer<Int>?
    ) -> [String] {
        let partial = (string as NSString).substring(with: charRange)
        let list =
            "documentclass usepackage begin end document title author maketitle date abstract section subsection subsubsection chapter textbf textit texttt emph footnote href label cite citet citep citeauthor citeyear nocite parencite textcite autocite ref eqref cref Cref autoref pageref nameref include input includegraphics figure caption centering linewidth width table tabular item itemize enumerate equation align frac sqrt sin cos sum int prod times infty alpha beta gamma delta epsilon theta lambda omega sigma partial nabla mathbb mathcal mathrm left right quad bibliography bibliographystyle newcommand"
            .split(separator: " ").map(String.init)
        return list.filter { $0.hasPrefix(partial) && $0 != partial }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.inVisibleRect, .mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow],
            owner: self)
        tracking = area
        addTrackingArea(area)
    }
    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updatePairHover(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        updatePairHover(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        updatePairHover(at: nil)
    }
    func updatePairHover(at point: NSPoint?) {
        var result: TeXPairs.Pair?
        if project?.highlightPairs != false, let point, visibleRect.contains(point), let lm = layoutManager, let tc = textContainer,
            lm.numberOfGlyphs > 0
        {
            let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
            let glyph = lm.glyphIndex(for: local, in: tc)
            if glyph < lm.numberOfGlyphs,
                lm.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: tc).contains(local)
            {
                result = pairCache?.match(at: lm.characterIndexForGlyph(at: glyph))
            }
        }
        if result != hovered || hoverOrigin != visibleRect.origin {
            hoverOrigin = visibleRect.origin
            hovered = result
            needsDisplay = true
        }
    }
    override func mouseDown(with event: NSEvent) {
        clearFields()
        project?.references.dismiss()
        vimScroll.stop()
        hovered = nil
        if vim.enabled { vim.flushMapping() }
        let location = convert(event.locationInWindow, from: nil)
        if !event.modifierFlags.contains(.command), openReviewMarker(at: location) { return }
        if !event.modifierFlags.contains(.command), let project, let row = reviewHit(at: location),
            !isEditable || !row.tracked || !project.suggesting || row.note.username != project.sync.str("username")
                || event.modifierFlags.contains(.option) || reviewDrawing.hitDeletion(location) != nil
        {
            project.showSuggestion(row)
            return
        }
        if event.modifierFlags.contains(.command) {
            let hit = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            if hit != NSNotFound {
                let fraction = visibleFraction(at: location)
                setSelectedRange(NSRange(location: hit, length: 0))
                project?.reading.toPDF(offset: hit, fraction: fraction)
            }
        } else {
            super.mouseDown(with: event)
        }
    }
    override func scrollWheel(with event: NSEvent) {
        project?.references.dismiss()
        vimScroll.stop()
        hovered = nil
        super.scrollWheel(with: event)
    }
    func jumpToMatchingDelimiter() {
        let offset = selectedRange().location
        guard !hasMarkedText(), let storage = textStorage, offset <= storage.length, !starts.isEmpty else { return }
        let text = VimText(text: storage.mutableString, starts: starts)
        guard let pair = pairs.jump(at: offset, before: text.end(text.row(offset))) else {
            project?.notify("No matching delimiter here")
            return
        }
        vimScroll.stop()
        showRange(pair.other(at: offset), select: true)
    }
    func jump(to line: Int) {
        vimScroll.stop()
        guard !starts.isEmpty else { return }
        let at = starts[max(0, min(starts.count - 1, line - 1))]
        let r = (string as NSString).lineRange(for: NSRange(location: at, length: 0))
        showRange(r, select: true)
    }
    func showRange(_ range: NSRange, select: Bool) {
        guard NSMaxRange(range) <= (string as NSString).length else { return }
        if select {
            setSelectedRange(NSRange(location: range.location, length: 0))
            window?.makeFirstResponder(self)
        }
        scrollRangeToVisible(range)
        if range.length > 0 { showFindIndicator(for: range) }
    }
    var vimVisibleRows: Int { max(1, Int(visibleRect.height / max(1, paragraph.minimumLineHeight))) }
    func vimDisplayLine(from offset: Int, direction: Int, count: Int, x: CGFloat? = nil) -> Int {
        guard let r = position(offset) else { return offset }
        let b = VimText(text: textStorage!.mutableString, starts: starts)
        let bottom = position(b.last(b.lastRow))?.midY ?? bounds.maxY
        let targetY = discussion.displayTarget(from: r.midY, to: r.midY + CGFloat(direction * count) * r.height)
        let y = max(textContainerOrigin.y + r.height / 2, min(bottom, targetY))
        let target = characterIndexForInsertion(at: NSPoint(x: x ?? r.minX, y: y))
        return target == NSNotFound ? offset : target
    }
    func vimScroll(to offset: Int, align: String) {
        guard let r = position(offset) else { return }
        let inset =
            align == "t" ? 0 : (align == "b" ? visibleRect.height - r.height : (visibleRect.height - r.height) / 2)
        project?.reading.input(.source)
        restore(CGPoint(x: visibleRect.minX, y: r.minY - inset))
        project?.reading.moved(.source)
    }
    func row(containing offset: Int) -> Int {
        var lo = 0
        var hi = starts.count
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if starts[mid] <= offset { lo = mid } else { hi = mid }
        }
        return lo
    }
    func visibleLines() -> Range<Int> {
        guard let lm = layoutManager, let container = textContainer else { return 0..<0 }
        let region = visibleRect.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
        let glyphs = lm.glyphRange(forBoundingRect: region, in: container)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        return row(containing: chars.location)..<(row(containing: NSMaxRange(chars)) + 1)
    }
    private func indexLines(replacing range: NSRange?, inserted: String? = nil) {
        hovered = nil
        pairCache = nil
        environmentLink = nil
        pairRevision += 1
        pairWork?.cancel()
        pairWork = nil
        let changed =
            authorRuler?.enabled == true
            ? range.map { row(containing: $0.location)...row(containing: NSMaxRange($0)) } : nil
        if let range, let inserted {
            let first = row(containing: range.location)
            let last = row(containing: NSMaxRange(range))
            let delta = inserted.utf16.count - range.length
            var next = Array(starts[...first])
            for (i, c) in inserted.utf16.enumerated() where c == 10 {
                next.append(range.location + i + 1)
            }
            for offset in starts.dropFirst(last + 1) { next.append(offset + delta) }
            starts = next
        } else {
            starts = [0]
            for (i, c) in modelText.utf16.enumerated() where c == 10 { starts.append(i + 1) }
        }
        authorRuler?.textChanged(rows: changed)
        needsDisplay = true
    }
    func highlight(change: NSRange? = nil, second: NSRange? = nil) {
        guard let layout = layoutManager else { return }
        let text = modelText as NSString
        if change != nil, text.length > 80000 {
            // Matching can cross the entire document. Compute it from an
            // immutable revision. A synchronous Vim command can still ask
            // for the current pairs before this task finishes.
            let version = pairRevision
            let snapshot = modelText
            let work = DispatchWorkItem { [weak self] in
                let result = TeXPairs(snapshot)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.pairRevision == version else { return }
                    self.pairCache = result
                    self.pairWork = nil
                    self.needsDisplay = true
                }
            }
            pairWork = work
            pairQueue.async(execute: work)
        } else {
            _ = pairs
        }
        tint(change, layout: layout, text: text)
        if let second { tint(second, layout: layout, text: text) }
    }
    private func tint(_ change: NSRange?, layout: NSLayoutManager, text: NSString) {
        // All syntax rules above are line-local. TextKit moves temporary
        // attributes along with the untouched text. Recolor both sides of
        // a split/join and every complete line between them.
        let range: NSRange
        if let change, NSMaxRange(change) <= text.length {
            let start = max(0, change.location - 1)
            let end = min(text.length, NSMaxRange(change) + 1)
            range = text.lineRange(for: NSRange(location: start, length: end - start))
        } else {
            range = NSRange(location: 0, length: text.length)
        }
        layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
        if range.length == 0 { return }
        for rule in Self.rules {
            rule.regex.enumerateMatches(in: modelText, range: range) { m, _, _ in
                if let m {
                    layout.addTemporaryAttribute(.foregroundColor, value: rule.color, forCharacterRange: m.range)
                }
            }
        }
        needsDisplay = true
    }
    func position(_ offset: Int) -> CGRect? {
        guard let lm = layoutManager, let container = textContainer, let storage = textStorage else { return nil }
        let n = storage.length
        let o = textContainerOrigin
        let height = paragraph.minimumLineHeight
        guard offset <= n else { return nil }
        if offset == n && (n == 0 || storage.mutableString.character(at: n - 1) == 10) {
            let r = lm.extraLineFragmentRect
            return CGRect(x: o.x, y: o.y + r.minY, width: 1, height: height)
        }
        let gi = lm.glyphIndexForCharacter(at: min(n - 1, offset))
        guard gi < lm.numberOfGlyphs else { return nil }
        let rect = lm.lineFragmentRect(forGlyphAt: gi, effectiveRange: nil)
        let x =
            offset == n
            ? lm.boundingRect(forGlyphRange: NSRange(location: gi, length: 1), in: container).maxX
            : lm.location(forGlyphAt: gi).x + rect.minX
        return CGRect(x: o.x + x, y: o.y + rect.minY, width: 1, height: min(height, rect.height))
    }
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let lm = layoutManager, let container = textContainer else { return }
        drawSuggestions(in: rect, layout: lm, container: container)
        if selectedRange().length == 0, let r = vimScroll.cursor ?? position(selectedRange().location),
            r.intersects(rect)
        {
            NSColor.coset.withAlphaComponent(0.048).setFill()
            NSRect(x: 0, y: r.minY, width: bounds.width, height: r.height).fill()
        }
        if let pair = highlightedPair {
            let origin = textContainerOrigin
            let clip = rect.offsetBy(dx: -origin.x, dy: -origin.y)
            let visible = lm.characterRange(
                forGlyphRange: lm.glyphRange(forBoundingRect: clip, in: container), actualGlyphRange: nil)
            for token in [pair.open, pair.close]
            where NSIntersectionRange(token, visible).length > 0 && NSMaxRange(token) <= (textStorage?.length ?? 0)
            {
                let glyphs = lm.glyphRange(forCharacterRange: token, actualCharacterRange: nil)
                lm.enumerateEnclosingRects(
                    forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                    in: container
                ) { area, _ in
                    var box = area.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: -1.5, dy: 0.5)
                    // Decoration spacing isn't part of a matched delimiter.
                    for gap in self.reviewDrawing.deletedRects where gap.intersects(box) && gap.minX > box.minX {
                        box.size.width = min(box.width, gap.minX - box.minX)
                    }
                    box.size.height = min(box.height, self.paragraph.minimumLineHeight - 1)
                    let path = NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3)
                    NSColor.coset.withAlphaComponent(0.16).setFill()
                    path.fill()
                    NSColor.coset.withAlphaComponent(0.55).setStroke()
                    path.lineWidth = 0.8
                    path.stroke()
                }
            }
        }
        if vim.enabled, vim.mode == .normal, window?.firstResponder === self,
            selectedRange().length == 0, var caret = vimScroll.cursor ?? position(selectedRange().location)
        {
            caret.size.width = ("M" as NSString).size(withAttributes: [.font: codeFont]).width
            NSColor.coset.withAlphaComponent(0.32).setFill()
            caret.fill()
        }
        for (peer, range) in remoteSelections where range.length > 0 && NSMaxRange(range) <= modelText.utf16.count {
            let rg = lm.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            peer.nsColor.withAlphaComponent(0.17).setFill()
            lm.enumerateEnclosingRects(
                forGlyphRange: rg, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
            ) { [weak self] r, _ in
                if let o = self?.textContainerOrigin { r.offsetBy(dx: o.x, dy: o.y).fill() }
            }
        }
        drawMarkers(in: rect)
    }
    private func drawMarkers(in dirtyRect: NSRect) {
        guard let project else { return }
        if numbered || relativeNumbers {
            let issues = project.result?.problems.filter { $0.path == project.active?.path }.map(\.line) ?? []
            let font = NSFont.monospacedDigitSystemFont(ofSize: max(10, cachedSize - 2.6), weight: .regular)
            for i in visibleLines() {
                guard let r = position(starts[i]), r.maxY > dirtyRect.minY, r.minY < dirtyRect.maxY else {
                    continue
                }
                let ink: NSColor =
                    issues.contains(i + 1) ? .systemRed : (project.line == i + 1 ? .coset : .numberInk)
                let value =
                    relativeNumbers && (!numbered || project.line != i + 1) ? abs(i + 1 - project.line) : i + 1
                let s = String(value) as NSString
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
                let size = s.size(withAttributes: attrs)
                s.draw(at: NSPoint(x: 34 - size.width, y: r.midY - size.height / 2), withAttributes: attrs)
                if issues.contains(i + 1) {
                    ink.setFill()
                    NSBezierPath(ovalIn: CGRect(x: 6, y: r.midY - 3, width: 6, height: 6)).fill()
                }
            }
        }
        for (peer, range) in remoteSelections {
            guard let r = position(NSMaxRange(range)) else { continue }
            let ink = peer.nsColor
            ink.setFill()
            NSRect(x: r.minX, y: r.minY, width: 2, height: r.height).fill()
            let label = String(peer.name.prefix(22)) as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: NSColor.white,
            ]
            let size = label.size(withAttributes: attrs)
            var box = CGRect(
                x: max(0, min(bounds.maxX - size.width - 13, r.minX)),
                y: (r.minY < visibleRect.minY + 15 ? r.minY + 2 : r.minY - 15), width: size.width + 10, height: 16)
            // Prefer a free slot after the last glyph on the same display
            // line. Never cover the preceding line of a wrapped suggestion.
            if let layout = layoutManager, let storage = textStorage {
                let at = NSMaxRange(range)
                let end: CGFloat
                if at < storage.length {
                    let gi = layout.glyphIndexForCharacter(at: at)
                    end = max(
                        r.maxX,
                        layout.lineFragmentUsedRect(forGlyphAt: gi, effectiveRange: nil).maxX
                            + textContainerOrigin.x)
                } else {
                    end = r.maxX
                }
                if end + box.width + 10 < visibleRect.maxX {
                    box.origin = CGPoint(x: end + 5, y: r.midY - 8)
                } else if let tc = textContainer {
                    let local = box.offsetBy(dx: -textContainerOrigin.x, dy: -textContainerOrigin.y)
                    let glyphs = layout.glyphRange(forBoundingRect: local, in: tc)
                    if (glyphs.length > 0 && layout.boundingRect(forGlyphRange: glyphs, in: tc).intersects(local))
                        || reviewDrawing.deletedRects.contains(where: { $0.intersects(box) })
                    {
                        // Only the caret fits. Keep the name in People.
                        continue
                    }
                }
            }
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            label.draw(at: CGPoint(x: box.minX + 5, y: box.minY + 1), withAttributes: attrs)
        }
    }
}

struct SourceEditor: NSViewRepresentable {
    @ObservedObject var project: Project
    func makeNSView(context: Context) -> NSScrollView { SourceView.make(project) }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let v = scroll.documentView as? SourceView else { return }
        v.configure()
        if v.fileID != project.activeID && project.active?.isSource == true {
            v.display(
                id: project.activeID, text: project.activeText, selection: project.savedPosition(project.activeID))
        }
        v.configureLineAuthors(in: scroll)
    }
    static func dismantleNSView(_ scroll: NSScrollView, coordinator: ()) {
        if let editor = scroll.documentView as? SourceView { editor.discussion.remove(from: editor) }
    }
}
