import Foundation

/// BibTeX keys and LaTeX labels live in separate namespaces, even when
/// one paper uses the same literal key for both.
struct CitationIndex {
    let documents: [String: BibTeX]
    let targets: [ReferenceTarget]

    // Both sides are folded once. Literal UTF-8 comparison avoids
    // bridging every field of a large library to NSString per word.
    private func contains(_ value: String, _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return false }
        var copy = value
        return copy.withUTF8 { bytes in
            guard bytes.count >= needle.count else { return false }
            #if os(Windows)
            return bytes.contains(needle)
            #else
            return needle.withUnsafeBufferPointer {
                memmem(bytes.baseAddress!, bytes.count, $0.baseAddress!, $0.count) != nil
            }
            #endif
        }
    }

    func matches(_ query: String) -> [ReferenceTarget] {
        let term = ReferenceIndex.fold(query).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if term.isEmpty { return targets }
        let phrase = Array(term.utf8)
        let words = term.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { Array($0.utf8) }
        let split = !words.isEmpty && (words.count > 1 || words[0] != phrase)
        var buckets = Array(repeating: [ReferenceTarget](), count: 6)
        for target in targets {
            let item = target.label
            let rank: Int
            if item.key.utf8.elementsEqual(query.utf8) {
                rank = 0
            } else if item.searchKey.utf8.starts(with: phrase) {
                rank = 1
            } else if item.searchDetail.utf8.starts(with: phrase) {
                rank = 2
            } else if contains(item.searchText, phrase) {
                rank = 3
            } else if contains(item.searchKey, phrase) {
                rank = 4
            } else if split && words.allSatisfy({ contains(item.searchText, $0) || contains(item.searchKey, $0) }) {
                rank = 5
            } else {
                continue
            }
            buckets[rank].append(target)
        }
        return buckets.flatMap { $0 }
    }

    /// The serial reference worker keeps the parsed files and the ordered
    /// result list across source edits. Rebuilding the list of 10,000
    /// targets on every keystroke would cost more than most queries.
    final class Cache {
        private struct Source {
            let id: String
            let path: String
            let text: String
            let approved: Bool
            let projection: ReviewText?

            func matches(_ other: Source) -> Bool {
                id == other.id && path == other.path && approved == other.approved
                    && projection?.presentationID == other.projection?.presentationID
                    && text.sameSource(as: other.text)
            }
        }

        private var previous: [Source] = []
        private var parsed: [String: [BibTeX]] = [:]
        private var index = CitationIndex(documents: [:], targets: [])
        private(set) var scans = 0

        func build(_ input: ReferenceIndex.Input, paths: [String: String], visible: [String], approved: Set<String>)
            -> CitationIndex
        {
            let files = visible.compactMap { id -> Source? in
                guard let path = paths[id], let text = input.sources[id] else { return nil }
                return Source(
                    id: id, path: path, text: text, approved: approved.contains(id),
                    projection: input.originalOnly ? nil : input.proposals[id])
            }
            if files.elementsEqual(previous, by: { $0.matches($1) }) { return index }

            var current = [String: [BibTeX]]()
            func document(_ file: String, _ text: String) -> BibTeX {
                if let hit = current[file]?.first(where: { $0.text.sameSource(as: text) }) { return hit }
                let doc: BibTeX
                if let hit = parsed[file]?.first(where: { $0.text.sameSource(as: text) }) {
                    doc = hit
                } else {
                    doc = BibTeX(text)
                    scans += 1
                }
                current[file, default: []].append(doc)
                return doc
            }

            var documents: [String: BibTeX] = [:]
            var targets = [ReferenceTarget]()
            for file in files {
                let doc = document(file.id, file.projection?.text ?? file.text)
                documents[file.id] = doc
                // Proposed changes to a title do not invalidate an existing
                // key. A new or renamed key needs its own review first.
                var known: [NSRange: Data] = [:]
                if file.approved && file.projection != nil {
                    for entry in document(file.id, file.text).entries {
                        known[entry.label.range] = Data(entry.label.key.utf8)
                    }
                }
                var occurrences: [Data: Int] = [:]
                for entry in doc.entries {
                    let bytes = Data(entry.label.key.utf8)
                    let id = ReferenceTarget.ID(
                        file: file.id, key: bytes, occurrence: occurrences[bytes, default: 0])
                    occurrences[bytes, default: 0] += 1
                    let proposed =
                        !file.approved
                        || (file.projection.map {
                            known[$0.range(entry.label.range, toOriginal: true)] != bytes
                        } ?? false)
                    targets.append(
                        ReferenceTarget(
                            id: id, path: file.path, label: entry.label, proposed: proposed, citation: entry.credit)
                    )
                }
            }
            previous = files
            parsed = current
            index = CitationIndex(documents: documents, targets: targets)
            return index
        }
    }
}
