import AppKit

extension QA {
    @MainActor static func checkWriting(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, press: (String) -> Void
    ) async throws {
        let saved = alice.activeText
        let refs = alice.references
        let at = (saved as NSString).range(of: "\n\\input{sections/counting}").location
        guard at != NSNotFound, let window = writer.window, window.makeFirstResponder(writer)
        else { throw CosetError("Writing sample missing") }
        func caret(_ p: Int) -> NSRange { NSRange(location: p, length: 0) }
        func with(_ text: String) -> String { (saved as NSString).replacingCharacters(in: caret(at), with: text) }
        func put(_ text: String) {
            writer.scrollRangeToVisible(caret(at))
            writer.replace(caret(at), with: text)
        }
        func type(_ text: String) { writer.insertText(text, replacementRange: writer.selectedRange()) }
        func clean() throws {
            let count = writer.string.utf16.count - saved.utf16.count
            if count > 0 { writer.replace(NSRange(location: at, length: count), with: "") }
            try require(writer.string == saved, "A Return changed surrounding text")
            refs.dismiss()
        }
        func enter(keypad: Bool = false, shift: Bool = false) {
            let flags: NSEvent.ModifierFlags = shift ? .shift : keypad ? .numericPad : []
            let ch = keypad ? "\u{3}" : "\r"
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: ch, charactersIgnoringModifiers: ch,
                isARepeat: false, keyCode: keypad ? 76 : 36)!
            writer.keyDown(with: event)
        }
        func picker(_ name: String) async throws {
            try await wait("Return picker for \(name)") {
                refs.picker != nil && refs.index != nil
                    && (refs.commandMatches.first?.name == name || refs.matches.first?.key == name
                        || refs.parameterMatches.first?.value == name)
            }
        }
        func synced() async throws {
            try await wait("writing sample on both Macs") {
                alice.synced && bob.synced && guest.string == writer.string
            }
        }

