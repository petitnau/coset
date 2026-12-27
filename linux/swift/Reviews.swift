import Foundation

extension SourceEdit {
    var payload: JSON { ["start": range.location, "end": NSMaxRange(range), "text": text] }
}

func wireRange(_ json: JSON) -> NSRange {
    let a = json.int("start")
    return NSRange(location: a, length: max(0, json.int("end") - a))
}
func wireRange(_ r: NSRange) -> JSON { ["start": r.location, "end": NSMaxRange(r)] }

/// Suggestions are projections over the replica. The UI never serializes
/// a projected document into the working folder or sends it as a new base.
enum Reviews {
    static func projection(_ source: String, rows: [JSON], user: String) -> ReviewText {
        let edits = rows.compactMap { row -> ProposedEdit? in
            guard row["start"] != nil else { return nil }
            return Suggestion(row).edit(at: wireRange(row), viewer: user)
        }
        return ReviewText(source, edits)
    }
    static func list(_ v: JSON) -> JSON {
        let wire = v.array("rows")
        let viewer = v.str("name")
        var positions = [String: Int]()
        var held = Set<String>()
        for item in wire {
            let id = item.str("id")
            if let at = item.obj("shown")["start"] as? Int { positions[id] = at }
            if item.flag("held") { held.insert(id) }
        }
        let items = wire.map(Suggestion.init)
        let scope: ReviewScope = v.str("tab") == "closed" ? .closed : .open
        let choice = DiscussionUI.Filter(rawValue: v.str("choice")) ?? .all
        let filter = ReviewFilter(
            scope: scope, author: v["author"] as? String, file: v["file"] as? String, query: v.str("query")
        ).matching(choice)
        let ids = Set(v["unread"] as? [String] ?? [])
        let rows = ReviewOrder.rows(
            items, filter: filter, viewer: viewer, unread: ids, focused: v["focused"] as? String,
            files: v["files"] as? [String] ?? [], masterID: v.str("master"),
            position: { positions[$0] }, held: { held.contains($0.id) }, paths: v["paths"] as? [String: String] ?? [:])
        if v.int("step") == 0 {
            let receipts = v.obj("seen")
            let paths = v.obj("paths")
            let lines = v.obj("lines")
            let conflicts = Set(wire.compactMap { $0.flag("conflict") ? $0.str("id") : nil })
            let query = DesktopSearch(filter.query)
            let summaries: [JSON] = rows.map { row in
                let unread = ids.contains(row.id)
                let receipt = ReviewReceipt(replies: Set(receipts.obj(row.id)["replies"] as? [String] ?? []))
                let preview = DiscussionUI.Preview(
                    row, viewer: viewer, unread: unread, incoming: unread ? receipt.newReplies(row, viewer: viewer) : [],
                    mentions: filter.kind == .mentions, search: query)
                let label = DiscussionUI.label(row, conflict: conflicts.contains(row.id), held: held.contains(row.id))
                let path = paths[row.anchor.file] as? String ?? DiscussionUI.noSource
                return [
                    "id": row.id, "title": row.note.author + "  ·  " + label,
                    "location": DiscussionUI.location(path, line: row.pending ? lines[row.id] as? Int : nil),
                    "snippet": preview.snippet, "direct": preview.direct, "unread": unread, "replies": row.replies.count,
                ]
            }
            return ["rows": summaries, "empty": DiscussionUI.empty(filter)]
        }
        var result: JSON = [:]
        if
            let index = ReviewOrder.step(
                v.int("step") > 0 ? 1 : -1, rows: rows, scope: filter.scope, origin: v["focused"] as? String,
                activeID: v.str("active"), at: v.int("at"), position: { positions[$0] })
        {
            result["next"] = rows[index].id
        }
        return result
    }

