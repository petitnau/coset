#if os(Linux) || os(Windows)
import Foundation
typealias Project = VimProject
typealias SourceView = VimSource
typealias VimUndo = VimUndoGroup
#else
import AppKit
import Combine
typealias VimKeyEvent = NSEvent
typealias VimUndo = UndoManager
#endif

final class VimStatus: VimObservable {
    #if canImport(Combine)
    @Published
    #endif
    var mode = VimMode.normal
    #if canImport(Combine)
    @Published
    #endif
    var input = ""
}

/// Interprets keys for one source view. Never owns the text. All edits reenter
/// SourceView or the native text input system, just like ordinary typing.
final class VimSession {
    unowned let editor: SourceView
    private var settings: VimSettings { .shared }
    private var config: VimConfig { settings.config }
    var options: VimOptions { overrides ?? config.options }
    private var overrides: VimOptions?
    var enabled: Bool { settings.enabled && editor.isEditable }
    private var project: Project? { editor.project }
    private var buffer: VimText { VimText(text: editor.textStorage!.mutableString, starts: editor.starts) }
    private(set) var mode = VimMode.normal
    // A Vim change first removes the target, then waits in Insert mode.
    // Leave those edits and their undo group alone. Only the automatic PDF
    // should wait for the first replacement text or the end of the command.
    private(set) var awaitingReplacement = false {
        didSet {
            if oldValue != awaitingReplacement { project?.replacementChanged() }
        }
    }
    private var head = 0, anchor = 0
    private var desiredColumn: Int?
    private var pageColumn: CGFloat?
    private var halfPageCount: Int?
    private static let pages = ["<C-u>", "<C-d>", "<C-b>", "<C-f>"]
    private var moving = false

    private var op = ""
    private var priorCount = 1
    private var digits = ""
    private var hasCount: Bool { !digits.isEmpty || priorCount > 1 }
    private var count: Int { min(9999, priorCount * (Int(digits) ?? 1)) }
    private var prefix = ""
    private var strokes: [String] = []
    private var register = ""
    private struct Clip {
        var value: String
        var linewise: Bool
    }
    private var registers = [String: Clip]()
    private var find: (key: String, char: String)?
    private var search: (pattern: String, forward: Bool, word: Bool)?
    private var prompt = ""
    private var surround: VimSurround.Input?
    private var passages = [VimSurround.Passage]()
    private var blockEnds: (AnchorPair, AnchorPair)?
    private var mapping = [String]()
    private var pendingWork: DispatchWorkItem?
    private var group: VimUndo?
    private struct Change {
        let keys: [String]
        var insertion: String?
        var isSurround = false
    }
    private var lastChange: Change?
    private var inserting: Change?
    private var insertOrigin = 0
    private var replaying = false
    // Keep recordings local to this editor. Never execute arbitrary text
    // from a coauthor, the clipboard or an ordinary yank as keystrokes.
    private enum Stroke {
        case key(String)
        case reference(command: String, fragment: String, cursor: Int, key: String, proposed: Bool)
        case completion(CommandChoice, CommandSlot.Kind, fragment: String, query: String, expansion: String)
        case field(back: Bool)
        case plainReturn
    }
    private var macros = [String: [Stroke]]()
    private var recording: String?
    private var recorded = [Stroke]()
    private var lastMacro: String?
    private var playing = [String]()
    private var budget = 0
    private var macroFailed = false
    private static let macroLimit = 4096

    init(_ editor: SourceView) { self.editor = editor }
    func configure() {
        flushMapping()
        if !settings.enabled || mode != .insert {
            reset()
        } else {
            clear()
        }
        overrides = nil
        update()
    }
    func reset() {
        project?.references.dismiss()
        cancelRecording()
        editor.vimScroll.stop()
        pageColumn = nil
        flushMapping()
        finishGroup()
        let wasBlock = mode == .visualBlock
        mode = .normal
        clear()
        if wasBlock { move(head, scroll: false) }
        inserting = nil
        desiredColumn = nil
        update()
    }
    private func clear() {
        op = ""
        digits = ""
        priorCount = 1
        prefix = ""
        strokes.removeAll(keepingCapacity: true)
        register = ""
        prompt = ""
        surround = nil
        passages.removeAll()
        if mode != .visualBlock { blockEnds = nil }
    }
    private func update() {
        let status = project?.vimStatus
        if status?.mode != mode { status?.mode = mode }
        let label: String
        if let input = surround, let question = input.hint {
            label = question + input.entered
        } else {
            label = prompt.isEmpty ? (strokes + mapping).joined() : prompt
        }
        let display = (recording.map { "recording @" + $0 + "  " } ?? "") + label
        if status?.input != display { status?.input = display }
        editor.needsDisplay = true
    }
    private func notify(_ text: String) { project?.notify(text) }
    private func move(_ location: Int, scroll: Bool = true) {
        let b = buffer
        head = mode == .insert ? max(0, min(location, b.length)) : b.point(location)
        let range: NSRange
        if mode == .visualBlock {
            // Retain both corners across a collaborator's insertion above a block.
            if let replica = project,
                let a = replica.anchor(editor.fileID, NSRange(location: anchor, length: 0)),
                let z = replica.anchor(editor.fileID, NSRange(location: head, length: 0))
            {
                blockEnds = (a, z)
            }
            let ranges = b.block(from: anchor, through: head, tab: options.tabStop, toEnd: desiredColumn == Int.max)
            moving = true
            if ranges.isEmpty {
                editor.setSelectedRange(NSRange(location: head, length: 0))
            } else {
                editor.setSelectedRanges(
                    ranges.map { NSValue(range: $0) }, affinity: .downstream, stillSelecting: false)
            }
            if scroll { editor.scrollRangeToVisible(NSRange(location: head, length: 0)) }
            moving = false
            return
        } else if mode == .visualLine {
            range = b.lineRange(b.row(anchor), b.row(head))
        } else if mode == .visual {
            let start = min(anchor, head)
            let end = b.next(max(anchor, head))
            range = NSRange(location: start, length: end - start)
        } else {
            range = NSRange(location: head, length: 0)
        }
        moving = true
        editor.setSelectedRange(range)
        if scroll { editor.scrollRangeToVisible(NSRange(location: head, length: 0)) }
        moving = false
    }
    /// Mouse selections and selections transformed by Automerge may arrive
    /// between keystrokes. Do not retain absolute endpoints across such edits.
    func selectionChanged(remote: Bool = false) {
        guard enabled, !moving else { return }
        if !remote {
            editor.vimScroll.stop()
            pageColumn = nil
        }
        defer {
            if remote { editor.vimScroll.retarget(to: head) }
        }
        let selected = editor.selectedRange()
        if mode == .visualBlock {
            if remote, let replica = project, let ends = blockEnds,
                let a = replica.resolve(editor.fileID, ends.0)?.location,
                let z = replica.resolve(editor.fileID, ends.1)?.location
            {
                anchor = buffer.point(a)
                move(z, scroll: false)
                update()
                return
            }
            mode = .normal
            clear()
        }
        if remote {
            desiredColumn = nil
            if mode == .insert { inserting = nil }
        }
        if selected.length > 0 && mode != .insert {
            if !mode.selecting { mode = .visual }
            let backward = remote && head < anchor
            let last = buffer.previous(NSMaxRange(selected))
            anchor = backward ? last : selected.location
            head = backward ? selected.location : last
        } else {
            head = selected.location
            if mode.selecting { mode = .normal }
        }
        if !remote { desiredColumn = nil }
        update()
    }
    func leaveFocus() {
        project?.references.dismiss()
        cancelRecording()
        flushMapping()
        if mode == .insert { finishInsert(moveBack: false) }
        clear()
        update()
    }

