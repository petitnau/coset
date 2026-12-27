import CosetTypeset
import Foundation

/// Both panes work in their own clip coordinates. PDFKit scales the
/// document inside its scroll view, so a view height in window points is
/// not interchangeable with a height in document points.
struct Viewport {
    let rect: CGRect
    let flipped: Bool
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

/// A jump uses a precise hit while scrolling uses a smoothed curve.
/// Ease out only the difference between them, never the chosen height.
/// The rate is at most 1/2 so the correction cannot reverse the motion.
struct ScrollAlignment {
    let index: ObjectIdentifier
    let origin: CGFloat
    let offset: CGFloat

    func adjusted(_ y: CGFloat) -> CGFloat {
        let remaining = max(0, abs(offset) - abs(y - origin) / 2)
        return y + (offset < 0 ? -remaining : remaining)
    }
}

enum ScrollMapping {
    /// The window determines the actual height of wrapped source lines
    /// and PDF pages. Everything else, including the treatment of floats
    /// and wide page gaps, is identical for both desktops.
    static func origin(
        rows: [SyncTeXIndex.ScrollRow], before: (SyncTeXIndex.ScrollRow) -> Bool,
        inMargin: Bool, leader: Viewport, follower: Viewport, at fraction: CGFloat,
        place: (SyncTeXIndex.ScrollRow) -> (CGFloat, CGFloat)?
    ) -> CGPoint? {
        guard !rows.isEmpty else { return nil }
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

        // A triangular average gives the nearest baseline the most weight.
        // Page margins spread over several steps without pulling ordinary
        // lines as far from their match. Include twice the radius so
        // switching the nearest row never changes either bracketing point.
        let radius = 3
        let start = max(0, low - 2 * radius - 1)
        let end = min(rows.count, low + 2 * radius + 1)
        var points = [(CGFloat, CGFloat)]()
        for row in rows[start..<end] {
            guard let point = place(row) else { return nil }
            points.append(point)
        }
        let first = max(0, low - radius - 1)
        let last = min(rows.count - 1, low + radius)
        var curve = [(CGFloat, CGFloat)]()
        for i in first...last {
            let span = min(radius, i, rows.count - i - 1)
            var x: CGFloat = 0
            var y: CGFloat = 0
            for delta in -span...span {
                let point = points[i - start + delta]
                let weight = CGFloat(span + 1 - abs(delta))
                x += point.0 * weight
                y += point.1 * weight
            }
            let total = CGFloat((span + 1) * (span + 1))
            curve.append((x / total, y / total))
        }
        guard let (coordinate, height) = interpolate(curve, in: leader, other: follower, at: fraction)
        else { return nil }
        return follower.origin(coordinate, at: height)
    }

    static func offset(in storage: NSString, range: NSRange, progress: Double, word: String?) -> Int? {
        guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= storage.length else { return nil }
        // For explicit clicks on a wrapped paragraph a unique printed word
        // is a better insertion point than the middle of the matching row.
        if let word, (2...128).contains(word.utf16.count), range.length <= 65536 {
            let text = storage
            let first = text.range(of: word, options: .literal, range: range)
            if first.location != NSNotFound
                && first == text.range(of: word, options: [.backwards, .literal], range: range)
            {
                return first.location
            }
        }
        let offset = range.location + min(max(0, range.length - 1), Int(Double(range.length) * progress))
        guard offset < storage.length else { return offset }
        return storage.rangeOfComposedCharacterSequence(at: offset).location
    }

    // TextKit usually counts down the page. PDFKit can count up. Reflect
    // each axis about its own centre before comparing the order of the
    // passages, then reflect the destination back. Keep offscreen points
    // intact so they can still bracket a gap.
    static func interpolate(_ points: [(CGFloat, CGFloat)], in source: Viewport, other target: Viewport, at fraction: CGFloat)
        -> (CGFloat, CGFloat)?
    {
        func reflect(_ y: CGFloat, _ view: Viewport) -> CGFloat {
            view.flipped ? y : view.rect.midY * 2 - y
        }
        let rows = points.map { (reflect($0.0, source), reflect($0.1, target)) }
        guard let (y, height) = interpolate(rows, in: source.rect, other: target.rect, at: fraction) else { return nil }
        return (reflect(y, target), height)
    }

    // Interpolate *between real adjacent correspondences* through a figure
    // or comment. If ordering reverses (a float) use one visible match.
    static func interpolate(_ points: [(CGFloat, CGFloat)], in rect: CGRect, other: CGRect, at fraction: CGFloat = 0.5)
        -> (CGFloat, CGFloat)?
    {
        let sorted = points.sorted { $0.0 < $1.0 }
        let focus = rect.minY + fraction * rect.height
        if let lower = sorted.last(where: { $0.0 <= focus }), let upper = sorted.first(where: { $0.0 > focus }),
            upper.0 > lower.0, upper.1 >= lower.1, upper.1 - lower.1 < 3 * other.height
        {
            let weight = (focus - lower.0) / (upper.0 - lower.0)
            return (lower.1 + weight * (upper.1 - lower.1), fraction)
        }
        guard let pair = sorted.min(by: { abs($0.0 - focus) < abs($1.0 - focus) }),
            rect.minY...rect.maxY ~= pair.0
        else { return nil }
        return (pair.1, Viewport(rect, flipped: true).fraction(pair.0))
    }
}
