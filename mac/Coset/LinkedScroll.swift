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
    }

    /// Just after a jump, matching text may be near the bottom of both
    /// panes. Recentring on the first wheel tick would undo the jump. Keep
    /// the initial offset, reducing it with distance travelled. The rate is
    /// at most 1/2, so the correction can never reverse the user's motion.
    struct Alignment {
        let index: ObjectIdentifier
        let origin: CGFloat
        let offset: CGFloat

        func adjusted(_ y: CGFloat) -> CGFloat {
            let remaining = max(0, abs(offset) - abs(y - origin) / 2)
            return y + (offset < 0 ? -remaining : remaining)
        }
    }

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
            let point = editor.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), from: source)
            let line = editor.row(containing: editor.characterIndexForInsertion(at: point)) + 1
            guard let box = extent(line), box.height > 0 else { return nil }
            let progress = Viewport(box, flipped: source.isFlipped).fraction(source.bounds.midY)
            before = { ($0.line, $0.progress) < (line, progress) }
        case .pdf:
            guard let spot = pdf.spot(at: 0.5) else { return nil }
            if let hit = index.reverse(page: spot.page, x: nil, y: spot.y, within: paper.bounds.height * 0.48) {
                guard hit.path == path else { return nil }
            } else {
                inMargin = true
            }
            before = { ($0.page, $0.y) < (spot.page, spot.y) }
        }
        var low = 0
        var high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if before(rows[mid]) { low = mid + 1 } else { high = mid }
        }
        // At high zoom a page break can fill the entire viewport. Continue
        // between this file's rows on either side, but never project across
        // intervening pages or beyond the start or end of the file.
        if inMargin {
            guard low > 0, low < rows.count, rows[low].page - rows[low - 1].page <= 1 else { return nil }
        }

        // A centred mean over adjacent baselines spreads page margins and
        // source-only lines over several steps. A moving average of ordered
        // points stays ordered on both axes. Include twice the radius so
        // switching the nearest row never changes either bracketing point.
        let radius = 3
        let start = max(0, low - 2 * radius - 1)
        let end = min(rows.count, low + 2 * radius + 1)
        var points = [(CGFloat, CGFloat)]()
        var line = 0
        var box = CGRect.zero
        for row in rows[start..<end] {
            if row.line != line {
                guard let extent = extent(row.line) else { return nil }
                box = extent
                line = row.line
            }
            guard let y = pdf.coordinate(page: row.page, y: row.y) else { return nil }
            let x = Viewport(box, flipped: source.isFlipped).coordinate(row.progress)
            points.append(side == .source ? (x, y) : (y, x))
        }
        let first = max(0, low - radius - 1)
        let last = min(rows.count - 1, low + radius)
        var curve = [(CGFloat, CGFloat)]()
        for i in first...last {
            let span = min(radius, i, rows.count - i - 1)
            var x: CGFloat = 0
            var y: CGFloat = 0
            for point in points[(i - start - span)...(i - start + span)] {
                x += point.0
                y += point.1
            }
            let count = CGFloat(2 * span + 1)
            curve.append((x / count, y / count))
        }
        let follower = Viewport(side == .source ? paper : source)
        guard
            let (coordinate, fraction) = ReadingCoordinator.interpolate(
                curve, in: Viewport(side == .source ? source : paper), other: follower)
        else { return nil }
        return follower.origin(coordinate, at: fraction)
    }
}
