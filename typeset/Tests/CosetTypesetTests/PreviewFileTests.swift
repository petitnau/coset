import Foundation
import Testing

@testable import CosetTypeset

struct PreviewFileTests {
    @Test func replaceCompressedFormatAfterReading() throws {
        let scratch = try Scratch(empty: "format-test")
        let format = scratch.url.appendingPathComponent("CosetPre.fmt")
        // A tiny gzip stream containing the uncompressed payload below.
        let compressed = try #require(Data(base64Encoded: "H4sIAAAAAAAA/wtJjVBIyy/KTSxhcM4vTi3h5QIAqQzW6RIAAAA="))
        let plain = Data("TeX format\0Coset\r\n".utf8)
        try compressed.write(to: format)
        for _ in 0..<2 {
            try PreviewFiles.unpack(format)
            #expect(try Data(contentsOf: format) == plain)
        }
    }

    private func input(_ source: String) -> BuildInput {
        BuildInput(root: FileManager.default.temporaryDirectory, master: "main.tex",
                   source: ["main.tex": Data(source.utf8)], full: false)
    }

    @Test(arguments: ["\n", "\r\n"])
    func checkpointUsesTheFirstBodyByte(_ newline: String) throws {
        let intro = "\\documentclass{article}" + newline + "\\begin{document} % β🖊️" + newline
        let paper = input(intro + "A theorem." + newline + "\\end{document}")
        let bytes = try #require(paper.source[paper.master])
        let header = try #require(FastPreview.preamble(paper))
        let offset = try #require(FastPreview.bodyStart(in: bytes, after: header))
        #expect(offset == intro.utf8.count)
        #expect(bytes.prefix(offset) == Data(intro.utf8))
        #expect(bytes[offset] == 65)
        let boundary = ReadAhead.Boundary(TypesetFocus(path: "main.tex", line: 3), in: paper)
        #expect(boundary?.count == offset)
        #expect(FastPreview.bodyStart(in: bytes, after: Data("\\anotherclass".utf8)) == nil)
        #expect(FastPreview.bodyStart(in: header, after: header) == nil)
    }

    @Test func auxiliaryFileLineEndingsAgree() throws {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("Coset-aux-\(UUID())")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: folder) }
        let paper = input("")
        func auxiliary(_ newline: String, citation: String = "orbit") throws -> (Data?, [String: String]) {
            let main = ["\\relax", "\\@input{section.aux}", "\\bibstyle{plain}", "\\bibdata{refs}", ""]
            let section = ["\\relax", "\\citation{\(citation)}", "\\newlabel{lem:orbit}{{2.4}{5}}", ""]
            for (name, lines) in [("main.aux", main), ("section.aux", section)] {
                try Data(lines.joined(separator: newline).utf8).write(to: folder.appendingPathComponent(name))
            }
            return Bibliography.auxiliary(paper, in: folder)
        }
        let (first, labels) = try auxiliary("\n")
        let reference = try #require(first)
        #expect(labels == ["lem:orbit": "2.4"])
        let windows = try auxiliary("\r\n")
        #expect(windows.0 == reference)
        #expect(windows.1 == labels)
        let changed = try auxiliary("\r\n", citation: "subgroup")
        #expect(changed.0 != nil && changed.0 != reference)
    }
}
