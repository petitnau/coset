import Foundation

/// A TeX key is case- and byte-sensitive. A bibliography entry and a label
/// can have exactly the same spelling without being duplicates.
struct ReferenceKey: Hashable {
    let name: String
    let citation: Bool
    private let bytes: Data
    init(_ name: String, citation: Bool) {
        self.name = name
        self.citation = citation
        bytes = Data(name.utf8)
    }
    init(_ arg: ReferenceArgument) {
        self.init(arg.key, citation: TeXReferences.citations.contains(arg.command))
    }
    var kind: String { citation ? "Citation" : "Label" }
}

extension TeXReferences {
    /// A comma does not prove that the argument is complete. A trailing
    /// fragment, a computed key or an unfinished search invalidates the
    /// entire group for diagnostics, while completion can still use it.
    var completeUses: [ReferenceArgument] { completeKeys.filter { $0.command != "nocite" || $0.key != "*" } }

    fileprivate var completeKeys: [ReferenceArgument] {
        let closed = Set(arguments.lazy.filter { $0.end == .brace }.map(\.start))
        let invalid = Set(
            arguments.lazy
                .filter {
                    $0.key.isEmpty || $0.key.contains(where: \.isWhitespace) || $0.end == .missing
                }
                .map(\.start))
        return arguments.filter {
            closed.contains($0.start) && !invalid.contains($0.start)
        }
    }
}

extension ReferenceIndex {
    func symbol(in file: String, at caret: Int) -> ReferenceKey? {
        func under(_ r: NSRange) -> Bool { r.location <= caret && caret <= NSMaxRange(r) }
        if let doc = documents[file] {
            if let label = doc.labels.first(where: { under($0.range) }) {
                return ReferenceKey(label.key, citation: false)
            }
            if let entry = doc.bibItems.first(where: { under($0.range) }) {
                return ReferenceKey(entry.key, citation: true)
            }
            if let slot = doc.parameters.first(where: {
                $0.command == "label" && $0.end == .brace && $0.start <= caret && caret <= $0.closing + 1
            }), doc.labels.contains(where: { $0.range == slot.token }) {
                return ReferenceKey(slot.key, citation: false)
            }
            if let arg = doc.argument(at: caret, forNavigation: true), doc.completeUses.contains(arg) {
                return ReferenceKey(arg)
            }
        }
        if let bib = citations.documents[file], let entry = bib.entries.first(where: { under($0.label.range) }) {
            return ReferenceKey(entry.label.key, citation: true)
        }
        return nil
    }
}

/// Materialized off the main thread only while References or Issues is open.
/// Each location points to a literal occurrence in the selected edition.
struct ReferenceReport {
    enum Scope: String, CaseIterable {
        case all = "All"
        case unused = "No Direct Uses"
        case issues = "Missing or Duplicate"
    }

    struct Location: Identifiable {
        struct ID: Hashable {
            let file: String
            let range: NSRange
        }
        let file: String
        let path: String
        let line: Int
        let range: NSRange
        let detail: String
        var proposed = false
        var context: OutlineLocation?
        var inProof = false
        func passage(_ numbers: [String: String]) -> String? {
            guard let context else { return nil }
            return (inProof ? "Proof of " : "") + context.displayName(numbers)
        }
        var id: ID { ID(file: file, range: range) }
    }
    struct Entry {
        var definitions = [Location]()
        var uses = [Location]()
        var statement: OutlineLocation?
        var credit = ""
        var kind = ""
        var search = ""
        var duplicate: Bool { definitions.count > 1 }
        var unresolved: Bool { definitions.isEmpty && !uses.isEmpty }
        func title(_ key: ReferenceKey, _ numbers: [String: String]) -> String {
            guard !duplicate, let definition = definitions.first else { return key.name }
            if key.citation { return definition.detail.isEmpty ? key.name : definition.detail }
            if let statement { return statement.displayName(numbers) }
            if let number = numbers[key.name], !kind.isEmpty, kind != "Label" { return kind + " " + number }
            return key.name
        }
    }
    private(set) var entries = [ReferenceKey: Entry]()
    private(set) var keys = [ReferenceKey]()
    private(set) var duplicates = [ReferenceKey]()
    private(set) var unresolved = [ReferenceKey]()
    // Keep wildcard locations once. A large reference library can contain
    // thousands of entries covered by a single \nocite{*}.
    private(set) var bibliographyUses = [Location]()
    var count: Int { duplicates.count + unresolved.count }
    let id = UUID()

