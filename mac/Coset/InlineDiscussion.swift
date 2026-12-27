import AppKit
import SwiftUI

extension Project {
    var discussionAnchor: SuggestionAnchor? {
        suggestionPanel.flatMap { discussionAnchor(for: $0) }
    }

    func discussionAnchor(for panel: SuggestionPanelMode) -> SuggestionAnchor? {
        switch panel {
        case .comment(let draft): return draft.anchor
        case .thread(let id): return suggestions.first { $0.id == id }?.anchor
        case .privateDraft(let id): return reviewNotebook.find(id, liveID)?.anchor
        case .list: return nil
        }
    }

    /// The relative mark of a stale thread is only a navigation hint. Review
    /// decisions and reattachment still require an exact range match.
    func discussionRange(_ anchor: SuggestionAnchor, for panel: SuggestionPanelMode) -> NSRange? {
        if let id = panel.threadID, let span = projection(anchor.file)?.span(id) { return span.shown }
        if let original = anchor.range(in: self) {
            return projection(anchor.file)?.range(original, toOriginal: false) ?? original
        }
        guard let mark = resolve(anchor.file, anchor.mark) else { return nil }
        return NSRange(location: mark.location, length: 0)
    }

    var unplacedDiscussion: Bool {
        guard let panel = suggestionPanel, let anchor = discussionAnchor else { return false }
        return file(anchor.file)?.isSource != true || discussionRange(anchor, for: panel) == nil
    }
}

extension SuggestionPanelMode {
    var cardID: String? {
        switch self {
        case .comment(let draft): return "comment/" + draft.id
        case .thread(let id): return "thread/" + id
        case .privateDraft(let id): return "draft/" + id
        case .list: return nil
        }
    }

    var threadID: String? {
        if case .thread(let id) = self { return id }
        return nil
    }

    var composer: CommentDraft? {
        if case .comment(let draft) = self { return draft }
        return nil
    }
}

/// Each card is a sibling of the text view in its clip view. They share the
/// document's vertical scroll but have independent SwiftUI state, focus and
/// undo. There are no attachments, invisible newlines or edits to the source.
final class InlineDiscussion: NSObject, NSLayoutManagerDelegate {
    private final class Card {
        let host: NSHostingView<InlineDiscussionCard>
        let panel: SuggestionPanelMode
        var rect = NSRect.zero
        var height: CGFloat = 128
        var requestedHeight: CGFloat?
        init(_ host: NSHostingView<InlineDiscussionCard>, _ panel: SuggestionPanelMode) {
            self.host = host
            self.panel = panel
        }
    }

    private struct Placement {
        let key: String
        let panel: SuggestionPanelMode
        let range: NSRange
        let newline: Int?
    }

    private var cards = [String: Card]()
    private var spacing = [Int: CGFloat]()
    private var gaps = [ClosedRange<CGFloat>]()
    private var active: String?
    private var revealKey: String?
    private var scheduled = false
    private var layingOut = false
    private var horizontal: NSObjectProtocol?
    private weak var observedClip: NSClipView?
    private var left: CGFloat = 0
    private var lastWidth: CGFloat = 0
    private let margin: CGFloat = 7
    private(set) var minimumHeight: CGFloat = 0
    var host: NSHostingView<InlineDiscussionCard>? { active.flatMap { cards[$0]?.host } }
    var rect: NSRect { active.flatMap { cards[$0]?.rect } ?? .zero }
    func frame(for key: String) -> NSRect? { cards[key]?.rect }
    var count: Int { cards.count }

    func host(containing view: NSView) -> NSView? {
        cards.values.first { view.isDescendant(of: $0.host) }?.host
    }

    deinit {
        if let horizontal { NotificationCenter.default.removeObserver(horizontal) }
    }

    func layoutManager(
        _ lm: NSLayoutManager, paragraphSpacingAfterGlyphAt glyph: Int,
        withProposedLineFragmentRect rect: NSRect
    ) -> CGFloat {
        let offset = lm.characterIndexForGlyph(at: glyph)
        // Keep a struck-out block at the start of the next line immediately
        // above its own text. It also owns space after this newline.
        let style = lm.textStorage?.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle
        return (style?.paragraphSpacing ?? 0) + (spacing[offset] ?? 0)
    }

