import Foundation

/// The editor shows approved TeX or includes suggested edits. Deleted
/// characters are painted separately. PDF export chooses its own edition.
enum ReviewView: Equatable {
    case original
    case suggestions
}

/// One of the replacements that still matches its original Automerge marks.
struct ProposedEdit {
    let id: String
    let range: NSRange
    let replacement: String
    let author: String
    let editable: Bool
    let hasDiscussion: Bool
}

struct ReviewPatch {
    let thread: String?
    // Nil withdraws an earlier suggestion, including when a writer erases
    // everything they just typed or returns to the original wording.
    let replacement: SourceEdit?
}

struct ReviewText {
    struct Span {
        let edit: ProposedEdit
        let shown: NSRange
        var id: String { edit.id }
        var original: NSRange { edit.range }
    }

    let presentationID = UUID()
    let original: String
    let text: String
    let spans: [Span]
    private let byThread: [String: Int]
    func span(_ thread: String) -> Span? { byThread[thread].map { spans[$0] } }
    let conflicts: Set<String>
    let pendingAlternatives: [NSRange]

    /// Ambiguous alternatives never get applied in timestamp or arrival
    /// order. Keep both in review for the writers to decide between.
    init(_ source: String, _ candidates: [ProposedEdit]) {
        original = source
        let sorted = candidates.sorted {
            ($0.range.location, $0.range.length, $0.id) < ($1.range.location, $1.range.length, $1.id)
        }
        var contested = Set<String>()
        var furthest: ProposedEdit?
        for edit in sorted {
            if let prior = furthest,
                edit.range.location < NSMaxRange(prior.range)
                    || (edit.range.location == prior.range.location && prior.range.length == 0)
            {
                contested.insert(prior.id)
                contested.insert(edit.id)
            }
            if furthest == nil || NSMaxRange(edit.range) >= NSMaxRange(furthest!.range) { furthest = edit }
        }
        var placed = [Span]()
        var delta = 0
        let base = source as NSString
        var size = source.utf8.count
        for edit in sorted where !contested.contains(edit.id) {
            let range = edit.range
            guard range.location >= 0, range.length >= 0, NSMaxRange(range) <= base.length else { continue }
            let n = edit.replacement.utf16.count
            placed.append(Span(edit: edit, shown: NSRange(location: range.location + delta, length: n)))
            delta += n - range.length
            size += edit.replacement.utf8.count - base.substring(with: range).utf8.count
        }
        if size > 4 * 1024 * 1024 {
            contested.formUnion(placed.map(\.id))
            placed.removeAll()
        }
        conflicts = contested
        pendingAlternatives = sorted.filter { contested.contains($0.id) }.map(\.range)
        spans = placed
        byThread = Dictionary(uniqueKeysWithValues: placed.enumerated().map { ($1.id, $0) })
        if placed.isEmpty {
            text = source
            return
        }
        let result = NSMutableString(string: source)
        for span in placed.reversed() {
            result.replaceCharacters(in: span.original, with: span.edit.replacement)
        }
        text = result as String
    }

    /// The start of a selection sticks to the text on its right, the end
    /// sticks to the left. At a deletion both edges share the same caret.
    private func offset(_ value: Int, reverse: Bool, trailing: Bool) -> Int {
        var delta = 0
        for span in spans {
            let from = reverse ? span.shown : span.original
            let to = reverse ? span.original : span.shown
            if value < from.location { break }
            if value == from.location {
                if from.length == 0 && !trailing {
                    delta = NSMaxRange(to) - value
                    continue
                }
                return to.location
            }
            if value < NSMaxRange(from) { return trailing ? NSMaxRange(to) : to.location }
            delta = NSMaxRange(to) - NSMaxRange(from)
        }
        return max(0, value + delta)
    }

    func range(_ range: NSRange, toOriginal: Bool) -> NSRange {
        let a = offset(range.location, reverse: toOriginal, trailing: false)
        let b = range.length == 0 ? a : offset(NSMaxRange(range), reverse: toOriginal, trailing: true)
        return NSRange(location: a, length: max(0, b - a))
    }

    func pin(_ position: Int) -> ReviewPin? {
        guard let span = spans.first(where: { $0.shown.location <= position && position <= NSMaxRange($0.shown) })
        else { return nil }
        return ReviewPin(thread: span.id, offset: position - span.shown.location)
    }

    func resolve(_ pin: ReviewPin?, fallback: Int) -> Int {
        if let pin, let span = span(pin.thread) {
            var n = min(max(0, pin.offset), span.shown.length)
            if n > 0, n < span.shown.length,
                UTF16.isTrailSurrogate((span.edit.replacement as NSString).character(at: n))
            {
                n -= 1
            }
            return span.shown.location + n
        }
        return fallback
    }