    static func compare(_ v: JSON) -> JSON {
        let source = v.str("source")
        let length = source.utf16.count
        var ranges: [String: NSRange] = [:]
        let candidates = v.array("rows")
            .compactMap { item -> Suggestion? in
                guard item.flag("conflict"), let start = item["start"] as? Int, let end = item["end"] as? Int,
                    start >= 0, end >= start, end <= length
                else { return nil }
                let row = Suggestion(item)
                ranges[row.id] = wireRange(item)
                return row
            }
        guard let chosen = candidates.first(where: { $0.id == v.str("id") }),
            let comparison = ReviewComparison.prepare(
                chosen, source: source, candidates: candidates, range: { ranges[$0.id] })
        else { return [:] }
        let options: [JSON] = comparison.options.map {
            ["id": $0.row.id, "author": $0.row.note.author, "text": $0.text]
        }
        return ["original": comparison.original, "options": options]
    }

    static func call(_ v: JSON) throws -> JSON {
        let source = v.str("source")
        let rows = v.array("rows")
        let shown = v.flag("show")
        let projection = projection(source, rows: rows, user: v.str("name"))
        let view = shown ? projection : ReviewText(source, [])
        switch v.str("op") {
        case "editions":
            let open =
                rows.filter { row -> Bool in
                    let p = row.obj("proposal")
                    return row.str("state") == "open" && !p.str("replacement").sameSource(as: p.str("original"))
                }
                .count
            return ["open": open, "included": projection.spans.count, "text": projection.text]
        case "view":
            let threads = rows.map { row -> JSON in
                var next = row
                let id = row.str("id")
                if row["start"] != nil {
                    let display = view.span(id)?.shown ?? view.range(wireRange(row), toOriginal: false)
                    next["shown"] = wireRange(display)
                    next["highlight"] = view.span(id) != nil
                }
                next["conflict"] = projection.conflicts.contains(id)
                let me = v.str("name")
                let item = Suggestion(row)
                next["mentioned"] = item.note.addresses(me) || item.replies.contains { $0.addresses(me) }
                next["held"] = item.pending && !item.isComment && projection.span(id) == nil
                next["title"] = item.title
                next["time"] = item.lastActivity
                next["decision"] = item.decision
                return next
            }
            return ["threads": threads, "text": view.text]
        case "mark", "resolve":
            let toSource = v.str("op") == "mark"
            var output: JSON = [:]
            for key in ["start", "end"] {
                let position = v.int(key)
                let mapped = view.range(NSRange(location: position, length: 0), toOriginal: toSource).location
                let name = key + "Pin"
                if toSource {
                    output[key] = mapped
                    if let pin = view.pin(position) {
                        output[name] = ["thread": pin.thread, "offset": pin.offset]
                    }
                } else {
                    let p = v.obj(name)
                    output[key] = view.resolve(
                        ReviewPin(thread: p.str("thread"), offset: p.int("offset")), fallback: mapped)
                }
            }
            return output
        case "plan":
            let userEdits = v.array("edits").map { SourceEdit(wireRange($0), $0.str("text")) }
            guard let plan = SourceEdit.plan(userEdits, in: view.text as NSString) else {
                throw CosetError("The selection changed or the document is too large.")
            }
            if v.flag("track") {
                guard shown else { throw CosetError("Show suggestions before suggesting an edit.") }
                let changes = try view.track(plan.changes)
                    .map { patch -> JSON in
                        var change: JSON = [:]
                        if let id = patch.thread, let row = rows.first(where: { $0.str("id") == id }) {
                            change["thread"] = id
                            change["version"] = row.str("version")
                        }
                        if let edit = patch.replacement {
                            change["start"] = edit.range.location
                            change["end"] = NSMaxRange(edit.range)
                            change["original"] = (source as NSString).substring(with: edit.range)
                            change["replacement"] = edit.text
                        } else {
                            change["withdraw"] = true
                        }
                        return change
                    }
                return ["patches": changes]
            }
            return ["edits": try view.approvedEdits(plan.changes).map(\.payload)]
        default: throw CosetError("Unknown discussion action")
        }
    }
}
