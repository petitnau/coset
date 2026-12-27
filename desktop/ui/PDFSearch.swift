import Foundation

/// Page numbers and offsets here are zero-based. Each host owns an immutable
/// PDF edition and supplies the text for just the pages visited by this search.
struct PDFSearch {
    static let next = "Next Match"
    static let previous = "Previous Match"
    static let close = "Close Search"
    static let missing = "No matches in the PDF"
    static let position = 0.35
    static let selectionLimit = 256

    struct Hit: Equatable {
        let page: Int
        let range: NSRange
    }

    private let words: String
    private let phrase: NSRegularExpression?
    private let backward: Bool
    private let start: Int
    private let prior: Int?
    private let count: Int
    private var visited = 0

    init?(_ query: String, pages: Int, near: Int, previous: Hit?, backward: Bool) {
        let parts = query.split(whereSeparator: \.isWhitespace)
        guard !parts.isEmpty, pages > 0 else { return nil }
        words = parts.joined(separator: " ")
        // PDFKit and Qt extract different line endings. Only whitespace is
        // flexible, so a period, math symbol or bracket always stays literal.
        if parts.count > 1 {
            let pattern = parts.map { NSRegularExpression.escapedPattern(for: String($0)) }
                .joined(separator: #"\s+"#)
            phrase = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        } else {
            phrase = nil
        }
        let resume = previous.flatMap { (0..<pages).contains($0.page) ? $0 : nil }
        start = resume?.page ?? min(max(near, 0), pages - 1)
        prior = resume?.range.location
        self.backward = backward
        count = pages
    }

    /// The first pass continues within the current page. Visit that page
    /// again after wrapping, including a document with only one match.
    mutating func nextPage() -> Int? {
        guard visited < count || (visited == count && prior != nil) else { return nil }
        defer { visited += 1 }
        return (start + (backward ? -visited : visited) + count) % count
    }

    func range(in page: String) -> NSRange? {
        let source = page as NSString
        let limit = visited == 1 ? prior : nil
        let first = backward ? 0 : (limit.map { $0 + 1 } ?? 0)
        guard first < source.length, !backward || limit != 0 else { return nil }
        let span = NSRange(location: first, length: source.length - first)
        if let phrase {
            var found: NSRange?
            phrase.enumerateMatches(in: page, range: span) { result, _, stop in
                guard let range = result?.range, range.location < (limit ?? Int.max) || !backward else {
                    stop.pointee = true
                    return
                }
                found = range
                if !backward { stop.pointee = true }
            }
            return found
        }
        var search = span
        if let limit, backward { search.length = min(source.length, limit + words.utf16.count - 1) }
        let range = source.range(
            of: words, options: backward ? [.caseInsensitive, .backwards] : .caseInsensitive, range: search)
        guard range.location != NSNotFound, !backward || range.location < (limit ?? Int.max) else { return nil }
        return range
    }
}
