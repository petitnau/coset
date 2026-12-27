import Foundation

/// A single literal command or environment name under the insertion point.
/// Parsing the immediate prefix is cheap enough for the native typing gate.
/// The background source index decides whether the command is active.
struct CommandSlot: Equatable {
    enum Kind { case command, begin, end }
    let kind: Kind
    let start: Int
    let token: NSRange
    let fragment: String
    let query: String
    let hasBrace: Bool
    var prefix = ""
    var newline = "\n"
    var buildBlock = false
    var parent: String?
    var matched = false
    var inPicture = false
    var inAxis = false
    var beforeSpace = false

    static func parse(_ text: NSString, at pos: Int, automatic: Bool) -> Self? {
        guard pos > 0, pos <= text.length else { return nil }
        var a = pos
        let minIndex = max(0, pos - 128)
        while a > minIndex && EnvironmentLink.character(text.character(at: a - 1)) { a -= 1 }
        guard a > 0 else { return nil }
        let separator = text.character(at: a - 1)
        let kind: Kind
        let start: Int
        let query = text.substring(with: NSRange(location: a, length: pos - a))
        if separator == 92 {
            guard !automatic || pos - a >= 2, query.utf16.allSatisfy({ TeXReferences.letter($0) || $0 == 42 })
            else { return nil }
            kind = .command
            start = a - 1
        } else if separator == 123 {
            var j = a - 1
            while j > 0 && a - j < 128 && [9, 10, 13, 32].contains(text.character(at: j - 1)) { j -= 1 }
            if j >= 6 && text.substring(with: NSRange(location: j - 6, length: 6)) == "\\begin" {
                start = j - 6
                kind = .begin
            } else if j >= 4 && text.substring(with: NSRange(location: j - 4, length: 4)) == "\\end" {
                start = j - 4
                kind = .end
            } else {
                return nil
            }
        } else {
            return nil
        }
        var p = start
        while p > 0 && text.character(at: p - 1) == 92 { p -= 1 }
        guard (start - p) % 2 == 0 else { return nil }
        var end = pos
        while end < text.length && end - a < 128 {
            let unit = text.character(at: end)
            if kind == .command {
                if !TeXReferences.letter(unit) && unit != 42 { break }
            } else if !EnvironmentLink.character(unit) {
                break
            }
            end += 1
        }
        let hasBrace: Bool
        if kind == .command {
            var q = end
            while q < text.length && [9, 32].contains(text.character(at: q)) { q += 1 }
            hasBrace = q < text.length && [91, 123].contains(text.character(at: q))
        } else {
            hasBrace = end < text.length && text.character(at: end) == 125
            if !hasBrace {
                // In front of prose there may be no separator at all. The
                // typed prefix ends at the caret, never inside the next word.
                if kind == .begin {
                    end = pos
                } else if end != pos || end < text.length && ![9, 10, 13, 32, 37].contains(text.character(at: end))
                {
                    return nil
                }
            }
        }
        let token = NSRange(location: a, length: end - a)
        return Self(
            kind: kind, start: start, token: token, fragment: text.substring(with: token), query: query,
            hasBrace: hasBrace)
    }

    static func find(_ doc: TeXReferences, at pos: Int, automatic: Bool) -> Self? {
        let text = doc.text as NSString
        guard var slot = parse(text, at: pos, automatic: automatic),
            !doc.ignored.contains(where: { NSLocationInRange(slot.start, $0) })
        else { return nil }

        // A later unpaired closing token prevents a second end even when
        // the opening is being renamed halfway through an existing paragraph.
        var stack = [String]()
        var nested = [String]()
        var next: String?
        for event in doc.environments {
            if event.start < slot.start {
                if event.opening {
                    stack.append(event.name)
                } else if stack.last == event.name {
                    stack.removeLast()
                } else {
                    stack.removeAll()
                }
            } else if slot.kind == .command {
                break
            } else if event.start > slot.start {
                if event.opening {
                    nested.append(event.name)
                } else if nested.isEmpty {
                    next = event.name
                    break
                } else if nested.popLast() != event.name {
                    next = ""
                    break
                }
            }
        }
        slot.inAxis = stack.contains(where: TeXDeclarations.axes.contains)
        slot.inPicture = slot.inAxis || stack.contains("tikzpicture")
        if slot.kind == .command {
            slot.parent = stack.last
            let end = NSMaxRange(slot.token)
            slot.beforeSpace = end < text.length && [9, 32].contains(text.character(at: end))
            return slot
        }
        slot.parent = stack.last
        if slot.kind == .end { return slot.parent == nil ? nil : slot }
        slot.matched = slot.hasBrace && next == slot.fragment
        let line = text.lineRange(for: NSRange(location: slot.start, length: 0))
        let after = NSMaxRange(slot.token) + (slot.hasBrace ? 1 : 0)
        guard after <= NSMaxRange(line), !slot.matched, next == nil || next == slot.parent else { return slot }
        // Existing arguments belong to the opener. Leave them in place
        // rather than moving them after a generated closing command.
        if after < text.length, [91, 123].contains(text.character(at: after)) { return slot }
        let layout = BlockLayout(in: text, at: slot.start, after: after)
        slot.prefix = layout.margin
        slot.newline = layout.newline
        slot.buildBlock = true
        return slot
    }