    private func beginGroup() {
        let history = editor.history
        guard group == nil, !history.isUndoing, !history.isRedoing, history.groupingLevel == 0 else { return }
        history.beginUndoGrouping()
        group = history
    }
    private func finishGroup() {
        awaitingReplacement = false
        guard let history = group else { return }
        group = nil
        if history.groupingLevel > 0 { history.endUndoGrouping() }
    }
    func didEdit(range: NSRange, replacement: String) {
        if mode == .insert && !replacement.isEmpty { awaitingReplacement = false }
        guard mode == .insert, let prior = inserting?.insertion else { return }
        let length = (prior as NSString).length
        guard range.location >= insertOrigin, NSMaxRange(range) <= insertOrigin + length else {
            inserting = nil
            return
        }
        let local = NSRange(location: range.location - insertOrigin, length: range.length)
        inserting?.insertion = (prior as NSString).replacingCharacters(in: local, with: replacement)
    }
    private func insert(at location: Int, replacing range: NSRange? = nil, with value: String = "") {
        beginGroup()
        if let range {
            awaitingReplacement = range.length > 0
            replace(range, with: value, at: location)
        }
        mode = .insert
        move(location)
        insertOrigin = head
        inserting = Change(keys: strokes, insertion: "")
        clear()
    }
    private func finishInsert(moveBack: Bool = true) {
        editor.clearFields()
        project?.references.dismiss()
        if let change = inserting, !replaying, let value = change.insertion,
            !value.isEmpty || !["i", "a", "A", "I"].contains(change.keys.last ?? "")
        {
            lastChange = change
        }
        inserting = nil
        finishGroup()
        let at = editor.selectedRange().location
        if let project { project.vimMarks.set("^", at: at, in: project) }
        mode = .normal
        if moveBack {
            let b = buffer
            let lineStart = at == b.length && b.starts.last == at ? at : b.begin(b.row(at))
            move(at > lineStart ? b.previous(at) : at)
        }
        clear()
        desiredColumn = nil
    }
    private func replace(_ range: NSRange, with replacement: String, at cursor: Int) {
        guard NSMaxRange(range) <= buffer.length else { return }
        moving = true
        editor.replace(range, with: replacement, select: NSRange(location: cursor, length: 0))
        moving = false
    }
    private func edit(_ range: NSRange, with replacement: String, at cursor: Int) {
        if !replaying && !mode.selecting && !strokes.isEmpty { lastChange = Change(keys: strokes) }
        mode = .normal
        replace(range, with: replacement, at: cursor)
        move(editor.selectedRange().location)
        desiredColumn = nil
        clear()
    }
    private func repeatChange() {
        guard let change = lastChange, !replaying else {
            clear()
            return
        }
        let times = min(count, 100)
        clear()
        replaying = true
        defer { replaying = false }
        for _ in 0..<times {
            for (index, key) in change.keys.enumerated() {
                run(key)
                // A failed target consumes the whole repeat. Never interpret
                // the remaining wrapper name as individual Normal commands.
                if change.isSurround && strokes.isEmpty && index + 1 < change.keys.count { return }
            }
            if mode == .insert {
                if let text = change.insertion, !text.isEmpty { editor.replace(editor.selectedRange(), with: text) }
                finishInsert()
            }
            clear()
        }
    }

    private func cancelRecording() {
        recording = nil
        recorded.removeAll()
    }

    var allowsReferenceCompletion: Bool {
        !enabled || mode == .insert && playing.isEmpty && !replaying && surround == nil && prefix.isEmpty
    }

    /// Keep a literal value in the recording, never a row number or a
    /// sequence of keys derived from another writer's label.
    func completedReference(_ slot: ReferenceArgument, at: Int, key: String, proposed: Bool, edit: SourceEdit) {
        didEdit(range: edit.range, replacement: edit.text)
        selectionChanged()
        record(
            .reference(
                command: slot.command, fragment: slot.key, cursor: at - slot.token.location, key: key,
                proposed: proposed))
    }

    func completedCommand(
        _ slot: CommandSlot, choice: CommandChoice, insertion: CommandSlot.Expansion, replay: Bool
    ) {
        didEdit(range: insertion.edit.range, replacement: insertion.edit.text)
        selectionChanged()
        if !replay {
            record(
                .completion(
                    choice, slot.kind, fragment: slot.fragment, query: slot.query, expansion: insertion.edit.text))
        }
    }
    func recordField(back: Bool) { record(.field(back: back)) }

    private func play(_ stroke: Stroke) {
        switch stroke {
        case .key(let key): run(key)
        case .plainReturn:
            guard mode == .insert else {
                stopMacro("Macro stopped outside Insert mode")
                return
            }
            editor.insertSourceLine(plain: true)
        case .field(let back):
            guard mode == .insert, editor.stepField(back: back, replay: true) else {
                stopMacro("Macro stopped outside a command argument")
                return
            }
        case .completion(let choice, let kind, let fragment, let query, let expansion):
            let selection = editor.selectedRange()
            guard mode == .insert, let project, selection.length == 0,
                !choice.proposed || project.suggesting,
                var slot = CommandSlot.find(
                    TeXReferences(project.activeText), at: selection.location, automatic: false),
                slot.kind == kind, slot.fragment.sameSource(as: fragment), slot.query.sameSource(as: query),
                kind != .end || slot.parent == choice.name
            else {
                stopMacro("Macro stopped at a different command")
                return
            }
            if kind == .begin, editor.linkedEnvironment(at: slot.token.location) != nil { slot.buildBlock = false }
            guard editor.expansion(slot, choice: choice).edit.text.sameSource(as: expansion),
                editor.insertCompletion(slot, choice: choice, replay: true)
            else {
                stopMacro("Macro stopped because the command context changed")
                return
            }
        case .reference(let command, let fragment, let cursor, let key, let proposed):
            let selection = editor.selectedRange()
            guard mode == .insert, let project, selection.length == 0,
                !proposed || project.suggesting,
                let slot = TeXReferences(project.activeText).completion(at: selection.location),
                slot.command == command, slot.key.sameSource(as: fragment),
                selection.location - slot.token.location == cursor
            else {
                stopMacro("Macro stopped at a different reference argument")
                return
            }
            if slot.isParameter {
                // A macro must never manufacture a duplicate label or
                // include a file that has disappeared since recording.
                let snapshot = ReferenceIndex.Cache(useInstalled: false)
                    .build(
                        .init(
                            master: project.masterID, files: project.files, sources: project.sources,
                            proposals: project.reviewTexts, originalOnly: project.reviewView == .original))
                guard
                    ParameterChoice.matches(slot, at: selection.location, file: project.activeID, in: snapshot)
                        .contains(where: { $0.value.sameSource(as: key) })
                else {
                    stopMacro("Macro stopped because the label or path is no longer available")
                    return
                }
            }
            let (edit, caret) = slot.completion(key)
            guard editor.applyEdits([edit], cursor: caret) else {
                stopMacro("Macro stopped at a reference that couldn’t be edited")
                return
            }
            editor.setSelectedRange(NSRange(location: caret, length: 0))
            didEdit(range: edit.range, replacement: edit.text)
            selectionChanged()
        }
    }

