import CosetTypeset
import Foundation

/// A PDF holds one immutable index. Resolving a scroll must not touch the
/// project folder or hold a lock while asking Qt about the visible lines.
final class ReadingIndex {
    let index: SyncTeXIndex
    let strings: [String: String]
    init(_ index: SyncTeXIndex, _ input: BuildInput) {
        self.index = index
        let formats: Set<String> = [
            "tex", "ltx", "sty", "cls", "tikz", "pgf", "def", "txt", "dtx", "bib", "bbl", "bst",
        ]
        strings = input.source.filter { formats.contains(($0.key as NSString).pathExtension.lowercased()) }
            .compactMapValues { String(data: $0, encoding: .utf8) }
    }
    func encode(_ hit: SyncTeXIndex.Hit, word: String? = nil) -> JSON {
        guard let range = index.range(hit.path, line: hit.line), let text = strings[hit.path],
            let location = ScrollMapping.offset(
                in: text as NSString, range: range, progress: hit.progress, word: word)
        else { return [:] }
        return [
            "path": hit.path, "line": hit.line, "start": range.location, "length": range.length,
            "offset": location, "page": hit.page - 1, "x": hit.x, "endX": hit.endX, "y": hit.y,
            "progress": hit.progress,
        ]
    }
    func hit(_ request: JSON) -> JSON {
        let file = request.str("path")
        switch request.str("op") {
        case "reverse":
            guard
                let match = index.reverse(
                    page: request.int("page") + 1, x: request["x"] as? Double,
                    y: request["y"] as? Double ?? 0, within: request["radius"] as? Double ?? 24)
            else { return [:] }
            return encode(match, word: request["word"] as? String)
        case "jump", "forward":
            let line = request.int("line")
            guard let range = index.range(file, line: line) else { return [:] }
            let progress =
                request["progress"] as? Double ?? Double(request.int("column")) / Double(max(1, range.length))
            if let match = request.str("op") == "jump"
                ? index.jump(file, line: line, progress: progress)
                : index.forward(file, line: line, progress: progress)
            {
                return encode(match)
            }
            let (a, b) = index.neighbors(file, line: line)
            let nearby = [b, a].compactMap { $0 }.sorted { abs($0.line - line) < abs($1.line - line) }
            return ["neighbors": nearby.map { encode($0) }]
        case "count": return ["rows": index.scrollRows(file).count]
        default: return [:]
        }
    }
}

private func reading(_ pointer: UnsafeMutableRawPointer) -> ReadingIndex {
    Unmanaged<ReadingIndex>.fromOpaque(pointer).takeUnretainedValue()
}
@_cdecl("coset_reading_free")
public func readingRelease(_ pointer: UnsafeMutableRawPointer) {
    Unmanaged<ReadingIndex>.fromOpaque(pointer).release()
}
@_cdecl("coset_reading_hit")
public func readingHit(_ pointer: UnsafeMutableRawPointer, _ bytes: UnsafePointer<CChar>) -> UnsafeMutablePointer<
    CChar
>? {
    guard let request = try? parseJSON(Data(bytes: bytes, count: strlen(bytes))) else { return nil }
    return try? encodeReply(reading(pointer).hit(request))
}

public typealias LocateRow =
    @convention(c) (
        UnsafeMutableRawPointer, Int32, Double, Int32, Double, UnsafeMutablePointer<Double>,
        UnsafeMutablePointer<Double>
    ) -> Int32

/// Return a target document coordinate. An absent mapping is represented
/// by NaN rather than by a jump to the beginning of a document.
@_cdecl("coset_reading_scroll")
public func readingScroll(
    _ pointer: UnsafeMutableRawPointer, _ path: UnsafePointer<CChar>, _ fromSource: Int32,
    _ lineOrPage: Int32, _ progressOrY: Double, _ sourceY: Double, _ sourceHeight: Double,
    _ paperY: Double, _ paperHeight: Double, _ pdfScale: Double, _ fraction: Double,
    _ initial: Double, _ offset: Double, _ context: UnsafeMutableRawPointer, _ place: LocateRow
) -> Double {
    let map = reading(pointer)
    let name = String(cString: path)
    let source = Viewport(CGRect(x: 0, y: sourceY, width: 1, height: sourceHeight), flipped: true)
    let pdf = Viewport(CGRect(x: 0, y: paperY, width: 1, height: paperHeight), flipped: true)
    let forward = fromSource != 0
    var margin = false
    if !forward {
        if let nearest = map.index.reverse(
            page: Int(lineOrPage) + 1, x: nil, y: progressOrY,
            within: paperHeight * 0.48 / max(0.01, pdfScale))
        {
            if nearest.path != name { return .nan }
        } else {
            margin = true
        }
    }
    let origin = ScrollMapping.origin(
        rows: map.index.scrollRows(name),
        before: { row in
            if forward { return (row.line, row.progress) < (Int(lineOrPage), progressOrY) }
            return (row.page, row.y) < (Int(lineOrPage) + 1, progressOrY)
        },
        inMargin: margin, leader: forward ? source : pdf, follower: forward ? pdf : source, at: fraction,
        place: { row in
            var x = 0.0
            var y = 0.0
            guard place(context, Int32(row.line), row.progress, Int32(row.page - 1), row.y, &x, &y) != 0,
                x.isFinite, y.isFinite
            else { return nil }
            return forward ? (x, y) : (y, x)
        })
    guard let origin else { return .nan }
    if initial.isFinite && offset.isFinite {
        return ScrollAlignment(index: ObjectIdentifier(map.index), origin: initial, offset: offset)
            .adjusted(origin.y)
    }
    return origin.y
}
