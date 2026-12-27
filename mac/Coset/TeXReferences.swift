import Foundation

/// A slot in a single or comma-separated reference. All positions, including
/// the insertion caret, use the same UTF-16 offsets as NSTextView.
struct ReferenceArgument: Equatable {
    enum End { case comma, brace, missing }
    let command: String
    var start: Int
    var slot: NSRange
    var token: NSRange
    var key: String
    let end: End
    var closing: Int
    let independent: Bool
    // Definitions and file names use the same slot editing rules, but
    // must never appear among the references to a key.
    var labelSite: TeXReferences.Site?
    var isParameter: Bool { command == "label" || ParameterChoice.files.contains(command) }

    func contains(_ at: Int) -> Bool { slot.location <= at && at <= NSMaxRange(slot) }

    /// With no closing delimiter the scanner cannot tell where an
    /// unfinished search ends and the surrounding sentence resumes. Only
    /// consume the text the writer has reached, even on a multiword query.
    func bounded(at caret: Int) -> Self {
        guard end == .missing, caret < NSMaxRange(token) else { return self }
        var copy = self
        let prefix = (key as NSString).substring(to: max(0, caret - token.location))
        copy.key = String(prefix.reversed().drop(while: \.isWhitespace).reversed())
        copy.token = NSRange(location: min(token.location, caret), length: copy.key.utf16.count)
        return copy
    }

    func query(at: Int) -> String {
        guard token.location < at, at < NSMaxRange(token) else { return key }
        return (key as NSString).substring(to: at - token.location)
    }

    func completion(_ label: String) -> (edit: SourceEdit, caret: Int) {
        let text = label + (end == .missing ? "}" : "")
        let after =
            end == .brace ? closing + 1 - token.length + text.utf16.count : token.location + text.utf16.count
        return (SourceEdit(token, text), after)
    }

    /// Cheap gate for ordinary typing. The full scanner still decides if
    /// this is a real reference (e.g. outside a verbatim block).
    static func possible(_ text: NSString, at: Int, parameters: Bool = true) -> Bool {
        guard at > 0, at <= text.length else { return false }
        let from = max(0, at - 1536)
        let range = NSRange(location: from, length: at - from)
        let open = text.range(of: "{", options: [.backwards, .literal], range: range).location
        guard open != NSNotFound, open >= from + 4 else { return false }
        let part = NSRange(location: open + 1, length: at - open - 1)
        guard text.range(of: "}", options: .literal, range: part).location == NSNotFound,
            text.range(of: "\\", options: .literal, range: part).location == NSNotFound
        else { return false }
        // A citation's optional notes may themselves contain TeX commands.
        // Leave the brackets and nested groups to the source scanner.
        var before = open
        while before > from && [9, 10, 13, 32].contains(text.character(at: before - 1)) { before -= 1 }
        if before > from, text.character(at: before - 1) == 93 { return true }
        if before > from, text.character(at: before - 1) == 42 { before -= 1 }
        var start = before
        while start > from && TeXReferences.letter(text.character(at: start - 1)) { start -= 1 }
        guard start > from, text.character(at: start - 1) == 92 else { return false }
        let name = text.substring(with: NSRange(location: start, length: before - start))
        return TeXReferences.commands.contains(name) || parameters && ParameterChoice.supports(name)
    }
}

/// A source scan, never a TeX evaluation. We follow only literal paths and
/// report only literal labels. Incomplete \ref arguments are useful for
/// completion, but are never treated as definitions.
struct TeXReferences {
    struct Label {
        let key: String
        let kind: String
        let detail: String
        let line: Int
        var range: NSRange
        let searchKey: String
        let searchText: String
        let searchDetail: String

