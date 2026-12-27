import Foundation

@main struct ReferenceSmoke {
    static func check(_ ok: Bool, _ why: String, line: UInt = #line) {
        if !ok {
            print("FAIL reference check \(line): \(why)")
            exit(1)
        }
    }
    static func input(
        _ sources: [String: String], root: String = "main.tex",
        proposals: [String: ReviewText] = [:]
    ) -> ReferenceIndex.Input {
        .init(
            master: root, files: sources.keys.map { ProjectFile(["id": $0, "path": $0]) },
            sources: sources, proposals: proposals)
    }

    static func main() throws {
        let demo = ["main.tex", "sections/counting.tex"]
        var files = Dictionary(
            uniqueKeysWithValues: try demo.map { path in
                (path, try String(contentsOfFile: "demo/" + path, encoding: .utf8))
            })
        files["old.tex"] = #"\label{thm:lagrange}\label{old}"#
        let cache = ReferenceIndex.Cache()
        let example = cache.build(input(files))
        let first = example.matches("lag", command: "ref").first
        check(first?.title == "Theorem · Lagrange" && first?.key == "thm:lagrange", "find by suffix and title")
        check(first?.location == "sections/counting.tex · 28", "exact bundled file and line")
        check(example.targets.count == 5 && cache.scans == 2, "ignore dormant documents")
        check(example.matches("finite group", command: "ref").first?.key == "thm:lagrange", "search theorem text")
        check(example.matches("left and right", command: "ref").first?.key == "fig:partitions", "figure caption")
        check(example.matches("partition", command: "ref").first?.key == "cor:partition", "corollary ranks first")
        _ = cache.build(input(files))
        check(cache.scans == 2, "reuse all unchanged files")
        files["main.tex"] = "📝\r\n" + files["main.tex"]!
        let next = cache.build(input(files))
        check(
            cache.scans == 3 && next.targets.first?.label.line == 34, "only changed file scanned, CRLF counted once"
        )
        check(cache.build(input(files, root: "old.tex")).targets.count == 2, "switch master")

        // Compare the incremental result with a fresh scan. This includes
        // a use before a label, a later command, Unicode, and CRLF.
        for value in ["l", "lagrange", "thm:lagrange", "s_1.2"] {
            let old = "α 👋 \\ref{ll}\r\n\\begin{theorem}\\label{new}Z.\\end{theorem}\n\\ref{new}"
            let fresh = old.replacingOccurrences(of: "{ll}", with: "{\(value)}")
            let end = NSMaxRange((fresh as NSString).range(of: "{\(value)}")) - 1
            let fast = TeXReferences(old).updatingKey(in: fresh, caret: end)
            let full = TeXReferences(fresh)
            check(
                fast?.arguments == full.arguments && fast?.labels.map(\.range) == full.labels.map(\.range),
                "incremental positions")
            check(
                TeXReferences(old).updatingKey(in: fresh + "!", caret: end) == nil, "another edit forces a rescan")
        }
        for ending in ["", "}", "\n\\section{Later}\n\\ref{new}"] {
            var scan = TeXReferences("\\ref{G" + ending)
            for value in ["Given", "Given ", "Given a", "Given an", "Given ", "Given  ", "Given  an"] {
                let input = "\\ref{" + value
                let full = TeXReferences(input + ending)
                let updated = scan.updatingKey(in: full.text, caret: input.utf16.count)
                check(
                    updated?.arguments == full.arguments
                        && updated?.sites.map(\.header) == full.sites.map(\.header),
                    "incremental search across words: " + full.text)
                scan = full
            }
        }
        for line in [
            #"\section{See \ref{ll}}\label{sec:example}"#, #"\label{thing}Also \ref{ll}"#,
            #"\begin{equation}\ref{ll}\label{eq:mass}\end{equation}"#,
        ] {
            let fresh = line.replacingOccurrences(of: "{ll}", with: "{zz}")
            let end = NSMaxRange((fresh as NSString).range(of: "{zz}")) - 1
            check(TeXReferences(line).updatingKey(in: fresh, caret: end) == nil, "metadata must refresh")
        }
        let sample = #"""
            \section[Alt]{Café {et} thé}\label{sec:first}
            \% \label{escaped} \\% \label{bad}
            \\label{inert} \verb|\label{verb}\ref{fake}| \Verb*+\label{v2}+
            \begin{verbatim}
            \label{no}\input{old}
            \end{verbatim}
            \begin{minted}{tex}\label{bad}\end{minted}
            \begin{comment}\ref{ignored}\label{bad}\end{comment}
            \begin{lemma}[Title {with ] inside}]\label{lem:étoile}
            \end{lemma}
            \begin{align}
              f(x) &= x^2 \label{calculation}
            \end{align}
            \label{unclosed
            \label{\prefix:name} \label{#1} \label{with space}
            \label{a} \ref{good} % \ref{not}
            \end{document}
            \label{after}
            """#
        let doc = TeXReferences(sample)
        check(
            doc.labels.map(\.key) == ["sec:first", "escaped", "lem:étoile", "calculation", "a"],
            "ignore examples, incomplete commands, escaped slashes and macros")
        check(doc.labels[0].detail == "Café {et} thé", "section title")
        check(doc.labels[2].detail == "Title {with ] inside}", "nested theorem title")
        check(doc.labels[3].kind == "Equation" && doc.labels[3].detail.contains("x^2"), "equation excerpt")
        check(doc.includes.isEmpty && doc.arguments.map(\.key) == ["good"], "no phantom uses or inputs")
        let scan = cache.build(input(["main.tex": sample]))
        check(scan.matches("etoile", command: "ref").first?.key == "lem:étoile", "accent-insensitive search")
        check(scan.matches("", command: "eqref").first?.key == "calculation", "prefer equations")
        check(scan.matches("a", command: "eqref").first?.key == "a", "exact spelling wins")
        for label in doc.labels {
            check((sample as NSString).substring(with: label.range) == label.key, "UTF-16 label ranges")
        }
        let shared = cache.build(
            input(
                [
                    "paper/main.tex":
                        #"\include{a/one}\input{a/one.tex}\input{../../outside}\input{../linked.tex}"#,
                    "paper/a/one.tex": #"\input{../main}\input{two}\label{same}"#,
                    "paper/a/two.tex": #"\label{same}\label{same}"#,
                    "linked.tex": #"\label{linked}"#, "outside.tex": #"\label{outside}"#,
                ], root: "paper/main.tex"))
        check(
            shared.targets.count == 4 && shared.definitions("same").count == 3,
            "relative paths, cycles, distinct duplicates")
        check(
            Set(shared.targets.map(\.id)).count == 4 && shared.definitions("outside").isEmpty, "no escaping project"
        )
        let canon = cache.build(input(["main.tex": "\\label{é}\\label{e\u{301}}"]))
        check(
            canon.definitions("é").count == 1 && canon.definitions("e\u{301}").count == 1, "exact Unicode identity")

        func replace(_ before: String, _ expected: String, command: String = "ref") {
            let at = (before as NSString).range(of: "|").location
            let raw = before.replacingOccurrences(of: "|", with: "")
            let doc = TeXReferences(raw)
            check(ReferenceArgument.possible(raw as NSString, at: at), "typing gate for " + before)
            guard let argument = doc.argument(at: at) else {
                check(false, "missing slot for " + before)
                return
            }
            check(argument.command == command, "command")
            let (edit, caret) = argument.completion("thm:lagrange")
            let result = (raw as NSString).replacingCharacters(in: edit.range, with: edit.text)
            let marked = (result as NSString)
                .replacingCharacters(in: NSRange(location: caret, length: 0), with: "|")
            check(marked == expected, "wanted \(expected), got \(marked)")
        }
        replace(#"🧮 See \ref{lag|"#, #"🧮 See \ref{thm:lagrange}|"#)
        replace(#"\ref{la|gr}"#, #"\ref{thm:lagrange}|"#)
        replace(#"\ref{Given an|"#, #"\ref{thm:lagrange}|"#)
        replace(#"\ref{Given an|}"#, #"\ref{thm:lagrange}|"#)
        replace(#"\ref{Given an| in this paragraph."#, #"\ref{thm:lagrange}| in this paragraph."#)
        replace(#"\ref{Given an| with $x$ here."#, #"\ref{thm:lagrange}| with $x$ here."#)
        replace(#"\ref{Given an| % note"#, #"\ref{thm:lagrange}| % note"#)
        replace(#"\cref{a, Given an|, next}"#, #"\cref{a, thm:lagrange|, next}"#, command: "cref")
        for q in ["Given", "Given ", "Given a", "Given an", "Given  an"] {
            let text = "\\ref{" + q
            let doc = TeXReferences(text)
            let slot = doc.argument(at: text.utf16.count)
            check(slot?.query(at: text.utf16.count) == q.trimmingCharacters(in: .whitespaces), "open phrase " + q)
        }
        replace(#"\ref{|}"#, #"\ref{thm:lagrange}|"#)
        replace(#"\ref*  {  lag|  }."#, #"\ref*  {  thm:lagrange  }|."#)
        replace(#"\cref{aa,  la|gr ,bb}"#, #"\cref{aa,  thm:lagrange| ,bb}"#, command: "cref")
        replace(#"\Cref{abc, |}"#, #"\Cref{abc, thm:lagrange}|"#, command: "Cref")
        replace("\\ref{\n  Given an|}", "\\ref{\n  thm:lagrange}|")
        replace("\\cref{abc,\n  Given an|, next}", "\\cref{abc,\n  thm:lagrange|, next}", command: "cref")
        replace("\\cref{abc,\n  lag|}", "\\cref{abc,\n  thm:lagrange}|", command: "cref")
        replace("\\eqref{lag|\n}", "\\eqref{thm:lagrange\n}|", command: "eqref")
        replace("\\ref{lag|\n\n\\input{article}", "\\ref{thm:lagrange}|\n\n\\input{article}")
        for (text, expected) in [
            (#"See \ref{Given an in this proof."#, #"\ref{lem:transfer}"#),
            (#"See \ref*  {Given an}."#, #"\ref* {lem:transfer}"#),
            (#"See \cref{first, Given an, third}."#, #"\cref{first, lem:transfer, third}"#),
            (#"See \Cref{first, Given an"#, #"\Cref{first, lem:transfer}"#),
        ] {
            let at = NSMaxRange((text as NSString).range(of: "Given an"))
            let scan = TeXReferences(text)
            let slot = scan.argument(at: at)
            check(slot.map { scan.preview($0, inserting: "lem:transfer") } == expected, "label preview " + text)
        }
        let usage = TeXReferences(#"\cref{first,second}"#)
        check(usage.argument(at: 0, forNavigation: true)?.key == "first", "jump on command")
        check(
            usage.argument(at: usage.text.utf16.count, forNavigation: true)?.key == "second",
            "jump after closing brace")
        check(usage.argument(at: usage.text.utf16.count) == nil, "no completion outside slot")
        for literal in [
            #"\uncite{a}"#, #"\myref{key}"#, #"\ref{\macro}"#,
            #"\\ref{abc}"#, #"\verb*|\ref{lag}|"#, #"%\ref{lag}"#, #"\ref{key,more}"#,
        ] {
            check(TeXReferences(literal).arguments.isEmpty, "invalid reference " + literal)
        }
        let sites = #"""
            \section{Graph colourings}
            \begin{lemma}[Extension of a colouring]
              Given
              an admissible colouring of the edges, the following holds.
            \end{lemma}
            \begin{theorem}
            Given an initial assignment, a solution exists.
            \label{thm:solution}
            \end{theorem}
            \begin{equation}x+y=z\end{equation}
            \begin{align}x&=y\\x&=z\end{align}
            \begin{equation*}x=y\end{equation*}
            \begin{equation}a=5\notag\end{equation}
            \begin{figure}[h]\caption[Fig]{Colour {classes}}\end{figure}
            \begin{table}\caption{Already named}\label{tab:existing}\end{table}
            \begin{figure}\caption*{Unnumbered}\end{figure}
            \begin{figure}No caption\end{figure}
            \begin{proof}No number here either\end{proof}
            \section*{Exercises}
            \subsection{Also named\label{sec:there}}
            \begin{lemma}\label{\computed}Already named\end{lemma}
            \begin{custom}[An aliased result]Here is a custom theorem.\end{custom}
            \begin{aside}No number here\end{aside}
            \newcommand{\fake}{\begin{lemma}A fake result\end{lemma}}
            \begin{verbatim}\begin{lemma}Example\end{lemma}\end{verbatim}
            % \section{An example}
            \begin{lemma}Broken
            """#
        let paper = [
            "main.tex": #"\input{pre}\input{results}\label{sec:graph-colourings}"#,
            "pre.tex": #"\newtheorem{custom}{Assertion}\newtheorem*{aside}{Aside}"#,
            "results.tex": sites, "old.tex": #"\section{Inactive}"#,
        ]
        let options = cache.build(input(paper))
        check(
            options.unlabelled.map(\.label.kind) == ["Section", "Lemma", "Equation", "Figure", "Assertion"],
            "offer only balanced, safe label sites \(options.unlabelled.map(\.title))")
        check(options.unlabelled.first?.key == "sec:graph-colourings-2", "unique generated key")
        let outline = PaperOutline.build(options).map { $0.displayName([:]) }
        check(outline.contains("Assertion (An aliased result)") && outline.contains("Aside")
            && !outline.contains("Inactive"), "numbered and unnumbered user environments follow the active document")
        let book = cache.build(input([
            "main.tex": #"""
            \newtheorem{thm}{Theorem}[section]\newtheorem*{note}{Note}
            \section{Cosets}
            \input{proofs}
            \section{Actions}
            \bibliography{works}
            """#,
            "proofs.tex": #"""
            \begin{thm}% note and label may follow comments
              [Lagrange]% adjacent label is below
              \label{lagrange}A statement.\end{thm}
            \begin{proof}By counting.\end{proof}
            \begin{note}[History]\label{not-a-counter}Background.\end{note}
            \begin{thm}An equation follows.\begin{equation}\label{inner}a=b\end{equation}\end{thm}
            % \begin{thm}[Ignore]
            \begin{verbatim}\begin{thm}[Literal]\end{thm}\end{verbatim}
            \input{main}
            """#,
        ]))
        let rows = PaperOutline.build(book)
        let counters = ["lagrange": "1.3", "not-a-counter": "1.3", "inner": "2"]
        check(rows.map { $0.displayName(counters) } == [
            "Cosets", "Theorem 1.3 (Lagrange)", "Proof", "Note (History)", "Theorem", "Actions", "Bibliography",
        ], "document order, literal theorem names, adjacent labels and cyclic inputs")
        check(rows.map(\.level) == [0, 1, 2, 1, 1, 0, 0] && rows[1].file == "proofs.tex" && rows[1].line == 1
            && rows[1].displayName([:]) == "Theorem (Lagrange)", "hierarchy, target and pre-build fallback")
        let found = options.matches("Given an", command: "ref")
        check(
            found.count == 2 && found.contains { $0.key == "thm:solution" } && found.contains { $0.needsLabel },
            "search a multi-line statement, with and without a label")
        check(options.matches("given   AN adm", command: "ref").first?.label.kind == "Lemma", "multiword prefix")
        check(
            options.matches("", command: "eqref").first?.label.kind == "Equation",
            "prefer unlabelled equations for eqref")
        let headers = options.unlabelled.map { (sites as NSString).substring(with: $0.label.range) }
        check(
            headers[1] == #"\begin{lemma}[Extension of a colouring]"#
                && headers[3] == #"\caption[Fig]{Colour {classes}}"#,
            "place after title or long caption")
        check(
            options.keyProblem("lem:new-key") == nil && options.keyProblem("thm:solution") != nil, "key collision")
        for bad in ["", "two words", "a,b", "x%y", #"x}\input{evil}"#, "a\nb", String(repeating: "x", count: 129)] {
            check(options.keyProblem(bad) != nil, "unsafe key")
        }
        let main = #"\label{A}\label{B}"#
        let approved = ["main.tex": main, "new.tex": #"\label{branch}"#]
        func patch(_ tag: String, _ start: Int, _ length: Int, _ replacement: String) -> ProposedEdit {
            ProposedEdit(
                id: tag, range: NSRange(location: start, length: length), replacement: replacement, author: "A",
                editable: true, hasDiscussion: false)
        }
        let projection = ReviewText(
            main,
            [
                patch("first", 0, 0, #"\input{new}\label{A}"#),
                patch("second", 16, 1, "C"),
            ])
        let review = cache.build(input(approved, proposals: ["main.tex": projection]))
        check(review.targets.map(\.key) == ["A", "A", "C", "branch"], "visible definitions only")
        check(
            review.targets.map(\.proposed) == [true, false, true, true],
            "duplicate proposal, edit, proposed include")
        let heading = #"\section{Waiting}"#
        let pending = heading + #"\section{Open}"#
        var inOriginal = input(
            ["main.tex": pending],
            proposals: [
                "main.tex": ReviewText(pending, [patch("pending", heading.utf16.count, 0, #"\label{sec:pending}"#)])
            ])
        inOriginal.originalOnly = true
        let reserved = cache.build(inOriginal)
        check(
            reserved.unlabelled.map(\.label.detail) == ["Open"] && reserved.targets.isEmpty,
            "avoid naming something that already has a pending label in Original")
        check(reserved.keyProblem("sec:pending") != nil, "reserve proposed key even if hidden")
        let original = cache.build(input(approved))
        check(
            original.targets.map(\.key) == ["A", "B"] && !original.targets.contains(where: \.proposed), "Original")
        print(
            "PASS  Reference scope, literal TeX, ranking, UTF-16 slots, duplicates, proposal dependencies and cache reuse"
        )
    }
}
