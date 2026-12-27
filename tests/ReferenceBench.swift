import Foundation

/// Reproducible, offline benchmark of the actual index and matching path.
/// Run with COSET_REFERENCE_BENCH=1 scripts/check.sh.
@main struct ReferenceBench {
    static func main() {
        setbuf(stdout, nil)
        func check(_ ok: Bool, _ why: String) {
            if !ok {
                print("FAIL  " + why)
                exit(1)
            }
        }
        let clock = ContinuousClock()
        func elapsed(_ start: ContinuousClock.Instant) -> Double {
            let time = (clock.now - start).components
            return Double(time.seconds) * 1000 + Double(time.attoseconds) / 1e15
        }
        func stats(_ name: String, _ times: [Double]) {
            let sorted = times.sorted()
            func p(_ n: Int) -> Double { sorted[(n * sorted.count + 99) / 100 - 1] }
            print(
                name, "n=\(times.count)",
                String(format: "median %.3f ms  p95 %.3f ms  max %.3f ms", p(50), p(95), sorted.last!))
        }
        var files = [String: String]()
        var main = "\\documentclass{article}\n\\begin{document}\n"
        for chapter in 0..<6 {
            main += "\\input{chapters/\(chapter)}\n"
            files["chapters/\(chapter).tex"] = (0..<60)
                .map { i in
                    let n = 60 * chapter + i
                    return """
                        \\section{An example of a quotient \(n)}\\label{sec:quotient-\(n)}
                        Here is a result in Chapter \(chapter) about the structure of finite groups and their quotients.
                        \\begin{lemma}[Finite subgroups \(n)]\\label{lem:finite-\(n)}
                        Every finite group acts on its set of left cosets by multiplication.
                        \\end{lemma}
                        See also Lemma~\\ref{lem:finite-\(n)} in Section~\\ref{sec:quotient-\(n)} and \\cite{work\(n)}.

                        """
                }
                .joined()
        }
        var changes = [ProposedEdit]()
        for i in 0..<250 {
            main += "\nThe \(i)th statement uses an "
            let at = main.utf16.count
            main += "example of an action on cosets. "
            changes.append(
                ProposedEdit(
                    id: "s\(i)", range: NSRange(location: at, length: 7),
                    replacement: "illustration \(i)", author: "writer", editable: false, hasDiscussion: false))
        }
        main += "\n\\bibliography{refs}\nSee also "
        let bib = (0..<10_000)
            .map { i in
                "@article{work\(i),author={Author\(i) and Writer, Amy},title={Group actions on cosets of index \(i)},year={\(1950+i%76)}}\n"
            }
            .joined()
        precondition(bib.utf8.count < 4 * 1024 * 1024)
        files["refs.bib"] = bib
        files["main.tex"] = main
        let paths = files.keys.sorted().map { ProjectFile(["id": $0, "path": $0]) }
        print(
            "Fixture", paths.count, "files,", bib.utf8.count, "bibliography bytes,",
            files.values.reduce(0) { $0 + $1.utf8.count }, "total bytes")
        var score = 0
        for tracked in [false, true] {
            let cache = ReferenceIndex.Cache(useInstalled: false)
            let label = tracked ? "250 open changes" : "approved"
            let queries = [
                "wo", "work9999", "Author92", "author9256 2000", "index 998", "group actions", "unmatched",
                "cosets 7777",
            ]
            var outlineTimes = [Double]()
            var ranking = [Double]()
            var rebuild = [Double]()
            var total = [Double]()
            var labelTime = [Double]()
            var projection = [Double]()
            var keyGate = [Double]()
            for i in 0...100 {
                let cite = i.isMultiple(of: 2)
                let q = cite ? queries[(i / 2) % queries.count] : (i % 4 == 1 ? "finite" : "quotient-\(i)")
                let before = main + (cite ? "\\cite{" : "\\ref{") + q
                let source = before + "}\n\\end{document}\n"
                files["main.tex"] = source
                let start = clock.now
                let view = tracked ? ReviewText(source, changes) : nil
                check(view?.spans.count == (tracked ? 250 : nil), "Wrong number of proposed changes")
                let text = (view?.text ?? source) as NSString
                let caret = text.length - "}\n\\end{document}\n".utf16.count
                projection.append(elapsed(start))
                let gate = clock.now
                let possible = ReferenceArgument.possible(text, at: caret)
                check(possible, "Missing argument")
                keyGate.append(elapsed(gate))
                let input = ReferenceIndex.Input(
                    master: "main.tex", files: paths, sources: files,
                    proposals: view.map { ["main.tex": $0] } ?? [:])
                let began = clock.now
                let index = cache.build(input, focus: ("main.tex", caret))
                let updated = elapsed(began)
                let outlineStart = clock.now
                let outline = PaperOutline.build(index)
                outlineTimes.append(elapsed(outlineStart))
                check(
                    outline.count == 721 && outline[719].label == "lem:finite-359"
                        && outline.last?.title == "Bibliography",
                    "Expected the full multi-file outline in reading order")
                check(
                    index.citations.targets.count == 10_000 && index.targets.count == 720,
                    "Indexed \(index.citations.targets.count) entries and \(index.targets.count) labels")
                let matching = clock.now
                let slot = index.documents["main.tex"]!.argument(at: caret)!
                let rows = index.matches(slot.query(at: caret), command: slot.command)
                let took = elapsed(matching)
                let combined = elapsed(began)
                score += rows.count
                if i == 0 {
                    print(label, String(format: "cold %.2f ms", updated))
                    continue
                }
                if q == "work9999" { check(rows.first?.key == q, "Missing exact match") }
                // Each lemma matches by name, each section also mentions
                // finite groups in its opening sentence.
                if q == "finite" {
                    check(
                        rows.count == 720 && rows.prefix(360).allSatisfy { $0.key.hasPrefix("lem:") },
                        "Expected 360 exact suffixes ahead of 360 excerpts, got \(rows.count) results")
                }
                if cite {
                    total.append(combined)
                    ranking.append(took)
                } else {
                    labelTime.append(combined)
                }
                rebuild.append(updated)
            }
            check(cache.bibliographyScans == 1, "Bibliography was parsed again during typing")
            stats(label + " · typing gate", keyGate)
            if tracked { stats(label + " · project changes", projection) }
            stats(label + " · index refresh", rebuild)
            stats(label + " · outline", outlineTimes)
            stats(label + " · citation ranking", ranking)
            stats(label + " · index + citation", total)
            stats(label + " · index + label", labelTime)
            print(label, "scans", cache.scans, "bibliography scans", cache.bibliographyScans)
        }
        print("Verified", score, "matching rows")
    }
}
