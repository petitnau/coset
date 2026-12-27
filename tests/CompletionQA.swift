import AppKit

extension QA {
    @MainActor static func checkEnvironmentEdits(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, press: (String) -> Void
    ) async throws {
        let saved = alice.activeText
        let file = alice.activeID
        let example = "\n\\begin{proof}[Sketch]\n  🧮 \\begin{proof}inner\\end{proof}\n\\end{proof}\n"
        let original = saved + example
        let first = saved.utf16.count + "\n\\begin{".utf16.count
        let target = NSRange(location: first, length: 5)
        func caret(_ at: Int) -> NSRange { NSRange(location: at, length: 0) }
        func paired(_ name: String) -> String {
            saved + "\n\\begin{\(name)}[Sketch]\n  🧮 \\begin{proof}inner\\end{proof}\n\\end{\(name)}\n"
        }
        let edited = paired("equation")
        func both(_ value: String) async throws {
            try await wait("paired environment on both Macs") {
                writer.string == value && guest.string == value && alice.synced && bob.synced
            }
        }
        let settings = VimSettings.shared
        writer.replace(caret(saved.utf16.count), with: example)
        try await both(original)
        writer.setSelectedRange(target)
        writer.insertText("equation", replacementRange: target)
        try require(
            writer.string == edited && writer.selectedRange() == caret(first + 8)
                && alice.sources[file] == edited, "Native paste did not update only the verified names")
        try await both(edited)
        writer.history.undo()
        try require(writer.string == original, "One undo must restore both environment names")
        writer.history.redo()
        try require(writer.string == edited, "One redo must restore both environment names")
        writer.history.undo()
        try await both(original)

        settings.activate(true)
        writer.setSelectedRange(caret(first + 1))
        press("ciwequation<Esc>")
        try require(writer.string == edited && writer.vim.mode == .normal, "Vim ciw lost a linked name")
        try await both(edited)
        press("u")
        try require(writer.string == original, "Vim undo did not restore a renamed environment")
        press("<C-r>")
        try require(writer.string == edited, "Vim redo did not restore a renamed environment")
        press("u")
        settings.activate(false)
        try await both(original)
        output("PASS  Matched name replacement, local Vim ciw, undo, redo, nested proof and two-writer sync")

        writer.replace(target, with: "equation")
        try await both(edited)
        let inner = (edited as NSString).range(of: "inner", options: .backwards)
        try require(inner.location != NSNotFound, "Missing nested proof body")
        let working = "a new paragraph from the second writer 👩🏽‍🔬"
        guest.replace(inner, with: working)
        try await both((edited as NSString).replacingCharacters(in: inner, with: working))
        let originalInner = (original as NSString).range(of: "inner", options: .backwards)
        let beforeRename = (original as NSString).replacingCharacters(in: originalInner, with: working)
        writer.history.undo()
        try await both(beforeRename)
        guest.history.undo()
        try await both(original)
        output("PASS  Undoing a rename preserves the other writer’s intervening paragraph")

        alice.linkEnvironments = false
        writer.replace(target, with: "equation")
        let unpaired = (original as NSString).replacingCharacters(in: target, with: "equation")
        try require(writer.string == unpaired, "Linked editing ignored its preference")
        try await both(unpaired)
        writer.history.undo()
        alice.linkEnvironments = true
        try await both(original)
        alice.setSuggesting(true)
        writer.replace(target, with: "equation")
        try require(writer.string == edited && alice.sources[file] == original, "Rename escaped Suggesting")
        try await both(edited)
        try require(bob.sources[file] == original, "Guest approved text changed with a proposed rename")
        writer.history.undo()
        try await both(original)
        alice.setSuggesting(false)
        try require(alice.openSuggestionsCount == 0, "Undo left a proposed name")
        output("PASS  Paired names respect preferences, review mode, approved files and tracked undo")

        writer.replace(target, with: "")
        try await both(paired(""))
        let close = (guest.string as NSString).range(of: "\\end{}", options: .backwards)
        try require(close.location != NSNotFound, "Missing empty end")
        guest.replace(caret(close.location + 5), with: "theorem")
        let changed = (paired("") as NSString).replacingCharacters(in: caret(close.location + 5), with: "theorem")
        try await both(changed)
        writer.replace(caret(first), with: "lemma")
        try require(
            writer.string == (changed as NSString).replacingCharacters(in: caret(first), with: "lemma"),
            "A stale link overwrote the other writer’s ending")
        let tail = NSRange(location: saved.utf16.count, length: writer.string.utf16.count - saved.utf16.count)
        writer.replace(tail, with: "")
        try await both(saved)
        output("PASS  Changing an end on another Mac invalidates the empty-name link")
    }
}

