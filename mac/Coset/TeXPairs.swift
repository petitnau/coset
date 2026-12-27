import Foundation

/// A snapshot of matched source tokens in TextKit / Automerge UTF-16 offsets.
/// The editor builds it once per text revision. Moving the mouse or caret is
/// just a binary search, including on papers with many nested environments.
struct TeXPairs {
    enum Kind: Equatable {
        case environment, inlineMath, displayMath, dollar, doubleDollar
        case scalable, angle, escapedBrace, round, square, brace, chevron
    }
    struct Pair: Equatable {
        let open: NSRange
        let close: NSRange
        let kind: Kind
        var inside: NSRange { NSRange(location: NSMaxRange(open), length: close.location - NSMaxRange(open)) }
        var outside: NSRange { NSRange(location: open.location, length: NSMaxRange(close) - open.location) }
        func other(at offset: Int) -> NSRange { offset < close.location ? close : open }
    }
    private struct Token {
        let range: NSRange
        let kind: Kind
        var mate = -1
    }
    private var tokens = [Token]()
    static let literal = Set([
        "verbatim", "verbatim*", "Verbatim", "Verbatim*", "BVerbatim", "LVerbatim",
        "lstlisting", "lstlisting*", "minted", "comment", "filecontents", "filecontents*",
    ])

    init(_ text: String) {
        let input = Array(text.utf16)
        let end = input.count
        var open = [Kind: [Int]]()
        var environments = [(name: String, token: Int)]()
        var depthByName = [String: Int]()
        func popEnvironment() -> Int? {
            guard let top = environments.popLast() else { return nil }
            depthByName[top.name, default: 1] -= 1
            if depthByName[top.name] == 0 { depthByName[top.name] = nil }
            return top.token
        }
        var literal: String?
        var dollars: Int?
        var i = 0

        func letter(_ ch: UInt16) -> Bool { (65...90).contains(ch) || (97...122).contains(ch) || ch == 64 }
        func space(_ ch: UInt16) -> Bool { ch == 9 || ch == 32 || ch == 10 || ch == 13 }
        func wordEnd(_ from: Int) -> Int {
            var j = from
            while j < end && letter(input[j]) { j += 1 }
            return j
        }
        func environment(_ after: Int) -> (String, Int)? {
            var j = after
            while j < end && space(input[j]) { j += 1 }
            guard j < end && input[j] == 123 else { return nil }
            let start = j + 1
            j = start
            while j < end && input[j] != 125 {
                if input[j] == 123 || input[j] == 92 || input[j] == 37 || space(input[j]) { return nil }
                j += 1
            }
            guard j < end && j > start else { return nil }
            return (String(decoding: input[start..<j], as: UTF16.self), j + 1)
        }
        func start(_ kind: Kind, _ until: Int) -> Int {
            let at = tokens.count
            tokens.append(Token(range: NSRange(location: i, length: until - i), kind: kind))
            return at
        }
        func finish(_ prior: Int, _ until: Int) {
            let other = start(tokens[prior].kind, until)
            tokens[prior].mate = other
            tokens[other].mate = prior
        }
        func delimiter(_ kind: Kind, opening: Bool, until: Int) {
            if opening {
                let t = start(kind, until)
                open[kind, default: []].append(t)
            } else if let t = open[kind]?.popLast() {
                finish(t, until)
            }
        }
        while i < end {
            let c = input[i]
            if let name = literal {
                // In a literal environment only its own terminator is TeX.
                if c == 92, i + 4 < end, input[i + 1] == 101, input[i + 2] == 110, input[i + 3] == 100,
                    let (found, until) = environment(i + 4), found == name, let env = popEnvironment()
                {
                    finish(env, until)
                    literal = nil
                    i = until
                } else {
                    i += 1
                }
                continue
            }
            switch c {
            case 37:  // Unescaped % starts a comment, even after an even run of slashes.
                while i < end && input[i] != 10 && input[i] != 13 { i += 1 }
                continue
            case 92:
                guard i + 1 < end else {
                    i += 1
                    continue
                }
                let next = input[i + 1]
                if !letter(next) {
                    switch next {
                    case 40, 41: delimiter(.inlineMath, opening: next == 40, until: i + 2)
                    case 91, 93: delimiter(.displayMath, opening: next == 91, until: i + 2)
                    case 123, 125: delimiter(.escapedBrace, opening: next == 123, until: i + 2)
                    default: break
                    }
                    i += 2
                    continue
                }
                var j = wordEnd(i + 1)
                let command = String(decoding: input[(i + 1)..<j], as: UTF16.self)
                switch command {
                case "begin", "end":
                    if let (name, until) = environment(j) {
                        if command == "begin" {
                            let t = start(.environment, until)
                            environments.append((name, t))
                            depthByName[name, default: 0] += 1
                            if Self.literal.contains(name) { literal = name }
                        } else if environments.last?.name == name, let token = popEnvironment() {
                            finish(token, until)
                        } else {
                            // Keep unmatched closers as inert tokens. A % on a broken
                            // command must not jump to a different proof on the line.
                            _ = start(.environment, until)
                            if depthByName[name] != nil {
                                while environments.last?.name != name { _ = popEnvironment() }
                                _ = popEnvironment()
                            }
                        }
                        j = until
                    }
                case "verb", "Verb", "lstinline":
                    if j < end && input[j] == 42 { j += 1 }
                    if command == "lstinline", j < end, input[j] == 91 {
                        while j < end && input[j] != 93 && input[j] != 10 && input[j] != 13 { j += 1 }
                        if j < end && input[j] == 93 { j += 1 }
                    }
                    if j < end, !space(input[j]) {
                        let separator = input[j]
                        j += 1
                        while j < end && input[j] != separator && input[j] != 10 && input[j] != 13 { j += 1 }
                        if j < end && input[j] == separator { j += 1 }
                    }
                case "left", "right":
                    while j < end && space(input[j]) { j += 1 }
                    if j < end && input[j] != 37 {
                        if input[j] == 92 && j + 1 < end { j = max(j + 2, wordEnd(j + 1)) } else { j += 1 }
                        delimiter(.scalable, opening: command == "left", until: j)
                    }
                case "langle", "rangle": delimiter(.angle, opening: command == "langle", until: j)
                default: break
                }
                i = j
                continue
            case 36:
                // The two middle dollars in $a$$b$ close one formula and open another.
                if let prior = dollars {
                    let width = tokens[prior].range.length
                    if width == 1 || (i + 1 < end && input[i + 1] == 36) {
                        finish(prior, i + width)
                        dollars = nil
                        i += width
                        continue
                    }
                } else {
                    let width = i + 1 < end && input[i + 1] == 36 ? 2 : 1
                    dollars = start(width == 2 ? .doubleDollar : .dollar, i + width)
                    i += width
                    continue
                }
            case 40, 41: delimiter(.round, opening: c == 40, until: i + 1)
            case 91, 93: delimiter(.square, opening: c == 91, until: i + 1)
            case 123, 125: delimiter(.brace, opening: c == 123, until: i + 1)
            case 60, 62: delimiter(.chevron, opening: c == 60, until: i + 1)
            default: break
            }
            i += 1
        }
    }

