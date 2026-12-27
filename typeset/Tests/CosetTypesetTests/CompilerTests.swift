import Foundation
import Testing

@testable import CosetTypeset

/// Exercise the real sandbox, recorder, reference pass, and SyncTeX. Nothing
/// in the project root needs to exist on disk for an in-memory text snapshot.
@Suite(.serialized)
struct CompilerTests {
    private let title = #"""
        \documentclass{article}
        \input{math}
        \begin{document}
        This example has \ref{lemma} and \cite{a,b}.
        \input{parts/proof}
        \bibliographystyle{unsrt}
        \bibliography{refs}
        \end{document}
        """#
    private let fragment = #"""
        \section{Cosets}\label{lemma}
        First paragraph.

        This is the original sentence.
        """#
    private let references = #"""
        @book{a, title={First}, author={Alfa, Ada}, publisher={Press}, year={2026}}
        @book{b, title={Second}, author={Beta, Ben}, publisher={Press}, year={2026}}
        """#

    private func snapshot(
        master: String? = nil, proof: String? = nil, refs: String? = nil,
        math: String = "\\usepackage{amsmath}\n", clean: Bool = false
    ) -> BuildInput {
        BuildInput(
            root: URL(fileURLWithPath: "/tmp/virtual-paper"), master: "main.tex",
            source: [
                "main.tex": Data((master ?? title).utf8),
                "parts/proof.tex": Data((proof ?? fragment).utf8),
                "math.tex": Data(math.utf8),
                "refs.bib": Data((refs ?? references).utf8),
            ], full: clean)
    }

    private func makePreview(_ input: BuildInput, engine: Typesetter) throws -> FastPreview {
        let regular = engine.build(input)
        let bytes = try #require(regular.pdf, "\(regular.log.suffix(600))")
        #expect(regular.problems.isEmpty)
        return try FastPreview(input: input, from: engine.folder, reference: bytes)
    }

    @Test func theoremNumbersFollowTheCompiledCounter() throws {
        let engine = Typesetter()
        defer { engine.close() }
        let tex = #"""
            \documentclass{article}
            \usepackage{amsmath,amsthm,hyperref}
            \newtheorem{lemma}{Lemma}[section]
            \newtheorem{theorem}[lemma]{Theorem}
            \begin{document}
            \section{Cosets}
            \begin{lemma}First.\end{lemma}
            \begin{lemma}Second.\end{lemma}
            \begin{theorem}[Lagrange]\label{thm:lagrange}Third.\end{theorem}
            \end{document}
            """#
        let input = snapshot(master: tex)
        let result = engine.build(input)
        #expect(result.labelNumbers["thm:lagrange"] == "1.3")
        let earlier = tex.replacingOccurrences(of: #"\begin{lemma}Second.\end{lemma}"#, with: "")
        let revised = engine.build(snapshot(master: earlier))
        #expect(revised.labelNumbers["thm:lagrange"] == "1.2")
        let duplicate = tex.replacingOccurrences(of: "First.", with: #"\label{thm:lagrange}First."#)
        #expect(engine.build(snapshot(master: duplicate)).labelNumbers["thm:lagrange"] == nil)
    }

    @Test func auxiliaryNumbersAreLiteralAndUnique() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let outer = #"""
            \newlabel{literal}{{A.3}{1}}
            \newlabel{nested}{{\protect \textup {3}}{1}}
            \newlabel{thm:dup}{{1.1}{1}}
            \@input{chapter.aux}
            """#
        let inner = #"""
            \newlabel{thm:dup}{{1.2}{1}}
            \newlabel{thm:ok}{{1.3}{1}{Lagrange}{theorem.1.3}{}}
            \@input{main.aux}
            """#
        try outer.write(to: folder.appendingPathComponent("main.aux"), atomically: true, encoding: .utf8)
        try inner.write(to: folder.appendingPathComponent("chapter.aux"), atomically: true, encoding: .utf8)
        let aux = Bibliography.auxiliary(snapshot(), in: folder)
        #expect(aux.numbers == ["literal": "A.3", "thm:ok": "1.3"])
        #expect(aux.signature == nil)
    }

    @Test func recordedPackagesComeOnlyFromTheSuccessfulPass() throws {
        let engine = Typesetter()
        let normal = engine.build(snapshot())
        let packages = try #require(normal.installedPackages)
        #expect(packages.isSuperset(of: ["article.cls", "amsmath.sty", "amstext.sty"]))
        #expect(packages.allSatisfy { !$0.contains("/") })
        let removed = engine.build(snapshot(math: "\n"))
        #expect(removed.installedPackages?.contains("amsmath.sty") == false)
        let failed = engine.build(snapshot(math: "\\undefinedCosetPackageCommand\n"))
        #expect(failed.pdf == nil && failed.installedPackages == nil)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".fls")
        defer { try? FileManager.default.removeItem(at: url) }
        let trace = """
            INPUT /usr/local/texlive/2025/texmf-dist/tex/latex/foo/foo.sty
            INPUT /usr/local/texlive/2025/texmf-dist/tex/generic/pgf/tikz.code.tex
            INPUT ./local.sty
            INPUT /Users/example/private.sty
            INPUT /usr/local/texlive/unsafe package.sty
            INPUT /usr/local/texlive/2025/texmf-dist/tex/latex/base/sample.def
            OUTPUT /usr/local/texlive/fake.sty
            """
        try trace.write(to: url, atomically: true, encoding: .utf8)
        #expect(PreviewFiles.installedPackages(url) == ["foo.sty", "tikz.code.tex"])
    }

    @Test func firstUseOfTextStylesKeepsTheFastPreview() throws {
        let engine = Typesetter()
        let master = #"""
            \documentclass{article}
            \input{math}
            \begin{document}
            \input{parts/proof}
            \end{document}
            """#
        // Palatino uses virtual fonts. The default class uses preloaded
        // Computer Modern metrics even when no bold glyph has been printed.
        for packages in ["", #"\usepackage{mathpazo}\usepackage[T1]{fontenc}"#] {
            func paper(_ text: String) -> BuildInput {
                snapshot(master: master, proof: text, math: packages + "\n")
            }
            let input = paper("Plain text.")
            let reference = try #require(engine.build(input).pdf)
            let fast = try FastPreview(
                input: input, seed: Scratch(copying: engine.folder, as: "font-test"),
                reference: reference, dumpPreamble: !packages.isEmpty)
            for folder in [engine.folder, fast.folder] {
                let unchanged = try Data(contentsOf: folder.appendingPathComponent("main.tex"))
                #expect(unchanged == input.source["main.tex"])
            }
            for text in [#"\texttt{Code}"#, #"\textbf{Bold}"#, #"\textit{Italic}"#, #"{\bf B} {\it I} {\tt T}"#] {
                let edit = paper(text)
                let quick = try fast.pass(edit)
                let pdf = try #require(quick.pdf)
                let normal = try #require(engine.build(edit).pdf)
                #expect(quick.accelerated && FastPreview.equivalent(pdf, normal))
                #expect(!FastPreview.equivalent(pdf, reference))
            }
        }
    }

    @Test func unsupportedFontSampleDoesNotDisablePreview() throws {
        let engine = Typesetter()
        let header = #"\AtBeginDocument{\def\ttfamily{\errmessage{No monospace}}}"# + "\n"
        let input = snapshot(math: header)
        let fast = try makePreview(input, engine: engine)
        let edit = snapshot(proof: fragment + "\nStill ordinary text.", math: header)
        let quick = try fast.pass(edit)
        let normal = try #require(engine.build(edit).pdf)
        let pdf = try #require(quick.pdf)
        #expect(FastPreview.equivalent(pdf, normal))
        #expect(!quick.log.contains("No monospace"))
    }

    @Test func includedFileResumesAndMatchesCleanTypeset() async throws {
        let engine = Typesetter()
        let input = snapshot()
        let fast = try makePreview(input, engine: engine)
        let focus = TypesetFocus(path: "parts/proof.tex", line: 4)
        fast.prepare(input, focus: focus)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(fast.hasReadAhead)
        let edit = fragment.replacingOccurrences(of: "original", with: "revised")
        let quick = try fast.pass(snapshot(proof: edit))
        #expect(quick.resumed)
        let normal = engine.build(snapshot(proof: edit, clean: true))
        let verified = try #require(normal.pdf)
        let preview = try #require(quick.pdf)
        #expect(FastPreview.equivalent(verified, preview))
        let query = ["view", "-i", "4:1:./parts/proof.tex", "-o", "main.pdf"]
        let direct = try Tool.run("synctex", query, folder: engine.folder)
        let early = try Tool.run("synctex", query, folder: fast.folder)
        #expect(direct.1.contains("Page:1"))
        #expect(direct.1 == early.1)
        let file = fast.folder.appendingPathComponent("parts/proof.tex")
        #expect(try Data(contentsOf: file) == Data(edit.utf8))
        #expect(try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true)
        #expect(!fast.matches(snapshot(math: "\\usepackage{amsmath,amssymb}\n")))
        #expect(!fast.matches(snapshot(refs: references + "\n% changed")))
    }

    @Test func earlierOrConcurrentChangesDiscardPreparedBytes() async throws {
        let engine = Typesetter()
        let input = snapshot()
        let fast = try makePreview(input, engine: engine)
        let focus = TypesetFocus(path: "parts/proof.tex", line: 4)
        for edit in [
            snapshot(proof: fragment.replacingOccurrences(of: "First", with: "Earlier")),
            snapshot(
                master: title.replacingOccurrences(of: "example", with: "document"),
                proof: fragment.replacingOccurrences(of: "original", with: "changed")),
        ] {
            fast.prepare(input, focus: focus)
            try await Task.sleep(nanoseconds: 220_000_000)
            let result = try fast.pass(edit)
            #expect(!result.resumed)
            let verified = try #require(engine.build(edit).pdf)
            let quick = try #require(result.pdf)
            #expect(FastPreview.equivalent(verified, quick))
        }
        let old = try Data(contentsOf: engine.folder.appendingPathComponent("main.bbl"))
        let reordered = snapshot(master: title.replacingOccurrences(of: "{a,b}", with: "{b,a}"))
        #expect(throws: TypesetError.self) { try fast.pass(reordered) }
        let updated = engine.build(reordered)
        #expect(updated.bibliography)
        #expect(try Data(contentsOf: engine.folder.appendingPathComponent("main.bbl")) != old)
    }

    @Test func readAheadCanBeCanceledWithABlockedWriter() throws {
        let engine = Typesetter()
        let large = String(repeating: "% Notes for later.\n", count: 24000) + fragment
        let input = snapshot(proof: large)
        let fast = try makePreview(input, engine: engine)
        fast.prepare(input, focus: TypesetFocus(path: "parts/proof.tex", line: 24004))
        let timer = Stopwatch()
        fast.cancelReadAhead()
        #expect(timer.milliseconds < 2000)
        #expect(!fast.hasReadAhead)
        let next = try fast.pass(snapshot())
        #expect(next.pdf != nil)
    }

    @Test func sourceErrorThenRecoveryAndExplicitCleanBuild() throws {
        let tool = Typesetter()
        let expected = tool.build(snapshot(clean: true))
        let good = try #require(expected.pdf)
        #expect(expected.bibliography)
        let failure = tool.build(snapshot(proof: "\\undefinedFunction\n"))
        #expect(failure.pdf == nil)
        #expect(failure.problems.first?.path == "parts/proof.tex")
        let fixed = tool.build(snapshot())
        #expect(FastPreview.equivalent(good, try #require(fixed.pdf)))
        let clean = tool.build(snapshot(clean: true))
        #expect(clean.bibliography)
        #expect(!clean.accelerated)
        #expect(FastPreview.equivalent(good, try #require(clean.pdf)))
    }

    @Test func liveNavigationAfterACleanBuild() throws {
        let session = Typesetter()
        let first = session.build(snapshot(clean: true))
        try #require(first.pdf != nil)
        #expect(first.navigation?.forward("parts/proof.tex", line: 4)?.page == 1)
        let query = ["view", "-i", "4:1:./parts/proof.tex", "-o", "main.pdf"]
        func location() throws -> String {
            try Tool.run("synctex", query, folder: session.folder).1
        }
        #expect(try location().contains("Page:1"))
        let moved = fragment.replacingOccurrences(of: "First paragraph.", with: "First paragraph. \\newpage")
        let second = session.build(snapshot(proof: moved))
        try #require(second.pdf != nil)
        #expect(try location().contains("Page:2"))
        #expect(second.navigation?.forward("parts/proof.tex", line: 4)?.page == 2)
        #expect(first.navigation?.forward("parts/proof.tex", line: 4)?.page == 1)
        #expect(FileManager.default.fileExists(atPath: session.folder.appendingPathComponent("main.synctex").path))
    }

    @Test func jumpsIntoDisplayedMathSurviveScratchReuse() throws {
        let session = Typesetter()
        let proof = #"""
            \section{Cosets}\label{lemma}
            The following equations hold.
            \begin{equation}\label{eq:index}
              |G| = [G:H] \cdot |H|.
            \end{equation}
            \begin{align}
              a+b &= c+d \label{eq:first}\\
              u+v &= w+z \label{eq:second}\\
              e+f &= g+h \label{eq:third}
            \end{align}
            \[
                \sum_{i=1}^{n} i = \frac{n(n+1)}2.
            \]
            \begin{equation*}
                x=0
            \end{equation*}
            """#
        let path = "parts/proof.tex"
        let initial = try #require(session.build(snapshot(proof: proof, clean: true)).navigation)
        let next = try #require(session.build(snapshot(proof: "\\newpage\n" + proof)).navigation)
        for (map, shift) in [(initial, 0), (next, 1)] {
            var previous = 0.0
            for i in [4, 7, 8, 9, 12, 15] {
                let hit = try #require(map.jump(path, line: i + shift), "Missing displayed row \(i)")
                #expect(hit.page == 1 + shift)
                #expect(hit.path == path && hit.line == i + shift)
                #expect(hit.y > previous + 5)
                previous = hit.y
            }
        }
    }

    @Test func burstChecksTheFinalSnapshotAndCleansUp() async throws {
        let session = Typesetter()
        let input = snapshot()
        let focus = TypesetFocus(path: "parts/proof.tex", line: 4)
        let first = await withCheckedContinuation { c in
            session.submit(input, focus: focus) { result in c.resume(returning: result) }
        }
        let prior = try #require(first.pdf)
        let timer = Stopwatch()
        while !session.isReadyForPreview && timer.milliseconds < 8000 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        try #require(session.isReadyForPreview)
        let final = fragment + "\nThe last change must be visible."
        let changed = snapshot(proof: final)
        let results = AsyncStream<TypesetResult> { stream in
            // A simulated coauthor edits the lead-in while we are typing.
            // There must never be a stale verification after this burst.
            for i in 0..<90 {
                let edit = snapshot(proof: fragment + "\nRevision \(i).")
                session.submit(edit, focus: focus) { _ in }
            }
            session.submit(changed, focus: focus) { result in
                stream.yield(result)
                if !result.accelerated { stream.finish() }
            }
        }
        var updates = [TypesetResult]()
        for await result in results { updates.append(result) }
        try #require(updates.count == 2)
        #expect(updates[0].accelerated)
        #expect(updates[1].previewDuration != nil)
        for result in updates {
            #expect(result.navigation?.forward("parts/proof.tex", line: 4)?.page == 1)
        }
        let actual = try #require(updates[0].pdf)
        let expected = try #require(Typesetter().build(snapshot(proof: final, clean: true)).pdf)
        #expect(!FastPreview.equivalent(prior, actual))
        #expect(FastPreview.equivalent(expected, actual))
        let scratch = try #require(updates[0].pdfFile?.deletingLastPathComponent())
        await withCheckedContinuation { c in session.close { c.resume() } }
        #expect(!FileManager.default.fileExists(atPath: scratch.path))
        #expect(!FileManager.default.fileExists(atPath: session.folder.path))
    }

    @Test func referenceChangesAreSettledBeforeReturningAPreview() throws {
        let engine = Typesetter()
        let input = snapshot()
        let fast = try makePreview(input, engine: engine)
        var queued = [SyncTeXIndex.Snapshot]()
        for text in ["\\newpage\n" + fragment, fragment, "\\newpage\n" + fragment] {
            let quick = try fast.pass(snapshot(proof: text), indexing: {
                queued.append($0)
                return nil
            })
            let actual = try #require(quick.pdf)
            let expected = try #require(engine.build(snapshot(proof: text, clean: true)).pdf)
            #expect(FastPreview.equivalent(expected, actual))
        }
        // Decode only after the scratch directories have been recycled.
        // Every captured map must still describe its own PDF.
        try #require(queued.count == 3)
        for (i, item) in queued.enumerated() {
            let index = try #require(SyncTeXIndex(item))
            let line = i == 1 ? 4 : 5
            #expect(index.forward("parts/proof.tex", line: line)?.page == (i == 1 ? 1 : 2))
        }
    }

    @Test func consecutiveEditsDuringReadAhead() throws {
        let engine = Typesetter()
        let start = snapshot()
        let focus = TypesetFocus(path: "parts/proof.tex", line: 4)
        let cache = try makePreview(start, engine: engine)
        cache.prepare(start, focus: focus)
        // The first edit arrives before TeX opens the chapter. Later jobs
        // overlap, and a change to another input must invalidate the prefix.
        for i in 1...8 {
            let body = fragment.replacingOccurrences(of: "original", with: "changed \(i)")
            let main = i < 5 ? title : title.replacingOccurrences(of: "example", with: "paper")
            let input = snapshot(master: main, proof: body)
            let quick = try cache.pass(input, anticipating: focus)
            #expect(quick.resumed == (i != 5))
            let actual = try #require(quick.pdf)
            let correct = try #require(engine.build(input).pdf)
            #expect(FastPreview.equivalent(correct, actual))
        }
    }

    @Test func draftSpecificCitationsRestartWithFullPasses() throws {
        let master = title.replacingOccurrences(
            of: "\\cite{a,b}", with: "\\ifnum\\pdfdraftmode=1 \\cite{a,b}\\else \\cite{b,a}\\fi")
        let normal = Typesetter().build(snapshot(master: master, clean: true))
        let initial = Typesetter().build(snapshot(master: master))
        let expected = try #require(normal.pdf)
        let result = try #require(initial.pdf)
        #expect(initial.log.contains("Restarted without draft passes"))
        #expect(FastPreview.equivalent(expected, result))
    }

    @Test func removingTheFinalCitationClearsTheGeneratedEntries() throws {
        let session = Typesetter()
        let original = try #require(session.build(snapshot()).pdf)
        let bbl = session.folder.appendingPathComponent("main.bbl")
        #expect(FileManager.default.fileExists(atPath: bbl.path))
        let edited = title.replacingOccurrences(of: #" and \cite{a,b}"#, with: "")
        let changed = try #require(session.build(snapshot(master: edited)).pdf)
        let clean = try #require(Typesetter().build(snapshot(master: edited, clean: true)).pdf)
        #expect(!FileManager.default.fileExists(atPath: bbl.path))
        #expect(FastPreview.equivalent(changed, clean))
        #expect(!FastPreview.equivalent(changed, original))
        let restored = session.build(snapshot())
        #expect(restored.bibliography)
        #expect(FastPreview.equivalent(try #require(restored.pdf), original))
    }

    @Test func stuckPassYieldsToCorrectionAndClose() async throws {
        let broken = #"""
            \documentclass{article}
            \begin{document}
            \newwrite\progress
            \immediate\openout\progress=started.tmp
            \immediate\write\progress{starting}
            \immediate\closeout\progress
            \loop\iftrue\repeat
            \end{document}
            """#
        let fixed = "\\documentclass{article}\n\\begin{document}\nCorrected.\n\\end{document}"
        for close in [true, false] {
            let session = Typesetter()
            let marker = session.folder.appendingPathComponent("started.tmp")
            session.submit(snapshot(master: broken)) { _ in Issue.record("Superseded output was delivered.") }
            let waiting = Stopwatch()
            while !FileManager.default.fileExists(atPath: marker.path), waiting.milliseconds < 5000 {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            try #require(FileManager.default.fileExists(atPath: marker.path))
            let timer = Stopwatch()
            if !close {
                let result = await withCheckedContinuation { c in
                    session.submit(snapshot(master: fixed)) { c.resume(returning: $0) }
                }
                #expect(result.pdf != nil)
                #expect(result.problems.isEmpty)
                #expect(!FileManager.default.fileExists(atPath: marker.path))
            }
            await withCheckedContinuation { c in session.close { c.resume() } }
            #expect(timer.milliseconds < 5000)
            #expect(!FileManager.default.fileExists(atPath: session.folder.path))
        }
    }

    @Test func changedAssetRequiresTheCorrectLocalBytes() throws {
        let temp = Scratch.location("assets")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let original = snapshot()
        let asset = temp.appendingPathComponent("diagram.pdf")
        let bytes = try #require(Typesetter().build(original).pdf)
        let input = BuildInput(
            root: temp, master: original.master, source: original.source,
            assets: ["diagram.pdf": BuildInput.digest(bytes)])
        let session = Typesetter()
        #expect(session.build(input).waitingForAsset)
        try Data("in transit".utf8).write(to: asset)
        #expect(session.build(input).waitingForAsset)
        try bytes.write(to: asset)
        #expect(session.build(input).pdf != nil)
        #expect(try Data(contentsOf: asset) == bytes)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.path) == ["diagram.pdf"])
        let held = Scratch.location("live-assets")
        try FileManager.default.createDirectory(at: held, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: held) }
        let live = held.appendingPathComponent(BuildInput.digest(bytes))
        let external = Data("private external change".utf8)
        try external.write(to: asset)
        let reviewed = BuildInput(root: temp, master: original.master, source: original.source,
                                  assets: input.assets, assetCopies: ["diagram.pdf": live], full: true)
        #expect(session.build(reviewed).waitingForAsset)
        try external.write(to: live)
        #expect(session.build(reviewed).waitingForAsset)
        try bytes.write(to: live)
        #expect(session.build(reviewed).pdf != nil)
        #expect(try Data(contentsOf: asset) == external)
    }
}
