import Foundation

/// Ranges that are not prose in a TeX source file. Native spelling still
/// handles language, dictionaries, learned words and contextual corrections.
struct TeXProse {
    private static let arguments = Set([
        "label","bibitem","bibliography","bibliographystyle","addbibresource",
        "includegraphics","input","include","includeonly","graphicspath","usepackage",
        "documentclass","RequirePackage","url","href","path","nolinkurl","index",
        "lstinputlisting","newtheorem","newcommand","renewcommand","providecommand",
        "DeclareMathOperator","newenvironment","renewenvironment","pagestyle","thispagestyle",
        "hypertarget","hyperlink","color","textcolor","texttt","verb","begin","end"
    ]).union(TeXReferences.commands)
    private static let literal = TeXPairs.literal.union([
        "math","displaymath","equation","align","alignat","aligned","alignedat","gather",
        "gathered","multline","split","eqnarray","matrix","pmatrix","bmatrix","cases",
        "array","tikzpicture","picture","algorithmic","thebibliography"
    ])
    private var ignored = [NSRange]()

    init(_ text: String, pairs: TeXPairs) {
        let u = Array(text.utf16)
        func word(_ c: UInt16) -> Bool { (65...90).contains(c) || (97...122).contains(c) || c == 64 }
        func endOfLine(_ i:Int) -> Int {
            var n = i
            while n < u.count && u[n] != 10 && u[n] != 13 { n += 1 }
            return n
        }
        var i = 0
        while i < u.count {
            let from = i
            let c = u[i]
            i += 1
            if c == 37 {
                i = endOfLine(i)
            } else if c == 36 || c == 92 {
                if let pair = pairs.match(at: from), pair.open.location == from,
                   [.inlineMath, .displayMath, .dollar, .doubleDollar].contains(pair.kind) {
                    i = NSMaxRange(pair.close)
                } else if c == 36 {
                    i = endOfLine(i)
                } else if i < u.count {
                    if !word(u[i]) { i += 1; continue }
                    let start = i
                    while i < u.count && word(u[i]) { i += 1 }
                    let name = String(decoding: u[start..<i], as: UTF16.self)
                    if i < u.count, u[i] == 42 { i += 1 }
                    if name == "verb", i < u.count {
                        let separator = u[i]
                        i += 1
                        while i < u.count && u[i] != separator && u[i] != 10 { i += 1 }
                        if i < u.count { i += 1 }
                    } else if Self.arguments.contains(name) {
                        while i < u.count {
                            while i < u.count && [9,10,13,32].contains(u[i]) { i += 1 }
                            guard i < u.count, u[i] == 91 || u[i] == 123 else { break }
                            let optional = u[i] == 91
                            guard let group = pairs.match(at: i), group.open.location == i else {
                                // Environment tokens include both braces.
                                if name == "begin" || name == "end" {
                                    let start = i + 1
                                    while i < u.count && u[i] != 125 && u[i] != 10 { i += 1 }
                                    if i < u.count && u[i] == 125 {
                                        let environment = String(decoding:u[start..<i], as:UTF16.self).trimmingCharacters(in:CharacterSet(charactersIn:"*"))
                                        i += 1
                                        if name == "begin", Self.literal.contains(environment),
                                            let pair = pairs.match(at:from), pair.open.location == from {
                                            i = NSMaxRange(pair.close)
                                        }
                                    }
                                } else { i = endOfLine(i) }
                                break
                            }
                            i = NSMaxRange(group.close)
                            if !optional { break }
                        }
                    }
                }
            } else { continue }
            ignored.append(NSRange(location: from, length: i - from))
        }
    }

    func contains(_ word: NSRange) -> Bool {
        guard word.location != NSNotFound, word.length > 0 else { return false }
        var a = 0, b = ignored.count
        while a < b {
            let m = (a + b) / 2
            if NSMaxRange(ignored[m]) <= word.location { a = m + 1 } else { b = m }
        }
        return a == ignored.count || ignored[a].location >= NSMaxRange(word)
    }
}