    /// First token whose end is strictly beyond the supplied position.
    private func index(at offset: Int) -> Int {
        var low = 0
        var high = tokens.count
        while low < high {
            let mid = low + (high - low) / 2
            if NSMaxRange(tokens[mid].range) <= offset { low = mid + 1 } else { high = mid }
        }
        return low
    }
    private func pair(_ index: Int) -> Pair? {
        guard tokens.indices.contains(index), tokens[index].mate >= 0 else { return nil }
        let other = tokens[index].mate
        return Pair(
            open: tokens[min(index, other)].range, close: tokens[max(index, other)].range, kind: tokens[index].kind)
    }
    func unmatchedDisplay(at offset: Int) -> Bool {
        let i = index(at: offset)
        return tokens.indices.contains(i) && tokens[i].range.location == offset && tokens[i].kind == .displayMath
            && tokens[i].mate < 0
    }

    func match(at offset: Int) -> Pair? {
        let i = index(at: offset)
        return i < tokens.count && NSLocationInRange(offset, tokens[i].range) ? pair(i) : nil
    }
    /// Hovering can tolerate a broken inner command. An automatic edit
    /// must never cross an unmatched environment or a group boundary.
    func renameable(at start: Int) -> Pair? {
        let i = index(at: start)
        guard let hit = pair(i), hit.kind == .environment, hit.open.location == start else { return nil }
        let end = tokens[i].mate
        for j in (i + 1)..<end {
            let item = tokens[j]
            if item.kind == .environment || item.kind == .brace {
                guard item.mate > i && item.mate < end else { return nil }
            }
        }
        return hit
    }

    func jump(at offset: Int, before endOfLine: Int) -> Pair? {
        var i = index(at: offset)
        while i < tokens.count && tokens[i].range.location < endOfLine {
            if let hit = pair(i) { return hit }
            // An unmatched command under the cursor should not jump to a different one.
            if tokens[i].range.location <= offset { return nil }
            i += 1
        }
        return enclosing(.environment, at: offset)
    }
    func enclosing(_ kind: Kind, at offset: Int, count: Int = 1, matching: (Pair) -> Bool = { _ in true }) -> Pair?
    {
        var left = count
        var i = min(index(at: offset), tokens.count - 1)
        while i >= 0 {
            let t = tokens[i]
            if t.kind == kind && t.mate > i && t.range.location <= offset
                && NSMaxRange(tokens[t.mate].range) > offset, let candidate = pair(i), matching(candidate)
            {
                left -= 1
                if left == 0 { return candidate }
            }
            i -= 1
        }
        return nil
    }
}
