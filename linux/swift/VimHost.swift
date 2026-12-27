import Foundation
#if os(Windows)
import ucrt
#else
import Glibc
#endif

struct VimKeyEvent {
    enum Modifier { case shift, command, option, control }
    var modifierFlags = Set<Modifier>()
    let key: String
    init(_ input: JSON) {
        key = input.str("key")
        if input.flag("shift") { modifierFlags.insert(.shift) }
        if input.flag("control") { modifierFlags.insert(.control) }
        if input.flag("alt") { modifierFlags.insert(.option) }
        if input.flag("meta") { modifierFlags.insert(.command) }
    }
}

/// These callbacks are synchronous on the window thread only. The Swift
/// commands see the replica *after* each edit, even inside a recorded macro.
public typealias QtVimCall = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<CChar>) -> UnsafePointer<CChar>?

private final class QtPort {
    let owner: UnsafeMutableRawPointer
    let invoke: QtVimCall
    init(_ owner: UnsafeMutableRawPointer, _ callback: @escaping QtVimCall) {
        self.owner = owner
        invoke = callback
    }
    @discardableResult func send(_ op: String, _ data: JSON = [:]) -> JSON {
        var request = data
        request["do"] = op
        guard let bytes = try? JSONSerialization.data(withJSONObject: request) else { return [:] }
        return String(decoding: bytes, as: UTF8.self)
            .withCString { text -> JSON in
                guard let reply = invoke(owner, text) else { return [:] }
                return (try? parseJSON(Data(bytes: reply, count: strlen(reply)))) ?? [:]
            }
    }
}

final class VimUndoGroup {
    unowned let source: VimSource
    init(_ source: VimSource) { self.source = source }
    var isUndoing = false, isRedoing = false
    var groupingLevel = 0
    var canUndo: Bool { source.port.send("history").flag("undo") }
    var canRedo: Bool { source.port.send("history").flag("redo") }
    func beginUndoGrouping() {
        groupingLevel += 1
        if groupingLevel == 1 { source.port.send("begin") }
    }
    func endUndoGrouping() {
        guard groupingLevel > 0 else { return }
        groupingLevel -= 1
        if groupingLevel == 0 { source.port.send("end") }
    }
    func undo() {
        isUndoing = true
        source.mutate("undo")
        isUndoing = false
    }
    func redo() {
        isRedoing = true
        source.mutate("redo")
        isRedoing = false
    }
}

final class VimScroll {
    unowned let source: VimSource
    init(_ source: VimSource) { self.source = source }
    func stop(finish: Bool = false) { source.port.send("stopScroll", ["finish": finish]) }
    func retarget(to at: Int) { source.port.send("retarget", ["start": at]) }
    func page(from: CGRect, to: CGRect, animated: Bool) {
        source.port.send("page", ["y": Double(from.minY), "dy": Double(to.minY - from.minY), "animate": animated])
    }
}

