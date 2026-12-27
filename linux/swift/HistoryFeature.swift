import Foundation

/// All comparisons, including a merge preview and an outside save, use
/// identical character boundaries, context and restoration plans.
enum HistoryFeature {
    static func compare(_ request: JSON) -> JSON {
        let before = request.str("before")
        let after = request.str("after")
        let diff = HistoryDiff(current: before, selected: after)
        let passages = diff.passages(file: ProjectFile(request.obj("file")), before: before, after: after)
        let outside = request.flag("outside")
        let rows = zip(diff.changes, diff.afterHighlights)
            .map { h, range -> JSON in
                var value: JSON = [
                    "id": h.id, "line": h.line, "action": h.action, "summary": h.summary, "edit": h.edit.payload,
                    "removed": h.removed, "inserted": h.inserted, "before": h.before, "after": h.after,
                    "destination": wireRange(range),
                ]
                if outside && !h.removed.isEmpty && !h.inserted.isEmpty {
                    value["mark"] = [
                        "start": h.unchangedPrefix, "removed": h.edit.range.length, "inserted": h.edit.text.utf16.count,
                    ]
                }
                if let context = passages[h.id] { value["passage"] = context }
                return value
            }
        var result: JSON = [
            "changes": rows, "tooLarge": diff.tooLarge, "additions": diff.additions, "deletions": diff.deletions,
        ]
        if outside {
            let save = OutsideReviewUI.savePacket(diff, live: before, outside: after)
            result["save"] = save
            result["tooLarge"] = diff.tooLarge || (!rows.isEmpty && save.isEmpty)
        }
        return result
    }

    private static func revision(_ r: FileRevision, precise: Bool, shared: Bool) -> JSON {
        let name =
            !shared && r.author.username.isEmpty && r.author.uploader.isEmpty ? ChangeAuthor.origin : r.author.label
        var item: JSON = [
            "seq": r.seq, "first": r.first, "count": r.count, "path": r.path, "key": r.id,
            "title": r.eventName ?? name,
            "detail": r.detail(precise: precise) + (precise && r.recorded != nil ? " · #\(r.seq)" : ""),
            "author": name, "help": r.author.help, "label": r.label, "day": HistoryTime.day(r.recorded),
            "members": r.members.map { revision($0, precise: true, shared: shared) },
        ]
        if r.held {
            item["id"] = r.fileID
            item["token"] = r.token
            item["original"] = r.originalPath
            item["asset"] = r.asset
            item["deleted"] = r.deleted
            item["renamed"] = r.renamed
            item["external"] = r.external
            item["title"] = r.path
            item["detail"] = r.externalAction
        }
        return item
    }

    private static func version(_ row: JSON, precise: Bool, shared: Bool) -> JSON {
        let v = ProjectVersion(row)
        let time = HistoryTime.span(v.started, v.received, precise: precise) ?? "#\(v.id)"
        var fields = [time]
        if precise && v.received != nil { fields.append("#\(v.id)") }
        if shared && v.kind != "start" { fields.append(v.author.label) }
        if !v.detail.isEmpty { fields.append(v.detail) }
        return [
            "seq": v.id, "count": v.count, "first": v.first, "day": HistoryTime.day(v.received),
            "version": v.heads, "prior": v.prior, "fileCount": v.fileCount, "kind": v.kind, "title": v.title, "label": v.label,
            "help": v.author.help, "detail": fields.joined(separator: " · "), "before": v.beforeLabel,
            "short": v.shortLabel, "key": String(v.id),
        ]
    }

