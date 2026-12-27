import Foundation

/// A window owns a cache. New indexes are built serially on a worker.
/// Cursor movement and completion only read the last immutable snapshot.
private final class Paper {
    private static let lock = NSLock()
    private static var all = [String: Paper]()
    static func instance(_ id: String) -> Paper {
        lock.withLock {
            if let paper = all[id] { return paper }
            let paper = Paper()
            all[id] = paper
            return paper
        }
    }
    static func release(_ id: String) { _ = lock.withLock { all.removeValue(forKey: id) } }

    let cache = ReferenceIndex.Cache()
    let worker = NSLock()
    let state = NSLock()
    var current: ReferenceIndex?
    var report: ReferenceReport?
    var numbers = [String: String]()
    var pairs: (String, TeXPairs)?
    var last: (String, TeXReferences)?
    var link: EnvironmentLink?
    var file = ""
    var buffer = ""
    var fields: CompletionFields?

    func tokens(_ text: String) -> TeXPairs {
        if let pairs, pairs.0.sameSource(as: text) { return pairs.1 }
        let next = TeXPairs(text)
        pairs = (text, next)
        return next
    }
    func arguments(_ text: String, _ caret: Int) -> TeXReferences {
        if let last, last.0.sameSource(as: text) { return last.1 }
        let doc = last?.1.updatingKey(in: text, caret: caret) ?? TeXReferences(text)
        last = (text, doc)
        return doc
    }

    static func input(_ v: JSON) -> ReferenceIndex.Input {
        var proposals = [String: ReviewText]()
        var sources = [String: String]()
        let files = v.array("files")
            .map { row -> ProjectFile in
                let f = ProjectFile(row)
                if f.isSource {
                    let source = row.str("source")
                    sources[f.id] = source
                    if !row.array("rows").isEmpty {
                        proposals[f.id] = Reviews.projection(source, rows: row.array("rows"), user: v.str("name"))
                    }
                }
                return f
            }
        let packages = v["packages"] as? [String]
        return .init(
            master: v.str("master"), files: files, sources: sources, proposals: proposals,
            originalOnly: !v.flag("show"), installedPackages: packages.map(Set.init))
    }