final class VimProject: SourcePositions {
    enum Panel { case marks }
    unowned let source: VimSource
    var vimMarks: VimMarks
    let vimStatus = VimStatus()
    init(_ source: VimSource, _ key: String) {
        self.source = source
        vimMarks = VimMarks(defaults: DesktopStorage.defaults, projectKey: key)
    }
    private var port: QtPort { source.port }
    var activeID: String { source.fileID }
    var openIDs: [String] { port.send("tabs")["ids"] as? [String] ?? [source.fileID] }
    var active: ProjectFile? { file(activeID) }
    var activeText: String { source.value }
    var sheet: Panel? { didSet { if sheet == .marks { port.send("marks", ["items": marks(vimMarks.filter)]) } } }
    var references: VimProject { self }
    var window: VimProject? { self }
    var suggesting: Bool { port.send("access").flag("suggesting") }
    var masterID: String { port.send("access").str("master") }
    var reviewView: ReviewView { port.send("access").flag("show") ? .suggestions : .original }
    var files: [ProjectFile] { port.send("manifest").array("files").map(ProjectFile.init) }
    var sources: [String: String] {
        Dictionary(uniqueKeysWithValues: port.send("paper").array("files").map { ($0.str("id"), $0.str("source")) })
    }
    var reviewTexts: [String: ReviewText] {
        let data = port.send("paper")
        return Dictionary(
            uniqueKeysWithValues: data.array("files")
                .compactMap { f -> (String, ReviewText)? in
                    guard !f.array("rows").isEmpty else { return nil }
                    return (
                        f.str("id"),
                        Reviews.projection(f.str("source"), rows: f.array("rows"), user: data.str("name"))
                    )
                })
    }
    func marks(_ filter: String) -> [JSON] {
        vimMarks.locations(in: self, filter: filter).map { ["key": $0.name, "id": $0.file, "start": $0.offset] }
    }
    func file(_ id: String) -> ProjectFile? { files.first { $0.id == id } }
    func visibleSource(_ id: String) -> String? {
        id == activeID ? activeText : port.send("text", ["id": id])["text"] as? String
    }
    func anchor(_ id: String, _ range: NSRange) -> AnchorPair? {
        var req = wireRange(range)
        req["id"] = id
        let result = port.send("mark", req)
        return result["a"] == nil ? nil : AnchorPair(result)
    }
    func resolve(_ id: String, _ mark: AnchorPair?) -> NSRange? {
        guard let mark, let bytes = try? JSONEncoder().encode(mark), var req = try? parseJSON(bytes) else {
            return nil
        }
        req["id"] = id
        let result = port.send("resolve", req)
        return result["start"] == nil ? nil : wireRange(result)
    }
    func replacementChanged() { port.send("replacing", ["active": source.session.awaitingReplacement]) }
    func notify(_ text: String) { port.send("feedback", ["text": text]) }
    func dismiss() { port.send("dismiss") }
    func definition() { source.mutate("definition") }
    func back() { source.mutate("back") }
    func select(_ id: String) { source.mutate("open", ["id": id]) }
    func build(full: Bool) { port.send("typeset", ["full": full]) }
    func saveNow(_ callback: (() -> Void)? = nil) {
        port.send("save")
        // The Qt host queues closure until the service acknowledges the flush.
        callback?()
    }
    func closeTab(_ id: String) { port.send("close", ["id": id]) }
    func performClose(_ sender: Any?) { port.send("closeWindow") }
    func handle(_ event: VimKeyEvent) -> Bool {
        guard source.session.mode == .insert else { return false }
        let result = source.mutate("picker", ["key": event.key])
        return result.flag("handled")
    }
}

final class VimSource {
    fileprivate let port: QtPort
    var project: VimProject?
    lazy var history = VimUndoGroup(self)
    lazy var vimScroll = VimScroll(self)
    lazy var session = VimSession(self)
    var fileID = "", value = ""
    var starts = [0]
    var isEditable = false, marked = false
    var selectedRanges = [NSValue]()
    var selection = NSRange(location: 0, length: 0)
    var needsDisplay = false
    private var parsed: TeXPairs?
    var pairs: TeXPairs {
        if let parsed { return parsed }
        let next = TeXPairs(value)
        parsed = next
        return next
    }
    var textStorage: VimSource? { self }
    var mutableString: NSString { value as NSString }
    enum Alignment { case downstream }
    fileprivate init(_ port: QtPort) { self.port = port }

    func update(_ data: JSON) {
        if let file = data["id"] as? String { fileID = file }
        if let next = data["text"] as? String, !next.sameSource(as: value) {
            value = next
            parsed = nil
            starts = [0]
            for (i, u) in next.utf16.enumerated() where u == 10 { starts.append(i + 1) }
        }
        if data["start"] != nil {
            selection = wireRange(data)
            if session.mode != .visualBlock { selectedRanges = [NSValue(range: selection)] }
        }
        if let editable = data["editable"] as? Bool { isEditable = editable }
        marked = data.flag("preedit")
    }