    func refresh(_ editor: SourceView, reveal: Bool = false) {
        guard !layingOut, !cards.isEmpty || editor.project?.openDiscussions.isEmpty == false else { return }
        if reveal { revealKey = editor.project?.suggestionPanel?.cardID }
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self, weak editor] in
            guard let self, let editor else { return }
            self.scheduled = false
            self.update(editor)
        }
    }

    private func placements(_ p: Project, editor: SourceView, length: Int) -> [Placement] {
        guard p.editor === editor, p.layout != .paper, editor.fileID == p.activeID, !editor.starts.isEmpty
        else { return [] }
        return p.openDiscussions.compactMap { panel in
            guard let key = panel.cardID, let anchor = p.discussionAnchor(for: panel),
                anchor.file == editor.fileID, let range = p.discussionRange(anchor, for: panel),
                range.location <= length, NSMaxRange(range) <= length
            else { return nil }
            // Selections ending with a newline belong to the preceding line.
            // A wrapped line reserves space only below its last visual row.
            let line = editor.row(containing: range.location + max(0, range.length - 1))
            let after = line + 1 < editor.starts.count ? editor.starts[line + 1] - 1 : nil
            return Placement(key: key, panel: panel, range: range, newline: after)
        }
    }

    private func attach(_ place: Placement, project: Project, editor: SourceView, clip: NSClipView, width: CGFloat)
        -> Card
    {
        if let card = cards[place.key], card.host.superview === clip, card.panel.composer === place.panel.composer {
            return card
        }
        let key = place.key
        cards[key]?.host.removeFromSuperview()
        let root = InlineDiscussionCard(p: project, panel: place.panel) { [weak self, weak editor] size in
            guard let self, let editor, let card = self.cards[key], size > 1, ceil(size) != card.height else {
                return
            }
            card.requestedHeight = ceil(size)
            if project.suggestionPanel?.cardID == key, card.rect.isEmpty || editor.visibleRect.intersects(card.rect)
            {
                self.revealKey = key
            }
            self.refresh(editor)
        }
        let host = NSHostingView(rootView: root)
        host.sizingOptions = []
        host.autoresizingMask = []
        host.setAccessibilityIdentifier("coset.inlineDiscussion")
        host.frame = NSRect(x: 0, y: 0, width: width, height: 128)
        let card = Card(host, place.panel)
        cards[key] = card
        clip.addSubview(host, positioned: .above, relativeTo: editor)
        return card
    }

    private func update(_ editor: SourceView) {
        guard let clip = editor.enclosingScrollView?.contentView, let lm = editor.layoutManager,
            let container = editor.textContainer, let storage = editor.textStorage, let p = editor.project
        else { return }
        let places = placements(p, editor: editor, length: storage.length)
        guard !places.isEmpty else {
            remove(from: editor)
            return
        }
        guard !editor.hasMarkedText(), clip.bounds.width > 1, clip.bounds.height > 1 else { return }
        layingOut = true
        defer {
            layingOut = false
            if cards.values.contains(where: { $0.requestedHeight != nil }) { refresh(editor) }
        }
        active = p.suggestionPanel?.cardID
        observe(clip, editor: editor)
        let available = floor(clip.bounds.width)
        left = min(editor.textContainerOrigin.x, max(8, available - 340))
        let width = min(650, max(1, available - left - 12))
        let origin = editor.visibleRect.origin
        let keep = Set(places.map(\.key))
        var shift: CGFloat = 0
        for key in cards.keys.filter({ !keep.contains($0) }) {
            if let removed = cards.removeValue(forKey: key) {
                if removed.rect.maxY <= origin.y { shift -= removed.height + 2 * margin }
                removed.host.removeFromSuperview()
            }
        }
        var offsets = [String: CGFloat]()
        var reservations = [Int: CGFloat]()
        for place in places {
            let card = attach(place, project: p, editor: editor, clip: clip, width: width)
            if let height = card.requestedHeight {
                if !card.rect.isEmpty, card.rect.maxY <= origin.y { shift += height - card.height }
                card.height = height
                card.requestedHeight = nil
            }
            let at = place.newline ?? storage.length
            offsets[place.key] = reservations[at] ?? 0
            reservations[at, default: 0] += card.height + 2 * margin
        }
        let endSpace = reservations.removeValue(forKey: storage.length)
        let old = spacing
        spacing = reservations
        let relayout = lastWidth != available || old != spacing || minimumHeight > 0 && endSpace == nil
        lastWidth = available
        lm.delegate = self
        if relayout {
            minimumHeight = 0
            reflow(editor, previous: old)
        }
        lm.ensureLayout(for: container)
        var bands = [ClosedRange<CGFloat>]()
        var target: (Placement, CGRect)?
        var minimum: CGFloat = 0
        for place in places {
            guard let card = cards[place.key], let at = editor.position(place.newline ?? storage.length) else {
                continue
            }
            let y = ceil(at.maxY) + (offsets[place.key] ?? 0)
            card.rect = NSRect(x: clip.bounds.minX + left, y: y + margin, width: width, height: card.height)
            if place.newline == nil {
                minimum = max(minimum, card.rect.maxY + 17)
            } else if let end = place.newline, offsets[place.key] == 0, let space = spacing[end] {
                bands.append(y...(y + space))
            }
            if revealKey == place.key { target = (place, at) }
        }
        gaps = bands.sorted { $0.lowerBound < $1.lowerBound }
        minimumHeight = minimum
        if minimum > 0 {
            let height = max(minimum, clip.bounds.height)
            if abs(editor.frame.height - height) > 0.5 {
                editor.setFrameSize(NSSize(width: editor.frame.width, height: height))
            }
        }
        for card in cards.values { card.host.frame = clip.convert(card.rect, from: editor) }
        revealKey = nil
        if let (place, at) = target, let card = cards[place.key] {
            reveal(editor, place: place, target: at, rect: card.rect)
        } else if abs(shift) > 0.5 {
            editor.restore(CGPoint(x: origin.x, y: origin.y + shift))
        }
        editor.needsDisplay = true
    }

    private func observe(_ clip: NSClipView, editor: SourceView) {
        guard observedClip !== clip else { return }
        if let horizontal { NotificationCenter.default.removeObserver(horizontal) }
        observedClip = clip
        clip.postsBoundsChangedNotifications = true
        horizontal = NotificationCenter.default.addObserver(
            forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
        ) { [weak self, weak editor, weak clip] _ in
            guard let self, let editor, let clip else { return }
            let x = clip.bounds.minX + self.left
            for card in self.cards.values where card.host.frame.minX != x {
                card.rect.origin.x = x
                card.host.setFrameOrigin(NSPoint(x: x, y: card.host.frame.minY))
            }
            if self.lastWidth != floor(clip.bounds.width) { self.refresh(editor) }
        }
    }

    private func reveal(_ editor: SourceView, place: Placement, target: CGRect, rect: CGRect) {
        let viewport = editor.visibleRect
        guard viewport.height > 1 else { return }
        var top = editor.position(place.range.location)?.minY ?? target.minY
        if let id = place.panel.threadID, let deletion = editor.reviewDrawing.deletionRect(id) {
            top = min(top, deletion.minY)
        }
        let spare = max(0, viewport.height - (rect.maxY - top) - 24)
        let context = min(2 * target.height, spare)
        let bottom = min(editor.bounds.maxY, rect.maxY + 12 + context)
        let y = max(bottom - viewport.height, min(top - 10, viewport.minY))
        if abs(y - viewport.minY) > 0.5 { editor.restore(CGPoint(x: viewport.minX, y: y)) }
    }

    /// Count text rows, including wraps, in both directions. A single Vim
    /// motion can cross several discussions or a stack on the same line.
    func displayTarget(from start: CGFloat, to target: CGFloat) -> CGFloat {
        var y = target
        if target >= start {
            for gap in gaps where start < gap.lowerBound && y >= gap.lowerBound {
                y += gap.upperBound - gap.lowerBound
            }
        } else {
            for gap in gaps.reversed() where start >= gap.upperBound && y < gap.upperBound {
                y -= gap.upperBound - gap.lowerBound
            }
        }
        return y
    }

    private func reflow(_ editor: SourceView, previous: [Int: CGFloat]) {
        guard let lm = editor.layoutManager, let storage = editor.textStorage, let tc = editor.textContainer
        else { return }
        for offset in Set(previous.keys).union(spacing.keys)
        where storage.length > 0 && previous[offset] != spacing[offset] {
            let at = min(offset, storage.length - 1)
            let range = storage.mutableString.lineRange(for: NSRange(location: at, length: 0))
            lm.invalidateLayout(forCharacterRange: range, actualCharacterRange: nil)
        }
        if !editor.reviewDrawing.deletedRects.isEmpty { editor.updateReviewDecorations() }
        lm.ensureLayout(for: tc)
        editor.sizeToFit()
        editor.authorRuler?.needsDisplay = true
    }

    func remove(from editor: SourceView) {
        revealKey = nil
        guard !cards.isEmpty else { return }
        layingOut = true
        defer { layingOut = false }
        let old = spacing
        let origin = editor.visibleRect.origin
        var dy: CGFloat = 0
        for card in cards.values {
            if card.rect.maxY <= origin.y { dy += card.height + 2 * margin }
            card.host.removeFromSuperview()
        }
        if let horizontal { NotificationCenter.default.removeObserver(horizontal) }
        horizontal = nil
        observedClip = nil
        cards.removeAll()
        gaps.removeAll()
        spacing.removeAll()
        active = nil
        editor.layoutManager?.delegate = nil
        minimumHeight = 0
        reflow(editor, previous: old)
        if dy > 0 { editor.restore(CGPoint(x: origin.x, y: origin.y - dy)) }
        editor.needsDisplay = true
    }
}

struct InlineDiscussionCard: View {
    @ObservedObject var p: Project
    let panel: SuggestionPanelMode
    let measured: (CGFloat) -> Void
    var body: some View {
        DiscussionPane(p: p, panel: panel)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(Color(nsColor: .separatorColor)))
            .fixedSize(horizontal: false, vertical: true)
            .background {
                GeometryReader { geo in
                    Color.clear.onChange(of: geo.size.height, initial: true) { _, value in measured(value + 2) }
                }
            }
            .padding(1)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
