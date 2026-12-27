import CosetTypeset
import Foundation
import Testing

/// Exercise the public package without an editor, account or PDF renderer.
struct PackageTests {
    @Test func paperWithReferences() throws {
        let session = Typesetter()
        defer { session.close() }
        let input = BuildInput(
            root: FileManager.default.temporaryDirectory, master: "paper.tex",
            source: [
                "paper.tex": Data(#"""
                    \documentclass{article}
                    \begin{document}
                    \input{parts/proof}
                    \bibliographystyle{plain}
                    \bibliography{works}
                    \end{document}
                    """#.utf8),
                "parts/proof.tex": Data(#"""
                    \section{Cosets}\label{cosets}
                    A left coset is a translate of a subgroup~\cite{example}.
                    """#.utf8),
                "works.bib": Data("@book{example,title={Groups},author={A. Writer},year={2026},publisher={Example}}".utf8),
            ], full: true)
        #expect(input.hasMaster)
        #expect(input.job == "paper")
        let result = session.build(input)
        let pdf = try #require(result.pdf, "\(result.log.suffix(800))")
        #expect(pdf.starts(with: "%PDF-".utf8))
        #expect(result.bibliography)
        #expect(result.labelNumbers["cosets"] == "1")
        #expect(result.navigation?.forward("parts/proof.tex", line: 2)?.page == 1)
    }

    @Test func invalidMasterDoesNotStartTeX() {
        let session = Typesetter()
        defer { session.close() }
        for path in ["../other.tex", "-flag.tex", "missing.tex"] {
            let input = BuildInput(
                root: FileManager.default.temporaryDirectory, master: path,
                source: ["../other.tex": Data(), "-flag.tex": Data()])
            #expect(!input.hasMaster)
            let result = session.build(input)
            #expect(result.pdf == nil && result.passes == 0)
        }
    }
}
