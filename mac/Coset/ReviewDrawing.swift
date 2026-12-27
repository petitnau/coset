import AppKit

extension NSTextStorage {
    var sourceSnapshot: String {
        mutableString.substring(with: NSRange(location: 0, length: length))
    }
}

/// TextKit reserves space, but there are no ghost characters or attachments
/// in the string. Cursor movement, IME, yanks and TeX all see clean text.
final class ReviewDrawing {
    private static let attribute = NSAttributedString.Key("CosetReview")
    private struct Ghost {
        let id: String
        let color: NSColor
        let label: NSAttributedString
        var rect: NSRect
        let blockOffset: CGFloat?
    }
    private var lastView: ReviewText?
    private var ghosts = [Ghost]()
    private var styled = false
    private var pendingResize = false
    private var lastWidth: CGFloat = 0

    func hitDeletion(_ point: NSPoint) -> String? { ghosts.first { $0.rect.contains(point) }?.id }
    var deletedRects: [NSRect] { ghosts.map(\.rect) }
    func deletionRect(_ id: String) -> NSRect? { ghosts.first(where: { $0.id == id })?.rect }

    func resized(_ editor: SourceView) {
        guard styled, !pendingResize else { return }
        pendingResize = true
        DispatchQueue.main.async { [weak editor, weak self] in
            guard let self, let editor else { return }
            pendingResize = false
            guard !editor.hasMarkedText(), let width = editor.textContainer?.containerSize.width, width != lastWidth
            else { return }
            editor.updateReviewDecorations()
            // A deletion that no longer fits inline reserves an extra row.
            // Recheck the active discussion after TextKit has that final layout.
            if editor.project?.editor === editor { editor.project?.keepReviewVisible() }
        }
    }

    private func clean(_ editor: SourceView, _ storage: NSTextStorage) {
        guard styled else { return }
        styled = false
        lastView = nil
        ghosts = []
        let all = NSRange(location: 0, length: storage.length)
        var decorated = [NSRange]()
        storage.enumerateAttribute(Self.attribute, in: all, options: []) { value, r, _ in
            if value != nil { decorated.append(r) }
        }
        storage.beginEditing()
        for r in decorated {
            storage.removeAttribute(Self.attribute, range: r)
            storage.removeAttribute(.kern, range: r)
            storage.addAttribute(.paragraphStyle, value: editor.paragraph, range: r)
            storage.addAttribute(.foregroundColor, value: NSColor.sourceInk, range: r)
        }
        storage.endEditing()
        if editor.textContainerInset.height != 17 { editor.textContainerInset.height = 17 }
    }

    private struct Deleted {
        let id: String
        let at: Int
        let ink: NSColor
        let text: String
        let line: NSRange
        let width: CGFloat
        let fits: Bool
    }

