import Foundation

struct ReferenceTarget {
    struct ID: Hashable {
        let file: String
        let key: Data
        let occurrence: Int
    }
    let id: ID
    let path: String
    let label: TeXReferences.Label
    let proposed: Bool
    var needsLabel = false
    var citation: BibTeX.Credit?
    var file: String { id.file }
    var key: String { label.key }
    var title: String {
        if citation != nil { return label.detail.isEmpty ? "Untitled " + label.kind.lowercased() : label.detail }
        return label.detail.isEmpty ? label.kind : label.kind + " · " + label.detail
    }
    var location: String { path + " · " + String(label.line) }
}

struct ReferenceIndex {
    struct Input {
        let master: String
        let files: [ProjectFile]
        let sources: [String: String]
        let proposals: [String: ReviewText]
        var originalOnly = false
        var installedPackages: Set<String>?
    }

    let documents: [String: TeXReferences]
    let order: [String]
    let files: [ProjectFile]
    let master: String
    let theorems: [String: TeXReferences.Theorem]
    let inputs: [String: [String]]
    let inputFiles: [String: [String: String]]
    let targets: [ReferenceTarget]
    let unlabelled: [ReferenceTarget]
    let reserved: Set<String>
    let citations: CitationIndex
    let catalog: CommandCatalog

    func keyProblem(_ key: String) -> String? {
        if reserved.contains(key) { return "This key already belongs to a label in the paper." }
        return Self.invalidKey(key)
    }
    static func invalidKey(_ key: String) -> String? {
        if key.isEmpty { return "Enter a label key." }
        if key.utf8.count > 128 { return "Use a shorter key (up to 128 characters)." }
        let allowed = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_:./")
        guard key.unicodeScalars.allSatisfy(allowed.contains),
            let first = key.first, first.isLetter || first.isNumber
        else {
            return "Start with a letter or digit. Use A–Z, 0–9 and - _ : . /."
        }
        return nil
    }

    static let prefixes = [
        "chapter": "ch", "section": "sec", "subsection": "sec", "subsubsection": "sec", "part": "part",
        "theorem": "thm", "lemma": "lem", "corollary": "cor", "proposition": "prop",
        "definition": "def", "example": "ex", "remark": "rem", "claim": "claim", "conjecture": "conj",
        "equation": "eq", "figure": "fig", "table": "tab", "assumption": "ass", "observation": "obs",
        "fact": "fact", "notation": "not", "problem": "prob", "exercise": "ex", "axiom": "ax",
    ]
    private static let fillers: Set<String> = [
        "the", "of", "a", "an", "to", "from", "at", "and", "be", "for", "let", "there", "is", "by",
        "on", "in", "with", "if", "then", "given", "this", "that", "it", "such", "suppose", "we",
        "are", "every", "any", "which", "all", "emph", "text", "textbf", "textit", "mathbb",
    ]

    static func suggestion(_ kind: String, _ detail: String, used: Set<String>) -> String {
        let words = fold(detail).split { !$0.isASCII || (!$0.isNumber && !$0.isLetter) }
            .filter { $0.count > 1 && !fillers.contains(String($0)) }
        let slug = words.prefix(3).joined(separator: "-")
        let prefix = prefixes[kind.lowercased()] ?? "thm"
        let base = prefix + ":" + (slug.isEmpty ? "result" : String(slug.prefix(48)))
        var key = base
        var n = 2
        while used.contains(key) {
            key = base + "-\(n)"
            n += 1
        }
        return key
    }

    func definitions(_ key: String, command: String = "ref") -> [ReferenceTarget] {
        let bytes = Data(key.utf8)
        let choices = TeXReferences.citations.contains(command) ? citations.targets : targets
        return choices.filter { $0.id.key == bytes }
    }

    func matches(_ query: String, command: String) -> [ReferenceTarget] {
        if TeXReferences.citations.contains(command) { return citations.matches(query) }
        let words = Self.fold(query).split(whereSeparator: \.isWhitespace).map(String.init)
        let term = words.joined(separator: " ")
        let component = ":" + term
        // Preserve source order within a rank. Give intact phrases in a
        // title or caption priority over words scattered in the proof.
        var buckets = Array(repeating: [ReferenceTarget](), count: 32)
        for group in [targets, unlabelled] {
            for target in group {
                let item = target.label
                let rank: Int
                if term.isEmpty {
                    rank = 1
                } else if !target.needsLabel && item.key.utf8.elementsEqual(query.utf8) {
                    rank = 0
                } else if !target.needsLabel && item.searchKey.hasPrefix(term) {
                    rank = 1
                } else if !target.needsLabel && item.searchKey.range(of: component, options: .literal) != nil {
                    rank = 2
                } else if !target.needsLabel && item.searchKey.range(of: term, options: .literal) != nil {
                    rank = 3
                } else if item.searchDetail.hasPrefix(term) {
                    rank = 4
                } else if item.searchDetail.range(of: term, options: .literal) != nil {
                    rank = 5
                } else if item.searchText.range(of: term, options: .literal) != nil {
                    rank = 6
                } else if words.allSatisfy({
                    item.searchText.range(of: $0, options: .literal) != nil
                        || item.searchKey.range(of: $0, options: .literal) != nil
                }) {
                    rank = 7
                } else {
                    continue
                }
                let penalty = command == "eqref" && item.kind != "Equation" && rank != 0 ? 16 : 0
                buckets[2 * rank + penalty + (target.needsLabel ? 1 : 0)].append(target)
            }
        }
        return buckets.flatMap { $0 }
    }