    /// The history service indexes the approved file. Resolve each displayed
    /// line through its first surviving character. Wholly new lines have no
    /// accepted revision or clickable history target yet.
    func approvedLines<T>(_ rows: [[T]], starts: [Int]) -> [[T]]? {
        var baseStarts = [0]
        for (i, c) in original.utf16.enumerated() where c == 10 { baseStarts.append(i + 1) }
        guard rows.count == baseStarts.count else { return nil }
        var result = [[T]]()
        var i = 0
        var line = 0
        var delta = 0
        for (n, start) in starts.enumerated() {
            var position = start
            let end = n + 1 < starts.count ? starts[n + 1] : text.utf16.count
            while i < spans.count && spans[i].shown.location <= position {
                if NSMaxRange(spans[i].shown) > end {
                    position = end
                    break
                }
                delta = NSMaxRange(spans[i].original) - NSMaxRange(spans[i].shown)
                position = max(position, NSMaxRange(spans[i].shown))
                i += 1
            }
            if position >= end && start < end {
                result.append([])
                continue
            }
            let base = position + delta
            while line + 1 < baseStarts.count && baseStarts[line + 1] <= base { line += 1 }
            result.append(rows[line])
        }
        return result
    }

    private func crosses(_ edit: NSRange, _ span: NSRange) -> Bool {
        if edit.length == 0 && span.length == 0 { return edit.location == span.location }
        return edit.location < NSMaxRange(span) && span.location < NSMaxRange(edit)
    }

    /// Editing mode writes to the approved source. Never feed projected
    /// offsets to the replica or silently approve another writer's words.
    func approvedEdits(_ edits: [SourceEdit]) throws -> [SourceEdit] {
        try edits.map { item in
            let r = item.range
            for span in spans {
                if crosses(r, span.shown)
                    || (span.original.length == 0 && NSMaxRange(span.shown) == r.location)
                {
                    throw CosetError(
                        "Review this suggestion first, or switch to Original to edit the approved text.")
                }
            }
            return SourceEdit(range(r, toOriginal: true), item.text)
        }
    }

    /// Apply disjoint source commands (including Vim surrounds) to a common
    /// snapshot. Merge only changes to the same draft or touching passages.
    func track(_ edits: [SourceEdit]) throws -> [ReviewPatch] {
        struct Group {
            var display: NSRange
            var edits: [SourceEdit]
            var touched: [Span]
        }
        // A deletion has no width in the editable text. Two touching edits
        // can still have another writer’s deleted passage between them.
        // Never extend a draft through that invisible boundary.
        let boundaries = Set(
            spans.compactMap { span -> Int? in
                !span.edit.editable && span.shown.length == 0 ? span.shown.location : nil
            })
        var groups = [Group]()
        for edit in edits {
            var group = Group(display: edit.range, edits: [edit], touched: [])
            for span in spans {
                let r = span.shown
                let inside = crosses(edit.range, r)
                let touches =
                    (NSMaxRange(edit.range) == r.location && !boundaries.contains(r.location))
                    || (NSMaxRange(r) == edit.range.location && !boundaries.contains(edit.range.location))
                if !span.edit.editable {
                    if inside || (span.original.length == 0 && edit.range.location == NSMaxRange(r))
                        || (edit.range.length == 0 && edit.range.location == r.location)
                    {
                        throw CosetError(
                            "This text belongs to \(span.edit.author)’s suggestion. Reply or review it first.")
                    }
                    continue
                }
                if inside || touches {
                    group.touched.append(span)
                    group.display = NSUnionRange(group.display, r)
                }
            }
            if let last = groups.last,
                NSMaxRange(last.display) > group.display.location
                    || (NSMaxRange(last.display) == group.display.location
                        && !boundaries.contains(group.display.location))
            {
                groups.removeLast()
                group.display = NSUnionRange(last.display, group.display)
                group.edits = last.edits + group.edits
                let prior = Set(last.touched.map(\.id))
                group.touched = last.touched + group.touched.filter { !prior.contains($0.id) }
            }
            groups.append(group)
        }
        var patches = [ReviewPatch]()
        for group in groups {
            var base = range(group.display, toOriginal: true)
            for span in group.touched { base = NSUnionRange(base, span.original) }
            if spans.contains(where: { !$0.edit.editable && crosses(base, $0.original) }) {
                throw CosetError("This edit would overlap another writer’s suggestion. Review it first.")
            }
            if pendingAlternatives.contains(where: { crosses(base, $0) || base.location == $0.location }) {
                throw CosetError("Review the overlapping suggestions before suggesting another change here.")
            }
            let next = NSMutableString(string: (text as NSString).substring(with: group.display))
            for edit in group.edits.reversed() {
                let local = NSRange(
                    location: edit.range.location - group.display.location, length: edit.range.length)
                next.replaceCharacters(in: local, with: edit.text)
            }
            let before = (original as NSString).substring(with: base)
            let after = next as String
            let unchanged = before.sameSource(as: after)
            let discussions = group.touched.filter { $0.edit.hasDiscussion }
            guard discussions.count <= 1, !(unchanged && !discussions.isEmpty) else {
                throw CosetError("This edit would hide a discussion. Resolve the suggestion first.")
            }
            let primary = discussions.first ?? group.touched.first
            if !unchanged {
                guard before.utf8.count <= 65536 && after.utf8.count <= 65536 else {
                    throw CosetError("Track a smaller passage, up to 64 KiB at a time.")
                }
                patches.append(ReviewPatch(thread: primary?.id, replacement: SourceEdit(base, after)))
            }
            for span in group.touched where unchanged || span.id != primary?.id {
                patches.append(ReviewPatch(thread: span.id, replacement: nil))
            }
        }
        return patches
    }
}

