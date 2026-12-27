import Foundation

extension String {
    /// Compare exact source. Swift equality folds canonically equivalent
    /// characters. Avoid transcoding an entire TextKit UTF-16 buffer just
    /// to compare it with another immutable string.
    func sameSource(as other: String) -> Bool {
        if !isContiguousUTF8 || !other.isContiguousUTF8 {
            return (self as NSString).isEqual(to: other)
        }
        var a = self
        var b = other
        return a.withUTF8 { left in
            b.withUTF8 { right in
                guard left.count == right.count else { return false }
                if left.isEmpty { return true }
                return memcmp(left.baseAddress!, right.baseAddress!, left.count) == 0
            }
        }
    }
}

/// Disjoint replacements expressed in the UTF-16 coordinates of one revision.
struct SourceEdit: Equatable {
    let range: NSRange
    let text: String
    init(_ range: NSRange, _ text: String) {
        self.range = range
        self.text = text
    }
    init(at offset: Int, _ text: String) {
        self.init(NSRange(location: offset, length: 0), text)
    }

    /// Reject overlaps up front. Equal insertion points are kept in input
    /// order, e.g. an empty pair with the insertion point between its ends.
    static func plan(_ edits: [Self], in original: NSString) -> (changes: [Self], result: String)? {
        var previous = 0
        var changes = [Self]()
        var size = (original as String).utf8.count
        func boundary(_ at: Int) -> Bool {
            at == original.length || !UTF16.isTrailSurrogate(original.character(at: at))
        }
        for item in edits {
            let r = item.range
            guard r.location >= previous, r.location <= original.length, r.length >= 0,
                r.length <= original.length - r.location,
                boundary(r.location), boundary(NSMaxRange(r)), !item.text.utf8.contains(0)
            else { return nil }
            previous = NSMaxRange(r)
            let value = original.substring(with: r)
            if value.sameSource(as: item.text) { continue }
            size += item.text.utf8.count - value.utf8.count
            changes.append(item)
        }
        guard size <= 4 * 1024 * 1024 else { return nil }
        let result = NSMutableString(string: original as String)
        for edit in changes.reversed() { result.replaceCharacters(in: edit.range, with: edit.text) }
        return (changes, result as String)
    }
}

/// A local undo that reinserts text gives it fresh Automerge character IDs.
/// Older undo entries that started at that exact text must follow the new ID.
/// Only an explicit inverse may rebind a point. Remote edits never do this,
/// even if an adjacent character happens to spell the same delimiter.
#if os(macOS)
final class UndoPositions {
    final class Point {
        fileprivate(set) var mark: AnchorPair
        fileprivate init(_ mark: AnchorPair) { self.mark = mark }
    }
    // The corresponding UndoManager entries own the points.
    private let points = NSMapTable<NSString, Point>.strongToWeakObjects()
    private func key(_ file: String, _ mark: AnchorPair) -> NSString { (file + "." + mark.a) as NSString }
    typealias Displaced = [Int: Point]

    /// A single completion can replace several keystrokes that each
    /// registered their own inverse. Restore *all* of those character IDs
    /// on undo. Never attach an old point to a coauthor's replacement just
    /// because its resolved offset happens to be inside the same range.
    func displaced(by range: NSRange, file: String, replica: Replica) -> Displaced {
        guard range.length > 0, points.count > 0 else { return [:] }
        var result: Displaced = [:]
        if range.length <= min(32, points.count + 1) {
            for offset in 0..<range.length {
                let position = NSRange(location: range.location + offset, length: 0)
                guard let mark = replica.anchor(file, position),
                    let point = points.object(forKey: key(file, mark)),
                    result[offset - 1] !== point
                else { continue }
                result[offset] = point
            }
        } else {
            // Bound the work on a long paste by the number of undo points.
            for case let id as NSString in points.keyEnumerator() where id.hasPrefix(file + ".") {
                guard let point = points.object(forKey: id),
                    let position = replica.resolve(file, point.mark),
                    NSLocationInRange(position.location, range),
                    replica.anchor(file, position) == point.mark
                else { continue }
                result[position.location - range.location] = point
            }
        }
        return result
    }

    func restore(_ positions: Displaced, at start: Int, file: String, replica: Replica) {
        for (offset, point) in positions {
            if let mark = replica.anchor(file, NSRange(location: start + offset, length: 0)) {
                _ = remember(mark, file: file, restoring: point)
            }
        }
    }

    func remember(_ mark: AnchorPair, file: String, restoring old: Point? = nil) -> Point {
        let id = key(file, mark)
        if let old {
            points.removeObject(forKey: key(file, old.mark))
            old.mark = mark
            points.setObject(old, forKey: id)
            return old
        }
        if let existing = points.object(forKey: id) { return existing }
        let point = Point(mark)
        points.setObject(point, forKey: id)
        return point
    }
}
#endif

/// A toolbar command returns one exact edit and a UTF-16 selection in its
/// result. It goes through the normal editor pipeline (including Suggesting).
struct SourceFormat {
    let edit: SourceEdit
    let selection: NSRange

    static func plan(_ command: String, in source: String, at selected: NSRange) -> Self? {
        let text = source as NSString
        guard selected.location >= 0, selected.length >= 0, selected.location <= text.length,
              selected.length <= text.length - selected.location else { return nil }
        switch command {
        case "textbf", "emph", "$":
            let (prefix, suffix) = command == "$" ? ("$", "$") : ("\\" + command + "{", "}")
            return Self(edit: SourceEdit(selected, prefix + text.substring(with: selected) + suffix),
                        selection: NSRange(location: selected.location + prefix.utf16.count, length: selected.length))
        case "comment":
            var range = text.lineRange(for: selected)
            var contentEnd = 0
            text.getLineStart(nil, end: nil, contentsEnd: &contentEnd, for: selected)
            range.length = max(0, contentEnd - range.location)
            // Swift treats CRLF as a single grapheme. Split on the UTF-16
            // newline so the preceding carriage return stays with each line.
            let lines = (text.substring(with: range) as NSString).components(separatedBy: "\n")
            let strip = lines.allSatisfy { $0.hasPrefix("%") }
            let replacement = lines.map {
                strip ? String($0.dropFirst($0.hasPrefix("% ") ? 2 : 1)) : "% " + $0
            }.joined(separator: "\n")
            return Self(edit: SourceEdit(range, replacement),
                        selection: NSRange(location: range.location, length: replacement.utf16.count))
        default: return nil
        }
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }
}
