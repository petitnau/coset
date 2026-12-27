import AppKit

extension QA {
    /// Rebuild the rows while alternating appearances and drawing into
    /// snapshots. A text child must never intercept a click on its row.
    @MainActor static func checkPickerDrawing(_ refs: ReferenceNavigation, _ press: (String) -> Void) throws {
        guard let panel = refs.picker, let window = panel.window, let container = panel.superview else {
            throw CosetError("Missing completion list")
        }
        let prior = container.appearance
        defer { container.appearance = prior }
        for i in 0..<12 {
            container.appearance = NSAppearance(named: i.isMultiple(of: 2) ? .darkAqua : .aqua)
            press(i.isMultiple(of: 2) ? "<Down>" : "<Up>")
            panel.layoutSubtreeIfNeeded()
            guard let bitmap = panel.bitmapImageRepForCachingDisplay(in: panel.bounds),
                let row = panel.subviews.first as? NSButton
            else { throw CosetError("Missing picker image") }
            panel.cacheDisplay(in: panel.bounds, to: bitmap)
            for x in [CGFloat(12), row.bounds.midX, row.bounds.maxX - 18] {
                let point = row.convert(NSPoint(x: x, y: 11), to: nil)
                try require(window.contentView?.hitTest(point) === row, "A label blocked a completion click")
            }
        }
        try require(refs.selected == 0, "Switching appearance changed the chosen item")
    }