    func update(_ editor: SourceView, change: SourceEdit?, ifNeeded: Bool) {
        guard let storage = editor.textStorage, let p = editor.project else { return }
        guard p.reviewView == .suggestions, editor.fileID == p.activeID, let view = p.activeReview,
            !view.spans.isEmpty,
            storage.sourceSnapshot.sameSource(as: view.text), let container = editor.textContainer,
            let lm = editor.layoutManager
        else {
            clean(editor, storage)
            return
        }
        let sameWidth = lastWidth == container.containerSize.width
        if ifNeeded && sameWidth && lastView?.presentationID == view.presentationID { return }
        defer { lastView = view }
        if sameWidth, let change, let lastView,
            amend(change, from: lastView, to: view, editor: editor, storage: storage, project: p)
        {
            return
        }
        clean(editor, storage)
        lastWidth = container.containerSize.width
        let column = max(80, min(4000, lastWidth - editor.paragraph.headIndent - 4))
        let rows = Dictionary(uniqueKeysWithValues: p.suggestions.map { ($0.id, $0) })
        let text = storage.mutableString
        let height = editor.paragraph.minimumLineHeight
        let font = editor.codeFont
        let style: [NSAttributedString.Key: Any] = [.font: font, .ligature: 0]
        let changes: [Deleted] = view.spans.compactMap { span in
            guard let row = rows[span.id], !row.anchor.original.isEmpty else { return nil }
            let at = span.shown.location
            let line = text.lineRange(for: NSRange(location: at, length: 0))
            let value = row.anchor.original.replacingOccurrences(of: "\t", with: "⇥")
            let simple = !value.contains(where: \.isNewline) && value.utf16.count < 180
            let width = simple ? ceil((value as NSString).size(withAttributes: style).width) + 7 : column
            let fits =
                simple && width < column * 0.68 && line.length > 0
                && (at == line.location
                    || (text.character(at: at - 1) != 9 && !UTF16.isTrailSurrogate(text.character(at: at - 1))))
            return Deleted(id: row.id, at: at, ink: row.note.ink, text: value, line: line, width: width, fits: fits)
        }
        let repeated = Dictionary(grouping: changes, by: \.at).filter { $0.value.count > 1 }
        var blocks = Set(changes.filter { !$0.fits || repeated[$0.at] != nil }.map(\.id))
        // Word wrapping may drop the kern on trailing whitespace. Verify
        // the actual glyph positions before drawing over a line of source.
        for pass in 0...1 {
            if pass > 0 { clean(editor, storage) }
            styled = true
            var styles = [Int: (NSRange, NSMutableParagraphStyle)]()
            var reserved = [Int: CGFloat]()
            var blockLabels = [String: (NSAttributedString, CGFloat, CGFloat)]()
            func paragraph(_ line: NSRange) -> NSMutableParagraphStyle {
                if let existing = styles[line.location] { return existing.1 }
                let value = editor.paragraph.mutableCopy() as! NSMutableParagraphStyle
                styles[line.location] = (line, value)
                return value
            }
            storage.beginEditing()
            for span in view.spans where span.shown.length > 0 {
                guard let row = rows[span.id] else { continue }
                storage.addAttributes([.foregroundColor: row.note.ink, Self.attribute: true], range: span.shown)
            }
            for item in changes {
                if blocks.contains(item.id) {
                    let ps = NSMutableParagraphStyle()
                    ps.lineBreakMode = .byCharWrapping
                    ps.minimumLineHeight = height
                    ps.maximumLineHeight = height
                    let label = NSAttributedString(
                        string: item.text.replacingOccurrences(of: "\r\n", with: "\n")
                            .replacingOccurrences(of: "\n", with: "↵\n"),
                        attributes: [
                            .font: font, .paragraphStyle: ps, .ligature: 0, .foregroundColor: item.ink,
                            .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        ])
                    let h = max(
                        height,
                        ceil(
                            label.boundingRect(
                                with: NSSize(width: column, height: .greatestFiniteMagnitude),
                                options: [.usesLineFragmentOrigin, .usesFontLeading]
                            )
                            .height))
                    let before = reserved[item.line.location] ?? 0
                    blockLabels[item.id] = (label, before, h)
                    reserved[item.line.location] = before + h
                } else if item.at == item.line.location {
                    paragraph(item.line).firstLineHeadIndent = item.width
                } else {
                    storage.addAttributes(
                        [.kern: item.width, Self.attribute: true], range: NSRange(location: item.at - 1, length: 1))
                }
            }
            for (at, h) in reserved where at > 0 {
                let prior = text.lineRange(for: NSRange(location: at - 1, length: 0))
                paragraph(prior).paragraphSpacing = h
            }
            for (_, pair) in styles {
                storage.addAttributes([.paragraphStyle: pair.1, Self.attribute: true], range: pair.0)
            }
            storage.endEditing()
            if let h = reserved[0] { editor.textContainerInset.height = 17 + h }
            lm.ensureLayout(for: container)
            var reflow = false
            ghosts = []
            for item in changes {
                let box: NSRect
                let label: NSAttributedString
                var blockOffset: CGFloat?
                if let (block, before, h) = blockLabels[item.id], let row = editor.position(item.line.location) {
                    label = block
                    blockOffset = before - (reserved[item.line.location] ?? 0)
                    box = NSRect(
                        x: editor.textContainerOrigin.x, y: row.minY - (reserved[item.line.location] ?? 0) + before,
                        width: column, height: h)
                } else {
                    label = NSAttributedString(
                        string: item.text,
                        attributes: [
                            .font: font, .ligature: 0,
                            .foregroundColor: item.ink, .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                        ])
                    guard
                        let layout = inlineBox(
                            at: item.at, line: item.line, width: item.width,
                            height: label.size().height, editor: editor)
                    else {
                        blocks.insert(item.id)
                        reflow = true
                        continue
                    }
                    box = layout
                }
                ghosts.append(
                    Ghost(id: item.id, color: item.ink, label: label, rect: box, blockOffset: blockOffset))
            }
            if !reflow { break }
        }
    }