    private func recordKey(_ key: String) { record(.key(key)) }
    private func record(_ stroke: Stroke) {
        guard recording != nil, playing.isEmpty, !replaying else { return }
        guard recorded.count < Self.macroLimit else {
            cancelRecording()
            notify("Macro recording cancelled at 4,096 keys")
            return
        }
        recorded.append(stroke)
    }

    private func macroRegister(_ key: String, recording start: Bool, times: Int) {
        clear()
        let name = !start && key == "@" ? lastMacro ?? "" : key.lowercased()
        guard name.utf8.count == 1, "abcdefghijklmnopqrstuvwxyz0123456789".contains(name) else {
            stopMacro("Choose a macro register from a–z or 0–9")
            return
        }
        if start {
            guard playing.isEmpty else {
                stopMacro("Cannot record during playback")
                return
            }
            recording = name
            recorded = key == name ? [] : macros[name] ?? []
            return
        }
        guard let keys = macros[name], !keys.isEmpty else {
            stopMacro("No macro in @" + name)
            return
        }
        guard playing.count < 12, !playing.contains(name) else {
            stopMacro("Recursive macro stopped")
            return
        }
        let outer = playing.isEmpty
        let history = editor.history
        let groupPlayback = outer && history.groupingLevel == 0
        let file = editor.fileID
        if outer {
            budget = Self.macroLimit
            macroFailed = false
            lastMacro = name
        }
        if groupPlayback { history.beginUndoGrouping() }
        playing.append(name)
        defer {
            playing.removeLast()
            if outer {
                if macroFailed {
                    if mode == .insert { finishInsert() }
                    mode = .normal
                    clear()
                }
                if groupPlayback { history.endUndoGrouping() }
                lastMacro = name
            }
        }
        for _ in 0..<times {
            for entry in keys {
                guard !macroFailed else { return }
                guard editor.fileID == file, enabled else {
                    stopMacro("Macro stopped at a file change")
                    return
                }
                guard budget > 0 else {
                    stopMacro("Macro stopped at 4,096 keys")
                    return
                }
                budget -= 1
                play(entry)
            }
        }
    }

    private func stopMacro(_ message: String) {
        if !playing.isEmpty { macroFailed = true }
        notify(message)
    }

    private func failedMotion() {
        if !playing.isEmpty { stopMacro("Macro stopped at an unavailable motion") }
        clear()
    }