    @discardableResult func mutate(_ operation: String, _ args: JSON = [:]) -> JSON {
        let result = port.send(operation, args)
        update(result)
        return result
    }
    func selectedRange() -> NSRange { selection }
    func setSelectedRange(_ range: NSRange) {
        guard range.location >= 0, NSMaxRange(range) <= value.utf16.count else { return }
        selection = range
        selectedRanges = [NSValue(range: range)]
        port.send("select", wireRange(range))
    }
    func setSelectedRanges(_ all: [NSValue], affinity: Alignment, stillSelecting: Bool) {
        selectedRanges = all
        selection = all.first?.rangeValue ?? selection
        port.send("block", ["ranges": all.map { wireRange($0.rangeValue) }])
    }
    func scrollRangeToVisible(_ range: NSRange) { port.send("visible", wireRange(range)) }
    func showFindIndicator(for r: NSRange) { port.send("found", wireRange(r)) }
    func scheduleMapping(_ time: Int) { port.send("timer", ["delay": time]) }
    func hasMarkedText() -> Bool { marked }
    func configure() { needsDisplay = true }
    func showGuide() { port.send("help") }
    func clearFields() { port.send("clearFields") }
    func copy(_ text: String) { port.send("copy", ["text": text]) }
    func paste() -> String? { port.send("paste")["text"] as? String }
    func position(_ at: Int) -> CGRect? {
        let p = port.send("position", ["start": at])
        guard p["y"] != nil else { return nil }
        return CGRect(x: p.int("x"), y: p.int("y"), width: p.int("w"), height: p.int("h"))
    }
    var vimVisibleRows: Int { max(1, port.send("height").int("rows")) }
    func vimScroll(to at: Int, align: String) { port.send("align", ["start": at, "align": align]) }
    func vimDisplayLine(from offset: Int, direction: Int, count: Int, x: CGFloat? = nil) -> Int {
        var query: JSON = ["start": offset, "direction": direction, "count": count]
        if let x { query["x"] = Int(x) }
        return port.send("displayLine", query)["start"] as? Int ?? offset
    }
    static func plainReturn(_ input: VimKeyEvent) -> Bool { input.key == "<CR>" && input.modifierFlags == [.shift] }
    func handleField(_ input: VimKeyEvent) -> Bool {
        guard input.key == "<Tab>", !input.modifierFlags.contains(.control) else { return false }
        return stepField(back: input.modifierFlags.contains(.shift), replay: false)
    }
    func stepField(back: Bool, replay: Bool) -> Bool {
        if !mutate("field", ["back": back]).flag("ok") { return false }
        if !replay { session.recordField(back: back) }
        return true
    }
    func linkedEnvironment(at: Int) -> EnvironmentLink? {
        guard let pair = pairs.match(at: at) else { return nil }
        return EnvironmentLink.locate(at: pair.open.location, in: mutableString, pairs: pairs)
    }
    func expansion(_ slot: CommandSlot, choice: CommandChoice) -> CommandSlot.Expansion {
        slot.expansion(choice, indent: session.options.indent)
    }
    func insertCompletion(_ slot: CommandSlot, choice: CommandChoice, replay: Bool) -> Bool {
        let next = expansion(slot, choice: choice)
        guard
            mutate("completion", ["edit": next.edit.payload, "caret": next.caret, "fields": next.fields]).flag("ok")
        else { return false }
        session.completedCommand(slot, choice: choice, insertion: next, replay: replay)
        return true
    }
    func replace(_ range: NSRange, with text: String, select: NSRange? = nil) {
        let at = select?.location ?? range.location + text.utf16.count
        let change = SourceEdit(range, text)
        if mutate("completion", ["edit": change.payload, "caret": at]).flag("ok") {
            session.didEdit(range: range, replacement: text)
        }
    }
    func applyEdits(_ changes: [SourceEdit], cursor: Int) -> Bool {
        let data: JSON = ["caret": cursor, "files": [["id": fileID, "edits": changes.map(\.payload)] as JSON]]
        return mutate("completion", data).flag("ok")
    }
    func insertText(_ value: String, replacementRange: NSRange) { replace(replacementRange, with: value) }
    func insertSourceLine(plain: Bool) { mutate("line", ["plain": plain]) }
    func insertNewline(_ sender: Any?) { insertSourceLine(plain: false) }
    func insertTab(_ sender: Any?) { mutate("literal", ["key": "tab"]) }
    func moveLeft(_ sender: Any?) { mutate("literal", ["key": "left"]) }
    func moveRight(_ sender: Any?) { mutate("literal", ["key": "right"]) }
    func moveUp(_ sender: Any?) { mutate("literal", ["key": "up"]) }
    func moveDown(_ sender: Any?) { mutate("literal", ["key": "down"]) }
    func moveToBeginningOfLine(_ sender: Any?) { mutate("literal", ["key": "home"]) }
    func moveToEndOfLine(_ sender: Any?) { mutate("literal", ["key": "end"]) }
    func deleteBackward(_ sender: Any?) { mutate("literal", ["key": "backspace"]) }
    func deleteForward(_ sender: Any?) { mutate("literal", ["key": "delete"]) }
}

