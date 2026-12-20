import AppKit
import CosetTypeset
import PDFKit

/// Both panes work in their own clip coordinates. PDFKit scales the
/// document inside its scroll view, so a view height in window points is
/// not interchangeable with a height in document points.
struct Viewport {
    let rect: CGRect
    let flipped: Bool
    init(_ clip: NSClipView) {
        rect = clip.bounds
        flipped = clip.isFlipped
    }
    init(_ rect: CGRect, flipped: Bool) {
        self.rect = rect
        self.flipped = flipped
    }
    func fraction(_ y: CGFloat) -> CGFloat {
        guard rect.height > 0 else { return 0.5 }
        return min(1, max(0, (flipped ? y - rect.minY : rect.maxY - y) / rect.height))
    }
    func coordinate(_ fraction: CGFloat) -> CGFloat {
        rect.minY + (flipped ? fraction : 1 - fraction) * rect.height
    }
    func origin(_ y: CGFloat, at fraction: CGFloat) -> CGPoint {
        CGPoint(x: rect.minX, y: rect.minY + y - coordinate(min(1, max(0, fraction))))
    }
}

extension SourceView {
    struct Passage {
        let offset: Int
        let fraction: CGFloat
    }
    var readingClip: NSClipView? { enclosingScrollView?.contentView }
    func visibleFraction(at point: CGPoint) -> CGFloat {
        guard let clip = readingClip else { return 0.5 }
        return Viewport(clip).fraction(clip.convert(point, from: self).y)
    }
    func passage(at offset: Int) -> Passage? {
        guard offset >= 0, offset != NSNotFound, let box = position(offset), let clip = readingClip,
            clip.bounds.minY...clip.bounds.maxY ~= clip.convert(box, from: self).midY
        else { return nil }
        return Passage(offset: offset, fraction: visibleFraction(at: CGPoint(x: box.midX, y: box.midY)))
    }
    func visiblePassage(caret: Bool) -> Passage? {
        if caret, let place = passage(at: selectedRange().location) { return place }
        let at = characterIndexForInsertion(at: CGPoint(x: visibleRect.midX, y: visibleRect.midY))
        return passage(at: at)
    }
    func place(_ place: Passage, select: Bool = false) {
        guard let clip = readingClip, let box = position(place.offset) else { return }
        if select {
            vimScroll.stop()
            setSelectedRange(NSRange(location: place.offset, length: 0))
            window?.makeFirstResponder(self)
        }
        let y = clip.convert(box, from: self).midY
        var target = Viewport(clip).origin(y, at: place.fraction)
        if select && !visibleRect.contains(CGPoint(x: box.minX, y: visibleRect.midY)) {
            target.x = max(0, box.minX - textContainerOrigin.x)
        }
        restore(target)
        if select, let storage = textStorage, storage.length > 0 {
            let range = storage.mutableString.lineRange(for: selectedRange())
            if range.length > 0 { showFindIndicator(for: range) }
        }
    }
    /// TextKit's displayed row, including wrapped fragments of one TeX line.
    func offset(for hit: SyncTeXIndex.Hit, in index: SyncTeXIndex, word: String? = nil) -> Int? {
        guard let range = index.range(hit.path, line: hit.line), let storage = textStorage,
            NSMaxRange(range) <= storage.length
        else { return nil }
        // For explicit clicks on a wrapped paragraph a unique printed word
        // is a better insertion point than the middle of the matching row.
        if let word, (2...128).contains(word.utf16.count), range.length <= 65536 {
            let text = storage.mutableString
            let first = text.range(of: word, options: .literal, range: range)
            if first.location != NSNotFound
                && first == text.range(of: word, options: [.backwards, .literal], range: range)
            {
                return first.location
            }
        }
        let offset = range.location + min(max(0, range.length - 1), Int(Double(range.length) * hit.progress))
        guard offset < storage.length else { return offset }
        return storage.mutableString.rangeOfComposedCharacterSequence(at: offset).location
    }
}