    static func fold(_ value: String) -> String {
        if value.utf8.allSatisfy({ $0 < 128 }) { return value.lowercased() }
        let folded = value.folding(
            options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        if folded.utf8.allSatisfy({ $0 < 128 }) { return folded }
        return folded.replacingOccurrences(of: "ø", with: "o").replacingOccurrences(of: "ł", with: "l")
            .replacingOccurrences(of: "æ", with: "ae").replacingOccurrences(of: "œ", with: "oe")
    }

    /// Accessed only by the project's serial index queue. File revision
    /// strings can lag typing and do not account for proposed text.
    final class Cache {
        private var previous = [String: [TeXReferences]]()
        private let bibliography = CitationIndex.Cache()
        let commands: CommandCatalog.Cache
        init(useInstalled: Bool = true) { commands = CommandCatalog.Cache(useInstalled: useInstalled) }
        var bibliographyScans: Int { bibliography.scans }
        private(set) var scans = 0

        func build(_ input: Input, focus: (file: String, caret: Int)? = nil) -> ReferenceIndex {
            var paths: [String: String] = [:]
            var ids: [String: String] = [:]
            var bibIDs: [String: String] = [:]
            for file in input.files where file.isSource {
                if file.isTeX {
                    paths[file.id] = file.path
                    ids[file.path] = file.id
                } else if file.ext == "bib" {
                    paths[file.id] = file.path
                    bibIDs[file.path] = file.id
                }
            }
            let base = ((paths[input.master] ?? "") as NSString).deletingLastPathComponent
            func linked(_ raw: String, from file: String, bib: Bool = false) -> String? {
                let files = bib ? bibIDs : ids
                let suffix = bib ? ".bib" : ".tex"
                guard !raw.isEmpty && !raw.hasPrefix("/") && !raw.hasPrefix("~") else { return nil }
                let folder = ((paths[file] ?? "") as NSString).deletingLastPathComponent
                // The compiler runs at the project root. Retain the two
                // existing relative-path fallbacks for imported chapters.
                for root in ["", base, folder] {
                    var path = root.split(separator: "/")
                    var outside = false
                    for part in raw.split(separator: "/") where part != "." {
                        if part == ".." {
                            if path.popLast() == nil {
                                outside = true
                                break
                            }
                        } else {
                            path.append(part)
                        }
                    }
                    guard !outside else { continue }
                    let name = path.joined(separator: "/")
                    if let id = files[name] ?? files[name + suffix] { return id }
                }
                return nil
            }

            var current = [String: [TeXReferences]]()
            func document(_ file: String, _ text: String) -> TeXReferences {
                if let hit = current[file]?.first(where: { $0.text.sameSource(as: text) }) { return hit }
                let doc: TeXReferences
                if let hit = previous[file]?.first(where: { $0.text.sameSource(as: text) }) {
                    doc = hit
                } else if let focus, focus.file == file, let prior = previous[file]?.first,
                    let updated = prior.updatingKey(in: text, caret: focus.caret)
                {
                    doc = updated
                } else {
                    doc = TeXReferences(text)
                    scans += 1
                }
                current[file, default: []].append(doc)
                return doc
            }

            func walk(proposed: Bool) -> (docs: [String: TeXReferences], order: [String], bib: [String]) {
                var bib = [String]()
                var seen = Set<String>()
                var docs = [String: TeXReferences]()
                var order = [String]()
                var stack = [input.master]
                while let file = stack.popLast() {
                    guard docs[file] == nil, let path = paths[file], ids[path] == file,
                        let approved = input.sources[file]
                    else {
                        continue
                    }
                    let source = proposed ? input.proposals[file]?.text ?? approved : approved
                    let doc = document(file, source)
                    docs[file] = doc
                    order.append(file)
                    for path in doc.bibliographies {
                        if let id = linked(path, from: file, bib: true), seen.insert(id).inserted { bib.append(id) }
                    }
                    for path in doc.includes.reversed() {
                        if let next = linked(path, from: file), docs[next] == nil { stack.append(next) }
                    }
                }
                return (docs, order, bib)
            }

            let reviewed = walk(proposed: true)
            let original = input.proposals.isEmpty ? reviewed : walk(proposed: false)
            let visible = input.originalOnly ? original : reviewed
            previous = current
            var targets = [ReferenceTarget]()
            var unlabelled = [ReferenceTarget]()
            var reserved = Set<String>()
            var declarations = [String: TeXReferences.Theorem]()
            var inputs = [String: [String]]()
            var inputFiles = [String: [String: String]]()
            for doc in original.docs.values { reserved.formUnion(doc.labels.map(\.key)) }
            if !input.proposals.isEmpty {
                for doc in reviewed.docs.values { reserved.formUnion(doc.labels.map(\.key)) }
            }
            for file in visible.order {
                guard let doc = visible.docs[file] else { continue }
                declarations.merge(doc.theorems) { prior, next in
                    prior == next ? prior : TeXReferences.Theorem(title: "", numbered: false)
                }
                inputs[file] = doc.includes.compactMap { path in
                    guard let next = linked(path, from: file) else { return nil }
                    inputFiles[file, default: [:]][path] = next
                    return next
                }
            }
            for file in visible.order {
                guard let doc = visible.docs[file], let path = paths[file] else { continue }
                let view = input.originalOnly ? nil : input.proposals[file]
                let approved = original.docs[file]
                // Match by position as well as by key. A second, proposed
                // occurrence of an approved key is still a proposed label.
                var known: [NSRange: Data] = [:]
                if view != nil {
                    for label in approved?.labels ?? [] { known[label.range] = Data(label.key.utf8) }
                }
                var occurrences: [Data: Int] = [:]
                for label in doc.labels {
                    let bytes = Data(label.key.utf8)
                    let id = ReferenceTarget.ID(file: file, key: bytes, occurrence: occurrences[bytes, default: 0])
                    occurrences[bytes, default: 0] += 1
                    let proposed: Bool
                    if let view {
                        proposed = known[view.range(label.range, toOriginal: true)] != bytes
                    } else {
                        // This entire chapter may have been linked only by
                        // a proposed \input in another file.
                        proposed = approved == nil
                    }
                    targets.append(ReferenceTarget(id: id, path: path, label: label, proposed: proposed))
                }
                let available = view == nil ? Set<NSRange>() : Set(approved?.sites.map(\.header) ?? [])
                // Original view hides suggestions. Do not offer a second
                // label for a statement that a pending edit already named.
                var alsoUnlabelled: Set<NSRange>?
                if input.originalOnly, let projection = input.proposals[file], let other = reviewed.docs[file] {
                    alsoUnlabelled = Set(other.sites.map { projection.range($0.header, toOriginal: true) })
                }
                for site in doc.sites.sorted(by: { $0.header.location < $1.header.location }) {
                    if let alsoUnlabelled, !alsoUnlabelled.contains(site.header) { continue }
                    var kind = site.kind
                    if let env = site.environment {
                        if let declared = declarations[env] {
                            guard let title = declared.labelKind else { continue }
                            kind = title
                        } else {
                            // Exclude arbitrary wrappers and multi-row maths,
                            // where we cannot infer a unique numbered object.
                            if kind == "Equation" && env != "equation" { continue }
                            guard ReferenceIndex.prefixes[kind.lowercased()] != nil else { continue }
                        }
                    }
                    let detail = site.title.isEmpty ? String(site.body.prefix(150)) : site.title
                    let key = ReferenceIndex.suggestion(kind, detail, used: reserved)
                    let label = TeXReferences.Label(
                        key: key, kind: kind, detail: detail, body: site.body,
                        line: site.line, range: site.header)
                    let proposed =
                        view.map { !available.contains($0.range(site.header, toOriginal: true)) }
                        ?? (approved == nil)
                    // A plain label cannot start with a NUL. Keep the two
                    // identity spaces separate, even before naming a site.
                    let id = ReferenceTarget.ID(
                        file: file, key: Data(("\0" + kind + "\0" + detail).utf8),
                        occurrence: site.header.location)
                    unlabelled.append(
                        ReferenceTarget(id: id, path: path, label: label, proposed: proposed, needsLabel: true))
                }
            }
            return ReferenceIndex(
                documents: visible.docs, order: visible.order, files: input.files, master: input.master,
                theorems: declarations,
                inputs: inputs, inputFiles: inputFiles, targets: targets, unlabelled: unlabelled, reserved: reserved,
                citations: bibliography.build(
                    input, paths: paths, visible: visible.bib, approved: Set(original.bib)),
                catalog: commands.build(
                    input, base: base, paths: paths, visible: visible.order, docs: visible.docs,
                    approved: original.order, originals: original.docs))
        }
    }
}

extension ReferenceArgument {
    /// Plan both halves in the same edition. TextKit and Qt commit them as
    /// one replica transaction without switching to the definition file.
    func insertingLabel(_ key: String, for target: ReferenceTarget, from fileID: String) throws
        -> ([(file: String, changes: [SourceEdit])], Int, SourceEdit)
    {
        let (use, after) = completion(key)
        let label = SourceEdit(at: NSMaxRange(target.label.range), "\\label{\(key)}")
        let sameFile = target.file == fileID
        let caret = after + (sameFile && label.range.location <= use.range.location ? label.text.utf16.count : 0)
        var groups = [(file: String, changes: [SourceEdit])]()
        if sameFile {
            guard NSMaxRange(use.range) <= target.label.range.location || use.range.location >= label.range.location
            else { throw CosetError("Choose a reference outside the heading being labelled.") }
            groups.append((fileID, [use, label].sorted { $0.range.location < $1.range.location }))
        } else {
            groups.append((fileID, [use]))
            groups.append((target.file, [label]))
        }
        return (groups, caret, use)
    }
}