    private func inlineBox(at: Int, line: NSRange, width: CGFloat, height: CGFloat, editor: SourceView) -> NSRect? {
        guard let end = editor.position(at) else { return nil }
        let start = end.minX - width
        guard start >= editor.textContainerOrigin.x - 1 else { return nil }
        if at > line.location {
            guard let prev = editor.position(at - 1), prev.minY == end.minY, start >= prev.minX else { return nil }
        }
        return NSRect(x: start + 2, y: end.midY - height / 2, width: width - 4, height: height)
    }

    /// TextKit shifts existing attributes with the text. When just one proposal
    /// changes inside its bounds, retain the spacing for all other deletions.
    /// Always measure their final positions again after the paragraph wraps.
    private func amend(
        _ change: SourceEdit, from prior: ReviewText, to view: ReviewText,
        editor: SourceView, storage: NSTextStorage, project: Project
    ) -> Bool {
        let r = change.range
        guard styled, let lm = editor.layoutManager, let container = editor.textContainer,
            prior.spans.count == view.spans.count, prior.original.sameSource(as: view.original),
            let old = prior.spans.first(where: {
                $0.shown.location < r.location && NSMaxRange(r) <= NSMaxRange($0.shown)
            }),
            let owner = project.suggestions.first(where: { $0.id == old.id }),
            !change.text.contains(where: \.isNewline),
            (prior.text as NSString).lineRange(for: NSRange(location: r.location, length: 0)).location < r.location,
            !(prior.text as NSString).substring(with: r).contains(where: \.isNewline)
        else { return false }
        let added = change.text.utf16.count
        let delta = added - r.length
        let local = NSRange(location: r.location - old.shown.location, length: r.length)
        for (a, b) in zip(prior.spans, view.spans) {
            guard a.id == b.id, a.original == b.original, a.edit.author == b.edit.author else { return false }
            if a.id == old.id {
                guard a.shown.location == b.shown.location, a.shown.length + delta == b.shown.length,
                    (a.edit.replacement as NSString).replacingCharacters(in: local, with: change.text)
                        .sameSource(as: b.edit.replacement)
                else { return false }
            } else {
                // In particular, never displace a kern anchored to a removed character.
                guard a.shown.location != NSMaxRange(r),
                    a.edit.replacement.sameSource(as: b.edit.replacement)
                else { return false }
            }
        }
        if added > 0 {
            let at = r.location
            let paragraph = storage.attribute(.paragraphStyle, at: at - 1, effectiveRange: nil) ?? editor.paragraph
            storage.addAttributes(
                [.foregroundColor: owner.note.ink, .paragraphStyle: paragraph, Self.attribute: true],
                range: NSRange(location: at, length: added))
        }
        lm.ensureLayout(for: container)
        for i in ghosts.indices {
            let item = ghosts[i]
            guard let span = view.span(item.id) else { return false }
            let at = span.shown.location
            let line = storage.mutableString.lineRange(for: NSRange(location: at, length: 0))
            if let offset = item.blockOffset {
                guard let row = editor.position(line.location) else { return false }
                ghosts[i].rect.origin.y = row.minY + offset
            } else {
                guard
                    let box = inlineBox(
                        at: at, line: line, width: item.rect.width + 4,
                        height: item.rect.height, editor: editor)
                else { return false }
                ghosts[i].rect = box
            }
        }
        return true
    }

    func draw(_ dirty: NSRect, focus: String?) {
        for item in ghosts where item.rect.intersects(dirty) {
            item.color.withAlphaComponent(item.id == focus ? 0.18 : 0.065).setFill()
            NSBezierPath(roundedRect: item.rect.insetBy(dx: -1, dy: 0), xRadius: 2, yRadius: 2).fill()
            item.label.draw(with: item.rect, options: [.usesLineFragmentOrigin, .usesFontLeading])
        }
    }
}

extension SourceView {
    // The marker is part of the existing number gutter, even for an
    // insertion at EOF or an empty selection with nothing to underline.
    func reviewMarker(for index: Int) -> NSRect? {
        guard starts.indices.contains(index), let line = position(starts[index]) else { return nil }
        return NSRect(x: textContainerOrigin.x - 14, y: line.midY - 8, width: 14, height: 16)
    }

    func openReviewMarker(at point: NSPoint) -> Bool {
        guard let p = project, p.activeID == fileID, point.x < textContainerOrigin.x else { return false }
        let visible = visibleLines()
        let hits = p.suggestions.filter { row in
            guard p.showsMarker(row), row.anchor.file == fileID, let range = p.displayedRange(row) else { return false }
            let index = self.row(containing: range.location)
            return visible.contains(index) && reviewMarker(for: index)?.contains(point) == true
        }
        guard let first = hits.first else { return false }
        if let unopened = hits.first(where: { !p.discussionOpen($0.id) }) {
            p.showSuggestion(unopened)
        } else {
            let item = hits.first { $0.id == p.currentSuggestion?.id } ?? first
            p.dismissDiscussion(.thread(item.id))
        }
        return true
    }

