import CoreGraphics
import Foundation
import Testing

@testable import CosetTypeset

struct InvalidationTests {
    let root = URL(fileURLWithPath: "/tmp/example", isDirectory: true)
    func snapshot(
        _ text: String = "αβ\nFirst line.\nSecond line.\n", master: String = "main.tex",
        other: String = "Common", asset: String = "v1", full: Bool = false
    ) -> BuildInput {
        BuildInput(
            root: root, master: master,
            source: [
                "main.tex": Data("\\input{chap}\n".utf8),
                "chap.tex": Data(text.utf8), "other.tex": Data(other.utf8),
            ], assets: ["plot.pdf": asset], full: full)
    }

    @Test func testHintIsOnlyAnOptimization() throws {
        let first = snapshot()
        let boundary = try #require(ReadAhead.Boundary(TypesetFocus(path: "chap.tex", line: 3), in: first))
        #expect(boundary.count == "αβ\nFirst line.\n".utf8.count)
        #expect(ReadAhead.canResume(first, snapshot("αβ\nFirst line.\nEdited!"), at: boundary))
        #expect(ReadAhead.canResume(first, snapshot("αβ\nFirst line.\n"), at: boundary))
        #expect(!ReadAhead.canResume(first, snapshot("αβ\nNew first.\nSecond line."), at: boundary))
        #expect(!ReadAhead.canResume(first, snapshot(""), at: boundary))
        #expect(!ReadAhead.canResume(first, snapshot(other: "coauthor"), at: boundary))
        #expect(!ReadAhead.canResume(first, snapshot(asset: "v2"), at: boundary))
        #expect(!ReadAhead.canResume(first, snapshot(full: true), at: boundary))
        #expect(!ReadAhead.canResume(first, snapshot(master: "other.tex"), at: boundary))
        #expect(ReadAhead.Boundary(TypesetFocus(path: "plot.pdf", line: 1), in: first) == nil)
        #expect(ReadAhead.Boundary(TypesetFocus(path: "missing.tex", line: 1), in: first) == nil)
    }

    @Test func testCheckpointSkipsCompletedFiguresAndPageBreaks() {
        let start = ReadAhead.Boundary(path: "chap.tex", count: 0)
        let prefix = "αβ\n\\newpage\n\\input{large-figure}\n"
        let text = prefix + "One line.\nAnother line.\n\\input{next}"
        let input = snapshot(text)
        let end = ReadAhead.Boundary(path: start.path, count: text.utf8.count)
        let after = start.advanced(toward: end, in: input)
        #expect(after.count == prefix.utf8.count)
        #expect(after.advanced(toward: end, in: input) == after)
        #expect(ReadAhead.canResume(input, snapshot(prefix + "Changed"), at: after))
        #expect(!ReadAhead.canResume(input, snapshot("Changed\n" + text), at: after))
    }

    @Test func testInputValidation() {
        for name in ["/etc/passwd", "../hello.tex", "a/.git/config", "./x", "a//b", "", "a\0b.tex", "x/"] {
            #expect(!BuildInput.validPath(name))
        }
        #expect(BuildInput.validPath("chapter 1/α.tex"))
        #expect(
            !FastPreview.canAttempt(
                BuildInput(
                    root: root, master: "main.tex", source: ["main.tex": Data(), "cosetlookups/font.tex": Data()])))
    }

    @Test func testOrderOfIncludedCitationsMatters() throws {
        let folder = Scratch.location("test")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func put(_ path: String, _ text: String) throws {
            try Data(text.utf8).write(to: folder.appendingPathComponent(path))
        }
        try put("main.aux", "\\@input{chap.aux}\n\\bibstyle{unsrt}\n\\bibdata{refs}\n")
        try put("chap.aux", "\\citation{A}\n\\citation{B}\n")
        let first = try #require(Bibliography.signature(snapshot(), in: folder))
        try put("chap.aux", "\\citation{A}\n\\newlabel{fig}{{2}{5}}\n\\citation{B}\n")
        #expect(first == Bibliography.signature(snapshot(), in: folder))
        try put("chap.aux", "\\citation{B}\n\\citation{A}\n")
        #expect(first != Bibliography.signature(snapshot(), in: folder))
        func bib(_ contents: String) -> BuildInput {
            BuildInput(
                root: root, master: "main.tex",
                source: ["main.tex": Data(), "refs.BIB": Data(contents.utf8)])
        }
        #expect(Bibliography.signature(bib("a"), in: folder) != Bibliography.signature(bib("b"), in: folder))
        try put("main.aux", "\\bibdata{refs}\n\\@input{main.aux}\n")
        #expect(Bibliography.signature(snapshot(), in: folder) == nil)
    }

    @Test func testFontMapUsesRecordedProgramsAndMetrics() throws {
        let url = Scratch.location("map")
        defer { try? FileManager.default.removeItem(at: url) }
        let map = "% sample\nunused Font <u.pfb\nmetric M <m.pfb\nalias A <foo.enc <x.pfb\n"
        try Data(map.utf8).write(to: url)
        let short = try #require(PreviewFiles.fontMap(url, names: ["metric.tfm", "x.pfb"]))
        #expect(String(decoding: short, as: UTF8.self) == "metric M <m.pfb\nalias A <foo.enc <x.pfb\n")
        #expect(PreviewFiles.fontMap(url, names: ["missing.tfm"]) == nil)
    }

    @Test func testComparisonIncludesLastPageAndCanStopEarly() {
        func pages(_ different: Bool, cropped: Bool = false) -> Data {
            var box = CGRect(x: 0, y: 0, width: 52, height: 70)
            let data = NSMutableData()
            let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
            for page in 1...62 {
                var media = page.isMultiple(of: 3) ? CGRect(x: 0, y: 0, width: 84, height: 75) : box
                var crop = cropped && page == 62 ? media.insetBy(dx: 2, dy: 2) : media
                context.beginPDFPage(
                    [
                        kCGPDFContextMediaBox: Data(bytes: &media, count: MemoryLayout<CGRect>.size),
                        kCGPDFContextCropBox: Data(bytes: &crop, count: MemoryLayout<CGRect>.size),
                    ] as CFDictionary)
                context.fill(CGRect(x: 1, y: 1, width: different && page == 62 ? 19 : 23, height: page))
                context.endPDFPage()
            }
            context.closePDF()
            return data as Data
        }
        let a = pages(false)
        #expect(FastPreview.equivalent(a, pages(false)))
        #expect(!FastPreview.equivalent(a, pages(true)))
        #expect(!FastPreview.equivalent(a, pages(false, cropped: true)))
        var checked = 0
        #expect(
            !FastPreview.equivalent(
                a, a,
                continuing: {
                    checked += 1
                    return checked < 3
                }))
        #expect(checked == 3)
    }
}