extension QA {
    @MainActor static func checkCommands(
        _ alice: Project, _ bob: Project, _ writer: SourceView, _ guest: SourceView, press: (String) -> Void
    ) async throws {
        // A bridged NSTextView.string can point into mutable storage in an
        // optimized build. Compute expected values from the immutable model.
        let saved = alice.activeText
        try require(writer.string == saved, "Command sample does not match the project")
        let home = alice.masterID
        let refs = alice.references
        let at = (saved as NSString).range(of: "\n\\input{sections/counting}").location
        guard at != NSNotFound, let scroll = writer.enclosingScrollView, let window = writer.window,
            let preamble = alice.byPath("preamble.tex")?.id, let before = alice.sources[preamble]
        else { throw CosetError("Missing completion sample") }
        func caret(_ p: Int) -> NSRange { NSRange(location: p, length: 0) }
        func with(_ text: String) -> String { (saved as NSString).replacingCharacters(in: caret(at), with: text) }
        func put(_ text: String) {
            writer.scrollRangeToVisible(caret(at))
            writer.replace(caret(at), with: text)
        }
        func type(_ text: String) { writer.insertText(text, replacementRange: writer.selectedRange()) }
        func clean() throws {
            let count = writer.string.utf16.count - saved.utf16.count
            try require(count >= 0, "Completion deleted surrounding text")
            if count > 0 { writer.replace(NSRange(location: at, length: count), with: "") }
            try require(writer.string == saved, "Completion modified surrounding text")
            refs.dismiss()
        }
        func shot(_ name: String) {
            scroll.layoutSubtreeIfNeeded()
            capture(scroll, in: scroll.bounds, name)
        }
        func select(_ name: String, origin: String? = nil) async throws {
            try await wait("command picker for \(name)") {
                refs.picker != nil && refs.index != nil && refs.commandMatches.contains { $0.name == name }
            }
            guard let idx = refs.commandMatches.firstIndex(where: { $0.name == name }) else {
                throw CosetError("Missing command \(name)")
            }
            if let origin {
                try require(
                    refs.commandMatches[idx].origin == origin,
                    "Wrong origin for \(name): \(refs.commandMatches[idx].origin)")
            }
            for _ in 0..<idx { press("<Down>") }
            try require(refs.selected == idx, "Wrong selected item \(name)")
        }

        try require(window.makeFirstResponder(writer), "Command editor could not get focus")
        put(#"\beg"#)
        try await select("begin")
        press("<Tab>")
        let opened = with(#"\begin{}"#)
        try require(writer.string == opened && alice.activeText == opened, "Tab did not insert the begin command")
        try require(writer.selectedRange() == caret(at + 7), "Begin did not enter the name")
        try await wait("immediate environment picker") {
            refs.picker != nil && !refs.commandMatches.isEmpty && refs.commandMatches.allSatisfy(\.environment)
        }
        type("pr")
        try await select("proposition", origin: "preamble.tex")
        shot("EnvironmentNames")
        press("<Tab>")
        let block = "\\begin{proposition}\n  \n\\end{proposition}"
        try require(
            writer.string == with(block) && writer.selectedRange() == caret(at + 22),
            "Did not expand the selected environment")
        try await wait("new environment on peer") { guest.string == writer.string && alice.synced && bob.synced }
        writer.history.undo()
        try require(writer.string == with(#"\begin{pr}"#), "Expanded block undo changed the original name")
        writer.history.redo()
        try require(writer.string == with(block), "Block redo")
        try clean()
        output("PASS  Command to environment handoff, preamble, paired block, caret, sync and undo")

        alice.highlightPairs = false
        put(#"\begin{proof}x\end{proof}"#)
        let opening = NSRange(location: at + 7, length: 5)
        writer.setSelectedRange(opening)
        type("eq")
        try await select("equation")
        try require(
            writer.string == with(#"\begin{eq}x\end{eq}"#), "Replacement as you type missed the closing name")
        alice.highlightPairs = true
        shot("RenameEnvironment")
        press("<Tab>")
        let equation = #"\begin{equation}x\end{equation}"#
        try require(
            writer.string == with(equation) && writer.selectedRange() == caret(at + 16),
            "Existing block gained an extra ending")
        writer.history.undo()
        try require(writer.string == with(#"\begin{eq}x\end{eq}"#), "Tab rename undo")
        try clean()
        put(#"\begin{proof}\begin{enumerate}\item A\end{"#)
        try await select("enumerate")
        try require(refs.commandMatches.count == 1, "Multiple ends offered")
        press("<Tab>")
        try require(
            writer.string == with(#"\begin{proof}\begin{enumerate}\item A\end{enumerate}"#), "Wrong nested end")
        try clean()
        output("PASS  Rename from the picker changes both names, one undo and closest matching end")

        alice.automaticCommands = false
        put(#"\topi"#)
        try await wait("manual completion setting") { refs.index?.documents[home]?.text == writer.string }
        try require(refs.picker == nil, "Automatic command completion ignored its setting")
        writer.complete(nil)
        try await select("topic", origin: "main.tex")
        press("<Tab>")
        try require(writer.string == with(#"\topic"#), "Custom project command")
        try clean()
        alice.automaticCommands = true
        for ignored in [#"% \beg"#, #"\verb+\beg"#, #"\begin{verbatim}\beg"#] {
            put(ignored)
            try await wait("command suppression") { refs.index?.documents[home]?.text == writer.string }
            try require(refs.picker == nil, "Picker inside a comment or literal")
            try clean()
        }
        put(#"\ci"#)
        try await select("cite")
        press("<Tab>")
        try await wait("command hands off to citation") {
            refs.picker != nil && refs.matches.first?.key == "judson"
        }
        press("<Tab>")
        try require(writer.string == with(#"\cite{judson}"#), "Command to citation used an extra closing brace")
        try clean()
        output("PASS  Manual request, commented examples, project command and direct citation handoff")

        put(#"\fr"#)
        try await select("frac")
        press("<Tab>")
        type("a")
        press("<Tab>")
        type("b")
        try require(
            writer.string == with(#"\frac{a}{b}"#) && writer.selectedRange() == caret(at + 10), "Fraction fields")
        try require(
            writer.stepField(back: true) && writer.selectedRange() == caret(at + 7), "Back to first argument")
        press("<Tab><Tab>")
        try require(writer.selectedRange() == caret(at + 11), "Leave final argument")
        try clean()

        put(#"\fr"#)
        try await select("frac")
        press("<Tab>")
        type(#"\fr"#)
        try await select("frac")
        press("<Tab>")
        type("x")
        press("<Tab>")
        type("y")
        press("<Tab><Tab>")
        type("z")
        press("<Tab>")
        let nested = #"\frac{\frac{x}{y}}{z}"#
        try require(
            writer.string == with(nested) && writer.selectedRange() == caret(at + nested.utf16.count),
            "Nested fields did not restore the outer argument")
        try await wait("only literal fraction on peer") {
            guest.string == with(nested) && alice.synced && bob.synced
        }
        try clean()
        output("PASS  Nested completion resumes the outer arguments and sends only TeX")

        let vim = VimSettings.shared
        vim.activate(true)
        writer.setSelectedRange(caret(at))
        press(#"qci\fr"#)
        try await select("frac")
        press("<Tab>a<Tab>b<Tab><Esc>q")
        try require(writer.string == with(#"\frac{a}{b}"#) && writer.vim.mode == .normal, "Vim argument movement")
        press("u")
        try require(writer.string == saved, "Vim template undo")
        writer.setSelectedRange(caret(at))
        press("@c")
        try require(writer.string == with(#"\frac{a}{b}"#), "Vim command macro replay")
        press("u")
        vim.activate(false)
        try require(writer.string == saved, "Vim command macro undo")
        output("PASS  Required argument navigation, Vim Tab, Escape, macro playback and undo")

        bob.select(preamble)
        let importText = "\n\\usepackage{booktabs,stmaryrd}\n\\newcommand{\\cosetOperator}[1]{T_{#1}}\n"
        guest.replace(caret(before.utf16.count), with: importText)
        try await wait("remote preamble update") {
            refs.index?.catalog.lookup("cosetOperator", environment: false) != nil && alice.synced && bob.synced
        }
        if TeXPackages().read("booktabs.sty") != nil {
            put(#"\topr"#)
            try await select("toprule", origin: "booktabs.sty")
            shot("PackageCommand")
            press("<Tab>")
            try require(writer.string == with(#"\toprule"#), "Missing command from booktabs")
            try clean()
        }
        if TeXPackages().read("stmaryrd.sty") != nil {
            put(#"\llbr"#)
            try await select("llbracket", origin: "stmaryrd.sty")
            let appearance = scroll.appearance
            scroll.appearance = NSAppearance(named: .darkAqua)
            shot("PackageDark")
            scroll.appearance = appearance
            press("<Tab>")
            try require(writer.string == with(#"\llbracket"#), "Missing math symbol")
            try clean()
        }
        put(#"\cosetOp"#)
        try await select("cosetOperator", origin: "preamble.tex")
        let old = refs.picker?.subviews.first as? NSButton
        let unchanged = alice.activeText
        guest.history.undo()
        try await wait("removed preamble with chooser open") {
            alice.sources[preamble] == before && refs.index != nil
                && refs.index?.catalog.lookup("cosetOperator", environment: false) == nil && alice.synced
                && bob.synced
        }
        old?.performClick(nil)
        try require(
            writer.string == unchanged && refs.picker == nil, "Stale command inserted after removing a package")
        try clean()
        output("PASS  Offline package commands, source provenance and live preamble invalidation")

        // The table option loads colortbl during the actual typeset.
        // Discover the command in the other window without parsing the
        // option as a rule in the app.
        let localTeX = TeXPackages()
        if localTeX.read("xcolor.sty") != nil && localTeX.read("colortbl.sty") != nil {
            let option = "\n\\usepackage[table]{xcolor}\n"
            guest.replace(caret(before.utf16.count), with: option)
            try await wait("table option on peer") {
                refs.index != nil && alice.sources[preamble] == before + option && alice.synced && bob.synced
            }
            alice.build(full: true)
            try await wait("actual packages from pdfLaTeX", timeout: 25) {
                refs.index?.catalog.installedPackages?.contains("colortbl.sty") == true
            }
            put(#"\rowcol"#)
            try await select("rowcolor", origin: "colortbl.sty")
            shot("IndirectPackage")
            press("<Tab>")
            try require(writer.string == with(#"\rowcolor"#), "Indirect package command")
            try clean()
            guest.history.undo()
            try await wait("immediate removal after changing options") {
                alice.sources[preamble] == before && refs.index != nil && alice.synced && bob.synced
                    && refs.index?.catalog.lookup("rowcolor", environment: false) == nil
            }
            output("PASS  A real typeset discovers an option-dependent command and a remote removal invalidates it")
        }

        bob.setSuggesting(true)
        guest.replace(caret(before.utf16.count), with: importText)
        try await wait("proposed preamble update") {
            refs.index?.catalog.lookup("cosetOperator", environment: false)?.proposed == true && alice.synced
                && bob.synced
        }
        put(#"\cosetOp"#)
        try await select("cosetOperator")
        press("<Tab>")
        try require(writer.string == with(#"\cosetOp"#), "Proposed command escaped into direct text")
        refs.dismiss()
        try clean()
        alice.setSuggesting(true)
        put(#"\cosetOp"#)
        try await select("cosetOperator")
        press("<Tab>")
        try require(
            writer.string == with(#"\cosetOperator{}"#) && alice.sources[home] == saved,
            "Suggested command did not stay proposed")
        writer.history.undo()
        writer.history.undo()
        alice.setSuggesting(false)
        guest.history.undo()
        bob.setSuggesting(false)
        bob.select(bob.masterID)
        try await wait("return both writers to the sample") {
            writer.string == saved && guest.string == saved && alice.sources[preamble] == before
                && alice.openSuggestionsCount == 0
                && refs.index?.catalog.lookup("cosetOperator", environment: false) == nil && alice.synced
                && bob.synced
        }
        output("PASS  Proposed preamble guarded, suggested completion and tracked undo")
    }
}
