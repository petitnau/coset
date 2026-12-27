import Foundation
import zlib
#if os(Windows)
import CWindowsTeX
#endif

/// Immutable, owned by the bytes of one completed PDF. All lines and pages
/// are one based. Coordinates are PDF points down from the media box top.
/// Freeze the sidecar on the compiler queue before its scratch folder is reused.
public final class SyncTeXIndex: Sendable {
    public struct Hit: Sendable, Equatable {
        public let path: String
        public let line: Int
        public let page: Int
        public let x: Double
        public let endX: Double
        public let y: Double
        /// Where this rendered row falls within a wrapped source line.
        public let progress: Double
    }

    /// One ordered sequence for both scroll directions. Keep every wrapped
    /// baseline, but only one source position per printed baseline. A float
    /// can move past several paragraphs, so retain the longest increasing
    /// subsequence rather than letting it displace the text that follows.
    /// Explicit clicks still have access to the full, unordered index.
    public struct ScrollRow: Sendable {
        public let line: Int
        public let progress: Double
        public let page: Int
        public let y: Double

        fileprivate static func ordered(_ lines: [Int], _ rows: [Int: [Hit]]) -> [ScrollRow] {
            var list = [ScrollRow]()
            var previous = [Int]()
            var tails = [Int]()
            for line in lines {
                for hit in rows[line] ?? [] {
                    let row = ScrollRow(line: line, progress: hit.progress, page: hit.page, y: hit.y)
                    // Nearly all runs arrive in reading order.
                    var low = tails.count
                    if let last = tails.last, (list[last].page, list[last].y) >= (row.page, row.y) {
                        low = 0
                    }
                    var high = tails.count
                    while low < high {
                        let mid = (low + high) / 2
                        let other = list[tails[mid]]
                        if (other.page, other.y) < (row.page, row.y) { low = mid + 1 } else { high = mid }
                    }
                    if low < tails.count {
                        let other = list[tails[low]]
                        if other.page == row.page && other.y == row.y { continue }
                    }
                    previous.append(low > 0 ? tails[low - 1] : -1)
                    if low == tails.count { tails.append(list.count) } else { tails[low] = list.count }
                    list.append(row)
                }
            }
            guard var cursor = tails.last, tails.count != list.count else { return list }
            var result = [ScrollRow]()
            result.reserveCapacity(tails.count)
            while cursor >= 0 {
                result.append(list[cursor])
                cursor = previous[cursor]
            }
            return result.reversed()
        }
    }

    private struct Source: Sendable {
        let starts: [Int]
        let lines: [Substring]
        let lengths: [Int]
        let unique: [Substring: Int]
        let printed: [Int]
        let scrollRows: [ScrollRow]
        let rows: [Int: [Hit]]
        let boxes: [Int: Hit]
        let ambiguous: Set<Int>

