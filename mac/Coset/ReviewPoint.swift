import Foundation

extension HistoryDiff {
    /// Locate passages in the two frozen texts. A deleted paragraph belongs to
    /// the earlier version. Today's PDF counters do not describe either snapshot.
    func passages(file: ProjectFile, before: String, after: String) -> [Int: String] {
        guard file.isSource, file.isTeX, !tooLarge, !changes.isEmpty else { return [:] }
        var titles = [Int: String]()
        func collect(_ source: String, _ ranges: [NSRange], deleted: Bool) {
            guard !source.isEmpty, changes.contains(where: { $0.edit.text.isEmpty == deleted }) else { return }
            let input = ReferenceIndex.Input(
                master: file.id, files: [file], sources: [file.id: source], proposals: [:])
            let index = ReferenceIndex.Cache(useInstalled: false).build(input)
            guard let doc = index.documents[file.id] else { return }
            let outline = Dictionary(uniqueKeysWithValues: PaperOutline.build(index).map { ($0.id, $0) })
            var context = PassageContext(doc, file: file.id, outline: outline)
            for (change, range) in zip(changes, ranges) where change.edit.text.isEmpty == deleted {
                let offset = range.location + min(1, range.length)
                let (owner, proof) = context.advance(to: offset, in: doc)
                guard let owner else { continue }
                var name = owner.displayName([:])
                if owner.title.isEmpty, let key = owner.label { name += " · " + key }
                if !name.isEmpty { titles[change.id] = (proof ? "Proof of " : "") + name }
            }
        }
        collect(after, afterHighlights, deleted: false)
        collect(before, beforeHighlights, deleted: true)
        return titles
    }
}

struct ReviewPoint: Codable, Equatable {
    let generation: String
    let heads: [String]
    let sequence: Int
    let through: Int
    let date: Date?
    var title: String {
        let when = date.map { $0.formatted(date: .abbreviated, time: .shortened) + " · " } ?? ""
        return when + "#\(sequence)"
    }

    init(_ value: JSON) throws {
        generation = value.str("generation")
        heads = value["version"] as? [String] ?? []
        sequence = value.int("seq")
        through = value.int("through")
        date = (value["received"] as? Int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        guard !heads.isEmpty, sequence > 0 else { throw CosetError("Wait for a confirmed version.") }
    }

    init(_ version: ProjectVersion, generation: String) {
        self.generation = generation
        heads = version.heads
        sequence = version.id
        through = version.id
        date = version.received
    }
}

struct ReviewFile: Identifiable {
    let before: ProjectFile?
    let after: ProjectFile?
    let content: Bool
    var file: ProjectFile { after ?? before! }
    var id: String { file.id }
    var operation: String {
        if before == nil { return "Added" }
        if after == nil { return "Deleted" }
        if before?.path != after?.path { return content ? "Renamed and edited" : "Renamed" }
        return content ? "Edited" : "Conflict changed"
    }
    init?(_ row: JSON) {
        before = (row["before"] as? JSON).map(ProjectFile.init)
        after = (row["after"] as? JSON).map(ProjectFile.init)
        content = row.flag("content")
        if before == nil && after == nil { return nil }
    }
}
