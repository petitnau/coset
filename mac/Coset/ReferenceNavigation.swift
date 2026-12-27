import AppKit
import Combine

/// One navigator per open paper. Only immutable source values and the
/// per-file scanner cache cross onto the serial queue.
final class ReferenceNavigation: ObservableObject {
    private weak var project: Project?
    private let queue = DispatchQueue(label: "studio.coset.references", qos: .userInitiated)
    private var cache = ReferenceIndex.Cache()
    private var generation = 0
    private var work: DispatchWorkItem?
    private var delayed = false
    private(set) var index: ReferenceIndex?
    private var master = ""
    private var branch = ""

    private struct Jump {
        let file: String
        let mark: AnchorPair?
        let inset: CGFloat?
        let origin: CGPoint
    }
    @Published private var jumps: [Jump] = []
    @Published private var future: [Jump] = []
    private enum Action { case typing, manual, definition, uses }
    private struct Request: Equatable {
        let file: String
        let action: Action
        let at: Int
        let selection: NSRange
    }
    private var request: Request?
    private var refreshing = false
    private var argument: ReferenceArgument?
    private var commandSlot: CommandSlot?
    private(set) var commandMatches = [CommandChoice]()
    private(set) var parameterMatches = [ParameterChoice]()
    private var rowCount: Int {
        if commandSlot != nil { return commandMatches.count }
        return argument?.isParameter == true ? parameterMatches.count : matches.count
    }
    private struct Commands {
        var slot: CommandSlot
        let matches: [CommandChoice]
        init?(_ doc: TeXReferences, request: Request, index: ReferenceIndex) {
            guard let slot = CommandSlot.find(doc, at: request.at, automatic: request.action == .typing) else {
                return nil
            }
            self.slot = slot
            matches = slot.choices(index.catalog)
        }
    }
    private var pendingAcceptance = false
    private(set) var matches: [ReferenceTarget] = []
    private(set) var selected: Int?
    private(set) var picker: ReferencePicker?
    var hasBack: Bool { !jumps.isEmpty }
    var hasForward: Bool { !future.isEmpty }
    @Published private(set) var report: ReferenceReport?
    @Published private(set) var checking = false
    @Published var focus: ReferenceKey?
    private var reportWork: DispatchWorkItem?
    private var reviewRequest = 0

    func reset() {
        dismiss()
        reviewRequest += 1
        hideReport()
        focus = nil
        jumps.removeAll()
        future.removeAll()
        generation += 1
        work?.cancel()
        work = nil
        index = nil
        if let project, !project.outline.isEmpty { project.outline.removeAll() }
        cache = ReferenceIndex.Cache()
    }

    /// Called by the same edit, projection and import paths as the outline.
    /// A remote edit may move a reference, but may never silently replace a
    /// choice that the writer was about to commit.
    func invalidate(_ p: Project, after delay: TimeInterval) {
        project = p
        if master != p.masterID || branch != p.liveID {
            reset()
            master = p.masterID
            branch = p.liveID
        }
        generation += 1
        work?.cancel()
        work = nil
        index = nil
        reportWork?.cancel()
        reportWork = nil
        if p.sidebar && (p.pane == .references || p.pane == .issues) && !checking { checking = true }
        if let prior = request {
            if prior.file != p.activeID || p.switchingBranch || p.checkoutBlocked {
                dismiss()
            } else if delay == 0, let editor = p.editor {
                // A definition command can be targeting a right click rather
                // than a caret. Never reinterpret that point after an edit.
                if prior.action == .definition || prior.action == .uses || argument == nil
                    || argument?.isParameter == true
                {
                    dismiss()
                } else {
                    let range = editor.selectedRange()
                    request = Request(file: p.activeID, action: prior.action, at: range.location, selection: range)
                    refreshing = true
                    pendingAcceptance = false
                }
            }
        }
        start(after: delay)
    }