    func index(_ v: JSON) -> JSON {
        worker.lock()
        defer { worker.unlock() }
        let index = cache.build(Self.input(v))
        let report = ReferenceReport(index)
        let numbers = v["numbers"] as? [String: String] ?? [:]
        let outline = SidebarUI.headings(PaperOutline.build(index))
            .map { row -> JSON in
                let point = row.entry
                return [
                    "id": point.file, "line": point.line, "title": point.displayName(numbers), "level": point.level,
                    "key": point.id, "parent": row.parentID ?? "",
                ]
            }
        state.withLock {
            self.current = index
            self.report = report
            self.numbers = numbers
        }
        return ["outline": outline, "issues": report.count, "labels": numbers]
    }
    func references(_ v: JSON) -> JSON {
        guard
            let (idx, report, numbers) = state.withLock({
                () -> (ReferenceIndex, ReferenceReport, [String: String])? in
                guard let current, let report else { return nil }
                return (current, report, self.numbers)
            })
        else { return [:] }
        // A highlighted result can be inspected before committing the key. Resolve its
        // identity against the new index, since typing can move its source offset.
        if v.str("op") == "definition", let choice = v["choice"] as? JSON,
            let arg = idx.documents[v.str("id")]?.completion(at: v.int("caret")), !arg.isParameter,
            idx.definitions(arg.key, command: arg.command).isEmpty,
            let target = idx.matches(arg.query(at: v.int("caret")), command: arg.command)
                .first(where: {
                    $0.file == choice.str("file") && $0.key.sameSource(as: choice.str("key"))
                        && $0.id.occurrence == choice.int("occurrence") && $0.needsLabel == choice.flag("add")
                })
        {
            let at = target.label.range
            return ["places": [["id": target.file, "start": at.location, "end": NSMaxRange(at)] as JSON]]
        }
        if v.str("op") == "definition", let key = idx.symbol(in: v.str("id"), at: v.int("caret")),
            let item = report.entries[key]
        {
            let onDefinition = item.definitions.contains {
                $0.file == v.str("id") && $0.range.location <= v.int("caret")
                    && v.int("caret") <= NSMaxRange($0.range)
            }
            return [
                "key": key.name, "citation": key.citation,
                "definitions": item.definitions.map { location($0, numbers) },
                "places": (onDefinition ? item.uses : item.definitions).map { location($0, numbers) },
            ]
        }
        if v.str("op") == "definition" { return [:] }
        let scope = v.int("scope")
        let keys = report.matching(
            v.str("query"), numbers: numbers, scope: scope == 1 ? .issues : scope == 2 ? .unused : .all)
        let rows = keys.compactMap { key -> JSON? in
            guard let item = report.entries[key] else { return nil }
            return [
                "key": key.name, "title": item.title(key, numbers), "kind": key.kind, "credit": item.credit,
                "problem": item.unresolved ? "Missing" : item.duplicate ? "Duplicate" : "",
                "definitions": item.definitions.map { location($0, numbers) },
                "uses": item.uses.map { location($0, numbers) },
            ]
        }
        let diagnostics = v.array("warnings").filter { !report.coversWarning($0.str("message")) }
        return ["rows": rows, "warnings": diagnostics]
    }
    private func location(_ pt: ReferenceReport.Location, _ numbers: [String: String]) -> JSON {
        [
            "id": pt.file, "path": pt.path, "line": pt.line, "start": pt.range.location,
            "end": NSMaxRange(pt.range),
            "detail": pt.passage(numbers) ?? pt.detail,
        ]
    }
    func choices(_ v: JSON, text: String, at caret: Int, indent: String) -> JSON {
        guard let index = state.withLock({ current }) else { return [:] }
        let automatic = !v.flag("manual")
        let raw = text as NSString
        let commands = !automatic || !v.flag("commandsOff")
        if ReferenceArgument.possible(raw, at: caret, parameters: commands),
            let arg = arguments(text, caret).completion(at: caret)
        {
            func result(_ key: String, _ title: String, _ detail: String) -> JSON {
                let (edit, after) = arg.completion(key)
                return ["key": key, "title": title, "detail": detail, "edit": edit.payload, "caret": after]
            }
            if arg.isParameter {
                guard commands else { return [:] }
                let choices = ParameterChoice.matches(arg, at: caret, file: v.str("id"), in: index)
                    .prefix(80).map { result($0.value, $0.detail, $0.badge) }
                return ["items": choices]
            }
            let choices = index.matches(arg.query(at: caret), command: arg.command).prefix(80)
                .map { item -> JSON in
                    let credit = [item.citation?.authors, item.citation?.year].compactMap { $0 }
                        .filter { !$0.isEmpty }.joined(separator: ", ")
                    var row = result(item.key, item.title, credit.isEmpty ? item.location : credit)
                    row["proposed"] = item.proposed
                    row["choice"] =
                        [
                            "file": item.file, "occurrence": item.id.occurrence, "key": item.key,
                            "add": item.needsLabel,
                        ] as JSON
                    if item.needsLabel {
                        row["target"] = item.file
                        row["at"] = item.label.range.location
                    }
                    return row
                }
            return ["items": choices]
        }
        guard commands, CommandSlot.parse(raw, at: caret, automatic: automatic) != nil,
            let slot = CommandSlot.find(arguments(text, caret), at: caret, automatic: automatic)
        else { return [:] }
        return [
            "items": slot.choices(index.catalog).prefix(80)
                .map { item -> JSON in
                    let next = slot.expansion(item, indent: indent)
                    return [
                        "key": item.key, "title": item.title, "detail": item.location, "edit": next.edit.payload,
                        "caret": next.caret, "fields": next.fields, "handoff": next.handoff, "origin": item.origin,
                        "arguments": item.arguments ?? 0, "proposed": item.proposed,
                    ]
                }
        ]
    }