    init(_ index: ReferenceIndex) {
        let paths = Dictionary(uniqueKeysWithValues: index.files.map { ($0.id, $0.path) })
        let outline = PaperOutline.build(index)
        let locations = Dictionary(uniqueKeysWithValues: outline.map { ($0.id, $0) })
        let statements = Dictionary(grouping: outline.compactMap { row -> (ReferenceKey, OutlineLocation)? in
            row.label.map { (ReferenceKey($0, citation: false), row) }
        }, by: { $0.0 })
        func define(_ label: TeXReferences.Label, file: String, citation: Bool, proposed: Bool,
                    credit: BibTeX.Credit? = nil) {
            let key = ReferenceKey(label.key, citation: citation)
            let place = Location(
                file: file, path: paths[file] ?? file, line: label.line, range: label.range,
                detail: label.detail.isEmpty ? label.kind : label.detail, proposed: proposed)
            if entries[key] == nil { keys.append(key) }
            entries[key, default: Entry()].definitions.append(place)
            entries[key]?.kind = label.kind
            if let credit {
                entries[key]?.credit = [credit.authors, credit.year].filter { !$0.isEmpty }.joined(separator: " · ")
            }
            if let matches = statements[key], matches.count == 1, matches[0].1.file == file {
                entries[key]?.statement = matches[0].1
            }
            entries[key]?.search += " " + label.searchKey + " " + label.searchText
        }
        for item in index.targets { define(item.label, file: item.file, citation: false, proposed: item.proposed) }
        for item in index.citations.targets {
            define(item.label, file: item.file, citation: true, proposed: item.proposed, credit: item.citation)
        }
        for file in index.order {
            guard let doc = index.documents[file] else { continue }
            for item in doc.bibItems { define(item, file: file, citation: true, proposed: false) }
            let uses = doc.completeKeys
            guard !uses.isEmpty else { continue }
            let text = doc.text as NSString
            let units = Array(doc.text.utf16)
            var cursor = 0
            var line = 1
            var context = PassageContext(doc, file: file, outline: locations)
            for arg in uses {
                let key = ReferenceKey(arg)
                let offset = arg.token.location
                while cursor < offset {
                    if units[cursor] == 10 || (units[cursor] == 13 && units[cursor + 1] != 10) { line += 1 }
                    cursor += 1
                }
                let row = text.lineRange(for: arg.token)
                var a = max(row.location, offset - 54)
                var b = min(NSMaxRange(row), NSMaxRange(arg.token) + 60)
                if a < units.count && UTF16.isTrailSurrogate(units[a]) { a -= 1 }
                if b < units.count && UTF16.isTrailSurrogate(units[b]) { b += 1 }
                let excerpt = text.substring(with: NSRange(location: a, length: b - a))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let passage = context.advance(to: offset, in: doc)
                let place = Location(
                    file: file, path: paths[file] ?? file, line: line, range: arg.token, detail: excerpt,
                    context: passage.0, inProof: passage.1)
                if arg.command == "nocite", arg.key == "*" {
                    bibliographyUses.append(place)
                    continue
                }
                if entries[key] == nil { keys.append(key) }
                entries[key, default: Entry()].uses.append(place)
            }
        }
        duplicates = keys.filter { entries[$0]?.duplicate == true }
        unresolved = keys.filter { entries[$0]?.unresolved == true }
    }

    func matching(_ term: String, numbers: [String: String], scope: Scope = .all) -> [ReferenceKey] {
        let words = ReferenceIndex.fold(term).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty || scope != .all else { return keys }
        return keys.filter { key in
            guard let row = entries[key] else { return false }
            switch scope {
            case .all: break
            case .issues:
                guard row.duplicate || row.unresolved else { return false }
            case .unused:
                guard row.definitions.count == 1, row.uses.isEmpty,
                    !key.citation || bibliographyUses.isEmpty else { return false }
            }
            return words.allSatisfy { word in
                row.search.contains(word) || (row.unresolved && ReferenceIndex.fold(key.name).contains(word))
                    || (!key.citation && numbers[key.name]?.contains(word) == true)
            }
        }
    }

    /// Only suppress a compiler warning if we can show the same key with a
    /// better location. Leave package-generated keys and unmatched errors alone.
    func coversWarning(_ message: String) -> Bool {
        if message == "There were undefined references." { return !unresolved.isEmpty }
        if message == "There were multiply-defined labels." { return duplicates.contains { !$0.citation } }
        for (prefix, citation) in [("Reference ", false), ("Label ", false), ("Citation ", true)] {
            guard message.hasPrefix(prefix) else { continue }
            let payload = message.dropFirst(prefix.count)
            guard let quote = payload.first, quote == "'" || quote == "\u{0060}" else { return false }
            for (ending, duplicate) in [("' on page ", false), ("' undefined", false), ("' multiply defined", true)] {
                guard let match = payload.dropFirst().range(of: ending, options: .backwards),
                    duplicate || message.contains("undefined")
                else { continue }
                let name = String(payload[payload.index(after: payload.startIndex)..<match.lowerBound])
                guard let entry = entries[ReferenceKey(name, citation: citation)] else { return false }
                return duplicate ? entry.duplicate : entry.unresolved
            }
        }
        return false
    }
}