    func choices(_ catalog: CommandCatalog) -> [CommandChoice] {
        if kind == .end, let parent {
            guard parent.lowercased().hasPrefix(query.lowercased()) else { return [] }
            return [
                catalog.lookup(parent, environment: true)
                    ?? CommandChoice(
                        name: parent, environment: true, arguments: nil, title: "", origin: "Opening in this file",
                        line: 0)
            ]
        }
        return catalog.search(query, environment: kind == .begin)
            .filter { choice in
                if choice.origin == "tikz.code.tex", TeXDeclarations.pictureCommands.contains(choice.name) {
                    return inPicture
                }
                if choice.origin == "pgfplots.code.tex" {
                    if TeXDeclarations.axisCommands.contains(choice.name) { return inAxis }
                    if TeXDeclarations.axes.contains(choice.name) { return inPicture }
                }
                return true
            }
    }

    struct Expansion {
        let edit: SourceEdit
        let caret: Int
        var fields: [Int] = []
        var handoff = false
    }

    func expansion(_ item: CommandChoice, indent: String) -> Expansion {
        let n = item.name.utf16.count
        let afterName = token.location + n
        if kind == .command {
            if item.name == "item", !hasBrace, !beforeSpace, let parent, LaTeXList.names.contains(parent) {
                let marker = String(LaTeXList.marker(parent).dropFirst())
                let after = token.location + marker.utf16.count
                let fields = parent == "description" ? [after - 2, after] : []
                return Expansion(edit: SourceEdit(token, marker), caret: fields.first ?? after, fields: fields)
            }
            // A word immediately after the cursor can happen to finish
            // "begin" (for instance, "in particular"). Keep it unless the
            // complete token already has its own environment argument.
            // A command typed directly before prose must not consume the
            // next word. Complete a partially written name only if the
            // suffix is actually part of the selected command.
            let keepTail = query != fragment && (item.name == "begin"
                ? !(fragment == item.name && hasBrace) : !item.name.hasPrefix(fragment))
            let count = hasBrace && !keepTail ? 0 : item.fieldCount
            let fields = (0..<count).map { afterName + 2 * $0 + 1 }
            let text = item.name + String(repeating: "{}", count: count)
            var replacement = token
            if keepTail { replacement.length = query.utf16.count }
            return Expansion(
                edit: SourceEdit(replacement, text), caret: fields.first ?? afterName,
                fields: count > 1 ? fields + [afterName + 2 * count] : [],
                handoff: count > 0
                    && (["begin", "end"].contains(item.name) || TeXReferences.commands.contains(item.name)
                        || ParameterChoice.supports(item.name))
            )
        }
        if kind == .end || !buildBlock {
            // An existing closing brace must stay out of the replacement
            // range so linked name editing can update its verified mate.
            return Expansion(edit: SourceEdit(token, item.name + (hasBrace ? "" : "}")), caret: afterName + 1)
        }
        let tokenAndBrace = NSRange(location: token.location, length: token.length + (hasBrace ? 1 : 0))
        let opening = item.name + "}"
        let tail = environmentBody(item.name, at: afterName + 1, fields: item.fieldCount, indent: indent)
        return Expansion(
            edit: SourceEdit(tokenAndBrace, opening + tail.edit.text), caret: tail.caret, fields: tail.fields)
    }

    private func environmentBody(_ name: String, at caret: Int, fields: Int, indent: String) -> LaTeXList.Insertion
    {
        let marker = LaTeXList.names.contains(name) ? LaTeXList.marker(name) : ""
        let body = prefix + (name == "document" ? "" : indent) + marker
        let content = String(repeating: "{}", count: fields) + newline + body
        let insertion = content + newline + prefix + "\\end{" + name + "}"
        let bodyCaret = caret + content.utf16.count
        var positions = (0..<fields).map { caret + 1 + 2 * $0 }
        if name == "description" { positions.append(bodyCaret - 2) }
        return .init(
            edit: SourceEdit(at: caret, insertion), caret: positions.first ?? bodyCaret,
            fields: positions.isEmpty ? [] : positions + [bodyCaret])
    }