    func addLabel(_ v: JSON, caret: Int) throws -> JSON {
        let id = v.str("id")
        let index = ReferenceIndex.Cache(useInstalled: false).build(Self.input(v))
        let key = v.str("key")
        if let problem = index.keyProblem(key) { throw CosetError(problem) }
        guard let arg = index.documents[id]?.argument(at: caret),
            let target = index.unlabelled.first(where: {
                $0.file == v.str("target") && $0.label.range.location == v.int("at") && $0.key == v.str("suggested")
            }),
            !target.proposed || v.flag("tracking")
        else {
            throw CosetError("The paper changed. Choose the reference again.")
        }
        let (groups, after, _) = try arg.insertingLabel(key, for: target, from: id)
        return [
            "files": groups.map { ["id": $0.file, "edits": $0.changes.map(\.payload)] as JSON }, "caret": after,
        ]
    }
}

enum Writing {
    static func input(_ v: JSON) -> ReferenceIndex.Input { Paper.input(v) }
    static func call(_ v: JSON) throws -> JSON {
        let session = v.str("session")
        let op = v.str("op")
        if op == "release" {
            Paper.release(session)
            return [:]
        }
        let p = Paper.instance(session)
        if op == "index" { return p.index(v) }
        if op == "report" || op == "definition" { return p.references(v) }
        if op == "pending" {
            let keys = ReferenceIndex.pendingDefinitions(
                Paper.input(v), file: v.str("id"),
                edit: SourceEdit(wireRange(v), v.str("text")))
            return ["keys": keys.map(\.name)]
        }
        if let source = v["text"] as? String { p.buffer = source }
        let text = p.buffer
        let caret = v.int("caret")
        let indent = v["indent"] as? String ?? "    "
        if op == "addLabel" { return try p.addLabel(v, caret: caret) }
        if op == "reset" || p.file != v.str("id") {
            p.file = v.str("id")
            p.fields = nil
            p.link = nil
            p.last = nil
            p.pairs = nil
            if op == "reset" { return [:] }
        }
        switch op {
        case "fields":
            p.fields = (v["positions"] as? [Int]).map(CompletionFields.init)
            return [:]
        case "step":
            guard var fields = p.fields, fields.contains(wireRange(v)),
                let step = fields.step(back: v.flag("back"))
            else {
                p.fields = nil
                return [:]
            }
            p.fields = step.finished ? nil : fields
            return ["caret": step.position]
        case "change":
            let data = v.obj("edit")
            let edit = SourceEdit(wireRange(data), data.str("text"))
            if var fields = p.fields { p.fields = fields.apply(edit) ? fields : nil }
            guard v.flag("mirror"),
                let update = EnvironmentLink.update(
                    edit, in: text as NSString, continuing: p.link, pairs: p.tokens(text))
            else {
                p.link = nil
                return [:]
            }
            p.link = update.next
            return ["edit": update.mirror.payload]
        default: break
        }
        guard caret >= 0, caret <= text.utf16.count else { return [:] }
        switch op {
        case "format":
            guard let plan = SourceFormat.plan(v.str("command"), in: text, at: wireRange(v)) else { return [:] }
            return [
                "edit": plan.edit.payload, "caret": NSMaxRange(plan.selection), "select": wireRange(plan.selection),
            ]
        case "pair", "jump":
            let pairs = p.tokens(text)
            let item = op == "pair" ? pairs.match(at: caret) : pairs.jump(at: caret, before: v.int("limit"))
            guard let item else { return [:] }
            return [
                "open": wireRange(item.open), "close": wireRange(item.close),
                "caret": item.other(at: caret).location,
            ]
        case "enter":
            let lists = v.flag("lists")
            let start =
                BlockLayout.display(in: text, at: caret, indent: indent) ?? CommandSlot.afterOpening(
                    in: text, at: caret, indent: indent, lists: lists)
                ?? (lists
                    ? LaTeXList.insertion(
                        in: text, at: caret, indent: indent, newline: text.contains("\r\n") ? "\r\n" : "\n") : nil)
            guard let start else { return [:] }
            return ["edit": start.edit.payload, "caret": start.caret, "fields": start.fields]
        case "complete":
            return p.choices(v, text: text, at: caret, indent: indent)
        default: throw CosetError("Unknown writing command")
        }
    }
}
