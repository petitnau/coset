import Foundation
import Testing

@testable import CosetTypeset

struct SyncTeXIndexTests {
    private func index(_ text: String, records: String, complete: Bool = true) throws -> SyncTeXIndex? {
        let folder = try Scratch(empty: "navigation-test")
        let input = BuildInput(
            root: folder.url, master: "main.tex",
            source: [
                "main.tex": Data("This is the master.".utf8),
                "sections/main.tex": Data(text.utf8),
            ])
        let content = """
            SyncTeX Version:1
            Input:1:./main.tex
            Input:2:\(folder.url.path)/./sections/main.tex
            Input:3:/outside/sections/main.tex
            Output:pdf
            Magnification:1000
            Unit:1
            X Offset:0
            Y Offset:0
            Content:
            {1
            \(records)
            }1

            """ + (complete ? "Postamble:\nCount:18\nPost scriptum:\n" : "")
        try Data(content.utf8).write(to: folder.url.appendingPathComponent("main.synctex"))
        return SyncTeXIndex(pdf: folder.url.appendingPathComponent("main.pdf"), input: input)
    }

    @Test func sameBasenameAndUTF16Coordinates() throws {
        let path = "sections/main.tex"
        let map = try #require(
            try index(
                "A🌿e\u{301}\r\nA longer wrapped line.\n% comment\nLast.",
                records: """
                    x1,1:657818,6578176
                    x2,1:1315635,6578176
                    x2,2,14:657818,7893811
                    x2,2:3289088,7893811
                    x2,2:657818,9209446
                    x2,3:657818,10525082
                    x2,4:657818,11840717
                    x3,4:657818,13560000
                    """))
        #expect(map.pageCount == 1)
        #expect(map.range(path, line: 2)?.location == 7)
        #expect(map.line(path, at: 7) == 2)
        #expect(map.line(path, at: 6) == 1)
        #expect(map.forward("main.tex", line: 1)?.x != map.forward(path, line: 1)?.x)
        #expect(map.reverse(page: 1, x: 20, y: 100, within: 1)?.path == path)
        let first = try #require(map.forward(path, line: 2))
        let last = try #require(map.forward(path, line: 2, progress: 0.97))
        #expect(abs(first.y - 120) < 0.01 && abs(last.y - 140) < 0.01)
        #expect(map.reverse(page: 1, x: 30, y: 120, within: 1) == first)
        #expect(map.forward(path, line: 3) == nil)
        #expect(map.reverse(page: 1, x: nil, y: 206, within: 3) == nil)
        let neighbors = map.neighbors(path, line: 3)
        #expect(neighbors.0 == last && neighbors.1?.line == 4)
        #expect(map.reverse(page: 2, x: nil, y: 120, within: 30) == nil)
    }

    @Test func scrollOrderKeepsWrapsAndBypassesFloatsAndSharedBaselines() throws {
        let path = "sections/main.tex"
        let map = try #require(
            try index(
                "Introduction.\nA floating caption.\nA long line.\nSame paragraph.\nNext.\nLast.",
                records: """
                    x2,1:1000,6578176
                    x2,2:1000,24000000
                    x2,3:1000,7893811
                    x2,3:1000,9209446
                    x2,4:8000,9209446
                    x2,5:1000,10525082
                    x2,6:1000,11840717
                    """))
        let rows = map.scrollRows(path)
        #expect(rows.map(\.line) == [1, 3, 3, 5, 6])
        #expect(rows.filter { $0.line == 3 }.map(\.progress) == [0.25, 0.75])
        #expect(zip(rows, rows.dropFirst()).allSatisfy { $0.y < $1.y })
        #expect(map.scrollRows("missing.tex").isEmpty)
        // The user can still deliberately jump to either location.
        #expect(map.jump(path, line: 2)?.line == 2)
        #expect(map.jump(path, line: 4)?.line == 4)
    }

    @Test func explicitLayoutHitsNeverSteerScrollingOrResurrectAmbiguity() throws {
        let path = "sections/main.tex"
        let map = try #require(
            try index(
                #"""
                Sentence.
                \[
                   (13) H \qquad H(13)
                \]
                \includegraphics{cosets}
                % Ignore this line.
                \includegraphics{repeated}
                \includegraphics{ambiguous}
                Final line.
                """#,
                records: """
                    x2,1:1000,6578176
                    g2,3:2000,7893811
                    h2,5:3000,9209446:0,0,0
                    (2,5:4000,9209446:8000,4000,0
                    )
                    g2,6:2000,9867264
                    h2,7:1000,10525082:0,0,0
                    h2,7:1000,12525082:0,0,0
                    h2,8:1000,12525082:0,0,0
                    x2,8:1000,12525082
                    x2,8:1000,20000000
                    x2,9:1000,24000000
                    """))
        let equation = try #require(map.jump(path, line: 3))
        let figure = try #require(map.jump(path, line: 5))
        #expect(abs(equation.y - 120) < 0.01 && abs(figure.y - 140) < 0.01)
        #expect(map.forward(path, line: 3) == nil)
        #expect(map.reverse(page: 1, x: nil, y: 140, within: 1) == nil)
        #expect(map.neighbors(path, line: 4).1?.line == 9)
        #expect(map.scrollRows(path).map(\.line) == [1, 9])
        for i in [0, 6, 7, 8, 100] {
            #expect(map.jump(path, line: i) == nil)
        }
    }

    @Test func legacyNamesStayWithinTheRecordedProject() throws {
        let folder = try Scratch(empty: "recorded-names")
        let log = folder.url.appendingPathComponent("main.fls")
        let paths = ["main.tex", "part α.ltx", "中文.tex", "∂♪.tex", "part a.ltx"]
        let files = Dictionary(uniqueKeysWithValues: paths.map { ($0, Data()) })
        let projected = [
            "/Étude β/": "/Étude ß/", "part α.ltx": "part a.ltx", "中文.tex": "??.tex", "∂♪.tex": "??.tex",
        ]
        func names(_ content: String? = nil) throws -> SyncTeXIndex.RecordedNames {
            if let content { try Data(content.utf8).write(to: log) }
            return SyncTeXIndex.RecordedNames(
                roots: ["/Étude β/"], source: files, recorder: content == nil ? nil : log,
                spelling: { projected[$0] })
        }
        let first = try names("INPUT ./main.tex\r\nINPUT ./part α.ltx\r\nINPUT ./中文.tex\r\n")
        #expect(!first.hasAmbiguousNames)
        #expect(first.resolve("/Étude ß/./part a.ltx") == "part α.ltx")
        #expect(first.resolve("./??.tex") == "中文.tex")
        #expect(first.resolve("part α.ltx") == "part α.ltx")
        #expect(first.resolve("/outside/part a.ltx") == nil)
        #expect(first.resolve("../part a.ltx") == nil)
        #expect(first.resolve("outside.tex") == nil)
        let both = try names("INPUT ./part α.ltx\nINPUT ./part a.ltx\nINPUT ./中文.tex\nINPUT ./∂♪.tex\n")
        #expect(both.resolve("./part a.ltx") == nil)
        #expect(both.resolve("??.tex") == nil)
        #expect(both.resolve("main.tex") == "main.tex")
        let plain = try names("INPUT ./part a.ltx\n")
        #expect(plain.resolve("part a.ltx") == "part a.ltx")
        let fast = try names()
        #expect(fast.hasAmbiguousNames)
        let unique = SyncTeXIndex.RecordedNames(
            roots: [], source: ["part α.ltx": Data(), "main.tex": Data()], spelling: { projected[$0] })
        #expect(!unique.hasAmbiguousNames)
        #expect(unique.resolve("part a.ltx") == "part α.ltx")
        #expect(fast.resolve("part a.ltx") == nil)
        #expect(fast.resolve("??.tex") == nil)
        #expect(first.resolve("part a.ltx") == "part α.ltx")
    }

    @Test func movedWorkerRootAndUnrelatedInputs() throws {
        let folder = try Scratch(empty: "moved-worker")
        let input = BuildInput(
            root: folder.url, master: "main.tex",
            source: ["main.tex": Data("First line.\nSecond line.\nThird line.\nFourth line.".utf8)])
        let content = """
            SyncTeX Version:1
            Input:1:/private/var/coset-test-worker/sections/../main.tex
            Input:2:/var/coset-test-worker-extra/main.tex
            Input:3:../main.tex
            Input:4:././main.tex
            Output:pdf
            Content:
            {1
            x1,1:100,1000
            x2,2:100,1200000
            x3,3:100,2400000
            x4,4:100,3600000
            }1
            Postamble:
            Count:4
            Post scriptum:

            """
        let file = folder.url.appendingPathComponent("main.synctex")
        try Data(content.utf8).write(to: file)
        let snapshot = try #require(
            SyncTeXIndex.Snapshot(
                pdf: folder.url.appendingPathComponent("main.pdf"), input: input,
                previousRoots: [URL(fileURLWithPath: "/var/coset-test-worker", isDirectory: true)]))
        try Data("New pass.".utf8).write(to: file)
        let map = try #require(SyncTeXIndex(snapshot))
        #expect(map.forward("main.tex", line: 1)?.page == 1)
        #expect(map.forward("main.tex", line: 2) == nil)
        #expect(map.forward("main.tex", line: 3) == nil)
        #expect(map.forward("main.tex", line: 4)?.page == 1)
    }

    @Test func footlineSharesTheLastSentenceAtShipout() throws {
        let map = try #require(
            try index(
                "Before the page break.",
                records: """
                    [2,1:4736286,46220574:26673152,41484288,0
                    x2,1:11613907,8865054
                    x2,1:12160040,8865054
                    k2,1:19940638,46220574:11141120
                    x2,1:20268318,46220574
                    k2,1:31409438,46220574:11141120
                    ]
                    """))
        let sentence = try #require(map.forward("sections/main.tex", line: 1))
        #expect(abs(sentence.y - 134.765) < 0.01)
        #expect(map.reverse(page: 1, x: nil, y: 702.635, within: 2) == nil)
    }

    @Test func ambiguousAndMissingMappings() throws {
        #expect(try index("Line", records: "x2,1:100,200", complete: false) == nil)
        #expect(try index("Line", records: "x2,1:100,200\n}1\nPostamble:", complete: false) == nil)
        #expect(try index("Line", records: "x2,1:100,200\n}1\nPostamble:\nCount:1", complete: false) == nil)
        #expect(try index("Line", records: "x2,1:100,200\nx2,1:100,16600000") == nil)
        #expect(try index("Line", records: "x2,2147483647890:100,200") == nil)
        #expect(try index("Line", records: "x3,1:100,200") == nil)
        #expect(try index("Line", records: "x2,1:100,200\n}1\n{4") == nil)
    }

    @Test func reflowUsesUniqueLinesOnly() throws {
        let path = "sections/main.tex"
        let old = try #require(try index("Left cosets", records: "x2,1:100,1000"))
        let hit = try #require(old.forward(path, line: 1))
        let moved = try #require(try index("Added\nLeft cosets", records: "x2,2:100,9000000"))
        #expect(moved.relocated(hit, from: old, to: path)?.line == 2)
        let repeated = try #require(
            try index("Left cosets\nLeft cosets", records: "x2,1:100,5000000\nx2,2:100,9000000"))
        #expect(repeated.relocated(hit, from: old, to: path) == nil)
        #expect(moved.relocated(hit, from: old, to: "main.tex") == nil)
    }
}
