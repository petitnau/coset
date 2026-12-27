import AppKit
import CosetTypeset

/// Both panes follow one curve in (source, PDF) coordinates. Smooth the
/// positions in the document, never the wheel events. Reversing direction
/// or stopping therefore doesn't have to catch up with an animation.
struct LinkedScroll {
    let index: SyncTeXIndex
    let path: String
    let editor: SourceView
    let pdf: PaperView
    let source: NSClipView
    let paper: NSClipView
    let fraction: CGFloat

    init?(_ project: Project) {
        guard let pdf = project.preview, let map = pdf.map, map.build.matches(project),
            pdf.stack?.surface.version ?? -1 < 0, let editor = project.editor, let path = project.active?.path,
            map.build.files[path] == editor.fileID, let source = editor.readingClip, let paper = pdf.readingClip,
            source.bounds.height > 1, paper.bounds.height > 1
        else { return nil }
        self.index = map.index
        self.path = path
        self.editor = editor
        self.pdf = pdf
        self.source = source
        self.paper = paper
        self.fraction = project.reading.followFraction
    }

    typealias Alignment = ScrollAlignment

    func alignment(from side: ReadingCoordinator.Side) -> Alignment? {
        let follower = side == .source ? paper : source
        guard let y = origin(from: side)?.y else { return nil }
        let offset = follower.bounds.minY - y
        // Independently positioned panes may show unrelated passages.
        // In that case the first scroll should find the matching passage.
        guard abs(offset) > 1, abs(offset) < follower.bounds.height else { return nil }
        return Alignment(index: ObjectIdentifier(index), origin: y, offset: offset)
    }

    /// A wrapped TeX line can occupy a different number of rows on each
    /// side. Give every printed baseline a continuous position in the
    /// rendered line instead of snapping it to the nearest editor row.
    private func extent(_ line: Int) -> CGRect? {
        guard let range = index.range(path, line: line),
            let first = editor.position(range.location),
            let last = editor.position(range.location + max(0, range.length - 1))
        else { return nil }
        return source.convert(first.union(last), from: editor)
    }

    func origin(from side: ReadingCoordinator.Side) -> CGPoint? {
        let rows = index.scrollRows(path)
        guard !rows.isEmpty else { return nil }
        // Locate the insertion point without laying out any distant text
        // or asking PDFKit to open pages elsewhere in the paper.
        let before: (SyncTeXIndex.ScrollRow) -> Bool
        var inMargin = false
        switch side {
        case .source:
            let focus = Viewport(source).coordinate(fraction)
            let point = editor.convert(CGPoint(x: source.bounds.midX, y: focus), from: source)
            let line = editor.row(containing: editor.characterIndexForInsertion(at: point)) + 1
            guard let box = extent(line), box.height > 0 else { return nil }
            let progress = Viewport(box, flipped: source.isFlipped).fraction(focus)
            before = { ($0.line, $0.progress) < (line, progress) }
        case .pdf:
            guard let spot = pdf.spot(at: fraction) else { return nil }
            if let hit = index.reverse(page: spot.page, x: nil, y: spot.y, within: paper.bounds.height * 0.48) {
                guard hit.path == path else { return nil }
            } else {
                inMargin = true
            }
            before = { ($0.page, $0.y) < (spot.page, spot.y) }
        }
        var line = 0
        var box = CGRect.zero
        return ScrollMapping.origin(
            rows: rows, before: before, inMargin: inMargin,
            leader: Viewport(side == .source ? source : paper), follower: Viewport(side == .source ? paper : source),
            at: fraction
        ) { row in
            if row.line != line {
                guard let extent = extent(row.line) else { return nil }
                box = extent
                line = row.line
            }
            guard let y = pdf.coordinate(page: row.page, y: row.y) else { return nil }
            let x = Viewport(box, flipped: source.isFlipped).coordinate(row.progress)
            return side == .source ? (x, y) : (y, x)
        }
    }
}