        put(#"\beg"#)
        try await picker("begin")
        enter()
        type("itemiz")
        try await picker("itemize")
        enter(keypad: true)
        let block = "\\begin{itemize}\n  \\item "
        let close = "\n\\end{itemize}"
        try require(writer.string == with(block + close), "Keypad Enter did not create an item")
        type("First 🐾")
        let first = block + "First 🐾"
        enter()
        let second = first + "\n  \\item "
        try require(writer.string == with(second + close), "Return did not continue the list")
        try await synced()
        enter()
        try require(
            writer.string == with(first + close)
                && writer.selectedRange() == caret(at + (first + close).utf16.count),
            "Empty last item did not step past the closer")
        writer.history.undo()
        try require(writer.string == with(second + close), "One undo should restore the empty item")
        try clean()
        let tail = "The rest of the paragraph 🧩."
        put(tail)
        writer.setSelectedRange(caret(at))
        type(#"\beg"#)
        try await picker("begin")
        enter()
        type("itemiz")
        try await picker("itemize")
        enter()
        try require(
            writer.string == with(block + close + tail)
                && writer.selectedRange() == caret(at + block.utf16.count), "A list absorbed existing prose")
        try await synced()
        try clean()
        put("\\")
        type("[")
        try require(writer.string == with("\\["), "Typing the opener should leave it literal")
        type("x\\]")
        try require(writer.string == with("\\[x\\]"), "Inline display entry inserted a second closer")
        try clean()
        put("\\[")
        enter(shift: true)
        try require(writer.string == with("\\[\n"), "Shift-Return generated a display closer")
        try clean()
        alice.automaticCommands = false
        put("\\[")
        enter()
        try require(writer.string == with("\\[\n"), "Display completion ignored the setting")
        alice.automaticCommands = true
        try clean()
        put("\\[")
        enter(keypad: true)
        try require(
            writer.string == with("\\[\n  \n\\]") && writer.selectedRange() == caret(at + 5),
            "Keypad Enter did not put the cursor on the display's inner line")
        try await synced()
        try clean()
        put(first)
        enter(shift: true)
        try require(writer.string == with(first + "\n  "), "Shift–Return added an item")
        try clean()
        alice.continueLists = false
        put(first)
        enter()
        try require(writer.string == with(first + "\n  "), "List continuation ignored the setting")
        alice.continueLists = true
        try clean()
        put(#"\beg"#)
        try await picker("begin")
        enter(shift: true)
        try require(writer.string == with("\\beg\n") && refs.picker == nil, "Shift–Return accepted completion")
        try clean()
        put(#"\begin{descrip"#)
        try await picker("description")
        enter()
        type("First")
        press("<Tab>")
        type("Body")
        enter()
        type("Second")
        enter()
        type("Next")
        try require(
            writer.string
                == with("\\begin{description}\n  \\item[First] Body\n  \\item[Second] Next\n\\end{description}"),
            "Description Tab fields did not advance")
        try clean()
        output("PASS  Return, keypad Enter, Shift–Return, list preference, nested fields, empty item exit and undo")

        put(#"\input{coun"#)
        try await picker("sections/counting")
        enter()
        try require(writer.string == with(#"\input{sections/counting}"#), "Wrong input path")
        try clean()
        put(#"\includegraphics[width=.4\linewidth]{cos"#)
        try await picker("figures/cosets")
        if let scroll = writer.enclosingScrollView { capture(scroll, in: scroll.bounds, "FigurePath") }
        press("<Tab>")
        try require(
            writer.string == with(#"\includegraphics[width=.4\linewidth]{figures/cosets}"#), "Graphics options")
        try clean()
        put(#"\section{Coset representatives}\lab"#)
        try await picker("label")
        enter()
        try await picker("sec:coset-representatives")
        if let scroll = writer.enclosingScrollView { capture(scroll, in: scroll.bounds, "FreshLabel") }
        enter()
        try require(
            writer.string == with(#"\section{Coset representatives}\label{sec:coset-representatives}"#),
            "Label completion changed the heading")
        try await synced()
        writer.history.undo()
        try require(writer.string == with(#"\section{Coset representatives}\label{}"#), "Label undo")
        try clean()
        output("PASS  File and label pickers, command handoff, figure options, shared text and undo")

        put(#"\ref{lag"#)
        try await picker("thm:lagrange")
        enter()
        try require(writer.string == with(#"\ref{thm:lagrange}"#), "Return inserted a newline in a reference")
        try clean()
        put(#"\cite{Jud"#)
        try await picker("judson")
        enter()
        try require(writer.string == with(#"\cite{judson}"#), "Return inserted a newline in a citation")
        try clean()

        put(#"\cite{"#)
        try await picker("judson")
        guard let stableRow = refs.picker?.subviews.first as? NSButton else { throw CosetError("No row") }
        type("Ju")
        try await picker("judson")
        try require(refs.picker?.subviews.first === stableRow, "An unchanged citation row was torn down")
        stableRow.performClick(nil)
        try require(writer.string == with(#"\cite{judson}"#), "The unchanged row retained a stale action")
        try clean()
        output("PASS  An unchanged row remains visible and clicks apply only to the refreshed argument")

        let vim = VimSettings.shared
        vim.activate(true)
        writer.setSelectedRange(caret(at))
        press(#"qri\fr"#)
        try await picker("frac")
        enter()
        press("a<Tab>b<Tab><Esc>q")
        let fraction = with(#"\frac{a}{b}"#)
        try require(writer.string == fraction, "Vim Return did not complete a fraction")
        press("u")
        writer.setSelectedRange(caret(at))
        press("@r")
        try require(writer.string == fraction, "Vim replay recorded a newline instead of a completion")
        press("u")
        try require(writer.string == saved, "Vim completion undo")
        writer.setSelectedRange(caret(at))
        press(#"qzi\["#)
        try require(writer.string == with("\\["), "Vim paired display math before Return")
        enter()
        press("x<Esc>q")
        let equation = with("\\[\n  x\n\\]")
        try require(writer.string == equation, "Vim did not create an editable display")
        try await synced()
        press("u")
        try require(writer.string == saved, "Vim display did not undo as one insertion")
        writer.setSelectedRange(caret(at))
        press("@z")
        try require(writer.string == equation, "Vim replay lost or duplicated a delimiter")
        press("u")
        vim.activate(false)
        try require(writer.string == saved, "Vim replay undo")
        try await synced()
        alice.setSuggesting(true)
        put(first)
        enter()
        try require(
            writer.string == with(second) && alice.sources[alice.activeID] == saved, "List escaped Suggesting")
        try await synced()
        try require(bob.sources[bob.activeID] == saved, "List changed the coauthor's approved file")
        writer.history.undo()
        writer.history.undo()
        alice.setSuggesting(false)
        try await synced()
        try require(writer.string == saved && alice.openSuggestionsCount == 0, "List suggestions survived undo")
        output("PASS  Return for references, citations, Vim replay, two-writer list suggestion and tracked undo")
        try await checkReferencePane(alice, bob, writer, guest, at: at)
    }

    @MainActor static func checkReferencePane(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, at: Int
    ) async throws {
        guard let window = writer.window, let chapter = alice.byPath("sections/counting.tex")?.id,
            let bib = alice.byPath("references.bib")?.id
        else { throw CosetError("Missing linked files") }
        let refs = alice.references
        let saved = alice.activeText
        let master = alice.masterID
        let text = #"\label{prop:test} See \ref{thm:lagrange}, \ref{lem:open} and \cite{judson,unknown}."#
        let caret = NSRange(location: at, length: 0)
        func check() async throws {
            try await wait("current reference check") {
                refs.report != nil && !refs.checking && refs.index != nil && alice.synced && bob.synced
            }
        }
        writer.replace(caret, with: text)
        refs.showReport()
        try await check()
        try require(
            refs.report?.duplicates.count == 1 && refs.report?.unresolved.count == 2,
            "Unexpected issues in approved sample")
        try await Task.sleep(nanoseconds: 160_000_000)
        capture(window, "ReferenceChecks")
        let key = ReferenceKey("thm:lagrange", citation: false)
        let offset = at + (text as NSString).range(of: key.name).location
        writer.setSelectedRange(NSRange(location: offset, length: 0))
        try require(refs.menuUses(at: offset) != nil, "Missing Find All References context menu")
        refs.findUses()
        try require(refs.focus == key, "Find All References did not select the key")
        try await Task.sleep(nanoseconds: 160_000_000)
        capture(window, "AllReferences")
        guard let report = refs.report, let place = report.entries[key]?.definitions.first else {
            throw CosetError("Missing definition")
        }
        refs.visit(place, in: report.id)
        try require(
            alice.activeID == chapter && writer.selectedRange().location == place.range.location,
            "Definition jump from the reference pane")
        try await check()
        refs.back()
        try require(alice.activeID == master && writer.selectedRange().location == offset, "Return to use")
        try await check()
        let bibKey = ReferenceKey("judson", citation: true)
        guard let latest = refs.report, let citation = latest.entries[bibKey]?.definitions.first else {
            throw CosetError("Missing citation definition")
        }
        refs.visit(citation, in: latest.id)
        try await check()
        refs.findUses()
        try require(alice.activeID == bib && refs.focus == bibKey, "Find uses from BibTeX")
        guard let current = refs.report,
            let use = current.entries[bibKey]?.uses.first(where: { $0.file == master })
        else { throw CosetError("Missing citation use") }
        refs.visit(use, in: current.id)
        try require(
            alice.activeID == master && writer.selectedRange().location == use.range.location,
            "Citation jump to use")
        refs.back()
        try require(
            alice.activeID == bib && writer.selectedRange().location == citation.range.location,
            "Citation jump did not return to BibTeX")
        refs.back()
        try await check()
        let move = "A coauthor added text. 🐾\n"
        guest.replace(NSRange(location: 0, length: 0), with: move)
        try await wait("new report after remote insert") {
            refs.report?.entries[bibKey]?.uses.first(where: { $0.file == master })?.range.location == use.range
                .location + move.utf16.count
        }
        let before = writer.selectedRange()
        refs.visit(use, in: current.id)
        try require(writer.selectedRange() == before, "Followed a stale use after an incoming edit")
        guest.history.undo()
        try await wait("remote undo and reference update") {
            writer.string == (saved as NSString).replacingCharacters(in: caret, with: text) && !refs.checking
        }
        writer.history.undo()
        try await wait("paper restored after reference checks") {
            writer.string == saved && guest.string == saved && refs.report?.count == 0 && !refs.checking
        }
        alice.choosePane(.files)
        try require(window.makeFirstResponder(writer), "Lost the editor after checking references")
        output("PASS  Reference checks, all uses from TeX and BibTeX, back, remote shifts and stale location guard")
    }
}