        init(_ data: Data, runs: [Int: [Run]], boxes: [Int: Run], path: String) {
            let text = String(decoding: data, as: UTF8.self)
            lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline })
            var starts = [Int]()
            var lengths = [Int]()
            var offset = 0
            var unique = [Substring: Int]()
            var rows = [Int: [Hit]]()
            var targets = [Int: Hit]()
            var ambiguous = Set<Int>()
            for (i, line) in lines.enumerated() {
                let number = i + 1
                starts.append(offset)
                lengths.append(line.utf16.count)
                offset += lengths[i]
                if line.endIndex < text.endIndex { offset += text[line.endIndex].utf16.count }
                guard runs[number] != nil || boxes[number] != nil else { continue }
                let body = line.drop(while: { $0.isWhitespace })
                // Running headers and footers often carry the line at
                // shipout, including a blank or a page-breaking command.
                guard !body.isEmpty, body.first != "%", !body.hasPrefix("\\end{document}"),
                    !body.hasPrefix("\\clearpage"), !body.hasPrefix("\\newpage")
                else { continue }
                guard var list = runs[number], !list.isEmpty else {
                    if let box = boxes[number], box.page > 0 {
                        targets[number] = Hit(
                            path: path, line: number, page: box.page, x: box.x, endX: box.endX,
                            y: box.y, progress: 0.5)
                    } else {
                        ambiguous.insert(number)
                    }
                    continue
                }
                list.sort { ($0.page, $0.y) < ($1.page, $1.y) }
                // An input used repeatedly is not a unique forward target.
                // Avoid guessing between separate copies, even on one page.
                if zip(list, list.dropFirst())
                    .contains(where: {
                        $1.page > $0.page + 1 || ($1.page == $0.page && $1.y - $0.y > 58)
                            || ($1.page != $0.page && $1.y >= $0.y)
                    })
                {
                    ambiguous.insert(number)
                    continue
                }
                unique[line] = unique[line] == nil ? number : 0
                rows[number] = list.enumerated()
                    .map { n, row in
                        Hit(
                            path: path, line: number, page: row.page, x: row.x, endX: row.endX, y: row.y,
                            progress: (Double(n) + 0.5) / Double(list.count))
                    }
            }
            self.starts = starts
            self.lengths = lengths
            self.unique = unique
            self.rows = rows
            self.boxes = targets
            self.ambiguous = ambiguous
            printed = rows.keys.sorted()
            scrollRows = ScrollRow.ordered(printed, rows)
        }

        // pdfTeX often attributes every glyph of a display to its closing
        // delimiter. Only use that location inside the matching display.
        // For a simple alignment, pair the explicit \\ rows with the printed
        // baselines only when their counts agree.
        func display(_ line: Int) -> Hit? {
            guard line > 1, line < lines.count, !ambiguous.contains(line) else { return nil }
            func body(_ i: Int) -> Substring {
                lines[i - 1].drop(while: { $0.isWhitespace })
            }
            guard !body(line).isEmpty, body(line).first != "%" else { return nil }
            let environments = ["equation", "displaymath", "align", "alignat", "flalign", "gather", "multline"]
            for start in stride(from: line - 1, through: max(1, line - 128), by: -1) {
                let opener = body(start)
                if opener.hasPrefix("\\]") || opener.hasPrefix("\\end{") { return nil }
                let close: String
                let single: Bool
                if opener.hasPrefix("\\[") {
                    close = "\\]"
                    single = true
                } else if opener.hasPrefix("\\begin{") {
                    guard let end = opener.firstIndex(of: "}") else { return nil }
                    let name = opener.dropFirst(7)[..<end]
                    let kind = name.last == "*" ? name.dropLast() : name
                    guard environments.contains(String(kind)) else { return nil }
                    close = "\\end{\(name)}"
                    single = kind == "equation" || kind == "displaymath"
                } else {
                    continue
                }
                var group = 0
                var selected = 0
                for i in (start + 1)...min(lines.count, start + 128) {
                    let text = body(i)
                    if text.isEmpty || text.first == "%" { continue }
                    if text.hasPrefix(close) {
                        guard i > line, !ambiguous.contains(i),
                            let list = rows[i] ?? boxes[i].map({ [$0] }), !list.isEmpty
                        else { return nil }
                        let hit: Hit
                        if single {
                            guard list.first?.page == list.last?.page else { return nil }
                            hit = list[list.count / 2]
                        } else {
                            guard list.count == group + 1 else { return nil }
                            hit = list[selected]
                        }
                        return Hit(
                            path: hit.path, line: line, page: hit.page, x: hit.x, endX: hit.endX,
                            y: hit.y, progress: 0.5)
                    }
                    if text.hasPrefix("\\begin{") || text.hasPrefix("\\end{")
                        || text.hasPrefix("\\[") || text.hasPrefix("\\]")
                    {
                        return nil
                    }
                    if i == line { selected = group }
                    if text.contains("\\\\") { group += 1 }
                }
                return nil
            }
            return nil
        }
    }
    private let files: [String: Source]
    private let pages: [Int: [Hit]]
    public let pageCount: Int

    public func scrollRows(_ path: String) -> [ScrollRow] { files[path]?.scrollRows ?? [] }

    public func line(_ path: String, at offset: Int) -> Int? {
        guard let file = files[path], offset >= 0, let end = file.starts.last, let last = file.lengths.last,
            offset <= end + last
        else { return nil }
        return file.starts.lowerBound(offset + 1)
    }
    public func range(_ path: String, line: Int) -> NSRange? {
        guard line > 0, let file = files[path], file.lines.indices.contains(line - 1) else { return nil }
        return NSRange(location: file.starts[line - 1], length: file.lengths[line - 1])
    }
    /// For an older visible build with no live anchor, only relocate exact,
    /// unique lines. Repeated wording is too weak to justify moving the view.
    public func relocated(_ hit: Hit, from old: SyncTeXIndex, to path: String) -> Hit? {
        guard let source = old.files[hit.path], source.lines.indices.contains(hit.line - 1),
            let file = files[path]
        else { return nil }
        let text = source.lines[hit.line - 1]
        guard source.unique[text] == hit.line, let line = file.unique[text], line > 0 else { return nil }
        return forward(path, line: line, progress: hit.progress)
    }
    public func forward(_ path: String, line: Int, progress: Double = 0) -> Hit? {
        guard let list = files[path]?.rows[line], !list.isEmpty else { return nil }
        let position = Double(list.count) * min(1, max(0, progress))
        return list[min(list.count - 1, Int(position))]
    }
    /// Deliberate jumps can use a box or a matched display, too. These
    /// weaker anchors never steer linked scrolling or inverse searches.
    public func jump(_ path: String, line: Int, progress: Double = 0) -> Hit? {
        guard let source = files[path] else { return nil }
        return forward(path, line: line, progress: progress) ?? source.boxes[line] ?? source.display(line)
    }
    /// The nearest printed source lines bracketing a gap. The caller decides
    /// which are actually on screen and whether interpolation is appropriate.
    public func neighbors(_ path: String, line: Int) -> (Hit?, Hit?) {
        guard line < Int.max, let file = files[path] else { return (nil, nil) }
        let index = file.printed.lowerBound(line)
        let next = file.printed.lowerBound(line + 1)
        return (
            index > 0 ? file.rows[file.printed[index - 1]]?.last : nil,
            next < file.printed.count ? file.rows[file.printed[next]]?.first : nil
        )
    }
    public func reverse(page: Int, x: Double?, y: Double, within radius: Double) -> Hit? {
        guard let list = pages[page] else { return nil }
        var low = 0
        var high = list.count
        while low < high {
            let middle = (low + high) / 2
            if list[middle].y < y - radius { low = middle + 1 } else { high = middle }
        }
        var best: Hit?
        var score = Double.infinity
        for row in list[low...] {
            if row.y > y + radius { break }
            let dy = abs(row.y - y)
            guard dy < score else { continue }
            let dx = x.map { max(row.x - $0, $0 - row.endX, 0) } ?? 0
            // Horizontal extent disambiguates two lines of TeX on one
            // baseline without letting long margins overpower nearby rows.
            let distance = dy + min(12, dx / 4)
            if distance < score {
                score = distance
                best = row
            }
        }
        return best
    }

    /// A queued map can outlive its work directory. Capture the bytes and
    /// input aliases before the next pass can reuse that directory.
    struct Snapshot: Sendable {
        let names: RecordedNames
        let input: BuildInput
        let bytes: Data

        init?(pdf: URL, input: BuildInput, previousRoots: [URL] = [], recorder: URL? = nil) {
            let folder = pdf.deletingLastPathComponent()
            let roots = ([folder] + previousRoots).map { String(SyncTeXIndex.scratchPath($0.path)) + "/" }
            self.input = input
            let sidecar = folder.appendingPathComponent(input.job + (input.full ? ".synctex.gz" : ".synctex"))
            guard let bytes = SyncTeXIndex.read(sidecar) else { return nil }
            self.bytes = bytes
            #if os(Windows)
            names = RecordedNames(
                roots: roots, source: input.source, recorder: recorder, spelling: WindowsTeX.spelling)
            #else
            names = RecordedNames(roots: roots, source: input.source)
            #endif
        }
    }

    convenience init?(pdf: URL, input: BuildInput) {
        // The regular job always runs with -recorder. Fast previews supply a
        // recorder separately, only when that pass produced a fresh one.
        let recorder = pdf.deletingLastPathComponent().appendingPathComponent(input.job + ".fls")
        guard let snapshot = Snapshot(pdf: pdf, input: input, recorder: recorder) else { return nil }
        self.init(snapshot)
    }

    init?(_ snapshot: Snapshot) {
        let input = snapshot.input
        guard
            let decoded = snapshot.bytes.withUnsafeBytes({ raw in
                Self.decode(raw.bindMemory(to: UInt8.self), names: snapshot.names)
            })
        else { return nil }
        var files = [String: Source]()
        var pages = [Int: [Hit]]()
        for path in Set(decoded.runs.keys).union(decoded.boxes.keys) {
            guard let data = input.source[path] else { continue }
            let file = Source(data, runs: decoded.runs[path] ?? [:], boxes: decoded.boxes[path] ?? [:], path: path)
            files[path] = file
            for line in file.printed {
                for hit in file.rows[line] ?? [] { pages[hit.page, default: []].append(hit) }
            }
        }
        guard !pages.isEmpty || files.values.contains(where: { !$0.boxes.isEmpty }) else { return nil }
        for page in pages.keys {
            pages[page]?.sort { ($0.y, $0.x, $0.line) < ($1.y, $1.x, $1.line) }
        }
        self.files = files
        self.pages = pages
        pageCount = decoded.count
    }

    // gzdopen transparently handles live (plain) and clean (gzip) passes.
    // Missing, malformed, truncated or oversized data disables navigation,
    // never the preview. Do not follow links or open paths from the file.
    private static func read(_ url: URL) -> Data? {
        #if os(Windows)
        let fd = coset_tex_fd(url.path)
        guard fd >= 0 else { return nil }
        guard let file = gzdopen(fd, "rb") else { coset_tex_close(fd); return nil }
        #else
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, let file = gzdopen(fd, "rb")
        else {
            close(fd)
            return nil
        }
        #endif
        defer { gzclose(file) }
        var bytes = Data()
        var block = [UInt8](repeating: 0, count: 65536)
        while bytes.count <= 64 * 1024 * 1024 {
            let size = gzread(file, &block, 65536)
            if size == 0 {
                var code: Int32 = 0
                _ = gzerror(file, &code)
                guard code == Z_OK, gzeof(file) != 0 else { return nil }
                #if os(Windows)
                if bytes.contains(13) { bytes.removeAll(where: { $0 == 13 }) }
                #endif
                return bytes
            }
            if size < 0 { break }
            bytes.append(block, count: Int(size))
        }
        return nil
    }

    private struct Run {
        let page: Int
        var x: Double
        var endX: Double
        let y: Double
    }
    private struct Decoded {
        var count = 0
        var runs = [String: [Int: [Run]]]()
        var boxes = [String: [Int: Run]]()
    }
    // macOS may spell the same temporary root /var or /private/var.
    // Foundation's file URL standardization can change its answer when a
    // job directory disappears. Resolve these names entirely in memory.
    private static func scratchPath(_ text: String) -> Substring {
        #if os(Windows)
        return WindowsTeX.path(text)[...]
        #else
        if text.hasPrefix("/private/var/") || text.hasPrefix("/private/tmp/") {
            return text.dropFirst("/private".count)
        }
        return text[...]
        #endif
    }

    private static func sourcePath(_ recorded: String, roots: [String]) -> String? {
        var name = scratchPath(recorded)
        #if os(Windows)
        if name.dropFirst().hasPrefix(":/") {
            guard let root = roots.first(where: { name.prefix($0.count).lowercased() == $0.lowercased() })
            else { return nil }
            name = name.dropFirst(root.count)
        }
        #endif
        if name.first == "/" {
            guard let root = roots.first(where: { name.hasPrefix($0) }) else { return nil }
            name = name.dropFirst(root.count)
        }
        var parts = [Substring]()
        for part in name.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                guard parts.popLast() != nil else { return nil }
            } else {
                parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }

    /// The recorder uses the real UTF-8 filenames. Windows pdfTeX can write a
    /// lossy spelling to SyncTeX instead. Recover only a unique project file,
    /// never read a path supplied by either sidecar.
    struct RecordedNames: Sendable {
        private let roots: [String]
        private let source: [String: Data]
        private var aliases = [String: String]()
        private var ambiguous = Set<String>()
        var hasAmbiguousNames: Bool { !ambiguous.isEmpty }

        init(
            roots: [String], source: [String: Data], recorder: URL? = nil,
            spelling: ((String) -> String?)? = nil
        ) {
            self.source = source
            self.roots = roots + (spelling.map { roots.compactMap($0) } ?? [])
            guard let spelling else { return }
            var candidates = [String: Set<String>]()
            for name in source.keys {
                guard let alias = spelling(name), alias != name else { continue }
                candidates[alias, default: []].insert(name)
                if source[alias] != nil { candidates[alias]?.insert(alias) }
            }
            guard !candidates.isEmpty else { return }
            // Accelerated jobs can have no recorder. In that case consider
            // every source in the snapshot, including unreferenced files.
            var used = Set<String>()
            if let recorder, let trace = PreviewFiles.recorderData(recorder) {
                for line in trace.split(separator: 10) where line.starts(with: "INPUT ".utf8) {
                    let bytes = line.dropFirst(6).prefix(while: { $0 != 13 })
                    if let origin = String(bytes: bytes, encoding: .utf8),
                        let path = sourcePath(origin, roots: roots), source[path] != nil
                    {
                        used.insert(path)
                    }
                }
            }
            for (key, files) in candidates {
                let present = files.intersection(used)
                let choices = present.isEmpty ? files : present
                if choices.count == 1, let file = choices.first {
                    aliases[key] = file
                } else {
                    ambiguous.insert(key)
                }
            }
        }

        func resolve(_ recorded: String) -> String? {
            guard let path = sourcePath(recorded, roots: roots), !ambiguous.contains(path) else { return nil }
            return aliases[path] ?? (source[path] == nil ? nil : path)
        }

        func resolve(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) -> String? {
            guard !bytes.contains(0) else { return nil }
            let direct = String(bytes: bytes, encoding: .utf8).flatMap(resolve)
            #if os(Windows)
            if let decoded = WindowsTeX.inputName(bytes), let fallback = resolve(decoded) {
                if let direct, direct != fallback { return nil }
                return fallback
            }
            #endif
            return direct
        }
    }

    /// Read pdfTeX v1 glyph runs. Keep single-baseline layout records
    /// separate, since a nested box can cover a whole paragraph.
    private static func decode(
        _ bytes: UnsafeBufferPointer<UInt8>, names: RecordedNames
    ) -> Decoded? {
        guard bytes.starts(with: "SyncTeX Version:1\n".utf8) else { return nil }
        var result = Decoded()
        var tags = [Int: String]()
        var unit = 1.0
        var mag = 1000.0
        var ox = 0.0
        var oy = 0.0
        var cursor = 0
        var page = 0
        var pageBottom: Int?
        var previous = 0
        var inContent = false
        var runs = 0
        var current: (tag: Int, line: Int, run: Run)?
        func flush() {
            if let item = current, let path = tags[item.tag] {
                result.runs[path, default: [:]][item.line, default: []].append(item.run)
                runs += 1
            }
            current = nil
        }
        // LaTeX's centered page number inherits the line at shipout,
        // sometimes the very sentence we want. Only skip a glyph on
        // the outer box's bottom baseline between equal positive kerns.
        // A second, distant body occurrence must still be ambiguous.
        func kern(at offset: Int) -> Int? {
            guard offset < bytes.count, bytes[offset] == 107 else { return nil }
            let record = bytes[offset...].prefix(128).prefix(while: { $0 != 10 })
            guard let colon = record.lastIndex(of: 58) else { return nil }
            return Int(String(decoding: record[(colon + 1)...], as: UTF8.self))
        }
        while cursor < bytes.count {
            let start = cursor
            defer { previous = start }
            while cursor < bytes.count, bytes[cursor] != 10 { cursor += 1 }
            let end = cursor
            cursor += 1
            guard start < end else { continue }
            var i = start + 1
            func consume(_ b: UInt8) -> Bool {
                guard i < end, bytes[i] == b else { return false }
                i += 1
                return true
            }
            func number() -> Int? {
                let negative = consume(45)
                let first = i
                var value = 0
                while i < end, bytes[i] >= 48, bytes[i] <= 57 {
                    if value > 214_748_364 { return nil }
                    value = value * 10 + Int(bytes[i] - 48)
                    i += 1
                }
                return i == first ? nil : negative ? -value : value
            }
            switch bytes[start] {
            case 91 where page > 0 && pageBottom == nil:  // outer vertical box
                guard number() != nil, consume(44), number() != nil else { continue }
                if consume(44) { _ = number() }
                guard consume(58), number() != nil, consume(44) else { continue }
                pageBottom = number()
            case 120, 103, 104, 114, 40:  // x, g, h, r, ( — glyph, glue, void box, rule, horizontal box
                guard page > 0, let tag = number(), let path = tags[tag],
                    consume(44), let line = number(), line > 0
                else {
                    continue
                }
                let glyph = bytes[start] == 120
                if !glyph && ((current?.tag == tag && current?.line == line) || result.runs[path]?[line] != nil) {
                    continue
                }
                if consume(44) { _ = number() }
                guard consume(58), let h = number(), consume(44), let v = number() else { continue }
                if v == pageBottom, let left = kern(at: previous), left > 0, left == kern(at: cursor) {
                    continue
                }
                let scale = unit * mag / 1000 / 65781.76
                let x = (Double(h) + ox) * scale
                let y = (Double(v) + oy) * scale
                guard abs(x) < 30000, abs(y) < 30000 else { continue }
                if !glyph {
                    guard v != pageBottom else { continue }
                    if let old = result.boxes[path]?[line] {
                        guard old.page > 0 else { continue }
                        // Page zero marks a non-unique target. No later
                        // record may resurrect that line as a single hit.
                        let same = old.page == page && abs(old.y - y) < 5
                        result.boxes[path]?[line] = Run(
                            page: same ? page : 0, x: min(old.x, x), endX: max(old.endX, x), y: old.y)
                    } else {
                        guard runs < 500_000 else { return nil }
                        runs += 1
                        result.boxes[path, default: [:]][line] = Run(page: page, x: x, endX: x, y: y)
                    }
                    continue
                }
                if let last = current, last.tag == tag, last.line == line, abs(last.run.y - y) < 5 {
                    current?.run.x = min(x, last.run.x)
                    current?.run.endX = max(x, last.run.endX)
                } else {
                    flush()
                    guard runs < 500_000 else { return nil }
                    current = (tag, line, Run(page: page, x: x, endX: x, y: y))
                }
            case 123 where inContent:
                guard page == 0, let n = number(), n == result.count + 1 else { return nil }
                page = n
                pageBottom = nil
            case 125 where inContent:
                guard page > 0, number() == page else { return nil }
                flush()
                result.count = page
                page = 0
            case 73:  // Input:
                guard bytes[start..<end].starts(with: "Input:".utf8) else { continue }
                i = start + 6
                guard let tag = number(), consume(58), end - i < 8192 else { continue }
                tags[tag] = names.resolve(bytes[i..<end])
            case 80 where inContent:
                if page == 0 && bytes[start..<end].elementsEqual("Postamble:".utf8) {
                    // A truncated plain sidecar may have a complete page
                    // and even the Postamble marker, but no final count.
                    guard cursor < bytes.count else { return nil }
                    let tail = bytes[cursor...].prefix(512).split(separator: 10)
                    guard let header = tail.first, header.starts(with: "Count:".utf8),
                        let count = Int(String(decoding: header.dropFirst(6), as: UTF8.self)), count > 0,
                        tail.contains(where: { $0.elementsEqual("Post scriptum:".utf8) })
                    else { return nil }
                    return result
                }
            default:
                guard !inContent else { continue }
                let parts = String(decoding: bytes[start..<end], as: UTF8.self).split(separator: ":")
                if parts.first == "Content" {
                    guard mag > 0, unit > 0, unit <= 1e6, mag < 1e6 else { return nil }
                    inContent = true
                } else if parts.count == 2, let value = Double(parts[1]) {
                    switch parts[0] {
                    case "Unit": unit = value
                    case "Magnification": mag = value
                    case "X Offset": ox = value
                    case "Y Offset": oy = value
                    default: break
                    }
                }
            }
        }
        return nil
    }
}

extension Array where Element == Int {
    fileprivate func lowerBound(_ value: Int) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if self[mid] < value { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