    func reviewHit(at point: NSPoint) -> Suggestion? {
        guard let p = project, p.activeID == fileID else { return nil }
        if let id = reviewDrawing.hitDeletion(point) { return p.suggestions.first { $0.id == id } }
        guard let lm = layoutManager, let tc = textContainer, lm.numberOfGlyphs > 0 else { return nil }
        let local = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        let i = lm.glyphIndex(for: local, in: tc)
        guard i < lm.numberOfGlyphs,
            lm.boundingRect(forGlyphRange: NSRange(location: i, length: 1), in: tc).contains(local)
        else { return nil }
        let at = lm.characterIndexForGlyph(at: i)
        return p.suggestions.first { row in
            guard p.showsMarker(row), row.anchor.file == fileID, let r = p.displayedRange(row) else { return false }
            return NSLocationInRange(at, r) || (r.length == 0 && r.location == at)
        }
    }

    func drawSuggestions(in rect: NSRect, layout lm: NSLayoutManager, container: NSTextContainer) {
        guard let p = project, p.activeID == fileID else { return }
        var focus: String?
        if case .thread(let id) = p.suggestionPanel { focus = id }
        let offset = textContainerOrigin
        let visible = lm.characterRange(
            forGlyphRange: lm.glyphRange(
                forBoundingRect: rect.offsetBy(dx: -offset.x, dy: -offset.y), in: container), actualGlyphRange: nil)
        func paint(_ r: NSRange, _ ink: NSColor, _ selected: Bool, _ comment: Bool) {
            guard NSMaxRange(r) <= (textStorage?.length ?? 0) else { return }
            if r.length == 0 {
                guard let caret = position(r.location), caret.intersects(rect) else { return }
                ink.setFill()
                caret.insetBy(dx: -1, dy: 1).fill()
            } else if NSIntersectionRange(visible, r).length > 0 {
                let glyphs = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
                let height = paragraph.minimumLineHeight
                lm.enumerateEnclosingRects(
                    forGlyphRange: glyphs,
                    withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container
                ) { box, _ in
                    var r = box.offsetBy(dx: offset.x, dy: offset.y)
                    r.size.height = min(r.height, height)
                    ink.withAlphaComponent(selected ? 0.21 : 0.09).setFill()
                    r.fill()
                    ink.withAlphaComponent(0.82).setFill()
                    NSRect(x: r.minX, y: r.maxY - 2, width: r.width, height: comment ? 2 : 1).fill()
                }
            }
        }
        var icons = [Int: (active: Bool, count: Int)]()
        let lines = visibleLines()
        for row in p.suggestions where p.showsMarker(row) && row.anchor.file == fileID {
            guard let area = p.displayedRange(row) else { continue }
            let line = self.row(containing: area.location)
            if lines.contains(line) {
                let prior = icons[line] ?? (false, 0)
                icons[line] = (prior.0 || p.discussionOpen(row.id), prior.1 + 1)
            }
            if row.isComment || p.isContested(row) {
                paint(area, .systemOrange, row.id == focus, true)
            } else if !row.diverged, area.length > 0 {
                paint(area, row.note.ink, row.id == focus, false)
            }
        }
        for (index, item) in icons {
            guard let box = reviewMarker(for: index), box.intersects(rect) else { continue }
            let glyph = item.count > 1 ? "bubble.left.and.bubble.right" : "bubble.left"
            let symbol = NSImage(systemSymbolName: glyph + (item.active ? ".fill" : ""), accessibilityDescription: nil)
            symbol?.withSymbolConfiguration(.init(paletteColors: [.controlAccentColor]))?.draw(
                in: box.insetBy(dx: 1.5, dy: 3), from: .zero, operation: .sourceOver, fraction: 1,
                respectFlipped: true, hints: nil)
        }
        for panel in p.openDiscussions {
            guard case .comment(let draft) = panel, draft.anchor.file == fileID,
                let range = draft.anchor.range(in: p) else { continue }
            paint(p.activeReview?.range(range, toOriginal: false) ?? range, .systemOrange, true, true)
        }
        reviewDrawing.draw(rect, focus: focus)
    }
}