        init(
            key: String, kind: String, detail: String, body: String, line: Int, range: NSRange,
            citation: Bool = false
        ) {
            self.key = key
            self.kind = kind
            self.detail = detail
            self.line = line
            self.range = range
            searchKey = ReferenceIndex.fold(key)
            searchDetail = ReferenceIndex.fold(detail)
            searchText =
                citation
                ? searchDetail + " " + ReferenceIndex.fold(body)
                : ReferenceIndex.fold(kind + " " + detail + (body == detail ? "" : " " + body))
        }
    }
    /// A balanced, potentially numbered object without a label. The
    /// insertion point is the end of its heading, caption or opening tag.
    struct Site: Equatable {
        let environment: String?
        let kind: String
        let title: String
        let body: String
        let line: Int
        var header: NSRange
    }
    private(set) var sites: [Site] = []
    // An unnumbered statement still has a printed name in the outline.
    // It must never offer a new label or inherit the preceding counter.
    struct Theorem: Equatable {
        let title: String
        let numbered: Bool
        var labelKind: String? { numbered && !title.isEmpty ? title : nil }
    }
    private(set) var theorems: [String: Theorem] = [:]
    private(set) var text: String
    private(set) var labels: [Label] = []
    // Record structure during the normal TeX scan. Comments, command definitions
    // and literal environments obey the same rules as reference completion.
    enum OutlineItem {
        case heading(String, String, Int)
        case bibliography(Int)
        case environment(String, String, Int, label: String?)
        case input(String)
    }
    private(set) var structure = [OutlineItem]()
    // UTF-16 starts for matching a use to a real enclosing statement, even
    // when several environments occupy the same source line.
    private(set) var structureOffsets = [Int: Int]()
    private(set) var includes: [String] = []
    private(set) var bibliographies: [String] = []
    private(set) var bibItems: [Label] = []
    private(set) var arguments: [ReferenceArgument] = []
    private(set) var parameters: [ReferenceArgument] = []
    private(set) var declarations = TeXDeclarations()
    struct Environment {
        let name: String
        let opening: Bool
        var start: Int
        var length = 0
    }
    private(set) var environments = [Environment]()
    private(set) var ignored = [NSRange]()
    struct ListItem {
        let name: String
        let first: Bool
        var start: Int
    }
    private(set) var listItems = [ListItem]()

    static let citations: Set<String> = [
        "cite", "Cite", "nocite", "citet", "Citet", "citep", "Citep",
        "citealt", "Citealt", "citealp", "Citealp", "citeauthor", "Citeauthor", "citeyear", "citeyearpar",
        "citetitle", "citeurl", "citedate", "parencite", "Parencite", "textcite", "Textcite",
        "autocite", "Autocite", "smartcite", "Smartcite", "footcite", "footcitetext", "supercite", "fullcite",
        "footfullcite", "citeonline", "citeasnoun", "shortcite", "citeA", "citeNP",
    ]
    static let commands: Set<String> = citations.union([
        "ref", "eqref", "cref", "Cref", "pageref", "autoref", "Autoref", "nameref",
        "vref", "Vref", "cpageref", "Cpageref", "subref",
    ])
    private static let lists = citations.union(["cref", "Cref", "cpageref", "Cpageref"])
    private static let sections: Set<String> = [
        "part", "chapter", "section", "subsection", "subsubsection", "paragraph",
    ]
    private static let kinds = [
        "thm": "Theorem", "lem": "Lemma", "prop": "Proposition", "cor": "Corollary",
        "def": "Definition", "defn": "Definition", "ex": "Example", "rem": "Remark",
        "fig": "Figure", "tab": "Table", "sec": "Section", "ch": "Chapter", "chap": "Chapter",
        "eq": "Equation", "equation": "Equation", "align": "Equation", "alignat": "Equation",
        "gather": "Equation", "multline": "Equation", "eqnarray": "Equation", "flalign": "Equation",
        "subequations": "Equation", "subfigure": "Figure", "subtable": "Table",
    ]
    private static let wrappers: Set<String> = [
        "document", "center", "minipage", "flushright", "flushleft", "split", "aligned",
        "alignedat", "gathered", "cases", "tabular", "tabularx", "array", "proof", "quote",
    ]
    private struct Frame {
        let name: String
        let kind: String?
        var title: String
        let body: Int
        var header: NSRange
        var line: Int
        var blocked: Bool
        var caption = false
        var labels: [Int] = []
        var hasItem = false
        var braceDepth = 0
    }

    static func letter(_ c: UInt16) -> Bool { (65...90).contains(c) || (97...122).contains(c) || c == 64 }
    private static func newline(_ c: UInt16) -> Bool { c == 10 || c == 13 }
    private static func space(_ c: UInt16) -> Bool { c == 32 || c == 9 || newline(c) }
    private static func kind(_ name: String) -> String {
        let bare = name.trimmingCharacters(in: CharacterSet(charactersIn: "*"))
        return kinds[bare.lowercased()] ?? (bare.prefix(1).uppercased() + bare.dropFirst())
    }