// Preferences are available before a paper is open. The Qt main thread
// owns both settings changes and VimSession callbacks.
enum VimPreferences {
    static func call(_ v: JSON) throws -> JSON {
        let saved = VimSettings.shared
        if let enabled = v["enabled"] as? Bool { saved.activate(enabled) }
        if v.flag("personal") { try saved.addPersonal() }
        if v.flag("reload") { saved.reload(force: true) }
        if let paths = v["paths"] as? [String] { saved.add(paths.map { URL(fileURLWithPath: $0) }) }
        if let f = saved.files.first(where: { $0.path == v.str("file") }) {
            if v.flag("remove") { saved.remove(f) } else { saved.set(f, enabled: v.flag("use")) }
        }
        DesktopStorage.defaults.synchronize()
        let files = saved.files.map { f -> JSON in
            ["path": f.path, "name": f.shortPath, "use": f.enabled, "issues": saved.issues[f.id] ?? []]
        }
        return ["enabled": saved.enabled, "files": files, "personal": saved.personal.path]
    }
}

extension VimSource {
    func perform(_ v: JSON) throws -> JSON {
        let saved = VimSettings.shared
        let op = v.str("op")
        update(v)
        if let key = v["project"] as? String {
            session.reset()
            project = VimProject(self, key)
        }
        var result: JSON = [:]
        switch op {
        case "reset":
            session.reset()
            session.selectionChanged()
        case "settingsChanged":
            session.configure()
            session.selectionChanged()
        case "key": result["handled"] = session.handle(VimKeyEvent(v))
        case "timeout": session.flushMapping()
        case "leave": session.leaveFocus()
        case "selection": session.selectionChanged(remote: v.flag("remote"))
        case "edit":
            let t = v.obj("edit")
            session.didEdit(range: wireRange(t), replacement: t.str("text"))
            if let p = project, let a = p.anchor(fileID, NSRange(location: t.int("start"), length: 0)) {
                p.vimMarks.recordChange(file: fileID, start: a, end: p.anchor(fileID, selection))
            }
            session.selectionChanged()
        case "marks": result["items"] = project?.marks("") ?? []
        case "forget": project?.vimMarks.remove(v.str("name"), file: v.str("target"))
        case "completed":
            let before = v.str("before")
            let at = v.int("at")
            let key = v.str("choice")
            let choice = v.obj("item")
            let data = choice.obj("edit")
            let edit = SourceEdit(wireRange(data), data.str("text"))
            guard at <= before.utf16.count, at >= 0 else { break }
            let doc = TeXReferences(before)
            if let arg = doc.completion(at: at) {
                session.completedReference(arg, at: at, key: key, proposed: choice.flag("proposed"), edit: edit)
            } else if let slot = CommandSlot.find(doc, at: at, automatic: false) {
                let name = slot.kind == .command ? String(key.dropFirst()) : key
                let item = CommandChoice(
                    name: name, environment: slot.kind != .command, arguments: choice["arguments"] as? Int,
                    title: choice.str("title"), origin: choice.str("origin"), line: 0,
                    proposed: choice.flag("proposed"))
                session.completedCommand(
                    slot, choice: item, insertion: .init(edit: edit, caret: choice.int("caret")), replay: false)
            }
        default: break
        }
        let options = session.options
        result["mode"] = session.mode.rawValue
        result["enabled"] = saved.enabled
        result["input"] = project?.vimStatus.input ?? ""
        result["insert"] = session.mode == .insert
        result["allow"] = session.allowsReferenceCompletion
        result["relative"] = options.relativeNumber
        if let number = options.number { result["number"] = number }
        if let wrap = options.wrap { result["wrap"] = wrap }
        result["expand"] = options.expandTab
        result["tab"] = options.tabStop
        result["indent"] = options.shiftWidth
        result["autoindent"] = options.autoIndent
        return result
    }
}

@_cdecl("coset_vim_create")
public func vimCreate(_ owner: UnsafeMutableRawPointer, _ callback: @escaping QtVimCall) -> UnsafeMutableRawPointer
{
    Unmanaged.passRetained(VimSource(QtPort(owner, callback))).toOpaque()
}
@_cdecl("coset_vim_destroy")
public func vimDestroy(_ handle: UnsafeMutableRawPointer) {
    Unmanaged<VimSource>.fromOpaque(handle).release()
}
@_cdecl("coset_vim_call")
public func vimCall(_ handle: UnsafeMutableRawPointer, _ text: UnsafePointer<CChar>) -> UnsafeMutablePointer<CChar>?
{
    do {
        let adapter = Unmanaged<VimSource>.fromOpaque(handle).takeUnretainedValue()
        let input = try parseJSON(Data(bytes: text, count: strlen(text)))
        return try encodeReply(adapter.perform(input))
    } catch { return try? encodeReply(["error": error.localizedDescription]) }
}