extension PaperView {
    struct Spot {
        let page: Int
        let y: CGFloat
        let fraction: CGFloat
    }
    var readingClip: NSClipView? { documentView?.enclosingScrollView?.contentView }
    var stack: PaperStack? { superview as? PaperStack }
    func visibleFraction(at point: CGPoint) -> CGFloat {
        guard let clip = readingClip else { return 0.5 }
        return Viewport(clip).fraction(clip.convert(point, from: self).y)
    }
    func spot(at fraction: CGFloat) -> Spot? {
        guard let clip = readingClip, let document, clip.bounds.height > 1 else { return nil }
        let point = convert(CGPoint(x: clip.bounds.midX, y: Viewport(clip).coordinate(fraction)), from: clip)
        guard let page = page(for: point, nearest: true) else { return nil }
        return Spot(
            page: document.index(for: page) + 1,
            y: page.bounds(for: .mediaBox).maxY - convert(point, to: page).y, fraction: fraction)
    }
    func coordinate(page n: Int, y: CGFloat) -> CGFloat? {
        guard let clip = readingClip, let document, n > 0, n <= document.pageCount,
            let page = document.page(at: n - 1)
        else { return nil }
        let bounds = page.bounds(for: .mediaBox)
        let point = convert(CGPoint(x: bounds.midX, y: bounds.maxY - y), from: page)
        return clip.convert(point, from: self).y
    }
    func fraction(_ hit: SyncTeXIndex.Hit) -> CGFloat? {
        guard let clip = readingClip, let y = coordinate(page: hit.page, y: hit.y),
            y >= clip.bounds.minY - 1, y <= clip.bounds.maxY + 1
        else { return nil }
        return Viewport(clip).fraction(y)
    }
    func place(_ spot: Spot) {
        guard let y = coordinate(page: spot.page, y: spot.y) else { return }
        alignCoordinate(y, at: spot.fraction)
    }
    func alignCoordinate(_ y: CGFloat, at fraction: CGFloat) {
        guard let clip = readingClip, clip.bounds.height > 0 else { return }
        let target = Viewport(clip).origin(y, at: fraction)
        if abs(target.y - clip.bounds.minY) > 0.25 { restore(target) }
    }
    func reveal(_ hit: SyncTeXIndex.Hit, at fraction: CGFloat, highlight: Bool = false) {
        place(Spot(page: hit.page, y: hit.y, fraction: fraction))
        guard highlight, let page = document?.page(at: hit.page - 1), let doc = documentView else { return }
        let b = page.bounds(for: .mediaBox)
        if let clip = readingClip {
            let left = clip.convert(convert(CGPoint(x: b.minX + hit.x, y: b.maxY - hit.y), from: page), from: self)
                .x
            let right =
                clip.convert(convert(CGPoint(x: b.minX + hit.endX, y: b.maxY - hit.y), from: page), from: self).x
            if max(left, right) < clip.bounds.minX || min(left, right) > clip.bounds.maxX {
                restore(CGPoint(x: left - clip.bounds.width * 0.25, y: clip.bounds.minY))
            }
        }
        let rect = CGRect(x: b.minX, y: b.maxY - hit.y - 5, width: b.width, height: 17)
        let box = doc.convert(convert(rect, from: page), from: self)
        let flash = JumpHighlight(frame: box)
        flash.wantsLayer = true
        flash.layer?.backgroundColor = NSColor.coset.withAlphaComponent(0.19).cgColor
        doc.subviews.compactMap { $0 as? JumpHighlight }.forEach { $0.removeFromSuperview() }
        doc.addSubview(flash)
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { flash.removeFromSuperview() }
        } else {
            NSAnimationContext.runAnimationGroup(
                { context in
                    context.duration = 1.1
                    flash.animator().alphaValue = 0
                }, completionHandler: { flash.removeFromSuperview() })
        }
    }
}

private final class JumpHighlight: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Preserve the rendered row across both a width change (wrapping) and
/// a height change (discussion drawer). The text view's own frame can
/// stay the same height while its visible content area shrinks.
final class SourceScrollView: NSScrollView {
    private var resizing = false
    private var ready: (() -> Void)?
    private var queued = false

    /// SwiftUI can construct this view several run loops before it has a
    /// window or usable bounds. Wait for both before consuming a jump.
    func whenAttached(_ action: @escaping () -> Void) {
        ready = action
        scheduleReady()
    }

    private var attached: Bool {
        window != nil && documentView?.window != nil && contentView.bounds.width > 1
            && contentView.bounds.height > 1
    }

    private func scheduleReady() {
        guard ready != nil, !queued, attached else { return }
        queued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.queued = false
            guard self.attached, let action = self.ready else { return }
            self.ready = nil
            action()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleReady()
    }

    override func layout() {
        super.layout()
        scheduleReady()
    }

    override func setFrameSize(_ size: NSSize) {
        defer { scheduleReady() }
        guard !resizing, window != nil, size != frame.size, size.width > 80, size.height > 40,
            let editor = documentView as? SourceView, let passage = editor.resizePassage
        else {
            super.setFrameSize(size)
            return
        }
        resizing = true
        super.setFrameSize(size)
        editor.place(passage)
        resizing = false
    }
}