    /// Return after a manually typed opening should work just like accepting
    /// a completion. Only insert the body so the opener keeps its authorship.
    static func afterOpening(
        in source: String, at caret: Int, indent: String, lists: Bool, cached: TeXReferences? = nil
    ) -> LaTeXList.Insertion? {
        let text = source as NSString
        guard caret > 1, caret <= text.length, text.character(at: caret - 1) == 125,
            let parsed = parse(text, at: caret - 1, automatic: false), parsed.kind == .begin,
            parsed.hasBrace, !parsed.fragment.isEmpty, lists || !LaTeXList.names.contains(parsed.fragment)
        else { return nil }
        let doc = cached.flatMap { $0.text.sameSource(as: source) ? $0 : nil } ?? TeXReferences(source)
        guard let slot = find(doc, at: caret - 1, automatic: false), slot.buildBlock else { return nil }
        return slot.environmentBody(slot.fragment, at: caret, fields: 0, indent: indent)
    }
}

/// Fields are private ranges over real, empty TeX groups. Updating a
/// collaborator's source or leaving Insert ends the local navigation.
struct CompletionFields {
    private var ranges: [NSRange]
    private var index = 0

    init(_ positions: [Int]) {
        ranges = positions.map { NSRange(location: $0, length: 0) }
    }
    func contains(_ selection: NSRange) -> Bool {
        guard ranges.indices.contains(index), selection.location != NSNotFound else { return false }
        let r = ranges[index]
        return r.location <= selection.location && NSMaxRange(selection) <= NSMaxRange(r)
    }
    mutating func apply(_ edit: SourceEdit) -> Bool {
        guard contains(edit.range) else { return false }
        let delta = edit.text.utf16.count - edit.range.length
        ranges[index].length += delta
        for i in (index + 1)..<ranges.count { ranges[i].location += delta }
        return true
    }
    mutating func step(back: Bool) -> (position: Int, finished: Bool)? {
        let n = index + (back ? -1 : 1)
        guard ranges.indices.contains(n) else { return nil }
        index = n
        return (NSMaxRange(ranges[n]), n == ranges.count - 1)
    }
}

/// Preserve indentation and the line ending of the insertion site. An
/// environment ends immediately before the untouched suffix of the line.
struct BlockLayout {
    let margin: String
    let newline: String
    private let contentEnd: Int

    init(in text: NSString, at opening: Int, after: Int) {
        var start = 0
        var end = 0
        var content = 0
        text.getLineStart(&start, end: &end, contentsEnd: &content, for: NSRange(location: after, length: 0))
        contentEnd = content
        var offset = start
        while offset < opening && [9, 32].contains(text.character(at: offset)) { offset += 1 }
        margin = text.substring(with: NSRange(location: start, length: offset - start))
        if end > content {
            newline = text.substring(with: NSRange(location: content, length: end - content))
        } else if start >= 2 && text.character(at: start - 2) == 13 && text.character(at: start - 1) == 10 {
            newline = "\r\n"
        } else {
            newline = start > 0 && text.character(at: start - 1) == 13 ? "\r" : "\n"
        }
    }

    /// Only Return immediately after an unmatched \[ expands display math.
    /// Use the same parsed tokens as hover matching and Vim's % motion.
    static func display(in source: String, at caret: Int, indent: String, cached: TeXPairs? = nil)
        -> LaTeXList.Insertion?
    {
        let text = source as NSString
        guard caret >= 2, caret <= text.length,
            text.character(at: caret - 1) == 91, text.character(at: caret - 2) == 92,
            (cached ?? TeXPairs(source)).unmatchedDisplay(at: caret - 2)
        else { return nil }
        let layout = BlockLayout(in: text, at: caret - 2, after: caret)
        let body = layout.newline + layout.margin + indent
        var close = layout.newline + layout.margin + "\\]"
        var tail = caret
        while tail < layout.contentEnd && [9, 32].contains(text.character(at: tail)) { tail += 1 }
        if tail < layout.contentEnd {
            close += layout.newline + (tail == caret ? layout.margin : "")
        }
        return .init(edit: SourceEdit(at: caret, body + close), caret: caret + body.utf16.count)
    }
}