    @MainActor static func checkReferences(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView
    ) async throws {
        let settings = VimSettings.shared
        settings.activate(false)
        alice.select(alice.masterID)
        bob.select(bob.masterID)
        alice.setSuggesting(false)
        bob.setSuggesting(false)
        alice.setReviewView(.suggestions)
        bob.setReviewView(.suggestions)
        try await wait("reference sample") {
            alice.synced && bob.synced && writer.string == guest.string && !writer.string.isEmpty
        }
        let wasLive = (alice.live, bob.live)
        alice.live = false
        bob.live = false
        defer {
            settings.activate(false)
            alice.live = wasLive.0
            bob.live = wasLive.1
        }
        let master = alice.masterID
        let refs = alice.references
        guard let chapter = alice.byPath("sections/counting.tex")?.id, let chapterSource = alice.sources[chapter],
            let window = writer.window, let scroll = writer.enclosingScrollView
        else { throw CosetError("Reference sample missing") }
        let original = writer.string
        let blank = (original as NSString).range(of: "\n\\input{sections/counting}").location
        try require(blank != NSNotFound && window.makeFirstResponder(writer), "Can't edit the sample")
        func caret(_ at: Int) -> NSRange { NSRange(location: at, length: 0) }
        func shot(_ name: String) {
            scroll.layoutSubtreeIfNeeded()
            capture(scroll, in: scroll.bounds, name)
        }
        func press(_ input: String) {
            for token in VimConfig.tokens(input, leader: " ")! {
                let code =
                    ["<Esc>": 53, "<Tab>": 48, "<CR>": 36, "<Up>": 126, "<Down>": 125, "<BS>": 51][token] ?? 0
                let flags: NSEvent.ModifierFlags = token.hasPrefix("<C-") ? .control : []
                let ch = flags.contains(.control) ? String(token.dropFirst(3).first!) : token
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: flags,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false,
                    keyCode: UInt16(code))!
                writer.keyDown(with: event)
            }
        }
        try await checkEnvironmentEdits(alice, bob, writer, guest, press: press)
        try await checkWriting(alice, bob, writer, guest, press: press)
        try await checkCommands(alice, bob, writer, guest, press: press)
        let trial = #"See also \ref{lag"#
        let completed = #"See also \ref{thm:lagrange}"#
        func put(_ text: String) {
            writer.scrollRangeToVisible(caret(blank))
            writer.replace(caret(blank), with: text)
        }
        func clearTrial(_ text: String) throws {
            let r = (writer.string as NSString).range(of: text)
            try require(r.location != NSNotFound, "Missing reference trial text")
            writer.replace(r, with: "")
            try require(writer.string == original, "Reference trial touched the surrounding paper")
        }
        func waitForPicker(_ first: String) async throws {
            try await wait("reference picker for \(first)") {
                refs.picker?.superview != nil && refs.index != nil && refs.matches.first?.key == first
            }
        }
        try await wait("approved labels") { refs.index?.targets.count == 5 }
        put(#"See also \ref{"#)
        try await wait("reference choices") {
            refs.picker != nil && refs.matches.filter({ !$0.needsLabel }).count == 5
        }
        shot("ReferenceList")
        let priorLook = scroll.appearance
        scroll.appearance = NSAppearance(named: .darkAqua)
        shot("ReferenceListDark")
        scroll.appearance = priorLook
        press("<Down>")
        try require(refs.selected == 1, "Down did not select a label")
        press("<Up><Esc>")
        try require(refs.picker == nil && writer.string.contains(#"\ref{"#), "Escape inserted a label")
        writer.insertText("l", replacementRange: writer.selectedRange())
        try await wait("first letter of a label") { refs.picker != nil && refs.index != nil }
        var times: [Double] = []
        for character in "ag" {
            let clock = Date()
            writer.insertText(String(character), replacementRange: writer.selectedRange())
            while refs.index == nil && Date().timeIntervalSince(clock) < 2 {
                try await Task.sleep(nanoseconds: 200_000)
            }
            times.append(Date().timeIntervalSince(clock) * 1000)
        }
        try await waitForPicker("thm:lagrange")
        output(
            "Visible reference updates including local edit on the sample (ms): "
                + times.map { String(format: "%.1f", $0) }.joined(separator: ", "))
        shot("References")
        try checkPickerDrawing(refs, press)
        try require(refs.matches.first?.location == "sections/counting.tex · 28", "Wrong location")
        press("<Tab>")
        let after = blank + completed.utf16.count
        try require(
            writer.string.contains(completed) && writer.selectedRange() == caret(after) && refs.picker == nil,
            "Tab did not replace just the argument")
        let top = writer.visibleRect.minY
        refs.definition()
        try await wait("jump to Lagrange") { writer.fileID == chapter }
        let label = (chapterSource as NSString).range(of: "thm:lagrange")
        try require(writer.selectedRange() == caret(label.location), "Jump missed the destination label")
        try await wait("completed text reached coauthor") { guest.string.contains(completed) }
        let prefix = "% a new paragraph 🌱\n% and a second line\n"
        guest.replace(caret(0), with: prefix)
        try await wait("collaborator edit moved return position") {
            alice.sources[master]?.hasPrefix(prefix) == true
        }
        refs.back()
        try require(
            writer.fileID == master && writer.selectedRange() == caret(after + prefix.utf16.count),
            "Back did not follow the original sentence")
        try require(
            abs(writer.visibleRect.minY - top - writer.paragraph.minimumLineHeight * 2) < 3,
            "Back lost the reading position")
        writer.history.undo()
        try require(
            writer.string.hasPrefix(prefix) && writer.string.contains(trial) && !writer.string.contains(completed),
            "Undo of completion touched another edit")
        guest.history.undo()
        try await wait("remove sample prefix") { writer.string == guest.string && !writer.string.hasPrefix(prefix) }
        output("PASS  Offline-independent picker, Tab, cross-file jump, moving return position, one undo")

        writer.setSelectedRange(caret(blank + trial.utf16.count))
        writer.complete(nil)
        try await waitForPicker("thm:lagrange")
        bob.select(chapter)
        let extra = "\n\\begin{lemma}[Lag example]\\label{lem:lagremote}\nA second result.\n\\end{lemma}\n"
        guest.replace(caret(chapterSource.utf16.count), with: extra)
        try await wait("new label with picker open") { refs.matches.contains { $0.key == "lem:lagremote" } }
        press("<Down>")
        try require(refs.selected == 1, "New coauthor label was not selectable")
        guest.replace((guest.string as NSString).range(of: "lem:lagremote"), with: "lem:lagrenamed")
        try await wait("renamed label in picker") {
            refs.matches.last?.key == "lem:lagrenamed" && refs.selected == nil
        }
        let prior = writer.string
        press("<Tab>")
        try require(writer.string == prior, "Stale selection silently inserted another label")
        press("<Esc>")
        guest.history.undo()
        guest.history.undo()
        try await wait("coauthor cleanup") {
            alice.sources[chapter] == chapterSource && guest.string == chapterSource
        }
        try clearTrial(trial)
        output("PASS  Live label additions and renames never substitute a stale choice")

        let list = #"\cref{fig:partitions,  lag,prop:test}"#
        put(list)
        let inside = blank + NSMaxRange((list as NSString).range(of: "lag"))
        writer.setSelectedRange(caret(inside))
        writer.complete(nil)
        try await waitForPicker("thm:lagrange")
        guard let row = refs.picker?.subviews.first as? NSButton else {
            throw CosetError("Missing completion button")
        }
        let center = row.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        try require(window.contentView?.hitTest(center) === row, "TextKit intercepted picker clicks")
        row.performClick(nil)
        let multi = list.replacingOccurrences(of: "lag", with: "thm:lagrange")
        try require(
            writer.string.contains(multi) && window.firstResponder === writer,
            "Click changed another key or lost focus")
        let selected = NSRange(location: blank + 6, length: 14)
        writer.setSelectedRange(selected)
        try await wait("menu ready") { refs.index != nil }
        guard let item = refs.menuDefinition(at: inside) else { throw CosetError("Missing Go to Definition") }
        try require(NSApp.sendAction(item.action!, to: item.target, from: item), "Definition action")
        try await wait("context menu definition") { writer.fileID == chapter }
        try require(
            writer.selectedRange().location == label.location,
            "Context menu used current selection instead of click")
        refs.back()
        try require(writer.selectedRange() == selected, "Back lost a selection")
        try clearTrial(multi)
        put(#"% example \ref{lag"#)
        try await wait("comment indexed") { refs.index != nil }
        try require(refs.picker == nil, "Example in a comment opened a picker")
        try clearTrial(#"% example \ref{lag"#)
        output("PASS  Mouse hit testing, comma list, context menu, selection on return, comment suppression")

        alice.setSuggesting(true)
        put(trial)
        try await waitForPicker("thm:lagrange")
        press("<Tab>")
        try require(
            writer.string.contains(completed) && alice.openSuggestionsCount == 1
                && alice.sources[master] == original,
            "Completion did not stay in one suggestion")
        try await wait("tracked reference") { bob.openSuggestionsCount == 1 && bob.sources[master] == original }
        writer.history.undo()
        try require(writer.string.contains(trial) && alice.openSuggestionsCount == 1, "Tracked undo failed")
        writer.history.undo()
        try await wait("remove tracked sample") { writer.string == original && bob.openSuggestionsCount == 0 }
        alice.setSuggesting(false)
        bob.setSuggesting(true)
        guest.replace(caret(chapterSource.utf16.count), with: extra)
        try await wait("proposed label arrives") {
            refs.index?.definitions("lem:lagremote").first?.proposed == true
        }
        alice.setReviewView(.original)
        try await wait("Original reference scope") { refs.index?.definitions("lem:lagremote").isEmpty == true }
        alice.setReviewView(.suggestions)
        try await wait("References with suggestions visible") {
            refs.index?.definitions("lem:lagremote").first?.proposed == true
        }
        let remote = #"\ref{lagrem"#
        put(remote)
        try await waitForPicker("lem:lagremote")
        shot("ReferenceProposal")
        let direct = writer.string
        press("<Tab>")
        try require(writer.string == direct && refs.picker != nil, "Direct edit depended on a proposed label")
        refs.definition()
        try await wait("inspect proposal") { writer.fileID == chapter && writer.string.contains("lem:lagremote") }
        refs.back()
        try clearTrial(remote)
        alice.setSuggesting(true)
        put(remote)
        try await waitForPicker("lem:lagremote")
        press("<Tab>")
        try require(
            writer.string.contains(#"\ref{lem:lagremote}"#) && alice.sources[master] == original,
            "Couldn't reference a proposed label as a suggestion")
        writer.history.undo()
        writer.history.undo()
        alice.setSuggesting(false)
        guest.history.undo()
        bob.setSuggesting(false)
        try await wait("clear reference proposals") {
            alice.openSuggestionsCount == 0 && bob.openSuggestionsCount == 0 && writer.string == original
                && guest.string == chapterSource && refs.index?.targets.count == 5
        }
        output(
            "PASS  Proposed labels, Original view, deliberate insertion, tracked undo and approved text isolation")

        let duplicate = "\n\\label{cor:partition}\n"
        guest.replace(caret(chapterSource.utf16.count), with: duplicate)
        try await wait("two definitions") { refs.index?.definitions("cor:partition").count == 2 }
        put(#"\ref{cor:partition}"#)
        refs.definition()
        try await wait("definition chooser") { refs.picker != nil && refs.matches.count == 2 }
        shot("ReferenceDuplicates")
        press("<Down><Tab>")
        try require(
            writer.fileID == chapter && writer.selectedRange().location > chapterSource.utf16.count,
            "Wrong duplicate definition")
        refs.back()
        try clearTrial(#"\ref{cor:partition}"#)
        guest.history.undo()
        try await wait("clear duplicate") {
            alice.sources[chapter] == chapterSource && refs.index?.targets.count == 5
        }
        output("PASS  Duplicate labels open a chooser with the two source locations")

        settings.activate(true)
        try require(window.makeFirstResponder(writer) && writer.vim.enabled, "Vim not active")
        writer.setSelectedRange(caret(blank))
        press(#"qai\ref{lag"#)
        try await waitForPicker("thm:lagrange")
        press("<Tab><Esc>q")
        let value = #"\ref{thm:lagrange}"#
        try require(writer.vim.mode == .normal && writer.string.contains(value), "Vim Insert completion")
        press("<C-]>")
        try await wait("Vim definition") { writer.fileID == chapter }
        press("<C-t>")
        try require(
            writer.fileID == master && writer.selectedRange().location == blank + value.utf16.count - 1,
            "Vim return")
        press("u")
        try require(writer.string == original, "Completion escaped Vim's Insert undo group")
        press("<C-r>")
        try require(writer.string.contains(value), "Vim completion redo")
        press("u")
        try require(writer.string == original, "Vim completion second undo")
        writer.setSelectedRange(caret(blank))
        press("@a")
        try require(
            writer.string.contains(value) && refs.picker == nil && writer.vim.mode == .normal,
            "Macro recorded a picker keystroke")
        press("u")
        try require(writer.string == original, "Vim macro undo")
        writer.setSelectedRange(caret(blank))
        press(#"i\ref{"#)
        try await wait("Vim picker") { refs.picker != nil }
        press("<Esc>")
        try require(refs.picker == nil && writer.vim.mode == .normal, "Vim needed two Escapes")
        press("u")
        try require(writer.string == original, "Escape recorded an edit")
        let mapping = CosetApp.shared.home.appendingPathComponent("Reference keys.vim")
        try "inoremap <Tab> Z\ninoremap <CR> Y\nnnoremap <C-]> 0\n"
            .write(to: mapping, atomically: true, encoding: .utf8)
        settings.add([mapping])
        try require(settings.issues.isEmpty, "Reference key mappings rejected")
        writer.setSelectedRange(caret(blank))
        press(#"i\ref{lag"#)
        try await waitForPicker("thm:lagrange")
        press("<Tab><Esc>")
        try require(writer.string.contains(#"\ref{lagZ"#), "Picker overrode inoremap")
        press("u")
        try require(writer.string == original, "Mapped typing undo failed")
        writer.setSelectedRange(caret(blank))
        press(#"i\ref{lag"#)
        try await waitForPicker("thm:lagrange")
        press("<CR><Esc>")
        try require(writer.string.contains(#"\ref{lagY"#), "Picker overrode a Return mapping")
        press("u")
        try require(writer.string == original, "Mapped Return undo failed")
        for file in settings.files { settings.remove(file) }
        settings.activate(false)
        bob.select(bob.masterID)
        try await wait("reference tests restored both papers") {
            writer.string == original && guest.string == original && alice.synced && bob.synced
                && alice.sources[chapter] == chapterSource && bob.sources[chapter] == chapterSource
        }
        output("PASS  Vim Insert, one Escape, Ctrl-], Ctrl-T, deterministic macros and undo")
        try await checkNewLabels(alice, bob, writer, guest, press: press)
        try await checkCitations(alice, bob, writer, guest, press: press)
    }

    @MainActor static func checkNewLabels(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, press: (String) -> Void
    ) async throws {
        let home = alice.masterID
        let refs = alice.references
        let original = writer.string
        let at = (original as NSString).range(of: "\n\\input{sections/counting}").location
        let caret = NSRange(location: at, length: 0)
        guard let chapter = alice.byPath("sections/counting.tex")?.id, let chapterSource = alice.sources[chapter],
            let window = writer.window, let scroll = writer.enclosingScrollView
        else { throw CosetError("Missing label fixture") }
        let heading = #"\begin{lemma}[Transfer principle]"#
        let fixture = "\n" + heading + "\nGiven\nan object, consider its image.\n\\end{lemma}\n"
        let target = chapterSource + fixture
        let prompt = #"\ref{Given an"#
        let chosen = "lem:transfer"
        let label = "\\label{\(chosen)}"
        let use = "\\ref{\(chosen)}"
        let before = (original as NSString).replacingCharacters(in: caret, with: prompt)
        let after = (original as NSString).replacingCharacters(in: caret, with: use)
        let labelled = target.replacingOccurrences(of: heading, with: heading + label)
        bob.select(chapter)
        guest.replace(NSRange(location: chapterSource.utf16.count, length: 0), with: fixture)
        try await wait("new unlabelled result") {
            refs.index?.unlabelled.contains { $0.label.detail == "Transfer principle" } == true && alice.synced
                && bob.synced
        }
        try require(window.makeFirstResponder(writer), "Lost label test editor")
        func choose() async throws -> ReferenceLabelDraft {
            try await wait("unlabelled search result") {
                refs.picker != nil && refs.index != nil && refs.matches.first?.needsLabel == true
            }
            press("<Tab>")
            try await wait("label preview") { alice.sheet == .addLabel && window.attachedSheet != nil }
            guard let draft = alice.labelDraft else { throw CosetError("No label preview") }
            return draft
        }
        func closed() async throws {
            try await wait("return from label preview") { window.attachedSheet == nil && alice.sheet == nil }
            try await wait("restore typing focus after naming a label", timeout: 3) {
                window.firstResponder === writer
            }
        }
        writer.scrollRangeToVisible(caret)
        writer.replace(caret, with: #"\ref{Given"#)
        for key in [" ", "a", "n"] {
            writer.insertText(key, replacementRange: writer.selectedRange())
            try await wait("multiword search after “\(key)”") {
                refs.picker != nil && refs.index != nil
                    && refs.matches.contains { $0.label.detail == "Transfer principle" }
            }
        }
        try require(
            writer.string == before && refs.matches.first?.label.detail == "Transfer principle",
            "Wrong statement for Given an")
        capture(scroll, in: scroll.bounds, "FindUnlabelled")
        let preview = try await choose()
        try require(
            preview.key == "lem:transfer-principle" && preview.target.file == chapter,
            "Label suggestion was not based on its title")
        if let sheet = window.attachedSheet {
            try await Task.sleep(nanoseconds: 160_000_000)
            capture(sheet, "NewLabel")
        }
        preview.key = "thm:lagrange"
        preview.confirm(alice)
        try require(preview.keyProblem != nil && alice.sheet == .addLabel, "Existing key accepted")
        preview.close(alice)
        try await closed()
        try require(writer.string == before && alice.sources[chapter] == target, "Cancel made an edit")
        writer.complete(nil)
        let stale = try await choose()
        let place = NSMaxRange((guest.string as NSString).range(of: heading))
        guest.replace(NSRange(location: place, length: 0), with: #"\label{lem:other}"#)
        try await wait("coauthor named the result first") { refs.index?.definitions("lem:other").count == 1 }
        stale.confirm(alice)
        try require(
            !stale.problem.isEmpty && writer.string == before && !guest.string.contains(label),
            "Stale label insertion")
        stale.close(alice)
        try await closed()
        guest.history.undo()
        try await wait("return to an unlabelled result") { alice.sources[chapter] == target && refs.index != nil }
        writer.complete(nil)
        let create = try await choose()
        try await wait("focus the key field", timeout: 3) {
            (window.attachedSheet?.firstResponder as? NSTextView)?.isEditable == true
        }
        guard let sheet = window.attachedSheet, let field = sheet.firstResponder as? NSTextView,
            let submit = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet.windowNumber,
                context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false,
                keyCode: 36)
        else { throw CosetError("Missing label key field") }
        field.selectAll(nil)
        field.insertText(chosen, replacementRange: field.selectedRange())
        try await wait("preview the edited key", timeout: 3) { create.key == chosen && create.preview == use }
        sheet.sendEvent(submit)
        try require(create.problem.isEmpty, "Could not label the result: " + create.problem)
        try await closed()
        try await wait("label and reference on both Macs") {
            writer.string == after && guest.string == labelled && bob.sources[home] == after
                && alice.sources[chapter] == labelled && alice.synced && bob.synced
        }
        try require(
            writer.fileID == home && writer.selectedRange().location == at + use.utf16.count,
            "Creation moved the writer to another file")
        refs.definition()
        try await wait("jump to created label") { writer.fileID == chapter }
        refs.back()
        writer.history.undo()
        try await wait("paired undo") { writer.string == before && guest.string == target }
        writer.history.redo()
        try await wait("paired redo") { writer.string == after && guest.string == labelled }
        let renamed = "lem:coauthor"
        let newLabel = "\\label{\(renamed)}"
        guest.replace((guest.string as NSString).range(of: chosen), with: renamed)
        try await wait("coauthor changed one side of the pair") {
            alice.sources[chapter]?.contains(newLabel) == true && alice.synced && bob.synced
        }
        alice.notice = ""
        writer.history.undo()
        try require(
            alice.notice.contains("Undo skipped") && writer.string == after
                && alice.sources[chapter]?.contains(newLabel) == true,
            "Undo changed part of the pair after a coauthor edit")
        alice.notice = ""
        guest.replace((guest.string as NSString).range(of: newLabel), with: "")
        try await wait("clean up changed label") { alice.sources[chapter] == target && guest.string == target }
        writer.replace(NSRange(location: at, length: use.utf16.count), with: "")
        try await wait("clear reference prompt") { writer.string == original && bob.sources[home] == original }
        output(
            "PASS  Given an across lines, editable key, Return, cancel, concurrent naming, jump, paired undo/redo and coauthor guard"
        )

        alice.setSuggesting(true)
        writer.replace(caret, with: prompt)
        let suggestion = try await choose()
        suggestion.key = chosen
        suggestion.confirm(alice)
        try require(suggestion.problem.isEmpty, "Tracked label: " + suggestion.problem)
        try await closed()
        try await wait("two suggested edits, no approval") {
            writer.string == after && guest.string == labelled && alice.openSuggestionsCount == 2
                && bob.openSuggestionsCount == 2 && alice.sources[home] == original
                && alice.sources[chapter] == target && bob.sources[home] == original
                && bob.sources[chapter] == target
        }
        bob.setReviewView(.original)
        try await wait("a pending label remains reserved in Original") {
            guard let index = bob.references.index else { return false }
            return guest.string == target && index.definitions(chosen).isEmpty && index.keyProblem(chosen) != nil
                && !index.unlabelled.contains { $0.label.detail == "Transfer principle" }
        }
        bob.setReviewView(.suggestions)
        try await wait("return to suggested label") { guest.string == labelled }
        guard let proposedUse = alice.suggestions.first(where: { $0.pending && $0.anchor.file == home })
        else { throw CosetError("Missing linked reference suggestion") }
        try alice.reviewWithReferences(proposedUse, .accept)
        try await wait("unapproved label warning") { window.attachedSheet != nil }
        guard let alert = window.attachedSheet else { throw CosetError("No dependent reference warning") }
        try await Task.sleep(nanoseconds: 300_000_000)
        alert.contentView?.layoutSubtreeIfNeeded()
        capture(alert, "ReferenceDependency")
        window.endSheet(alert, returnCode: .alertFirstButtonReturn)
        try await wait("inspect definition without approving") {
            alice.pane == .references && alice.references.focus == ReferenceKey(chosen, citation: false)
                && alice.references.report?.entries[ReferenceKey(chosen, citation: false)]?.definitions.count == 1
                && window.attachedSheet == nil
        }
        try require(
            alice.openSuggestionsCount == 2 && alice.sources[home] == original
                && alice.sources[chapter] == target, "Inspecting a dependency approved a suggestion")
        alice.choosePane(.files)
        try require(window.makeFirstResponder(writer), "Lost the editor after inspecting a reference")
        output("PASS  Accepting a reference before its label warns and inspection preserves both proposals")
        writer.history.undo()
        try await wait("undo both suggestions") {
            writer.string == before && guest.string == target && bob.openSuggestionsCount == 1
        }
        writer.history.redo()
        try await wait("redo both suggestions") {
            writer.string == after && guest.string == labelled && bob.openSuggestionsCount == 2
        }
        writer.history.undo()
        writer.history.undo()
        try await wait("clear both suggestions") {
            writer.string == original && guest.string == target && bob.openSuggestionsCount == 0
        }
        alice.setSuggesting(false)
        guest.replace(NSRange(location: chapterSource.utf16.count, length: fixture.utf16.count), with: "")
        bob.select(bob.masterID)
        try await wait("clean chapter") { alice.sources[chapter] == chapterSource && writer.string == guest.string }
        output("PASS  Paired suggestions stay off disk, undo and redo together and sync with the coauthor")

        let vim = VimSettings.shared
        vim.activate(true)
        defer { vim.activate(false) }
        writer.setSelectedRange(caret)
        press(#"i\ref{Cosets of a subg"#)
        let local = try await choose()
        try require(
            local.target.file == home && local.target.label.kind == "Section", "Expected an unlabelled section")
        local.key = "sec:cosets"
        local.confirm(alice)
        try require(local.problem.isEmpty, local.problem)
        try await closed()
        try require(
            writer.string.contains(#"\section{Cosets of a subgroup}\label{sec:cosets}"#)
                && writer.string.contains(#"\ref{sec:cosets}"#), "Same-file insertion")
        try require(
            writer.vim.mode == .insert
                && writer.selectedRange().location
                    == NSMaxRange((writer.string as NSString).range(of: #"\ref{sec:cosets}"#)),
            "Vim caret shifted by preceding label")
        press("<Esc>u")
        try require(writer.string == original, "Vim did not undo both halves in the same file")
        press("<C-r>u")
        try await wait("shared label cleanup") {
            writer.string == original && guest.string == original && alice.synced && bob.synced
                && alice.openSuggestionsCount == 0
        }
        output("PASS  Vim creates a label in the same file, keeps the caret in Insert mode and undoes both changes")
    }
}
