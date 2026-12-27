import Foundation

@main struct CommandSmoke {
    static func main() {
        let base = #"""
            \newtheorem{prop}{Proposition}
            \newenvironment{demo}{}{}
            \newcommand{\coordinate}[2]{(#1,#2)}
            \begin{document}
            """#
        let index = ReferenceIndex.Cache(useInstalled: false)
            .build(
                .init(
                    master: "m", files: [ProjectFile(["id": "m", "path": "paper.tex"])],
                    sources: ["m": base], proposals: [:]))
        let catalog = index.catalog
        func tryIt(_ marked: String, name: String, expected: String?, line: UInt = #line) {
            let at = (marked as NSString).range(of: "|").location
            let text = marked.replacingOccurrences(of: "|", with: "")
            var result: String?
            if let slot = CommandSlot.find(TeXReferences(text), at: at, automatic: true),
                let item = slot.choices(catalog).first(where: { $0.name == name })
            {
                let proposal = slot.expansion(item, indent: "  ")
                let changed = (text as NSString)
                    .replacingCharacters(in: proposal.edit.range, with: proposal.edit.text)
                result = (changed as NSString)
                    .replacingCharacters(in: NSRange(location: proposal.caret, length: 0), with: "|")
            }
            guard result == expected else {
                print(
                    "FAIL  Command \(line) expected \(String(describing:expected)) for \(marked) got \(String(describing:result))"
                )
                exit(1)
            }
        }
        tryIt(#"\beg|"#, name: "begin", expected: #"\begin{|}"#)
        tryIt(#"\beg|{proof}"#, name: "begin", expected: #"\begin|{proof}"#)
        tryIt(#"\sec|[Short]{Long}"#, name: "section", expected: #"\section|[Short]{Long}"#)
        tryIt(#"\coor|After."#, name: "coordinate", expected: #"\coordinate{|}{}After."#)
        tryIt(#"\coor|dinate{p}{q}"#, name: "coordinate", expected: #"\coordinate|{p}{q}"#)
        tryIt(#"A \coor|."#, name: "coordinate", expected: #"A \coordinate{|}{}."#)
        tryIt(#"\begin{prop|"#, name: "prop", expected: "\\begin{prop}\n  |\n\\end{prop}")
        tryIt("  \\begin{de|}\r\n", name: "demo", expected: "  \\begin{demo}\r\n    |\r\n  \\end{demo}\r\n")
        tryIt(#"Inline \begin{de|} body"#, name: "demo", expected: "Inline \\begin{demo}\n  |\n\\end{demo} body")
        tryIt(
            #"\begin{it|}After."#, name: "itemize", expected: "\\begin{itemize}\n  \\item |\n\\end{itemize}After."
        )
        tryIt(
            #"\begin{it|After."#, name: "itemize", expected: "\\begin{itemize}\n  \\item |\n\\end{itemize}After.")
        tryIt(#"\beg|After."#, name: "begin", expected: #"\begin{|}After."#)
        tryIt(#"\beg|in particular"#, name: "begin", expected: #"\begin{|}in particular"#)
        tryIt(#"\beg|in{proof}"#, name: "begin", expected: #"\begin|{proof}"#)
        tryIt(#"\beg|Text{group}"#, name: "begin", expected: #"\begin{|}Text{group}"#)
        tryIt(
            "  \\begin{it|}Following 🌿\r\n", name: "itemize",
            expected: "  \\begin{itemize}\r\n    \\item |\r\n  \\end{itemize}Following 🌿\r\n")
        tryIt(#"\begin{de|}Text \end{demo}"#, name: "demo", expected: #"\begin{demo}|Text \end{demo}"#)
        tryIt(#"\begin{prop|}More"#, name: "prop", expected: "\\begin{prop}\n  |\n\\end{prop}More")
        tryIt(#"\begin{de|}[Title]"#, name: "demo", expected: #"\begin{demo}|[Title]"#)
        tryIt("\\begin{de|}\nbody\n\\end{demo}", name: "demo", expected: "\\begin{demo}|\nbody\n\\end{demo}")
        tryIt(
            "\\begin{prop}\n\\begin{demo}text\n\\end{|", name: "demo",
            expected: "\\begin{prop}\n\\begin{demo}text\n\\end{demo}|")
        tryIt(
            #"\begin{prop}\begin{demo}\end{demo}\end{|}"#, name: "prop",
            expected: #"\begin{prop}\begin{demo}\end{demo}\end{prop}|"#)
        tryIt(#"\begin{prop}\begin{demo}\end{prop}\end{|"#, name: "demo", expected: nil)
        tryIt(#"\begin{it|"#, name: "itemize", expected: "\\begin{itemize}\n  \\item |\n\\end{itemize}")
        tryIt(
            #"\begin{des|"#, name: "description", expected: "\\begin{description}\n  \\item[|] \n\\end{description}"
        )
        tryIt("\\begin{enumerate}\n  \\it|", name: "item", expected: "\\begin{enumerate}\n  \\item |")
        for trial in [
            #"A % \sec|"#, #"\\sec|"#, #"\verb+\sec|+"#, #"\begin{verbatim}\sec|\end{verbatim}"#,
            #"\begin{lstlisting}\sec|"#, #"\end{document}\sec|"#, #"\newcommand{\foo}{\sec|}"#,
            #"ordinary sec|"#, #"\s|"#,
        ] { tryIt(trial, name: "section", expected: nil) }
        tryIt(#"A \% \sec|"#, name: "section", expected: #"A \% \section{|}"#)
        func block(_ marked: String, _ expected: String?, opening: Bool, lists: Bool = true, line: UInt = #line) {
            let caret = (marked as NSString).range(of: "|").location
            let text = marked.replacingOccurrences(of: "|", with: "")
            let plan =
                opening
                ? CommandSlot.afterOpening(in: text, at: caret, indent: "  ", lists: lists)
                : BlockLayout.display(in: text, at: caret, indent: "  ")
            let actual = plan.map { block in
                let replaced = (text as NSString).replacingCharacters(in: block.edit.range, with: block.edit.text)
                return (replaced as NSString)
                    .replacingCharacters(in: .init(location: block.caret, length: 0), with: "|")
            }
            if actual != expected {
                print("FAIL  Block insertion \(line) \(String(describing: actual))")
                exit(1)
            }
        }
        block(#"\begin{itemize}|After."#, "\\begin{itemize}\n  \\item |\n\\end{itemize}After.", opening: true)
        block(#"\begin{proof}|After."#, "\\begin{proof}\n  |\n\\end{proof}After.", opening: true)
        block(#"\begin{proof}|  After."#, "\\begin{proof}\n  |\n\\end{proof}  After.", opening: true)
        block("  \\begin{proof}|% tail\r\n", "  \\begin{proof}\r\n    |\r\n  \\end{proof}% tail\r\n", opening: true)
        block(#"\begin{proof}|[Name]"#, nil, opening: true)
        block(#"\begin{itemize}|Text \end{itemize}"#, nil, opening: true)
        block(#"\begin{itemize}|Text"#, nil, opening: true, lists: false)
        block(#"\begin{}|"#, nil, opening: true)
        block(#"% \begin{proof}|After."#, nil, opening: true)
        block(#"\verb+\begin{proof}|+"#, nil, opening: true)
        func display(_ source: String, _ expected: String?, line: UInt = #line) {
            block(source, expected, opening: false, line: line)
        }
        display(#"\[|"#, "\\[\n  |\n\\]")
        display("  \\[|More 🧩\r\n", "  \\[\r\n    |\r\n  \\]\r\n  More 🧩\r\n")
        display("Hence \\[|", "Hence \\[\n  |\n\\]")
        display(#"\|"#, nil)
        display(#"\\[|"#, nil)
        display(#"\[x|"#, nil)
        display(#"\[ |"#, nil)
        display(#"\[|x\]"#, nil)
        display("\\[|\nx\n\\]", nil)
        display(#"% \[|"#, nil)
        display(#"\verb+\[|+"#, nil)
        display(#"\begin{verbatim}\[|\end{verbatim}"#, nil)
        let input = TeXReferences(#"\cite{a} \begin{prop} \verb+\sec+ \end{|}"#)
        let revised = input.text.replacingOccurrences(of: "{a}", with: "{many more}")
        let fast = input.updatingKey(in: revised, caret: (revised as NSString).range(of: "}").location)!
        let full = TeXReferences(revised)
        precondition(fast.ignored == full.ignored)
        precondition(fast.environments.map(\.start) == full.environments.map(\.start))
        var fields = CompletionFields([6, 8, 9])
        precondition(fields.apply(SourceEdit(at: 6, "abc")))
        precondition(fields.step(back: false)?.position == 11)
        precondition(fields.apply(SourceEdit(at: 11, "🐙")))
        precondition(fields.step(back: true)?.position == 9)
        precondition(fields.step(back: false)?.position == 13)
        precondition(fields.step(back: false)?.position == 14)
        print(
            "PASS  Command context, multiline expansion, existing closers, indentation, inactive examples and field positions"
        )
    }
}