    func argument(at: Int, forNavigation: Bool = false) -> ReferenceArgument? {
        var low = 0
        var high = arguments.count
        while low < high {
            let mid = low + (high - low) / 2
            if NSMaxRange(arguments[mid].slot) < at { low = mid + 1 } else { high = mid }
        }
        if low < arguments.count {
            let arg = arguments[low]
            if arg.command == "nocite" && arg.key == "*" { return nil }
            if forNavigation, arg.start <= at {
                return arg.key.contains(where: \.isWhitespace) ? nil : arg
            }
            if arg.contains(at) { return arg.bounded(at: at) }
        }
        if forNavigation && low > 0 {
            let arg = arguments[low - 1]
            if arg.command == "nocite" && arg.key == "*" { return nil }
            if arg.end == .brace && (at == arg.closing || at == arg.closing + 1) { return arg }
        }
        return nil
    }

    func completion(at: Int) -> ReferenceArgument? {
        argument(at: at) ?? parameters.first(where: { $0.contains(at) })?.bounded(at: at)
    }

    /// Display the real command, including a star, whitespace or other
    /// list entries. The edit itself only ever replaces the active slot.
    func preview(_ argument: ReferenceArgument, inserting key: String) -> String {
        let source = text as NSString
        let prefix = source.substring(
            with: NSRange(
                location: argument.start, length: argument.token.location - argument.start))
        let suffix: String
        if let end = arguments.last(where: { $0.start == argument.start }), end.end == .brace {
            let from = NSMaxRange(argument.token)
            suffix = source.substring(with: NSRange(location: from, length: end.closing + 1 - from))
        } else {
            suffix = argument.end == .comma ? ", …" : "}"
        }
        return (prefix + key + suffix).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Fast path for typing inside a known argument, even if several
    /// keystrokes overtook the worker. Prove the entire new snapshot is
    /// identical outside one plain key. No delimiters, newlines, titles
    /// or excerpts may change. Otherwise scan the file normally.
    func updatingKey(in source: String, caret: Int) -> Self? {
        let delta = source.utf16.count - text.utf16.count
        guard let i = arguments.firstIndex(where: { $0.contains(caret - delta) }) else { return nil }
        let old = arguments[i]
        // Use the entire slot, including trailing spaces. Typing a
        // space and the first letter of the next word must not each
        // trigger a full scan of an otherwise unchanged paper.
        let size = old.slot.length + delta
        guard old.independent, (0...512).contains(size), old.slot.location + size == caret
        else { return nil }
        let range = NSRange(location: old.slot.location, length: size)
        let updated = source as NSString
        if old.end == .missing, caret < updated.length, !Self.newline(updated.character(at: caret)) {
            return nil
        }
        let contents = updated.substring(with: range)
        guard
            contents.utf8.allSatisfy({
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                    || $0 >= 128 || [9, 32, 39, 43, 45, 46, 47, 58, 95].contains($0)
            }),
            (text as NSString).replacingCharacters(in: old.slot, with: contents).sameSource(as: source)
        else { return nil }
        var first = range.location
        var last = caret
        while first < last && Self.space(updated.character(at: first)) { first += 1 }
        while last > first && Self.space(updated.character(at: last - 1)) { last -= 1 }
        if first == last {
            // An empty slot next to a line break may be a continuation
            // of a different line. Let the full parser decide.
            guard range.location > 0, [123, 44].contains(updated.character(at: range.location - 1)),
                caret == updated.length || [125, 44].contains(updated.character(at: caret))
            else { return nil }
        }
        let token = NSRange(location: first, length: last - first)
        let key = token == range ? contents : updated.substring(with: token)
        var result = self
        result.text = source
        result.arguments[i].key = key
        result.arguments[i].token = token
        result.arguments[i].slot = range
        result.arguments[i].closing += delta
        if delta != 0 {
            for j in (i + 1)..<arguments.count {
                if result.arguments[j].start > old.slot.location { result.arguments[j].start += delta }
                result.arguments[j].slot.location += delta
                result.arguments[j].token.location += delta
                result.arguments[j].closing += delta
            }
            for j in ignored.indices where ignored[j].location > old.token.location {
                result.ignored[j].location += delta
            }
            for j in environments.indices where environments[j].start > old.token.location {
                result.environments[j].start += delta
            }
            for (index, position) in structureOffsets where position > old.token.location {
                result.structureOffsets[index] = position + delta
            }
            for j in listItems.indices where listItems[j].start > old.token.location {
                result.listItems[j].start += delta
            }
            for j in parameters.indices {
                if parameters[j].start > old.slot.location { result.parameters[j].start += delta }
                if parameters[j].slot.location > old.slot.location {
                    result.parameters[j].slot.location += delta
                    result.parameters[j].token.location += delta
                    result.parameters[j].closing += delta
                }
                if let site = parameters[j].labelSite, site.header.location > old.slot.location {
                    result.parameters[j].labelSite?.header.location += delta
                }
            }
            for j in sites.indices where sites[j].header.location > old.token.location {
                result.sites[j].header.location += delta
            }
            for j in labels.indices where labels[j].range.location > old.token.location {
                result.labels[j].range.location += delta
            }
            for j in bibItems.indices where bibItems[j].range.location > old.token.location {
                result.bibItems[j].range.location += delta
            }
        }
        return result
    }

    init(_ text: String, package: Bool = false, library: String? = nil) {
        self.text = text
        let u = Array(text.utf16)
        let n = u.count
        var line = 1
        var i = 0
        var frames: [Frame] = []
        var heading: (kind: String, title: String)?
        var literalTitles = [String: String]()
        var pendingHeading: Site?
        var literal: String?
        var literalStart = 0
        var metadataEnd = 0
        // A prenote can itself contain a reference. Its slot precedes
        // the citation key even though we encounter its command later.
        var outOfOrder = false
        defer {
            if outOfOrder { arguments.sort { $0.slot.location < $1.slot.location } }
        }
        func string(_ a: Int, _ b: Int) -> String { String(decoding: u[a..<b], as: UTF16.self) }
        func skip(_ a: Int) -> Int {
            var j = a
            while j < n && Self.space(u[j]) { j += 1 }
            return j
        }
        func throughLine(_ a: Int) -> Int {
            var j = a
            while j < n && !Self.newline(u[j]) { j += 1 }
            return j
        }
        func afterComments(_ from: Int) -> Int {
            var next = skip(from)
            while next < n && u[next] == 37 { next = skip(throughLine(next)) }
            return next
        }
        func advance(_ until: Int) {
            while i < until {
                if u[i] == 10 || u[i] == 13 && (i + 1 == n || u[i + 1] != 10) { line += 1 }
                i += 1
            }
        }
        func compact(_ value: String) -> String {
            String(value.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(150))
        }

        // Braced titles can include formatting, optional groups and nested
        // braces. A malformed title must not hide the rest of the document.
        func group(_ from: Int, optional: Bool = false) -> (value: String, next: Int)? {
            let open = skip(from)
            guard open < n, u[open] == (optional ? 91 : 123) else { return nil }
            var j = open + 1
            var depth = 0
            let limit = min(n, j + 4096)
            while j < limit {
                let c = u[j]
                if c == 92 {
                    j += 2
                    continue
                }
                if c == 37 {
                    j = throughLine(j)
                    continue
                }
                if depth == 0 && c == (optional ? 93 : 125) { return (string(open + 1, j), j + 1) }
                if c == 123 { depth += 1 }
                if c == 125 {
                    guard depth > 0 else { return nil }
                    depth -= 1
                }
                j += 1
            }
            return nil
        }
        func plain(_ value: String) -> Bool {
            !value.isEmpty && !value.contains(where: { "\\{}%#$\n\r".contains($0) })
        }
        func excerpt(_ from: Int, _ until: Int) -> String {
            let a = skip(from)
            guard a < until else { return "" }
            var b = a
            while b < min(until, a + 180) && !Self.newline(u[b]) && u[b] != 37 { b += 1 }
            metadataEnd = max(metadataEnd, b)
            let part = string(a, b)
            guard !part.hasPrefix("\\end{"), !part.hasPrefix("\\begin{"), !part.hasPrefix("\\label{") else {
                return ""
            }
            return compact(part)
        }
        // Search the start of the actual statement, even if the label
        // was placed at its end or the words straddle a source line.
        let snippetLength = 960
        func statement(_ frame: Frame) -> String {
            var a = frame.body
            let stop = min(i, a + snippetLength)
            var words = [UInt16]()
            while a < stop {
                if u[a] == 37 {
                    a = throughLine(a)
                    words.append(32)
                    continue
                }
                if u[a] == 92 && a + 1 < stop {
                    if !Self.letter(u[a + 1]) {
                        words.append(u[a])
                        words.append(u[a + 1])
                        a += 2
                        continue
                    }
                    var b = a + 1
                    while b < stop && Self.letter(u[b]) { b += 1 }
                    let command = string(a + 1, b)
                    if ["verb", "Verb", "lstinline", "begin", "end"].contains(command) { break }
                    if command == "label" || Self.commands.contains(command) {
                        if b < stop && u[b] == 42 { b += 1 }
                        if Self.citations.contains(command) { b = citationStart(b) }
                        guard let g = group(b), g.next <= stop else { break }
                        a = g.next
                        words.append(32)
                        continue
                    }
                }
                words.append(u[a] == 126 ? 32 : u[a])
                a += 1
            }
            return String(decoding: words, as: UTF16.self).split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
        }
        func finish(_ frame: Frame) {
            guard let kind = frame.kind else { return }
            let float = kind == "Figure" || kind == "Table"
            let content = float ? "" : statement(frame)
            let detail = frame.title.isEmpty ? String(content.prefix(150)) : frame.title
            for index in frame.labels {
                let prior = labels[index]
                labels[index] = Label(
                    key: prior.key, kind: kind, detail: detail.isEmpty ? prior.detail : detail,
                    body: content, line: prior.line, range: prior.range)
            }
            guard !frame.blocked, frame.labels.isEmpty, !frame.name.hasSuffix("*"),
                !float || frame.caption
            else { return }
            sites.append(
                Site(
                    environment: frame.name, kind: kind, title: frame.title, body: content,
                    line: frame.line, header: frame.header))
        }

        func citationStart(_ from: Int) -> Int {
            var next = from
            for _ in 0..<2 {
                guard let option = group(next, optional: true) else { break }
                next = option.next
            }
            return next
        }
        func reference(_ name: String, _ after: Int) -> [ReferenceArgument] {
            let options = Self.citations.contains(name) || ParameterChoice.files.contains(name)
            let open = skip(options ? citationStart(after) : after)
            guard open < n, u[open] == 123 else { return [] }
            var result: [ReferenceArgument] = []
            var a = open + 1
            let limit = min(n, a + 8192)
            while a <= limit {
                var j = a
                while j < limit && ![44, 125, 123, 92, 37, 10, 13, 35, 36].contains(u[j]) { j += 1 }
                var x = a
                var y = j
                while x < j && Self.space(u[x]) { x += 1 }
                while y > x && Self.space(u[y - 1]) { y -= 1 }
                guard y - x <= 512, j == n || j < limit else { return [] }
                let key = string(x, y)
                var end: ReferenceArgument.End
                var next = j
                if j < n && Self.newline(u[j]) {
                    next = skip(j)
                    if key.isEmpty, next < limit, u[next] != 125, u[next] != 44 {
                        // Only cross onto another line if it is itself a
                        // literal argument. Never consume the next paragraph.
                        var endOfKey = next
                        while endOfKey < limit && ![44, 125, 123, 92, 37, 10, 13, 35, 36].contains(u[endOfKey]) {
                            endOfKey += 1
                        }
                        let stop = skip(endOfKey)
                        if endOfKey > next, stop < limit, u[stop] == 44 || u[stop] == 125 {
                            a = next
                            continue
                        }
                    }
                }
                if next < n && u[next] == 44 && (Self.lists.contains(name) || ParameterChoice.lists.contains(name))
                {
                    end = .comma
                } else if next < n && u[next] == 125 {
                    end = .brace
                } else if j == n || Self.newline(u[j]) {
                    end = .missing
                } else if u[j] == 37 || u[j] == 92 || u[j] == 36, y < j && x < y {
                    // A following comment, command or inline formula
                    // belongs to the sentence, outside the search.
                    end = .missing
                } else {
                    return result
                }
                result.append(
                    ReferenceArgument(
                        command: name, start: i,
                        slot: NSRange(location: a, length: j - a), token: NSRange(location: x, length: y - x),
                        key: key, end: end, closing: next,
                        independent: i >= metadataEnd
                            && !frames.contains(where: {
                                $0.kind != nil && (i - $0.body < snippetLength || $0.kind == "Equation")
                            })))
                guard end == .comma else { break }
                a = next + 1
            }
            return result
        }
        var packageDepth = 0
        var braceDepth = 0
        var pending: (start: Int, value: TeXDeclarations.Condition)?
        var active = [(depth: Int, value: TeXDeclarations.Condition)]()
        while i < n {
            if u[i] == 37 && literal == nil {
                let end = throughLine(i)
                if !package { ignored.append(NSRange(location: i, length: end - i)) }
                advance(end)
                continue
            }
            guard u[i] == 92, i + 1 < n else {
                if !package && literal == nil {
                    if u[i] == 123 { braceDepth += 1 }
                    if u[i] == 125 { braceDepth = max(0, braceDepth - 1) }
                } else if package && literal == nil {
                    if u[i] == 123 {
                        packageDepth += 1
                        if let next = pending, next.start == i, active.count < 16 {
                            active.append((packageDepth, next.value))
                            pending = nil
                        }
                    }
                    if u[i] == 125 {
                        if active.last?.depth == packageDepth, var value = active.popLast()?.value,
                            value.file != nil && !value.inverse
                        {
                            value.inverse = true
                            pending = (skip(i + 1), value)
                        }
                        packageDepth = max(0, packageDepth - 1)
                    }
                }
                advance(i + 1)
                continue
            }
            if let raw = literal {
                if i + 4 < n, u[i + 1] == 101, u[i + 2] == 110, u[i + 3] == 100,
                    let g = group(i + 4), g.value == raw
                {
                    if !package { ignored.append(NSRange(location: literalStart, length: i - literalStart)) }
                    if !package { environments.append(Environment(name: raw, opening: false, start: i)) }
                    literal = nil
                    advance(g.next)
                } else {
                    i += 1
                }
                continue
            }
            guard Self.letter(u[i + 1]) else {
                advance(i + 2)
                continue
            }
            var j = i + 1
            while j < n && Self.letter(u[j]) { j += 1 }
            let name = string(i + 1, j)
            let starred = j < n && u[j] == 42
            if starred { j += 1 }
            if package && !starred, let gate = TeXDeclarations.condition(name, after: j, units: u) {
                pending = gate
            }
            if TeXDeclarations.recognized.contains(name) {
                declarations.read(
                    name, after: j, line: line, units: u, nested: packageDepth != 0,
                    library: library, conditions: active.map(\.value))
                // An entire heading may be a literal zero-argument command.
                // Keep anything ambiguous or computed in its source spelling.
                if !package && (name == "newcommand" || name == "renewcommand"),
                    let command = group(j), command.value.hasPrefix("\\")
                {
                    if let body = group(command.next), !body.value.contains(where: { "\\{}%#$".contains($0) }) {
                        literalTitles[command.value] = compact(body.value)
                    } else { literalTitles[command.value] = nil }
                }
                if !package, let end = TeXDeclarations.templateEnd(name, after: j, units: u) {
                    ignored.append(NSRange(location: i, length: end - i))
                    advance(end)
                    continue
                }
            }
            if package && !["input", "begin", "end", "verb", "Verb", "lstinline"].contains(name) {
                advance(j)
                continue
            }
            if !package && ParameterChoice.files.contains(name) {
                parameters.append(contentsOf: reference(name, j))
            }
            switch name {
            case "verb", "Verb", "lstinline":
                if name == "lstinline", let option = group(j, optional: true) { j = option.next }
                if j < n && !Self.space(u[j]) {
                    let sep = u[j]
                    j += 1
                    while j < n && u[j] != sep && !Self.newline(u[j]) { j += 1 }
                    if j < n && u[j] == sep { j += 1 }
                }
                if !package { ignored.append(NSRange(location: i, length: j - i)) }
            case "newtheorem":
                if let env = group(j), plain(env.value),
                    let title = group(group(env.next, optional: true)?.next ?? env.next)
                {
                    theorems[env.value] = Theorem(title: compact(title.value), numbered: !starred)
                    j = title.next
                }
            case "bibitem":
                if let g = group(group(j, optional: true)?.next ?? j), plain(g.value),
                    !g.value.contains(where: { $0.isWhitespace || $0 == "," })
                {
                    let length = g.value.utf16.count
                    bibItems.append(
                        Label(
                            key: g.value, kind: "Bibliography", detail: excerpt(g.next, n), body: "", line: line,
                            range: NSRange(location: g.next - 1 - length, length: length), citation: true))
                    j = g.next
                }
            case "printbibliography":
                if !package { structure.append(.bibliography(line)) }
            case "bibliography", "nobibliography", "addbibresource", "addglobalbib", "addsectionbib":
                if let g = group(group(j, optional: true)?.next ?? j) {
                    if name == "bibliography" && !package { structure.append(.bibliography(line)) }
                    // Bibliographies often wrap long lists with TeX
                    // comments after each comma. Keep only literal paths.
                    let names = g.value.split(whereSeparator: \.isNewline)
                        .map {
                            $0.prefix { $0 != "%" }.trimmingCharacters(in: .whitespaces)
                        }
                        .joined(separator: " ")
                    for piece in names.split(separator: ",") {
                        let path = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                        if plain(path) { bibliographies.append(path) }
                    }
                    j = g.next
                }
            case "input", "include", "subfile":
                guard packageDepth == 0 else { break }
                if let g = group(j), plain(g.value) {
                    let path = g.value.trimmingCharacters(in: .whitespaces)
                    includes.append(path)
                    structure.append(.input(path))
                    j = g.next
                } else if name == "input" {
                    let a = skip(j)
                    var b = a
                    while b < n && !Self.space(u[b]) && ![37, 92, 123, 125].contains(u[b]) { b += 1 }
                    if b > a, plain(string(a, b)) {
                        includes.append(string(a, b))
                        structure.append(.input(string(a, b)))
                    }
                }
            case "begin", "end":
                guard let g = group(j), plain(g.value) else { break }
                let env = g.value
                j = g.next
                if package {
                    if name == "begin", TeXPairs.literal.contains(env) { literal = env }
                    break
                }
                environments.append(Environment(name: env, opening: name == "begin", start: i, length: j - i))
                if name == "end" {
                    if env == "document" {
                        if j < n { ignored.append(NSRange(location: j, length: n - j)) }
                        if let pendingHeading { sites.append(pendingHeading) }
                        return
                    }
                    if let k = frames.lastIndex(where: { $0.name == env }) {
                        if k == frames.count - 1 { finish(frames[k]) }
                        frames.removeSubrange(k...)
                    }
                } else if TeXPairs.literal.contains(env) {
                    literalStart = j
                    literal = env
                } else {
                    let kind = Self.wrappers.contains(env) ? nil : Self.kind(env)
                    let next = afterComments(j)
                    let option = group(next, optional: true)
                    metadataEnd = max(metadataEnd, option?.next ?? 0)
                    let title =
                        ["Figure", "Table", "Equation", "Enumerate", "Itemize"].contains(kind ?? "")
                        ? "" : compact(option?.value ?? "")
                    let end = option?.next ?? j
                    if env == "thebibliography" {
                        structure.append(.bibliography(line))
                    } else if env != "document" {
                        // Only associate an immediate label. A label farther down
                        // could belong to an equation or list item in the body.
                        let at = option == nil ? next : afterComments(end)
                        var label: String?
                        if at + 6 < n && u[at] == 92 && string(at, at + 6) == "\\label",
                            let key = group(at + 6), plain(key.value), key.value.utf16.count <= 512
                        {
                            label = key.value
                        }
                        structureOffsets[structure.count] = i
                        structure.append(.environment(env, title, line, label: label))
                    }
                    let malformed = next < n && u[next] == 91 && option == nil
                    frames.append(
                        Frame(
                            name: env, kind: kind, title: title, body: end,
                            header: NSRange(location: i, length: end - i), line: line, blocked: malformed,
                            braceDepth: braceDepth))
                }
            case "item":
                if !starred, let parent = frames.last, LaTeXList.names.contains(parent.name),
                    parent.braceDepth == braceDepth
                {
                    listItems.append(ListItem(name: parent.name, first: !parent.hasItem, start: i))
                    frames[frames.count - 1].hasItem = true
                }
            case "caption":
                if let index = frames.lastIndex(where: { $0.kind == "Figure" || $0.kind == "Table" }),
                    let title = group(group(j, optional: true)?.next ?? j)
                {
                    metadataEnd = max(metadataEnd, title.next)
                    if starred || frames[index].caption { frames[index].blocked = true }
                    frames[index].caption = true
                    frames[index].header = NSRange(location: i, length: title.next - i)
                    frames[index].line = line
                    frames[index].title = compact(title.value)
                }
            case "notag", "nonumber":
                if let k = frames.lastIndex(where: { $0.kind == "Equation" }) { frames[k].blocked = true }
            case "label":
                let owner = frames.lastIndex(where: { $0.kind != nil })
                if var slot = reference(name, j).first {
                    if let owner, slot.key.isEmpty || slot.end == .missing {
                        let frame = frames[owner]
                        if let kind = frame.kind, !frame.blocked, !frame.name.hasSuffix("*") || frame.caption,
                            !["Figure", "Table"].contains(kind) || frame.caption
                        {
                            let body = frame.title.isEmpty ? statement(frame) : ""
                            let nearby =
                                body.isEmpty && frame.title.isEmpty && slot.end == .brace
                                ? excerpt(slot.closing + 1, n) : body
                            slot.labelSite = Site(
                                environment: frame.name, kind: kind, title: frame.title, body: nearby,
                                line: frame.line, header: frame.header)
                        }
                    } else if owner == nil, let heading = pendingHeading, NSMaxRange(heading.header) <= i,
                        skip(NSMaxRange(heading.header)) == i
                    {
                        slot.labelSite = heading
                    }
                    parameters.append(slot)
                }
                // A computed or half-written label also means that adding
                // another one here would be unsafe.
                if let owner { frames[owner].blocked = true } else { pendingHeading = nil }
                guard let g = group(j), plain(g.value), g.value.utf16.count <= 512,
                    !g.value.contains(where: { $0.isWhitespace || $0 == "," })
                else { break }
                if let owner { frames[owner].labels.append(labels.count) }
                let frame = owner.map { frames[$0] }
                let hint = g.value.split(separator: ":")
                let inferred = hint.count > 1 ? Self.kinds[String(hint[0]).lowercased()] : nil
                let kind = frame?.kind ?? inferred ?? heading?.kind ?? "Label"
                var detail = frame?.title ?? heading?.title ?? ""
                if detail.isEmpty, kind == "Equation", let frame { detail = excerpt(frame.body, i) }
                let body = excerpt(g.next, n)
                if detail.isEmpty { detail = body }
                let size = g.value.utf16.count
                labels.append(
                    Label(
                        key: g.value, kind: kind, detail: detail, body: body, line: line,
                        range: NSRange(location: g.next - 1 - size, length: size)))
                j = g.next
            case _ where Self.sections.contains(name):
                if let title = group(group(j, optional: true)?.next ?? j) {
                    metadataEnd = max(metadataEnd, title.next)
                    if let pendingHeading { sites.append(pendingHeading) }
                    let value = compact(title.value.components(separatedBy: "\\label").first ?? "")
                    if !value.isEmpty {
                        structureOffsets[structure.count] = i
                        structure.append(.heading(name, literalTitles[value] ?? value, line))
                    }
                    heading = (Self.kind(name), value)
                    pendingHeading =
                        starred || value.isEmpty || name == "paragraph"
                        ? nil
                        : Site(
                            environment: nil, kind: Self.kind(name), title: value, body: "", line: line,
                            header: NSRange(location: i, length: title.next - i))
                }
            case _ where Self.commands.contains(name):
                let found = reference(name, j)
                if let first = found.first {
                    if let prior = arguments.last, prior.slot.location > first.slot.location { outOfOrder = true }
                    if Self.citations.contains(name) { metadataEnd = max(metadataEnd, first.slot.location) }
                    arguments.append(contentsOf: found)
                }
            default: break
            }
            advance(j)
        }
        if literal != nil && !package { ignored.append(NSRange(location: literalStart, length: n - literalStart)) }
        if let pendingHeading { sites.append(pendingHeading) }
    }
}