    /// Keep Command shortcuts, IME composition and ordinary Insert typing in
    /// AppKit. Normal-mode key comparisons use the user's keyboard layout.
    func handle(_ event: VimKeyEvent) -> Bool {
        guard enabled, !editor.hasMarkedText() else { return false }
        let flags = event.modifierFlags
        guard !flags.contains(.command) else {
            flushMapping()
            return false
        }
        #if os(Linux) || os(Windows)
        let key = event.key
        #else
        let key: String
        switch event.keyCode {
        case 53: key = "<Esc>"
        case 36, 76: key = "<CR>"
        case 48: key = "<Tab>"
        case 51: key = "<BS>"
        case 117: key = "<Del>"
        case 123: key = "<Left>"
        case 124: key = "<Right>"
        case 125: key = "<Down>"
        case 126: key = "<Up>"
        case 115: key = "<Home>"
        case 119: key = "<End>"
        default:
            if flags.contains(.control) {
                guard let c = event.charactersIgnoringModifiers?.lowercased(), c.count == 1 else { return false }
                key = c == "[" ? "<Esc>" : "<C-" + c + ">"
            } else {
                guard let s = event.characters, !s.isEmpty else { return mode != .insert }
                key = s
            }
        }
        #endif
        if key == "<Esc>" || key == "<C-c>" {
            project?.references.dismiss()
            flushMapping()
            run("<Esc>")
            return true
        }
        if surround != nil || mode == .insert && (prefix == "<C-g>" || key == "<C-s>" || key == "<C-g>") {
            flushMapping()
            run(key)
            return true
        }
        if !prompt.isEmpty || ["q", "@", "m", "'", "`", "[", "]", "g'", "g`"].contains(prefix) {
            run(key)
            return true
        }
        if mode == .insert && key == "<Tab>" && flags.contains(.shift) && editor.handleField(event) { return true }
        if mode == .insert && SourceView.plainReturn(event) {
            flushMapping()
            record(.plainReturn)
            editor.insertSourceLine(plain: true)
            return true
        }
        if mode == .insert
            && (flags.contains(.option) || flags.contains(.control) || flags.contains(.shift) && key.count > 1)
        {
            flushMapping()
            if !flags.contains(.control), key.count == 1 { recordKey(key) }
            return false
        }
        if !mapping.isEmpty || config.mappings[mode.mappingMode]?.contains(where: { $0.keys.first == key }) == true
        {
            feed(key)
            return true
        }
        if project?.references.handle(event) == true { return true }
        if mode == .insert && editor.handleField(event) { return true }
        if mode == .insert {
            recordKey(key)
            return false
        }
        run(key)
        return true
    }
    func flushMapping() {
        pendingWork?.cancel()
        pendingWork = nil
        let buffered = mapping
        mapping.removeAll()
        for key in buffered { run(key) }
        if !buffered.isEmpty { update() }
    }
    private func feed(_ key: String) {
        pendingWork?.cancel()
        pendingWork = nil
        mapping.append(key)
        while !mapping.isEmpty {
            let candidates = config.mappings[mode.mappingMode] ?? []
            if let exact = candidates.first(where: { $0.keys == mapping }) {
                mapping.removeAll()
                for output in exact.output { run(output) }
                break
            } else if candidates.contains(where: { $0.keys.starts(with: mapping) }) {
                #if os(Linux) || os(Windows)
                editor.scheduleMapping(options.timeout)
                #else
                let work = DispatchWorkItem { [weak self] in self?.flushMapping() }
                pendingWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(options.timeout) / 1000, execute: work)
                #endif
                break
            } else {
                run(mapping.removeFirst())
            }
        }
        update()
    }
    private func literal(_ key: String) {
        switch key {
        case "<BS>", "<C-h>": editor.deleteBackward(nil)
        case "<Del>": editor.deleteForward(nil)
        case "<Tab>": editor.insertTab(nil)
        case "<CR>": editor.insertNewline(nil)
        case "<Left>": editor.moveLeft(nil)
        case "<Right>": editor.moveRight(nil)
        case "<Up>": editor.moveUp(nil)
        case "<Down>": editor.moveDown(nil)
        case "<Home>": editor.moveToBeginningOfLine(nil)
        case "<End>": editor.moveToEndOfLine(nil)
        default:
            if key.count == 1 { editor.insertText(key, replacementRange: editor.selectedRange()) }
        }
    }

    private func run(_ key: String) {
        defer { update() }
        if key == "q", let name = recording, playing.isEmpty, !replaying, mode == .normal,
            surround == nil, prompt.isEmpty, prefix.isEmpty, op.isEmpty
        {
            macros[name] = recorded
            cancelRecording()
            clear()
            return
        }
        if mode == .normal, prefix.isEmpty, op.isEmpty, prompt.isEmpty, surround == nil,
            key == "<C-]>" || key == "<C-t>"
        {
            clear()
            if !playing.isEmpty {
                stopMacro("A macro can’t change reference locations")
                return
            }
            if key == "<C-]>" { project?.references.definition() } else { project?.references.back() }
            return
        }
        recordKey(key)
        if !Self.pages.contains(key) {
            editor.vimScroll.stop(finish: true)
            pageColumn = nil
        }
        if key == "<Nop>" { return }
        if key == "<Esc>" || key == "<C-c>" {
            if surround != nil || prefix == "<C-g>" {
                clear()
                return
            }
            if mode.selecting { saveVisualMarks() }
            if mode == .insert {
                finishInsert()
            } else {
                let at = mode.selecting ? head : editor.selectedRange().location
                mode = .normal
                clear()
                move(at)
            }
            return
        }
        if var input = surround {
            strokes.append(key)
            let action = input.read(key, templates: config.surrounds)
            surround = input
            readSurround(action, input: input)
            return
        }
        if mode == .insert {
            if prefix == "<C-g>" || key == "<C-s>" {
                let trigger = prefix == "<C-g>" ? (key == "s" || key == "S") : true
                clear()
                if trigger {
                    strokes.append(key)
                    beginSurround(
                        VimSurround.Edges(wrapping: editor.selectedRange()),
                        input: .init(style: key == "S" ? .indented : .inline, inserting: true))
                }
                return
            }
            if key == "<C-g>" {
                prefix = key
                strokes.append(key)
                return
            }
            literal(key)
            return
        }
        if !prompt.isEmpty {
            promptKey(key)
            return
        }
        let b = buffer
        if !mode.selecting { head = b.point(editor.selectedRange().location) }
        let line = b.row(head)
        let amount = count
        strokes.append(key)
        if !prefix.isEmpty {
            let waiting = prefix
            prefix = ""
            switch waiting {
            case "q", "@":
                macroRegister(key, recording: waiting == "q", times: amount)
            case "m":
                if let p = project, !p.vimMarks.set(key, at: head, in: p) { notify("Choose a letter for the mark") }
                clear()
            case "'", "`", "g'", "g`":
                goToMark(key, linewise: waiting.hasSuffix("'"), remember: !waiting.hasPrefix("g"))
            case "[", "]":
                guard key == "`" || key == "'" else {
                    clear()
                    return
                }
                adjacentMark(forward: waiting == "]", linewise: key == "'")
            case "\"":
                if key.count == 1 && "abcdefghijklmnopqrstuvwxyz0123456789+*\"_".contains(key) {
                    register = key
                } else {
                    clear()
                }
            case "f", "F", "t", "T":
                guard key.count == 1 else {
                    clear()
                    return
                }
                find = (waiting, key)
                findChar(waiting, key, repeating: false)
            case "i", "a":
                guard
                    let range = b.object(key, at: head, around: waiting == "a", count: amount, pairs: editor.pairs)
                else {
                    failedMotion()
                    return
                }
                if mode.selecting {
                    mode = .visual
                    anchor = range.location
                    move(range.length > 0 ? b.previous(NSMaxRange(range)) : range.location)
                    clear()
                } else {
                    apply(range)
                }
            case "r":
                let end = b.step(head, amount)
                let range = mode.selecting ? editor.selectedRange() : NSRange(location: head, length: end - head)
                guard range.length > 0, key.count == 1 || key == "<CR>" else {
                    clear()
                    return
                }
                let old = b.text.substring(with: range)
                guard mode.selecting || old.count == amount else {
                    clear()
                    return
                }
                let replacement = key == "<CR>" ? b.newline : old.map { $0.isNewline ? String($0) : key }.joined()
                edit(range, with: replacement, at: range.location)
            case "g":
                switch key {
                case "'", "`": prefix = "g" + key
                case "g", "e", "E", "j", "k", "_": motion("g" + key)
                case "c", "u", "U", "~": startOperator("g" + key)
                case "t", "T":
                    if let p = project, let i = p.openIDs.firstIndex(of: p.activeID) {
                        let total = p.openIDs.count
                        let next = (i + (key == "t" ? amount : -amount) % total + total) % total
                        clear()
                        p.select(p.openIDs[next])
                    }
                default: clear()
                }
            case "z":
                if ["z", "t", "b"].contains(key) { editor.vimScroll(to: head, align: key) }
                clear()
            default: clear()
            }
            return
        }
        if let digit = key.utf8.first, key.utf8.count == 1, (48...57).contains(digit), key != "0" || !digits.isEmpty
        {
            if digits.count < 4 { digits += key } else { clear() }
            return
        }
        if mode == .visualBlock {
            if key == "s" || key == "S" {
                let spans = b.block(
                    from: anchor, through: head, tab: options.tabStop, toEnd: desiredColumn == Int.max,
                    trim: key == "S")
                let edges = spans.map { VimSurround.Edges(wrapping: $0) }
                beginSurround(edges, input: .init())
                return
            }
            guard
                [
                    "h", "j", "k", "l", "0", "^", "$", "|", "G", "<Left>", "<Right>", "<Down>", "<Up>", "<C-d>",
                    "<C-u>", "<C-f>", "<C-b>", "v", "V", "<C-v>", "o", "O", "w", "W", "b", "B", "e", "E", "%",
                ]
                .contains(key)
            else {
                clear()
                notify("Use s or S to surround a block, or press Escape to cancel")
                return
            }
        }
        if key == "s" || key == "S" {
            switch op {
            case "y":
                op = "y" + key
                return
            case "ys", "yS":
                apply(b.lineRange(line, line + amount - 1), linewise: true)
                return
            case "d", "c":
                surround = .init(style: key == "S" && op == "c" ? .indented : .inline, target: true, amount: amount)
                return
            case "" where mode.selecting:
                startOperator("y" + key)
                return
            default: break
            }
        }
        if !op.isEmpty && (op == key || op == "g" + key) {
            apply(b.lineRange(line, line + amount - 1), linewise: true)
            return
        }
        switch key {
        case "\"", "f", "F", "t", "T", "g", "z", "m", "'", "`", "[", "]":
            prefix = key
            return
        case "i" where !op.isEmpty || mode.selecting, "a" where !op.isEmpty || mode.selecting:
            prefix = key
            return
        case ";", ",":
            guard let find else {
                clear()
                return
            }
            let direction =
                key == ";"
                ? find.key : (find.key == find.key.uppercased() ? find.key.lowercased() : find.key.uppercased())
            findChar(direction, find.char, repeating: true)
            return
        case "/", "?", ":":
            prompt = key
            return
        case "n", "N":
            if let search {
                searchFor(search.pattern, forward: key == "n" ? search.forward : !search.forward, word: search.word)
            } else {
                clear()
            }
            return
        case "*", "#":
            if let range = b.wordObject(at: head, around: false, wide: false), b.kind(head) == 1 {
                let pattern = b.text.substring(with: range)
                search = (pattern, key == "*", true)
                searchFor(pattern, forward: key == "*", word: true)
            } else {
                clear()
            }
            return
        case "d", "c", "y", ">", "<":
            startOperator(key)
            return
        case "h", "j", "k", "l", "0", "^", "$", "_", "+", "-", "w", "W", "b", "B", "e", "E", "G", "%", "{", "}",
            "|", " ",
            "<Up>", "<Down>", "<Left>", "<Right>", "<Home>", "<End>", "<CR>", "<BS>", "<C-h>", "<C-u>", "<C-d>",
            "<C-b>", "<C-f>":
            motion(key)
            return
        default: break
        }
        guard op.isEmpty else {
            clear()
            return
        }
        desiredColumn = nil
        switch key {
        case "q", "@":
            if mode == .normal { prefix = key } else { clear() }
        case "v", "V", "<C-v>":
            let next: VimMode = key == "v" ? .visual : (key == "V" ? .visualLine : .visualBlock)
            if mode == next { saveVisualMarks() }
            if !mode.selecting { anchor = head }
            mode = mode == next ? .normal : next
            move(head)
            clear()
        case "o" where mode.selecting, "O" where mode.selecting:
            let old = anchor
            anchor = head
            move(old)
            clear()
        case "i": insert(at: head)
        case "a": insert(at: min(b.end(line), b.next(head)))
        case "A": insert(at: b.end(line))
        case "I": insert(at: b.first(line))
        case "o", "O":
            let indent = options.autoIndent ? b.indent(line) : ""
            let before = key == "O"
            let location = before ? b.begin(line) : b.end(line)
            let value = before ? indent + b.newline : b.newline + indent
            let cursor = location + (indent as NSString).length + (before ? 0 : b.newline.utf16.count)
            insert(at: cursor, replacing: NSRange(location: location, length: 0), with: value)
        case "x", "X", "s", "<Del>":
            if mode.selecting {
                startOperator(key == "s" ? "c" : "d")
            } else {
                let other = b.step(head, key == "X" ? -amount : amount)
                op = key == "s" ? "c" : "d"
                apply(NSRange(location: min(head, other), length: abs(head - other)))
            }
        case "D", "C", "Y", "S":
            op = key == "D" ? "d" : key == "Y" ? "y" : "c"
            if mode.selecting || key == "Y" || key == "S" {
                let first = mode.selecting ? b.row(anchor) : line + amount - 1
                apply(b.lineRange(first, line), linewise: true)
            } else {
                apply(NSRange(location: head, length: b.end(line + amount - 1) - head))
            }
        case "p", "P": put(after: key == "p")
        case "r": prefix = key
        case "J": join()
        case "u" where mode.selecting: startOperator("gu")
        case "U" where mode.selecting: startOperator("gU")
        case "~":
            if mode.selecting {
                startOperator("g~")
            } else {
                let limit = b.step(head, amount)
                op = "g~"
                apply(NSRange(location: head, length: limit - head))
            }
        case "u", "<C-r>":
            clear()
            guard playing.isEmpty else {
                stopMacro("Undo and redo are unavailable inside a macro")
                return
            }
            let history = editor.history
            for _ in 0..<amount {
                if key == "u" {
                    if !history.canUndo { break }
                    history.undo()
                } else {
                    if !history.canRedo { break }
                    history.redo()
                }
            }
            move(editor.selectedRange().location)
        case ".": repeatChange()
        default: clear()
        }
    }

    private func beginSurround(_ edges: VimSurround.Edges, input: VimSurround.Input) {
        beginSurround([edges], input: input)
    }
    private func beginSurround(_ spans: [VimSurround.Edges], input: VimSurround.Input) {
        guard let project, !spans.isEmpty else {
            clear()
            return
        }
        let b = buffer
        let held = spans.compactMap {
            VimSurround.Passage($0, in: b, file: editor.fileID, replica: project)
        }
        guard held.count == spans.count else {
            clear()
            return
        }
        passages = held
        surround = input
    }
    private func readSurround(_ action: VimSurround.Input.Action, input: VimSurround.Input) {
        switch action {
        case .more: return
        case .cancel: clear()
        case .target(let name, let count, let custom):
            let b = buffer
            let at = b.point(editor.selectedRange().location)
            let edges: VimSurround.Edges?
            if let custom {
                edges = VimSurround.customTarget(custom, in: b, at: at, count: count, pairs: editor.pairs)
            } else {
                edges = VimSurround.target(name, in: b, pairs: editor.pairs, at: at, count: count)
            }
            guard let edges else {
                clear()
                notify("No matching surround")
                return
            }
            if op == "d" && edges.left.length == 0 && edges.right.length == 0 {
                clear()
                return
            }
            beginSurround(edges, input: input)
            if op == "d" { finishSurround(.empty, input: input) }
        case .wrap(let wrapper): finishSurround(wrapper, input: input)
        }
    }
    private func finishSurround(_ wrapper: VimSurround.Wrapper, input: VimSurround.Input) {
        defer { clear() }
        let b = buffer
        guard let project, !passages.isEmpty else { return }
        var edits = [SourceEdit]()
        var at = 0
        for (i, passage) in passages.enumerated() {
            guard let edges = passage.resolve(in: b, file: editor.fileID, replica: project) else {
                notify("Surround cancelled because a delimiter changed")
                return
            }
            let end = input.fromInsert ? wrapper.right + config.surroundTail : wrapper.right
            let plan = VimSurround.plan(
                edges, wrapper: .init(wrapper.left, end), style: input.style, extraSpace: input.extraSpace, in: b,
                indent: options.indent)
            if i == 0 { at = input.fromInsert ? plan.inside : edges.left.location }
            edits += plan.edits
        }
        if mode == .visualBlock { saveVisualMarks() }
        moving = true
        let accepted = editor.applyEdits(edits, cursor: at)
        moving = false
        guard accepted else { return }
        if input.fromInsert {
            inserting = nil
        } else {
            if !replaying && !mode.selecting { lastChange = Change(keys: strokes, isSurround: true) }
            mode = .normal
        }
        desiredColumn = nil
        move(at)
    }

    private func findChar(_ key: String, _ ch: String, repeating: Bool) {
        let forward = key == "f" || key == "t"
        guard
            let target = buffer.find(
                ch, from: head, forward: forward, till: key.lowercased() == "t", count: count, repeating: repeating)
        else {
            failedMotion()
            return
        }
        desiredColumn = nil
        finishMotion(target, inclusive: forward)
    }
    private func motion(_ key: String) {
        let b = buffer
        let line = b.row(head)
        let n = count
        var target = head
        var linewise = false
        var inclusive = false
        let retainColumn = ["j", "k", "<Up>", "<Down>", "<C-u>", "<C-d>", "<C-f>", "<C-b>"].contains(key)
        if !retainColumn { desiredColumn = nil }
        switch key {
        case "h", "<Left>", "<BS>", "<C-h>": target = b.step(head, -n)
        case "l", "<Right>", " ": target = b.step(head, n)
        case "0", "<Home>": target = b.begin(line)
        case "^": target = b.first(line)
        case "$", "<End>":
            target = b.last(line + n - 1)
            desiredColumn = Int.max
            inclusive = target < b.end(line + n - 1)
        case "g_":
            target = b.last(line + n - 1)
            while target > b.begin(line + n - 1) && b.kind(target) == 0 { target = b.previous(target) }
            inclusive = true
        case "|": target = b.atColumn(n - 1, line: line, tab: options.tabStop)
        case "<C-u>", "<C-d>", "<C-f>", "<C-b>":
            let direction = ["<C-d>", "<C-f>"].contains(key) ? 1 : -1
            let half = ["<C-d>", "<C-u>"].contains(key)
            let rows = editor.vimVisibleRows
            if half && hasCount { halfPageCount = n }
            let distance = half ? (halfPageCount ?? max(1, rows / 2)) : n * max(1, rows - 2)
            guard let before = editor.position(head) else {
                clear()
                return
            }
            pageColumn = pageColumn ?? before.minX
            target = b.point(
                editor.vimDisplayLine(from: head, direction: direction, count: distance, x: pageColumn))
            if op.isEmpty, let after = editor.position(target) {
                move(target, scroll: false)
                editor.vimScroll.page(from: before, to: after, animated: options.smoothScroll)
                clear()
                return
            }
            linewise = true
        case "j", "k", "<Up>", "<Down>":
            let direction = ["j", "<Down>"].contains(key) ? 1 : -1
            let dest = max(0, min(b.lastRow, line + direction * n))
            if dest == line && (!op.isEmpty || !playing.isEmpty) {
                failedMotion()
                return
            }
            let column = desiredColumn ?? b.column(head, tab: options.tabStop)
            desiredColumn = column
            target = b.atColumn(column, line: dest, tab: options.tabStop)
            linewise = true
        case "gj", "gk":
            target = editor.vimDisplayLine(from: head, direction: key == "gj" ? 1 : -1, count: n)
        case "+", "<CR>", "-", "_":
            target = b.first(line + (key == "-" ? -n : key == "_" ? n - 1 : n))
            linewise = true
        case "gg", "G":
            target = b.first(hasCount ? n - 1 : key == "G" ? b.lastRow : 0)
            linewise = true
        case "%":
            if hasCount {
                guard n <= 100 else {
                    clear()
                    return
                }
                target = b.first(max(0, ((b.lastRow + 1) * n + 99) / 100 - 1))
                linewise = true
            } else {
                guard let pair = editor.pairs.jump(at: head, before: b.end(line)) else {
                    failedMotion()
                    return
                }
                let mate = pair.other(at: head)
                // Multi-character TeX commands are indivisible endpoints for
                // operators. A plain jump always lands on the backslash.
                if !op.isEmpty && (NSLocationInRange(head, pair.open) || NSLocationInRange(head, pair.close)) {
                    apply(pair.outside)
                    return
                }
                target = mate.location
                if mode == .visual || !op.isEmpty {
                    if mode == .visual && head == anchor {
                        if NSLocationInRange(head, pair.open) { anchor = pair.open.location }
                        if NSLocationInRange(head, pair.close) { anchor = b.previous(NSMaxRange(pair.close)) }
                    }
                    if target > head { target = b.previous(NSMaxRange(mate)) }
                }
                inclusive = true
            }
        case "{", "}": target = b.paragraph(from: head, direction: key == "}" ? 1 : -1, count: n)
        default:
            if op == "c" && (key == "w" || key == "W") && b.kind(head) > 0 {
                if n == 1 && b.kind(head, wide: key == "W") != b.kind(b.next(head), wide: key == "W") {
                    target = head
                } else {
                    target = b.word(key == "w" ? "e" : "E", from: head, count: n)
                }
                inclusive = true
            } else {
                target = b.word(key, from: head, count: n)
                inclusive = ["e", "E", "ge", "gE"].contains(key)
                if !op.isEmpty && (key == "w" || key == "W") && target > b.end(line) && n == 1 && head < b.end(line)
                {
                    target = b.end(line)
                }
            }
        }
        if !playing.isEmpty, target == head, !inclusive,
            ["h", "l", "w", "W", "b", "B", "<Left>", "<Right>", "<BS>", " "].contains(key)
        {
            failedMotion()
            return
        }
        if ["gg", "G", "%", "{", "}"].contains(key), target != head { rememberJump() }
        finishMotion(target, inclusive: inclusive, linewise: linewise)
    }
    private func finishMotion(_ target: Int, inclusive: Bool = false, linewise: Bool = false) {
        let b = buffer
        if op.isEmpty {
            move(target)
            clear()
        } else if linewise {
            apply(b.lineRange(b.row(head), b.row(target)), linewise: true)
        } else {
            let start = min(head, target)
            let end = max(head, target)
            let stop = inclusive ? b.next(end) : end
            if stop == start {
                clear()
                return
            }
            apply(NSRange(location: start, length: stop - start))
        }
    }

    private func startOperator(_ command: String) {
        guard op.isEmpty else {
            clear()
            return
        }
        op = command
        if mode.selecting {
            apply(editor.selectedRange(), linewise: mode == .visualLine)
        } else {
            priorCount = count
            digits = ""
        }
    }

    private func store(_ value: String, linewise: Bool) {
        if register == "_" || value.isEmpty { return }
        let clip = Clip(value: value, linewise: linewise)
        registers[""] = clip
        if op == "y" { registers["0"] = clip }
        if !register.isEmpty { registers[register] = clip }
        if register == "+" || register == "*" || (register.isEmpty && options.clipboard) {
            #if os(Linux) || os(Windows)
            editor.copy(value)
            #else
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
            #endif
        }
    }
    private func apply(_ range: NSRange, linewise: Bool = false) {
        if mode.selecting { saveVisualMarks() }
        let b = buffer
        guard NSMaxRange(range) <= b.length else {
            clear()
            return
        }
        let first = b.row(range.location)
        let last = b.row(range.length > 0 ? NSMaxRange(range) - 1 : range.location)
        if op == "ys" || op == "yS" {
            let style: VimSurround.Style = op == "yS" ? .indented : mode == .visualLine ? .lines : .inline
            var start = range.location
            var end = NSMaxRange(range)
            if linewise {
                start = b.first(first)
                end = b.end(last)
            } else if !mode.selecting && (strokes.last == "w" || strokes.last == "W")
                && strokes.dropLast().last != "a"
            {
                while end > start && b.kind(b.previous(end)) == 0 { end = b.previous(end) }
            }
            beginSurround(
                VimSurround.Edges(wrapping: NSRange(location: start, length: max(0, end - start))),
                input: .init(style: style))
            return
        }
        let before = b.text.substring(with: range)
        switch op {
        case "y", "d", "c":
            let clip = linewise && before.last?.isNewline != true ? before + b.newline : before
            store(clip, linewise: linewise)
            if op == "y" {
                let position = mode.selecting ? range.location : head
                mode = .normal
                move(position)
                clear()
            } else if op == "c" {
                let target = linewise ? b.lineRange(first, last, includeBreak: false) : range
                let pad = linewise && options.autoIndent ? b.indent(first) : ""
                insert(at: target.location + pad.utf16.count, replacing: target, with: pad)
            } else {
                var target = range
                if linewise && NSMaxRange(range) == b.length && before.last?.isNewline != true && first > 0 {
                    let start = b.end(first - 1)
                    target = NSRange(location: start, length: b.length - start)
                }
                guard target.length > 0 else {
                    clear()
                    return
                }
                edit(target, with: "", at: target.location)
                if linewise { move(buffer.first(buffer.row(editor.selectedRange().location))) }
            }
        case "<", ">", "gc":
            let target = b.lineRange(first, last, includeBreak: false)
            var lines = (first...last).map { b.slice(b.begin($0), b.end($0)) }
            let strip = lines.allSatisfy { $0.trimmingCharacters(in: .whitespaces).hasPrefix("%") || $0.isEmpty }
            let width = min(32, mode.selecting ? count : 1)
            for i in lines.indices where !lines[i].isEmpty {
                let pad = b.indent(first + i)
                switch op {
                case ">":
                    lines[i] = String(repeating: options.indent, count: width) + lines[i]
                case "<":
                    for _ in 0..<width {
                        if lines[i].hasPrefix("\t") {
                            lines[i].removeFirst()
                        } else {
                            let remove = lines[i].prefix(options.shiftWidth).prefix(while: { $0 == " " }).count
                            lines[i].removeFirst(remove)
                        }
                    }
                default:
                    let content = lines[i].dropFirst(pad.count)
                    lines[i] =
                        pad + (strip ? String(content.dropFirst(content.hasPrefix("% ") ? 2 : 1)) : "% " + content)
                }
            }
            edit(target, with: lines.joined(separator: b.newline), at: target.location)
            move(buffer.first(first))
        case "gu", "gU", "g~":
            let changed: String
            if op == "gu" {
                changed = before.lowercased()
            } else if op == "gU" {
                changed = before.uppercased()
            } else {
                changed = before.map { $0.isUppercase ? $0.lowercased() : $0.uppercased() }.joined()
            }
            let target = range.location + (strokes.last == "~" && !mode.selecting ? changed.utf16.count : 0)
            edit(range, with: changed, at: target)
        default: clear()
        }
        desiredColumn = nil
    }
    private func put(after: Bool) {
        let b = buffer
        var clip = registers[register == "\"" ? "" : register]
        if register == "+" || register == "*" || (register.isEmpty && options.clipboard) {
            #if os(Linux) || os(Windows)
            let clipboard = editor.paste()
            #else
            let clipboard = NSPasteboard.general.string(forType: .string)
            #endif
            if let value = clipboard {
                clip = Clip(value: value, linewise: value.last?.isNewline == true)
            } else {
                clip = nil
            }
        }
        guard let clip, !clip.value.isEmpty, clip.value.utf8.count <= 4 * 1024 * 1024 / count else {
            clear()
            notify("The register is empty or the paste is too large.")
            return
        }
        var value = String(repeating: clip.value, count: count)
        if mode.selecting {
            let range = editor.selectedRange()
            if mode == .visualLine && value.last?.isNewline != true && NSMaxRange(range) != b.length {
                value += b.newline
            }
            edit(range, with: value, at: range.location)
        } else if clip.linewise {
            let line = b.row(head)
            let slot = after && b.length > 0 ? NSMaxRange(b.lineRange(line, line)) : b.begin(line)
            let needsBreak = after && slot == b.length && slot > 0 && b.text.character(at: slot - 1) != 10
            if needsBreak {
                if value.last?.isNewline == true { value.removeLast() }
                value = b.newline + value
            }
            edit(
                NSRange(location: slot, length: 0), with: value, at: slot + (needsBreak ? b.newline.utf16.count : 0)
            )
            move(buffer.first(buffer.row(head)))
        } else {
            let slot = after ? min(b.next(head), b.end(b.row(head))) : head
            let cursor =
                value.contains(where: \.isNewline)
                ? slot : slot + value.utf16.count - (value.last.map { String($0).utf16.count } ?? 0)
            edit(NSRange(location: slot, length: 0), with: value, at: cursor)
        }
    }
    private func join() {
        let b = buffer
        let first = b.row(mode.selecting ? min(head, anchor) : head)
        let last = min(b.lastRow, mode.selecting ? b.row(max(head, anchor)) : first + max(1, count - 1))
        guard first < last else {
            clear()
            return
        }
        var value = b.slice(b.begin(first), b.end(first))
        let cursor = b.end(first)
        for next in (first + 1)...last {
            let rest = b.slice(b.first(next), b.end(next))
            if !value.isEmpty && !rest.isEmpty && value.last?.isWhitespace == false && !rest.hasPrefix(")") {
                value += " "
            }
            value += rest
        }
        edit(b.lineRange(first, last, includeBreak: false), with: value, at: cursor)
    }

    private func promptKey(_ key: String) {
        switch key {
        case "<BS>", "<C-h>":
            prompt.removeLast()
            if prompt.isEmpty { clear() }
        case "<C-u>": prompt = String(prompt.prefix(1))
        case "<C-w>":
            while prompt.count > 1 && prompt.last?.isWhitespace == true { prompt.removeLast() }
            while prompt.count > 1 && prompt.last?.isWhitespace == false { prompt.removeLast() }
        case "<CR>":
            let type = prompt.first
            let body = String(prompt.dropFirst())
            if type == ":" {
                clear()
                command(body.trimmingCharacters(in: .whitespaces))
            } else {
                let pattern = body.isEmpty ? search?.pattern ?? "" : body
                if pattern.isEmpty {
                    clear()
                    return
                }
                search = (pattern, type == "/", false)
                searchFor(pattern, forward: type == "/", word: false)
            }
        default: if key.count == 1 && prompt.utf16.count < 1024 { prompt += key }
        }
    }

    private func searchFor(_ pattern: String, forward: Bool, word: Bool) {
        let b = buffer
        var flags: NSString.CompareOptions = forward ? [.literal] : [.literal, .backwards]
        if options.ignoreCase && (!options.smartCase || !pattern.contains(where: \.isUppercase)) {
            flags.insert(.caseInsensitive)
        }
        func find(_ start: Int, _ stop: Int) -> Int? {
            var a = start
            var z = stop
            while a < z {
                let hit = b.text.range(of: pattern, options: flags, range: NSRange(location: a, length: z - a))
                if hit.location == NSNotFound || hit.length == 0 { break }
                if !word
                    || ((hit.location == 0 || b.kind(b.previous(hit.location)) != 1)
                        && b.kind(NSMaxRange(hit)) != 1)
                {
                    return hit.location
                }
                if forward { a = NSMaxRange(hit) } else { z = hit.location }
            }
            return nil
        }
        var result = head
        for _ in 0..<count {
            let at = forward ? b.next(result) : result
            let found = forward ? (find(at, b.length) ?? find(0, b.length)) : (find(0, at) ?? find(0, b.length))
            guard let found else {
                stopMacro("Pattern not found")
                clear()
                return
            }
            result = found
        }
        desiredColumn = nil
        if result != head { rememberJump() }
        finishMotion(result)
        if let match = search, match.pattern == pattern && mode == .normal && !replaying {
            let range = NSRange(location: result, length: pattern.utf16.count)
            if NSMaxRange(range) <= buffer.length { editor.showFindIndicator(for: range) }
        }
    }

    private func rememberJump() {
        guard let project, op.isEmpty else { return }
        let offset = mode.selecting ? head : editor.selectedRange().location
        project.vimMarks.set("'", at: offset, in: project)
    }
    private func saveVisualMarks() {
        guard let project, mode.selecting else { return }
        var sel = editor.selectedRange()
        if mode == .visualBlock, let last = editor.selectedRanges.last { sel = NSUnionRange(sel, last.rangeValue) }
        guard sel.length > 0, NSMaxRange(sel) <= buffer.length else { return }
        project.vimMarks.set("<", at: sel.location, in: project)
        project.vimMarks.set(">", at: buffer.previous(NSMaxRange(sel)), in: project)
    }
    func goToMark(_ name: String, linewise: Bool, remember: Bool = true) {
        guard let project, let hit = project.vimMarks.get(name, in: project) else {
            notify("Mark \(name) is not set")
            clear()
            return
        }
        if hit.file != editor.fileID && (mode.selecting || !op.isEmpty) {
            notify("A selection must stay in one file")
            clear()
            return
        }
        if remember { rememberJump() }
        if hit.file != editor.fileID { project.select(hit.file) }
        guard editor.fileID == hit.file else {
            clear()
            return
        }
        desiredColumn = nil
        let target = linewise ? buffer.first(buffer.row(hit.offset)) : buffer.point(hit.offset)
        finishMotion(target, linewise: linewise)
    }
    private func adjacentMark(forward: Bool, linewise: Bool) {
        guard let project else {
            clear()
            return
        }
        let b = buffer
        func coordinate(_ n: Int) -> Int { linewise ? b.row(n) : n }
        let here = coordinate(head)
        let candidates = project.vimMarks.locations(in: project, filter: VimMarks.lower)
        let next = Set(candidates.map { coordinate($0.offset) }).filter { forward ? $0 > here : $0 < here }
            .sorted(by: forward ? (<) : (>))
        guard next.count >= count else {
            clear()
            return
        }
        let at = next[count - 1]
        rememberJump()
        finishMotion(linewise ? b.first(at) : at, linewise: linewise)
    }
    private func markCommand(_ value: String, project p: Project) -> Bool {
        let words = value.split(maxSplits: 1, whereSeparator: \.isWhitespace)
        let verb = words.first.map(String.init) ?? ""
        let args = words.count > 1 ? words[1].trimmingCharacters(in: .whitespaces) : ""
        switch verb {
        case "ma", "mark":
            if !VimMarks.named(args) {
                notify("Use :mark followed by a letter")
            } else {
                p.vimMarks.set(args, at: editor.selectedRange().location, in: p)
            }
        case "marks":
            guard let filter = VimMarks.expand(args) else {
                notify("Invalid marks")
                return true
            }
            p.vimMarks.filter = filter
            p.sheet = .marks
        case "delm", "delmarks":
            guard !args.isEmpty, let names = VimMarks.expand(args) else {
                notify("Use :delmarks a or :delmarks a-z")
                return true
            }
            p.vimMarks.remove(names, file: p.activeID)
        case "delm!", "delmarks!":
            p.vimMarks.remove(VimMarks.lower, file: p.activeID)
        default:
            if value.count == 2 && value.first == "'" {
                goToMark(String(value.suffix(1)), linewise: true)
            } else {
                return false
            }
        }
        return true
    }

    private func command(_ value: String) {
        guard let p = project else { return }
        if let line = Int(value), line > 0 {
            rememberJump()
            move(buffer.first(line - 1))
            return
        }
        if markCommand(value, project: p) { return }
        switch value {
        case "w", "write": p.saveNow()
        case "q", "quit", "wq", "x":
            guard playing.isEmpty else {
                stopMacro("A macro can’t close a paper")
                return
            }
            // Flush Coset's journal first. A failed save keeps the view open.
            let file = editor.fileID
            p.saveNow { [weak p] in
                guard let p, p.activeID == file else { return }
                if p.openIDs.count > 1 { p.closeTab(file) } else { p.window?.performClose(nil) }
            }
        case "build", "make": p.build(full: true)
        case "undo", "u": run("u")
        case "redo": run("<C-r>")
        case "set": notify("Use Settings → Vim Mode to manage your vimrc files.")
        case "reload", "vimreload":
            settings.reload(force: true)
            notify(
                settings.issues.isEmpty
                    ? "Vim configuration reloaded" : "Check Vim settings for configuration warnings.")
        case "help":
            #if os(Linux) || os(Windows)
            editor.showGuide()
            #else
            CosetApp.shared.showGuide()
            #endif
        case "$": move(buffer.first(buffer.lastRow))
        case "": return
        default:
            if value.hasPrefix("set ") {
                var changed = options
                for item in value.dropFirst(4).split(whereSeparator: \.isWhitespace) {
                    guard changed.set(String(item)) else {
                        notify("Unsupported option “\(item)”")
                        return
                    }
                }
                overrides = changed
                editor.configure()
            } else {
                notify("Unsupported Vim command “\(value.prefix(32))”")
            }
        }
    }
}
