import Foundation

@main struct WritingSmoke {
    static func main() {
        lists()
        parameters()
        report()
        passages()
        dependencies()
    }

    static func parameters() {
        let files = [
            "main.tex", "sections/one.tex", "sections/two.tex", "books.bib", "papers.bib",
            "images/flower.png", "images/flower.pdf", "images/résumé.pdf", "images/large plot.jpg",
            "bad#key.png", "not.svg", ".private.tex", "reading.bst",
        ]
        let manifest = files.map { ProjectFile(["id": $0, "path": $0]) }
        func check(_ input: String, _ expected: String?, line: UInt = #line) {
            let caret = (input as NSString).range(of: "|").location
            let value = input.replacingOccurrences(of: "|", with: "")
            let file = "sections/one.tex"
            let main = #"\input{sections/one}\label{sec:finite-groups}\newtheorem{pr}{Proposition}"#
            let change = ProposedEdit(
                id: "p", range: NSRange(location: main.utf16.count, length: 0),
                replacement: #"\label{sec:finite-groups-2}"#, author: "writer",
                editable: true, hasDiscussion: false)
            let index = ReferenceIndex.Cache(useInstalled: false)
                .build(
                    .init(
                        master: "main.tex", files: manifest, sources: ["main.tex": main, file: value],
                        proposals: ["main.tex": ReviewText(main, [change])]))
            var actual: String?
            if let slot = index.documents[file]?.completion(at: caret), slot.isParameter,
                let choice = ParameterChoice.matches(slot, at: caret, file: file, in: index).first
            {
                let (edit, after) = slot.completion(choice.value)
                let completed = (value as NSString).replacingCharacters(in: edit.range, with: edit.text)
                actual = (completed as NSString)
                    .replacingCharacters(in: NSRange(location: after, length: 0), with: "|")
            }
            precondition(
                actual == expected,
                "Parameter \(line) expected \(String(describing:expected)) but got \(String(describing:actual))")
        }
        check(#"\input{tw|"#, #"\input{sections/two}|"#)
        check(#"\input{./sections/two.t|}"#, #"\input{./sections/two.tex}|"#)
        check(#"\include{sections/|}"#, #"\include{sections/two}|"#)
        check(#"\includeonly{one, tw|}"#, #"\includeonly{one, sections/two}|"#)
        check(
            #"\includegraphics*[width=.5\linewidth]{resu|}"#,
            #"\includegraphics*[width=.5\linewidth]{images/résumé.pdf}|"#)
        check(
            #"\includegraphics{1}\includegraphics{flower.pn|}"#,
            #"\includegraphics{1}\includegraphics{images/flower.png}|"#)
        check(
            #"\includegraphics{1}\includegraphics{large pl|}"#,
            #"\includegraphics{1}\includegraphics{images/large plot}|"#)
        check(#"\bibliography{books, |}"#, #"\bibliography{books, papers}|"#)
        check(#"\addbibresource[location=local]{pa|"#, #"\addbibresource[location=local]{papers.bib}|"#)
        check(#"\bibliographystyle{r|}"#, #"\bibliographystyle{reading}|"#)
        check(#"\section{Finite groups}\label{|}"#, #"\section{Finite groups}\label{sec:finite-groups-3}|"#)
        check(#"\begin{pr}[Finite index]\label{|"#, #"\begin{pr}[Finite index]\label{prop:finite-index}|"#)
        check(
            #"\begin{figure}\caption{A Cayley graph}\label{|}"#,
            #"\begin{figure}\caption{A Cayley graph}\label{fig:cayley-graph}|"#)
        check(
            #"\begin{figure*}\caption{Both columns}\label{|}"#,
            #"\begin{figure*}\caption{Both columns}\label{fig:both-columns}|"#)
        check(#"\section{Cosets}\begin{proof}\label{|}"#, nil)
        for text in [
            #"\input{main|}"#, #"\include{one|}"#, #"\input{../|}"#, #"\includegraphics{bad|}"#,
            #"\includegraphics{svg|}"#, #"\verb+\input{tw|}+"#, #"% \bibliography{|}"#,
            #"\section*{Groups}\label{|}"#, #"\section{Cosets}\label{my|}"#,
            #"\begin{theorem*}\label{|}"#, #"\section{Test}\label{a}\label{|}"#,
        ] { check(text, nil) }
        print("PASS  Project file arguments, command-specific extensions, safe paths and unique contextual labels")
    }

    static func dependencies() {
        let files = ["main.tex", "chapter.tex", "refs.bib"].map { ProjectFile(["id": $0, "path": $0]) }
        let main = #"\input{chapter}\bibliography{refs} See also \ref{old}."#
        let chapter = #"\label{old}"#
        func proposal(_ source: String, _ replacement: String) -> ReviewText {
            ReviewText(
                source,
                [
                    ProposedEdit(
                        id: "proposal", range: NSRange(location: 0, length: 0), replacement: replacement,
                        author: "writer", editable: true, hasDiscussion: false)
                ])
        }
        let input = ReferenceIndex.Input(
            master: "main.tex", files: files,
            sources: ["main.tex": main, "chapter.tex": chapter, "refs.bib": ""],
            proposals: [
                "chapter.tex": proposal(chapter, #"\label{pending}"#),
                "refs.bib": proposal("", #"@book{forthcoming,title={Soon}}"#),
            ], originalOnly: true)
        func dependencies(_ edit: SourceEdit) -> [ReferenceKey] {
            ReferenceIndex.pendingDefinitions(input, file: "main.tex", edit: edit)
        }
        let pending = ReferenceKey("pending", citation: false)
        let forthcoming = ReferenceKey("forthcoming", citation: true)
        precondition(
            dependencies(SourceEdit(at: 0, #"\ref{pending} \cite{forthcoming}"#)) == [pending, forthcoming])
        precondition(dependencies(SourceEdit((main as NSString).range(of: "old"), "pending")) == [pending])
        precondition(dependencies(SourceEdit(at: 0, #"\ref{old} \ref{missing} \cite{pending}"#)).isEmpty)
        precondition(dependencies(SourceEdit(at: 0, #"\label{pending}\ref{pending}"#)).isEmpty)
        precondition(dependencies(SourceEdit(at: 0, #"% \ref{pending}"#)).isEmpty)
        print(
            "PASS  Review dependencies, key-only replacement, Original view, same-edit definition and literal TeX")
    }

    static func report() {
        let files = ["main.tex", "chapter.tex", "refs.bib", "other.bib", "dormant.tex"]
        let title = #"\label{key}\input{chapter}\bibliography{refs,other}"#
        let main =
            title + "\r\n🧮 " + #"\cref{key,missing} and \eqref{key} \cite[see \ref{key}]{key,bad}"# + "\n"
                + #"""
                \cite{half,unfinished
                \cite{\unknown}
                % \ref{comment}
                \nocite{*} \verb+\ref{verb}+ \ref{a search}
                \begin{verbatim}\ref{raw}\end{verbatim}
                \newcommand{\demo}{\ref{example}}
                \cite{local}\bibitem[Doe]{local} A book.
                \end{document}\ref{late}
                """#
        let chapter = "\\label{key}\n\\ref{key}\n\\ref{missing}\n\\input{main}"
        let sources = [
            "main.tex": main, "chapter.tex": chapter, "dormant.tex": "\\label{missing}",
            "refs.bib": "@book{key,title={A}}", "other.bib": "@article{key,title={B}}",
        ]
        let cache = ReferenceIndex.Cache(useInstalled: false)
        var input = ReferenceIndex.Input(
            master: "main.tex", files: files.map { ProjectFile(["id": $0, "path": $0]) },
            sources: sources, proposals: [:])
        let index = cache.build(input)
        let report = ReferenceReport(index)
        let label = ReferenceKey("key", citation: false)
        let citation = ReferenceKey("key", citation: true)
        precondition(Set(report.duplicates) == [label, citation])
        precondition(
            Set(report.unresolved) == [
                ReferenceKey("missing", citation: false), ReferenceKey("bad", citation: true),
            ])
        precondition(report.entries[label]?.uses.map(\.line) == [2, 2, 2, 2])
        precondition(report.entries[citation]?.uses.count == 1)
        precondition(report.entries[ReferenceKey("missing", citation: false)]?.uses.count == 2)
        precondition(report.entries[ReferenceKey("local", citation: true)]?.definitions.count == 1)
        for (key, entry) in report.entries {
            for place in entry.definitions + entry.uses {
                let expected = (sources[place.file]! as NSString).substring(with: place.range)
                precondition(expected.sameSource(as: key.name), "Location drifted")
                precondition(index.symbol(in: place.file, at: place.range.location) == key, "Key under cursor")
            }
        }
        let next = ProposedEdit(
            id: "new", range: NSRange(location: 0, length: 0), replacement: "\\label{missing}",
            author: "writer", editable: true, hasDiscussion: false)
        input = .init(
            master: input.master, files: input.files, sources: sources,
            proposals: ["chapter.tex": ReviewText(chapter, [next])])
        let revised = ReferenceReport(cache.build(input))
        precondition(
            revised.unresolved.count == 1
                && revised.entries[ReferenceKey("missing", citation: false)]?.definitions.first?.proposed == true)
        input.originalOnly = true
        precondition(ReferenceReport(cache.build(input)).count == report.count)
        precondition(ReferenceKey("e\u{301}", citation: false) != ReferenceKey("é", citation: false))
        print(
            "PASS  All uses, duplicate and unresolved labels and citations, UTF-16 ranges, scope, editions and literal TeX"
        )
    }

    static func passages() {
        let main = #"""
        \newtheorem{result}{Claim}
        \section{Finiteness}
        \begin{result}[Compactness]\label{r}a\end{result}% boundary
        \begin{proof}See \ref{r}.\end{proof} Also \ref{r}.
        \begin{proof}[A separate proof]\ref{r}\end{proof}
        \ref{unknown}\cite{key}\bibliography{articles}
        """#
        let files = ["main.tex", "articles.bib"].map { ProjectFile(["id": $0, "path": $0]) }
        let cache = ReferenceIndex.Cache(useInstalled: false)
        let index = cache.build(.init(master: "main.tex", files: files, sources: [
            "main.tex": main, "articles.bib": "@book{key,title={A great book},author={Noether},year={1918}}",
        ], proposals: [:]))
        let report = ReferenceReport(index)
        let numbers = ["r": "1.3"]
        let key = ReferenceKey("r", citation: false)
        let row = report.entries[key]!
        precondition(row.title(key, numbers) == "Claim 1.3 (Compactness)")
        precondition(row.uses.compactMap { $0.passage(numbers) } == [
            "Proof of Claim 1.3 (Compactness)", "Finiteness", "Proof (A separate proof)",
        ])
        precondition(report.matching("compact 1.3", numbers: numbers) == [key])
        precondition(report.matching("Noether 1918", numbers: numbers) == [ReferenceKey("key", citation: true)])
        let tag = ReferenceKey("standalone", citation: false)
        let article = ReferenceKey("article", citation: true)
        func browse(_ extra: String) -> ReferenceReport {
            ReferenceReport(cache.build(.init(master: "main.tex", files: files, sources: [
                "main.tex": main + "\n\\label{standalone}\n" + extra,
                "articles.bib": "@book{key,title={A great book}}\n@article{article,title={Untitled Article}}",
            ], proposals: [:])))
        }
        let either = browse("% \\nocite{*}\n\\nocite{")
        precondition(Set(either.matching("", numbers: [:], scope: .unused)) == [tag, article])
        precondition(either.matching("article", numbers: [:], scope: .unused) == [article])
        precondition(either.matching("", numbers: [:], scope: .issues) == [ReferenceKey("unknown", citation: false)])
        let all = browse("\\nocite{*}")
        precondition(all.matching("", numbers: [:], scope: .unused) == [tag])
        precondition(all.bibliographyUses.count == 1 && all.bibliographyUses.first?.detail == "\\nocite{*}")
        precondition(all.entries[ReferenceKey("*", citation: true)] == nil)
        precondition(report.coversWarning("Reference 'unknown' on page 2 undefined on input line 8."))
        precondition(!report.coversWarning("Citation 'unknown' on page 2 undefined on input line 8."))
        precondition(!report.coversWarning("Reference 'generated' on page 2 undefined on input line 8."))
        print("PASS  Printed theorem names, adjacent proofs, title and author lookup, scoped warning deduplication")
    }

    static func lists() {
        func check(_ before: String, _ after: String?, line: UInt = #line) {
            let at = (before as NSString).range(of: "|").location
            let source = before.replacingOccurrences(of: "|", with: "")
            let plan = LaTeXList.insertion(in: source, at: at, indent: "  ", newline: "\n")
            let actual: String? = plan.map {
                let text = (source as NSString).replacingCharacters(in: $0.edit.range, with: $0.edit.text)
                return (text as NSString).replacingCharacters(in: NSRange(location: $0.caret, length: 0), with: "|")
            }
            precondition(
                actual == after,
                "List \(line) expected \(String(describing:after)), got \(String(describing:actual))")
        }
        let open = "\\begin{itemize}\n"
        let close = "\n\\end{itemize}"
        check("\\begin{itemize}|", open + "  \\item |")
        check("\\begin{itemize}|\\end{itemize}", open + "  \\item |" + close)
        check("  \\begin{enumerate}[label={\\alph*)}]|", "  \\begin{enumerate}[label={\\alph*)}]\n    \\item |")
        check("\\begin{description}|", "\\begin{description}\n  \\item[|] ")
        check(open + "  \\item 🥥|" + close, open + "  \\item 🥥\n  \\item |" + close)
        check(open + "\\item[Two] one| two", open + "\\item[Two] one\n\\item |two")
        check(open + "\\item 50\\% \\emph{ok} $x$|", open + "\\item 50\\% \\emph{ok} $x$\n\\item |")
        check(open + "\\item A\n  \\item |" + close + "\nNext", open + "\\item A" + close + "|\nNext")
        check(open + "\\item A\n\\item |\n\\end{itemize} % keep", open + "\\item A" + close + "| % keep")
        let nested = open + "  \\item Outer\n  \\begin{description}\n"
        check(nested + "    \\item[Term] Inner|", nested + "    \\item[Term] Inner\n    \\item[|] ")
        check(nested + "    \\item[Term|] ", nested + "    \\item[Term] |")
        check(nested + "    \\item[Term|]", nested + "    \\item[Term] |")
        check(nested + "    \\item[|] ", nested + "    \\item[] |")
        check(
            nested + "    \\item[Term] Inner\n    \\item[] |\n  \\end{description}" + close,
            nested + "    \\item[Term] Inner\n  \\end{description}|" + close)
        check(
            nested + "    \\item[Term] Inner\n    \\item[|] \n  \\end{description}" + close,
            nested + "    \\item[Term] Inner\n  \\end{description}|" + close)
        check("\\begin{enumerate}\r\n\t\\item 1|\r\n", "\\begin{enumerate}\r\n\t\\item 1\r\n\t\\item |\r\n")
        for example in [
            "\\item Outside|", "% \\begin{itemize}\n\\item Outside|", open + "\\itemized abc|",
            open + "Plain text|", open + "\\item A % note|", open + "\\item A\n  More|",
            open + "\\item \\emph{half| done}", open + "\\item $x| = y$", open + "\\item A\\verb!xx|!",
            open + "\\item [Not| finished] X", open + "\\item |" + close, open + "\\item A\n\\item |\n\\item B",
            open + "\\item X\n\\begin{proof}\n\\item Inside|", open + "\\begin{verbatim}\n\\item Code|",
            open + "\\newcommand{\\x}{\n\\item Inside|\n}", open + "\\emph{\n\\item Inside|\n}",
            open + "\\item A\n\\end{itemize}\n\\item Outside|", open + "\\item A\n\\item |" + close + " keep",
            "\\begin{description}[incomplete|", open + "\\item wo|rd",
        ] { check(example, nil) }
        print("PASS  Nested lists, options, descriptions, CRLF, splitting, exiting and protected source")
    }
}