struct ReviewDifference {
    let prefix: String
    let changed: String
    let suffix: String
    init(before: String, after: String) {
        let a = Array(before)
        let b = Array(after)
        var start = 0
        var end = 0
        let n = min(a.count, b.count)
        while start < n && String(a[start]).utf8.elementsEqual(String(b[start]).utf8) { start += 1 }
        while end < n - start && String(a[a.count - 1 - end]).utf8.elementsEqual(String(b[b.count - 1 - end]).utf8)
        {
            end += 1
        }
        prefix = String(b.prefix(start))
        changed = String(b[start..<(b.count - end)])
        suffix = String(b.suffix(end))
    }
}

extension ReviewDifference {
    struct Part: Equatable {
        var text: String
        let changed: Bool
    }

    /// Keep a shared sentence or equation quiet between two substitutions.
    /// Bound the token diff for large pastes. Fine grained emphasis never
    /// feeds back into the stored replacement or splits a review decision.
    static func parts(before: String, after: String) -> [Part] {
        guard !after.isEmpty else { return [] }
        guard !before.isEmpty, before.utf8.count <= 6000, after.utf8.count <= 6000 else {
            return [Part(text: after, changed: true)]
        }
        let edge = ReviewDifference(before: before, after: after)
        let simple = [
            Part(text: edge.prefix, changed: false), Part(text: edge.changed, changed: true),
            Part(text: edge.suffix, changed: false),
        ]
        .filter { !$0.text.isEmpty }
        guard !edge.changed.isEmpty && !edge.changed.allSatisfy(\.isWhitespace) else { return simple }
        let a = tokens(before)
        let b = tokens(after)
        guard a.count + b.count <= 1200 else { return simple }
        let diff = b.difference(from: a, by: { $0.sameSource(as: $1) })
        let inserted = Set(
            diff.insertions.compactMap { change -> Int? in
                if case .insert(let offset, _, _) = change { return offset }
                return nil
            })
        var parts = [Part]()
        for (i, piece) in b.enumerated() {
            let changed = inserted.contains(i)
            if let last = parts.last, last.changed == changed {
                parts[parts.count - 1].text += piece
            } else {
                if parts.count >= 96 { return simple }
                parts.append(Part(text: piece, changed: changed))
            }
        }
        return parts
    }

    private static func tokens(_ text: String) -> [String] {
        var start = text.startIndex
        var output = [String]()
        while start < text.endIndex {
            var end = text.index(after: start)
            let first = text[start]
            if first == "\\" {
                if end < text.endIndex && !text[end].isLetter {
                    end = text.index(after: end)
                } else {
                    while end < text.endIndex && text[end].isLetter { text.formIndex(after: &end) }
                }
            } else if first.isLetter || first.isNumber {
                while end < text.endIndex && (text[end].isLetter || text[end].isNumber) {
                    text.formIndex(after: &end)
                }
            }
            output.append(String(text[start..<end]))
            start = end
        }
        return output
    }

    static func spacing(_ text: String) -> String? {
        guard !text.isEmpty, text.allSatisfy(\.isWhitespace) else { return nil }
        let groups: [(String, Int)] = [
            ("space", text.filter { $0 == " " }.count),
            ("tab", text.filter { $0 == "\t" }.count),
            ("line break", text.filter(\.isNewline).count),
        ]
        let others = text.count - groups.reduce(0) { $0 + $1.1 }
        return (groups + [("other space", others)])
            .compactMap { name, count in
                count > 0 ? "\(count) " + name + (count == 1 ? "" : "s") : nil
            }
            .joined(separator: ", ")
    }
}