    private static func authors(_ v: JSON) throws -> JSON {
        let result = v.obj("data")
        let projection = Reviews.projection(
            v.str("source"), rows: v.flag("show") ? v.array("threads") : [], user: "")
        var starts = [0]
        for (i, c) in projection.text.utf16.enumerated() where c == 10 { starts.append(i + 1) }
        guard let rows = result["lines"] as? [[Int]], let shown = projection.approvedLines(rows, starts: starts)
        else {
            throw CosetError("The authors don’t match the current text.")
        }
        let authors = result.array("revisions")
            .map { entry -> JSON in
                let contribution = LineContribution(entry)
                return [
                    "seq": contribution.revision, "name": contribution.author.title, "title": contribution.title,
                    "help": contribution.author.help,
                ]
            }
        return ["lines": shown, "authors": authors, "source": projection.text]
    }

    static func call(_ v: JSON) throws -> JSON {
        let precise = v.flag("expanded")
        let shared = v.flag("shared")
        switch v.str("op") {
        case "exports":
            return ["actions": HistoryUI.Export.allCases.map { ["id": $0.rawValue, "title": $0.title] }]
        case "query":
            return HistoryUI.query(v.str("operation"), generation: v.str("generation"), heads: v["heads"] as? [String] ?? [])
        case "actions":
            let state = HistoryUI.Actions(
                ready: v.flag("ready"), writable: v.flag("writer"), current: v.flag("current"),
                stale: v.flag("stale"), conflicted: v.flag("conflicted"), selected: v.flag("selected"),
                different: v.flag("different"), sourcePair: v.flag("sourcePair"))
            let revert = HistoryUI.canRevertMerge(
                merge: v.flag("merge"), singleHead: v.flag("singleHead"), hasPrior: v.flag("hasPrior"),
                latest: v.flag("latest"), comparingPrevious: v.flag("previous"), changedFiles: v.flag("changedFiles"))
            return ["restoreFile": state.restoreFile, "restoreSelection": state.restoreSelection, "revert": revert]
        case "target":
            let target = HistoryUI.Target(
                file: v.str("id"), sequence: v.int("seq"), stamp: v["stamp"] as? String, review: v["review"] as? String)
            if let heads = v["version"] as? [String], !heads.isEmpty { return target.fileVersion(heads) }
            if let edits = v["edits"] as? [JSON], !edits.isEmpty { return target.selection(edits) }
            if v.flag("dismiss"), let cmd = target.dismiss { return cmd }
            throw CosetError("Compare the file again before restoring.")
        case "total":
            let diff = HistoryDiff(current: v.str("before"), selected: v.str("after"))
            return diff.tooLarge ? [:] : ["added": diff.additions, "removed": diff.deletions]
        case "outside":
            let row = FileRevision(v.obj("row"))
            let file = (v["file"] as? JSON).map(ProjectFile.init)
            let policy = OutsideReviewUI(
                choice: ExternalFileChoice(row: row, live: file),
                current: v.flag("current"), reviewer: v.flag("reviewer"), changedLive: v.flag("moved"),
                partial: v.flag("partial"), tooLarge: v.flag("tooLarge"),
                hasSelection: v.flag("selected"), wantsRename: v.flag("rename"), choosing: v.flag("choosing"))
            var result: JSON = [
                "keep": policy.allows(.keep), "suggest": policy.allows(.suggest),
                "apply": policy.allows(.apply), "file": policy.allows(.file), "rename": policy.canRename,
                "showFile": policy.offerWholeFile, "applyTitle": policy.applyTitle,
                "suggestTitle": policy.suggestTitle, "showSuggestion": policy.showSuggestion,
                "keepTitle": policy.keepTitle, "confirmKeep": policy.confirmKeep,
                "chooseTitle": policy.chooseTitle, "applyHelp": policy.applyHelp, "suggestHelp": policy.suggestHelp,
                "notice": OutsideReviewUI.changeNotice(
                    onDisk: v.flag("resaved"), live: policy.changedLive, partial: policy.partial),
            ]
            if let decision = OutsideReviewUI.Decision(rawValue: v.str("decision")),
                let heads = v["version"] as? [String],
                let command = policy.command(
                    decision, version: heads, selection: v.array("edits"), save: v.array("save"))
            {
                result["command"] = command
            }
            return result
        case "outsidePrompt":
            let prompt = OutsideReviewPrompt(
                v.array("rows").map(FileRevision.init), shown: Set(v["shown"] as? [String] ?? []), active: v.str("active"))
            return [
                "message": prompt.message, "help": OutsideReviewPrompt.reviewHelp,
                "later": OutsideReviewPrompt.later, "laterHelp": OutsideReviewPrompt.laterHelp,
                "delay": OutsideReviewPrompt.delayMS, "first": prompt.first?.fileID ?? "",
                "unseen": prompt.unseen.sorted(), "tokens": prompt.tokens.sorted(),
                "rows": prompt.rows.map { revision($0, precise: false, shared: false) },
            ]
        case "externalChoice":
            let row = FileRevision(v.obj("row"))
            let file = (v["file"] as? JSON).map(ProjectFile.init)
            let choice = ExternalFileChoice(row: row, live: file)
            return [
                "title": OutsideReviewPrompt.title(for: row),
                "alreadyDeleted": choice.alreadyDeleted, "keep": choice.keep, "adopt": choice.adopt,
                "keepMessage": choice.keepMessage, "adoptMessage": choice.adoptMessage,
                "name": choice.name, "notice": choice.explanation ?? "",
            ]
        case "revisions":
            return ["rows": v.array("rows").map { revision(FileRevision($0), precise: precise, shared: shared) }]
        case "versions":
            return ["rows": v.array("rows").map { version($0, precise: precise, shared: shared) }]
        case "authors":
            return try authors(v)
        case "proposal":
            let edits = v.array("edits").map { SourceEdit(wireRange($0), $0.str("text")) }
            guard let proposal = HistoryProposal.prepare(edits, current: v.str("before")) else {
                throw CosetError("The selection cannot be applied to this version.")
            }
            return [
                "packet": proposal.packet, "result": proposal.result,
                "highlights": proposal.highlights.map(wireRange),
            ]
        case "copy", "recovered":
            guard DesktopStorage.absolute(v.str("home")) else {
                throw CosetError("Reopen the project to locate Recovered Files.")
            }
            let state = URL(fileURLWithPath: v.str("home"), isDirectory: true)
            if v.str("op") == "recovered" { return ["path": try PrivateCopy.recoveryFolder(state).path] }
            return ["path": try PrivateCopy.writeCopy(v.str("text"), path: v.str("path"), home: state).path]
        case "point":
            let point = try ReviewPoint(v.obj("data"))
            let rows = v.obj("data").array("files")
                .compactMap { row -> JSON? in
                    guard let file = ReviewFile(row) else { return nil }
                    var item = row
                    item["title"] = file.file.path
                    item["detail"] = file.operation
                    item["key"] = file.id
                    return item
                }
            return ["rows": rows, "label": point.title]
        case "files":
            // File identity follows a rename. A path is never a fallback for an unknown id.
            let before = Dictionary(
                v.array("before").map { ($0.str("id"), $0) }, uniquingKeysWith: { first, _ in first })
            let after = Dictionary(
                v.array("after").map { ($0.str("id"), $0) }, uniquingKeysWith: { first, _ in first })
            let files = Set(before.keys).union(after.keys)
                .map { id -> JSON in
                    let file = VersionFile(
                        id: id, selected: after[id].map(ProjectFile.init),
                        reference: before[id].map(ProjectFile.init))
                    return [
                        "key": id, "title": file.file.path, "detail": file.description, "changed": file.changed,
                        "before": before[id] ?? [:], "after": after[id] ?? [:],
                    ]
                }
            return [
                "rows": files.sorted { a, b in
                    if a.flag("changed") != b.flag("changed") { return a.flag("changed") }
                    return a.str("title").localizedStandardCompare(b.str("title")) == .orderedAscending
                }
            ]
        default:
            throw CosetError("Unknown version action.")
        }
    }
}
