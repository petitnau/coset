import Foundation

enum Replacements {
    private static func documents(_ rows: [JSON]) -> [ProjectReplacement.Document] {
        rows.compactMap { row in
            let file = ProjectFile(row)
            guard file.isSource, let text = row["text"] as? String else { return nil }
            return .init(id: file.id, path: file.path, text: text, isTeX: file.isTeX)
        }
    }

    /// The input for a commit is the same immutable snapshot that produced
    /// the preview. Newer matches cannot be swept into a replacement.
    static func call(_ v: JSON) throws -> JSON {
        let q = ProjectReplacement.Query(
            find: v.str("find"), replacement: v.str("replacement"),
            label: v.flag("label"), exact: v.flag("exact"), file: v["fileID"] as? String)
        let review = ProjectReplacement(documents: documents(v.array("files")), query: q)
        if let message = review.issue { throw CosetError(message) }
        if let selected = v["chosen"] as? [Int] {
            let plan = try review.plan(Set(selected), current: documents(v.array("current")))
            let groups = plan.map { file, changes -> JSON in ["id": file, "edits": changes.map(\.payload)] }
            return ["groups": groups]
        }
        let rows = review.rows.map { r -> JSON in
            [
                "id": r.id, "file": r.file, "path": r.path, "line": r.line, "start": r.edit.range.location,
                "end": NSMaxRange(r.edit.range), "left": r.left, "right": r.right, "original": r.original,
            ]
        }
        return ["count": review.count, "rows": rows]
    }
}