    /// Refine package dependencies only for the exact document that compiled.
    /// This runs behind any outstanding typing request on the same worker.
    /// Never change the highlighted command under someone's finger.
    func compiled(with names: Set<String>) {
        guard let p = project, !master.isEmpty, !p.switchingBranch, !p.showingProposals,
            index?.catalog.installedPackages != names
        else { return }
        let input = ReferenceIndex.Input(
            master: master, files: p.files, sources: p.sources,
            proposals: p.reviewTexts, originalOnly: p.reviewView == .original, installedPackages: names)
        let revision = generation
        queue.async { [weak self, cache] in
            let verified = cache.build(input)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == revision, let p = self.project,
                    self.branch == p.liveID, self.master == p.masterID
                else { return }
                self.index = verified
                if let slot = self.commandSlot, let selected = self.selected,
                    self.commandMatches.indices.contains(selected),
                    !slot.choices(verified.catalog).contains(self.commandMatches[selected])
                {
                    self.dismiss()
                }
            }
        }
    }

    private func start(after delay: TimeInterval) {
        guard let p = project, !master.isEmpty, !p.switchingBranch else { return }
        let input = ReferenceIndex.Input(
            master: master, files: p.files, sources: p.sources,
            proposals: p.reviewTexts, originalOnly: p.reviewView == .original)
        let revision = generation
        let query = request?.action == .definition || request?.action == .uses ? nil : request
        let task = DispatchWorkItem { [weak self, cache] in
            let snapshot = cache.build(input, focus: query.map { ($0.file, $0.at) })
            let structure = PaperOutline.build(snapshot)
            // Typing can fan out over thousands of targets. Rank results on
            // the same worker, leaving just the visible rows for AppKit.
            var results: [ReferenceTarget]?
            var code: Commands?
            var parameters: [ParameterChoice]?
            if let query, let doc = snapshot.documents[query.file] {
                if let slot = doc.completion(at: query.at) {
                    if slot.isParameter {
                        parameters = ParameterChoice.matches(slot, at: query.at, file: query.file, in: snapshot)
                    } else {
                        results = snapshot.matches(slot.query(at: query.at), command: slot.command)
                    }
                } else {
                    code = Commands(doc, request: query, index: snapshot)
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == revision, let p = self.project,
                    self.branch == p.liveID, self.master == p.masterID
                else { return }
                self.work = nil
                self.index = snapshot
                if p.outline != structure { p.outline = structure }
                if self.request == query {
                    self.respond(prepared: results, commands: code, parameters: parameters)
                } else {
                    self.respond()
                }
                self.updateReport()
            }
        }
        delayed = delay != 0
        work = task
        queue.asyncAfter(deadline: .now() + delay, execute: task)
    }

    private func ask(_ request: Request) {
        self.request = request
        pendingAcceptance = false
        refreshing = false
        if index != nil {
            respond()
        } else if work == nil || delayed {
            work?.cancel()
            generation += 1
            start(after: 0)
        }
    }

    func dismiss() {
        picker?.removeFromSuperview()
        picker = nil
        selected = nil
        matches = []
        commandMatches = []
        parameterMatches = []
        commandSlot = nil
        argument = nil
        request = nil
        refreshing = false
        pendingAcceptance = false
    }

    func moved(to range: NSRange) {
        if let request, range != request.selection { dismiss() }
    }

    func typed(in editor: SourceView, at end: Int) {
        guard let p = project, p.active?.isTeX == true, p.activeID == editor.fileID,
            editor.vim.allowsReferenceCompletion, editor.isEditable, !editor.hasMarkedText(),
            let text = editor.textStorage?.mutableString,
            ReferenceArgument.possible(text, at: end, parameters: p.automaticCommands)
                || (p.automaticCommands && CommandSlot.parse(text, at: end, automatic: true) != nil)
        else {
            dismiss()
            return
        }
        // SourceView.replace updates the selection just after didChangeText.
        // The freshly invalidated snapshot arrives on the next main turn.
        ask(Request(file: editor.fileID, action: .typing, at: end, selection: NSRange(location: end, length: 0)))
    }

    func complete(in editor: SourceView) -> Bool {
        let range = editor.selectedRange()
        guard project?.active?.isTeX == true, editor.isEditable, editor.vim.allowsReferenceCompletion,
            !editor.hasMarkedText(), range.length == 0, let text = editor.textStorage?.mutableString,
            ReferenceArgument.possible(text, at: range.location)
                || CommandSlot.parse(text, at: range.location, automatic: false) != nil
                || index?.documents[editor.fileID]?.completion(at: range.location) != nil
        else { return false }
        ask(Request(file: editor.fileID, action: .manual, at: range.location, selection: range))
        return true
    }

    private var editor: SourceView? { project?.active?.isTeX == true ? sourceEditor : nil }

    private var sourceEditor: SourceView? {
        guard let p = project, !p.switchingBranch, !p.checkoutBlocked, p.layout != .paper,
            p.activeID == p.editor?.fileID, p.active?.isSource == true, p.sheet == nil,
            let editor = p.editor, !editor.hasMarkedText()
        else { return nil }
        return editor
    }

    func definition(at offset: Int? = nil) {
        guard let editor else { return }
        let range = editor.selectedRange()
        // Also let the writer inspect a candidate before inserting it.
        if offset == nil, let selected, let picker, picker.superview != nil,
            let argument, !argument.isParameter, matches.indices.contains(selected),
            index != nil, request?.selection == range,
            request?.action == .definition
                || index?.definitions(argument.key, command: argument.command).isEmpty == true
        {
            jump(to: matches[selected])
            return
        }
        dismiss()
        ask(Request(file: editor.fileID, action: .definition, at: offset ?? range.location, selection: range))
    }

    private func pdfReference(at offset: Int) -> ReferenceArgument? {
        guard let editor = sourceEditor,
            let arg = index?.documents[editor.fileID]?.argument(at: offset, forNavigation: true),
            !arg.key.isEmpty, !arg.isParameter, !TeXReferences.citations.contains(arg.command)
        else { return nil }
        return arg
    }

    func definitionInPDF(at offset: Int? = nil) {
        guard let p = project, let editor = sourceEditor else { return }
        guard let index else { p.notify("Updating references. Try the label again in a moment."); return }
        guard let arg = pdfReference(at: offset ?? editor.selectedRange().location) else {
            p.notify("Place the caret in a reference to a label.")
            return
        }
        let choices = index.definitions(arg.key, command: arg.command)
        guard !choices.isEmpty else { p.notify("No definition for “\(arg.key)” in this document."); return }
        guard choices.count == 1 else {
            p.notify("“\(arg.key)” has \(choices.count) definitions. Use Go to Definition to choose one.")
            return
        }
        guard let document = index.documents[editor.fileID], editor.matchesSource(document.text),
            valid(choices[0]) else { p.notify("The source changed. Choose the reference again."); return }
        dismiss()
        p.reading.showDefinition(choices[0])
    }

    func menuPDFDefinition(at offset: Int) -> NSMenuItem? {
        guard pdfReference(at: offset) != nil else { return nil }
        let item = NSMenuItem(title: "Show Definition in PDF", action: #selector(contextPDF(_:)), keyEquivalent: "")
        item.target = self
        item.tag = generation
        item.representedObject = offset
        return item
    }

    @objc private func contextPDF(_ item: NSMenuItem) {
        guard item.tag == generation, let offset = item.representedObject as? Int else {
            project?.notify("The source changed. Choose the reference again.")
            return
        }
        definitionInPDF(at: offset)
    }

    func menuDefinition(at offset: Int) -> NSMenuItem? {
        guard let editor, let arg = index?.documents[editor.fileID]?.argument(at: offset, forNavigation: true),
            !arg.key.isEmpty
        else { return nil }
        let item = NSMenuItem(title: "Go to Definition", action: #selector(contextJump(_:)), keyEquivalent: "")
        item.target = self
        item.tag = generation
        item.representedObject = offset
        return item
    }
    @objc private func contextJump(_ item: NSMenuItem) {
        guard item.tag == generation, let offset = item.representedObject as? Int else {
            project?.notify("The source changed. Choose the reference again.")
            return
        }
        definition(at: offset)
    }

    private func respond(
        prepared: [ReferenceTarget]? = nil, commands: Commands? = nil, parameters: [ParameterChoice]? = nil
    ) {
        guard let request, let index else { return }
        if request.action == .uses {
            dismiss()
            guard let editor = sourceEditor, request.file == editor.fileID,
                request.selection == editor.selectedRange(), let project
            else { return }
            guard let key = index.symbol(in: editor.fileID, at: request.at) else {
                project.notify("Place the cursor on a label, reference, citation or bibliography key.")
                return
            }
            showReport(for: key)
            return
        }
        let opening = request.action == .definition
        guard let editor, request.file == editor.fileID, request.selection == editor.selectedRange(),
            let p = project
        else {
            dismiss()
            return
        }
        guard let doc = index.documents[request.file] else {
            dismiss()
            if request.action != .typing { p.notify("This file is outside the current master document.") }
            return
        }
        let current = opening ? doc.argument(at: request.at, forNavigation: true) : doc.completion(at: request.at)
        parameterMatches = []
        guard let slot = current else {
            if !opening, !refreshing, editor.isEditable, editor.vim.allowsReferenceCompletion,
                editor.window?.firstResponder === editor,
                let options = commands ?? Commands(doc, request: request, index: index)
            {
                guard !options.matches.isEmpty else {
                    dismiss()
                    if request.action == .manual { p.notify("No matching commands in this paper.") }
                    return
                }
                argument = nil
                matches = []
                commandSlot = adjusted(options.slot, editor: editor)
                commandMatches = options.matches
                selected = 0
                presentResults()
                return
            }
            dismiss()
            if opening {
                p.notify("Place the cursor on a reference or citation.")
            } else if request.action == .manual,
                CommandSlot.parse(doc.text as NSString, at: request.at, automatic: false) == nil
            {
                editor.completeCommand()
            }
            return
        }
        if commandSlot != nil { selected = nil }
        commandSlot = nil
        commandMatches = []
        if slot.isParameter {
            guard !refreshing, editor.isEditable, editor.vim.allowsReferenceCompletion,
                editor.window?.firstResponder === editor, request.action == .manual || p.automaticCommands
            else {
                dismiss()
                return
            }
            parameterMatches =
                parameters ?? ParameterChoice.matches(slot, at: request.at, file: request.file, in: index)
            guard !parameterMatches.isEmpty else {
                dismiss()
                return
            }
            argument = slot
            matches = []
            selected = 0
            presentResults()
            return
        }
        if argument?.isParameter == true { selected = nil }
        if refreshing, let prior = argument,
            prior.command != slot.command || !prior.key.sameSource(as: slot.key) || prior.end != slot.end
        {
            dismiss()
            return
        }
        let keep = selected.map { matches[$0].id }
        let refreshed = refreshing
        refreshing = false
        argument = slot
        if opening {
            matches = index.definitions(slot.key, command: slot.command)
            if matches.count == 1 {
                jump(to: matches[0])
                return
            }
        } else {
            guard editor.isEditable, editor.vim.allowsReferenceCompletion, editor.window?.firstResponder === editor
            else {
                dismiss()
                return
            }
            matches = prepared ?? index.matches(slot.query(at: request.at), command: slot.command)
        }
        guard !matches.isEmpty else {
            dismiss()
            if TeXReferences.citations.contains(slot.command) {
                if opening {
                    p.notify("No entry for “\(slot.key)” in the linked bibliographies.")
                } else if request.action == .manual {
                    p.notify(
                        index.citations.documents.isEmpty
                            ? "Link a .bib file with \\bibliography or \\addbibresource."
                            : "No matching entries in the linked bibliographies.")
                }
            } else if opening {
                p.notify("No definition for “\(slot.key)” in \(p.master?.name ?? "this document").")
            } else if request.action == .manual {
                p.notify("No matching labels in the current document.")
            }
            return
        }
        selected = refreshed ? matches.firstIndex(where: { $0.id == keep }) : 0
        presentResults()
    }

    private func adjusted(_ slot: CommandSlot, editor: SourceView) -> CommandSlot {
        var result = slot
        if slot.kind == .begin {
            if editor.linkedEnvironment(at: slot.token.location) != nil {
                result.buildBlock = false
                result.matched = true
            } else if slot.matched {
                result.matched =
                    project?.linkEnvironments == true && editor.pairs.renameable(at: slot.start) != nil
                    && slot.fragment != "document" && !TeXPairs.literal.contains(slot.fragment)
            }
        }
        return result
    }

    private func presentResults() {
        present()
        if pendingAcceptance {
            pendingAcceptance = false
            commit()
        }
    }

    private func present() {
        guard let request, let editor, let p = project else {
            dismiss()
            return
        }
        let panel = picker ?? ReferencePicker()
        picker = panel
        panel.move = { [weak self] delta in self?.move(delta) }
        let revision = generation
        panel.choose = { [weak self, weak panel] i in
            guard let self, self.picker === panel, self.index != nil, self.generation == revision,
                self.request == request, (0..<self.rowCount).contains(i)
            else { return }
            self.selected = i
            self.commit()
        }
        if !panel.show(
            in: editor, at: request.at, anchor: commandSlot?.start ?? argument?.slot.location, targets: matches,
            selection: selected,
            navigating: request.action == .definition, suggesting: p.suggesting, slot: commandSlot,
            commands: commandMatches, parameters: parameterMatches)
        {
            dismiss()
        }
    }
    private func move(_ step: Int) {
        guard rowCount > 0, index != nil else { return }
        selected = min(rowCount - 1, max(0, (selected ?? (step > 0 ? -1 : rowCount)) + step))
        present()
    }

    @discardableResult func handle(_ event: NSEvent) -> Bool {
        guard picker != nil, let editor, !editor.hasMarkedText(),
            event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
        else { return false }
        switch event.keyCode {
        case 53: dismiss()
        case 125: move(1)
        case 126: move(-1)
        case 36, 76, 48:
            // Return, keypad Enter and Tab accept only a visible choice.
            // A refresh after a remote edit must never pick a new row.
            if index != nil {
                commit()
            } else if !refreshing && request?.action == .typing {
                pendingAcceptance = true
            }
        default: return false
        }
        return true
    }

    private func commit() {
        if let commandSlot {
            guard let editor, let p = project, let index, let request,
                editor.window?.firstResponder === editor, editor.isEditable, editor.vim.allowsReferenceCompletion,
                p.canEdit, request.file == editor.fileID, editor.selectedRange() == request.selection,
                let selected, commandMatches.indices.contains(selected),
                let doc = index.documents[request.file], editor.matchesSource(doc.text),
                p.activeText.sameSource(as: doc.text),
                let actual = CommandSlot.find(doc, at: request.at, automatic: request.action == .typing),
                adjusted(actual, editor: editor) == commandSlot
            else {
                dismiss()
                return
            }
            let item = commandMatches[selected]
            guard commandSlot.choices(index.catalog).contains(item) else {
                dismiss()
                return
            }
            guard !item.proposed || p.suggesting else {
                p.notify("Switch to Suggesting to use this proposed definition.")
                return
            }
            dismiss()
            _ = editor.insertCompletion(commandSlot, choice: item)
            return
        }
        guard let editor, let p = project, let index, let request, let argument, let selected else { return }
        let opening = request.action == .definition
        guard request.file == editor.fileID, editor.selectedRange() == request.selection,
            let doc = index.documents[request.file],
            (opening ? doc.argument(at: request.at, forNavigation: true) : doc.completion(at: request.at))
                == argument,
            p.activeText.sameSource(as: doc.text), editor.matchesSource(doc.text)
        else {
            dismiss()
            return
        }
        if argument.isParameter {
            guard !opening, p.canEdit, editor.isEditable, editor.vim.allowsReferenceCompletion,
                editor.window?.firstResponder === editor, parameterMatches.indices.contains(selected),
                index.files == p.files,
                ParameterChoice.matches(argument, at: request.at, file: request.file, in: index)
                    .contains(parameterMatches[selected])
            else {
                dismiss()
                return
            }
            insert(
                parameterMatches[selected].value, proposed: false, argument: argument, request: request,
                editor: editor, project: p)
            return
        }
        guard matches.indices.contains(selected), valid(matches[selected]) else {
            dismiss()
            return
        }
        let item = matches[selected]
        if opening {
            jump(to: item)
            return
        }
        guard editor.isEditable && editor.vim.allowsReferenceCompletion && p.canEdit else {
            dismiss()
            return
        }
        guard !item.proposed || p.suggesting else {
            p.notify(
                item.citation == nil
                    ? "Switch to Suggesting to reference this proposed label."
                    : "Switch to Suggesting to cite this proposed entry.")
            return
        }
        if item.needsLabel {
            guard let draft = ReferenceLabelDraft(p, target: item, argument: argument, caret: request.selection)
            else {
                dismiss()
                p.notify("Choose the result again to add a label.")
                return
            }
            dismiss()
            p.labelDraft = draft
            p.sheet = .addLabel
            return
        }
        insert(item.key, proposed: item.proposed, argument: argument, request: request, editor: editor, project: p)
    }

    private func insert(
        _ key: String, proposed: Bool, argument: ReferenceArgument, request: Request,
        editor: SourceView, project p: Project
    ) {
        let (edit, caret) = argument.completion(key)
        dismiss()
        guard editor.applyEdits([edit], cursor: caret) else { return }
        // Choosing an already complete key still moves past its brace.
        editor.setSelectedRange(NSRange(location: caret, length: 0))
        editor.scrollRangeToVisible(editor.selectedRange())
        if editor.vim.enabled {
            editor.vim.completedReference(
                argument, at: request.at, key: key, proposed: proposed, edit: edit)
        }
        p.flushDeferred()
    }

    private func valid(_ item: ReferenceTarget) -> Bool {
        if item.citation != nil {
            guard let p = project, let doc = index?.citations.documents[item.file],
                p.file(item.file)?.path == item.path, p.visibleSource(item.file)?.sameSource(as: doc.text) == true,
                NSMaxRange(item.label.range) <= doc.text.utf16.count
            else { return false }
            return (doc.text as NSString).substring(with: item.label.range).sameSource(as: item.key)
        }
        guard let p = project, let doc = index?.documents[item.file],
            p.visibleSource(item.file)?.sameSource(as: doc.text) == true,
            p.file(item.file)?.path == item.path
        else { return false }
        if item.needsLabel { return doc.sites.contains { $0.header == item.label.range } }
        return (doc.text as NSString).substring(with: item.label.range).sameSource(as: item.key)
    }

    private func jump(to item: ReferenceTarget) {
        guard let p = project, let editor, valid(item) else {
            dismiss()
            return
        }
        jump(to: item.file, range: item.label.range, from: editor, in: p)
    }

    private func jump(to file: String, range: NSRange, from editor: SourceView, in p: Project) {
        guard rememberPosition() else { return }
        dismiss()
        if editor.vim.enabled { editor.vim.leaveFocus() }
        p.select(file)
        editor.showRange(range, select: true)
    }

    /// Keep a CRDT position and its distance from the top of the editor. A coauthor
    /// inserting lines before our return point must not leave the caret offscreen.
    private func position() -> Jump? {
        guard let p = project, let active = p.active else { return nil }
        guard active.isSource else { return Jump(file: active.id, mark: nil, inset: nil, origin: .zero) }
        let editor = sourceEditor
        let here = editor?.selectedRange() ?? p.savedPosition(active.id) ?? NSRange(location: 0, length: 0)
        guard let mark = p.anchor(active.id, here) else { return nil }
        let origin = editor?.visibleRect.origin ?? p.scrollPositions[active.id] ?? .zero
        let inset = editor?.position(here.location).map { $0.minY - origin.y }
        return Jump(file: active.id, mark: mark, inset: inset, origin: origin)
    }

    @discardableResult func rememberPosition() -> Bool {
        guard let here = position() else { return false }
        jumps.append(here)
        if jumps.count > 40 { jumps.removeFirst() }
        if !future.isEmpty { future.removeAll() }
        return true
    }

    func back() { returnToPosition(forward: false) }
    func forward() { returnToPosition(forward: true) }

    private func returnToPosition(forward: Bool) {
        dismiss()
        guard let p = project, !p.switchingBranch, !p.checkoutBlocked, p.sheet == nil,
            p.editor?.hasMarkedText() != true else { return }
        while let spot = forward ? future.popLast() : jumps.popLast() {
            guard let file = p.file(spot.file) else { continue }
            if file.isSource && p.resolve(spot.file, spot.mark) == nil { continue }
            if let here = position() {
                if forward { jumps.append(here) } else { future.append(here) }
            }
            if p.editor?.vim.enabled == true { p.editor?.vim.leaveFocus() }
            if p.showsDiscussion { p.leaveDiscussionFocus() }
            if p.layout == .paper { p.layout = .split }
            p.select(spot.file)
            guard file.isSource else { return }
            p.withSourceEditor(spot.file) { editor in
                guard let range = p.resolve(spot.file, spot.mark),
                    NSMaxRange(range) <= editor.string.utf16.count else { return }
                editor.window?.makeFirstResponder(editor)
                editor.setSelectedRange(range)
                var origin = spot.origin
                if let inset = spot.inset, let line = editor.position(range.location) { origin.y = line.minY - inset }
                editor.restore(origin)
                if let caret = editor.position(range.location), !editor.visibleRect.intersects(caret) {
                    editor.scrollRangeToVisible(range)
                }
            }
            return
        }
        p.notify(forward ? "No later location" : "No earlier location")
    }
}

extension ReferenceNavigation {
    func findUses(at offset: Int? = nil) {
        guard let editor = sourceEditor else { return }
        dismiss()
        let range = editor.selectedRange()
        ask(Request(file: editor.fileID, action: .uses, at: offset ?? range.location, selection: range))
    }

    func menuUses(at offset: Int) -> NSMenuItem? {
        guard let editor = sourceEditor, index?.symbol(in: editor.fileID, at: offset) != nil else { return nil }
        let item = NSMenuItem(title: "Find All References", action: #selector(contextUses(_:)), keyEquivalent: "")
        item.target = self
        item.tag = generation
        item.representedObject = offset
        return item
    }
    @objc private func contextUses(_ item: NSMenuItem) {
        guard item.tag == generation, let offset = item.representedObject as? Int else {
            project?.notify("The source changed. Choose the key again.")
            return
        }
        findUses(at: offset)
    }

    func showReport(for key: ReferenceKey? = nil) {
        guard let p = project else { return }
        dismiss()
        focus = key
        p.choosePane(.references)
        updateReport()
    }

    func hideReport() {
        reportWork?.cancel()
        reportWork = nil
        report = nil
        checking = false
    }

    func releaseReportIfHidden() {
        guard let p = project, p.sidebar, p.pane == .references || p.pane == .issues else {
            hideReport()
            return
        }
    }

    func updateReport() {
        guard let p = project, p.sidebar, p.pane == .references || p.pane == .issues, !p.switchingBranch,
            let index, reportWork == nil, report == nil || checking
        else { return }
        let revision = generation
        let job = DispatchWorkItem { [weak self] in
            let result = ReferenceReport(index)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == revision, let p = self.project,
                    self.master == p.masterID, self.branch == p.liveID,
                    p.sidebar && (p.pane == .references || p.pane == .issues)
                else { return }
                self.reportWork = nil
                self.report = result
                self.checking = false
            }
        }
        reportWork = job
        checking = true
        // Do not compete with completion while a writer is typing.
        queue.asyncAfter(deadline: .now() + (report == nil ? 0 : 0.18), execute: job)
    }

    func visit(_ place: ReferenceReport.Location, in reportID: UUID) {
        guard let p = project, !checking, report?.id == reportID, let index,
            !p.switchingBranch, !p.checkoutBlocked, p.sheet == nil, p.file(place.file)?.path == place.path,
            let text = index.documents[place.file]?.text ?? index.citations.documents[place.file]?.text,
            NSMaxRange(place.range) <= text.utf16.count, p.visibleSource(place.file)?.sameSource(as: text) == true
        else {
            project?.notify("References changed. Choose the location again.")
            return
        }
        if p.layout == .paper {
            p.layout = .split
            DispatchQueue.main.async { [weak self] in self?.visit(place, in: reportID) }
            return
        }
        if let editor = sourceEditor {
            jump(to: place.file, range: place.range, from: editor, in: p)
        } else if p.active?.isSource != true {
            p.select(place.file)
            DispatchQueue.main.async { [weak p] in
                guard let p, p.activeID == place.file, p.activeText.sameSource(as: text) else { return }
                p.editor?.showRange(place.range, select: true)
            }
        }
    }
}

extension Project {
    /// Shared by the discussion and the source context menu. A warning can
    /// never approve a dependency or skip the normal stale-suggestion guard.
    func reviewWithReferences(_ row: Suggestion, _ action: ReviewAction, comment: String = "") throws {
        guard action == .accept, activeID == row.anchor.file, active?.isTeX == true,
            suggestions.contains(where: { $0.pending && !$0.isComment && $0.id != row.id })
        else { return try reviewSuggestion(row, action, comment: comment) }
        try prepareSuggestion(row.anchor.file)
        guard let range = row.anchor.range(in: self) else {
            throw CosetError("Check the original passage in the source before accepting.")
        }
        references.checkAcceptance(row, edit: SourceEdit(range, row.replacement))
    }
}

extension ReferenceNavigation {
    func checkAcceptance(_ row: Suggestion, edit: SourceEdit) {
        guard let p = project, p.window?.attachedSheet == nil else { return }
        reviewRequest += 1
        let requestID = reviewRequest
        let version = generation
        let file = row.anchor.file
        let input = ReferenceIndex.Input(
            master: p.masterID, files: p.files, sources: p.sources, proposals: p.reviewTexts)
        DispatchQueue.global(qos: .userInitiated)
            .async { [weak self] in
                let keys = ReferenceIndex.pendingDefinitions(input, file: file, edit: edit)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.reviewRequest == requestID, let p = self.project, let window = p.window
                    else { return }
                    func current() -> Bool {
                        guard version == self.generation, p.activeID == file,
                            !p.switchingBranch, !p.checkoutBlocked, p.sheet == nil
                        else {
                            p.notify("The paper changed. Review the suggestion again.")
                            return false
                        }
                        return true
                    }
                    func accept() {
                        guard current() else { return }
                        do { try p.reviewSuggestion(row, .accept) } catch { p.notify(error.localizedDescription) }
                    }
                    guard current(), window.attachedSheet == nil else { return }
                    guard let first = keys.first else {
                        accept()
                        return
                    }
                    let alert = NSAlert()
                    alert.messageText =
                        keys.count == 1
                        ? "This reference depends on another suggestion"
                        : "These references depend on other suggestions"
                    let names = keys.prefix(4).map { $0.kind + " “" + String($0.name.prefix(80)) + "”" }
                        .joined(separator: "\n")
                    let more = keys.count > 4 ? "\nAnd \(keys.count - 4) more" : ""
                    alert.informativeText =
                        names + more
                        + "\n\nAccepting this edit alone would leave the approved paper with unresolved references. You can review the definitions first."
                    alert.addButton(withTitle: "Show in References")
                    alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                    alert.addButton(withTitle: "Accept This Edit Only")
                    alert.beginSheetModal(for: window) { answer in
                        guard self.reviewRequest == requestID else { return }
                        if answer == .alertFirstButtonReturn, current() {
                            if p.reviewView == .original { p.setReviewView(.suggestions) }
                            self.showReport(for: first)
                        } else if answer == .alertThirdButtonReturn {
                            accept()
                        }
                    }
                }
            }
    }
}