/// Ask which newly introduced keys are defined only by *other* proposals.
/// Test the actual document after accepting this one edit, so a change that
/// introduces a reference and its definition together needs no warning.
extension ReferenceIndex {
    static func pendingDefinitions(_ input: Input, file: String, edit: SourceEdit) -> [ReferenceKey] {
        guard let source = input.sources[file],
            let plan = SourceEdit.plan([edit], in: source as NSString), !plan.changes.isEmpty
        else { return [] }
        let doc = TeXReferences(plan.result)
        let end = edit.range.location + edit.text.utf16.count
        var seen = Set<ReferenceKey>()
        let keys = doc.completeUses.compactMap { arg -> ReferenceKey? in
            guard arg.start < end, arg.closing >= edit.range.location else { return nil }
            let key = ReferenceKey(arg)
            return seen.insert(key).inserted ? key : nil
        }
        guard !keys.isEmpty else { return [] }
        var approved = input.sources
        approved[file] = plan.result
        let cache = Cache(useInstalled: false)
        let accepted = cache.build(
            Input(master: input.master, files: input.files, sources: approved, proposals: [:]))
        guard accepted.documents[file] != nil else { return [] }
        let missing = accepted.missing(keys)
        guard !missing.isEmpty else { return [] }
        var proposed = input
        proposed.originalOnly = false
        let unavailable = Set(cache.build(proposed).missing(missing))
        return missing.filter { !unavailable.contains($0) }
    }

    private func missing(_ keys: [ReferenceKey]) -> [ReferenceKey] {
        var unknown = Set(keys)
        for target in targets { unknown.remove(ReferenceKey(target.key, citation: false)) }
        if unknown.contains(where: \.citation) {
            for target in citations.targets { unknown.remove(ReferenceKey(target.key, citation: true)) }
            for doc in documents.values {
                for item in doc.bibItems { unknown.remove(ReferenceKey(item.key, citation: true)) }
            }
        }
        return keys.filter(unknown.contains)
    }
}

/// Consume the existing TeX scan in source order. Only associate a proof with
/// a statement when the two blocks are adjacent, and never carry a statement
/// past its closing tag. A use outside a block belongs to the current heading.
struct PassageContext {
    let offsets: [Int: OutlineLocation]
    let headings: [(Int, OutlineLocation)]
    var heading = 0
    var next = 0
    var stack = [(String, OutlineLocation, Bool)]()
    var preceding: (OutlineLocation, Int)?

    init(_ doc: TeXReferences, file: String, outline: [String: OutlineLocation]) {
        var byOffset = [Int: OutlineLocation]()
        var sections = [(Int, OutlineLocation)]()
        for (index, start) in doc.structureOffsets {
            guard let item = outline["\(file):\(index)"] else { continue }
            if item.kind == nil { sections.append((start, item)) }
            else { byOffset[start] = item }
        }
        offsets = byOffset
        headings = sections.sorted { $0.0 < $1.0 }
    }

    mutating func advance(to offset: Int, in document: TeXReferences) -> (OutlineLocation?, Bool) {
        while heading < headings.count, headings[heading].0 <= offset { heading += 1 }
        while next < document.environments.count, document.environments[next].start < offset {
            let tag = document.environments[next]
            next += 1
            if tag.opening {
                defer { preceding = nil }
                guard let owner = offsets[tag.start] else { continue }
                if tag.name == "proof", owner.title.isEmpty,
                    let (prior, end) = preceding, end <= tag.start, tag.start - end < 4096,
                    prior.label != nil, prior.kind != "Proof" {
                    let gap = (document.text as NSString).substring(
                        with: NSRange(location: end, length: tag.start - end))
                    if gap.split(whereSeparator: \.isNewline).allSatisfy({
                        let line = $0.drop(while: \.isWhitespace)
                        return line.isEmpty || line.first == "%"
                    }) {
                        stack.append((tag.name, prior, true))
                        continue
                    }
                }
                stack.append((tag.name, owner, false))
            } else if let i = stack.lastIndex(where: { $0.0 == tag.name }) {
                preceding = i == stack.count - 1 && tag.name != "proof" ? (stack[i].1, tag.start + tag.length) : nil
                stack.removeSubrange(i...)
            } else {
                preceding = nil
            }
        }
        if let (_, owner, proof) = stack.last { return (owner, proof) }
        return (heading > 0 ? headings[heading - 1].1 : nil, false)
    }
}
