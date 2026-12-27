#if os(Linux) || os(Windows)
import Crypto
#else
import CryptoKit
#endif
import Foundation

enum Bibliography {
    /// BibTeX processes child auxiliary files at their \@input position.
    /// Sorting citation lines would miss reordered entries in unsrt papers.
    static func signature(_ input: BuildInput, in folder: URL) -> Data? {
        auxiliary(input, in: folder, collectLabels: false).signature
    }

    /// The normal and accelerated passes already walk these files for BibTeX.
    /// Read only the first literal field of \newlabel, never execute a TeX
    /// command or assume that a theorem's counter is its position in the file.
    static func auxiliary(_ input: BuildInput, in folder: URL, collectLabels: Bool = true)
        -> (signature: Data?, numbers: [String: String]) {
        var numbers = [String: String]()
        var seenLabels = Set<String>()
        func collect(_ line: Substring) {
            let text = line.dropFirst(10)
            guard let end = text.firstIndex(of: "}"), text[end...].hasPrefix("}{{") else { return }
            let key = String(text[..<end])
            guard !key.isEmpty, key.utf8.count <= 512, !key.hasSuffix("@cref") else { return }
            guard seenLabels.insert(key).inserted else { numbers[key] = nil; return }
            let rest = text[end...].dropFirst(3)
            guard let close = rest.firstIndex(of: "}"), rest[close...].hasPrefix("}{") else { return }
            let value = rest[..<close]
            guard !value.isEmpty, value.utf8.count <= 48,
                value.allSatisfy({ $0.isLetter || $0.isNumber || ".:-–".contains($0) })
            else { return }
            numbers[key] = String(value)
        }
        var hash = SHA256()
        var visited = Set<String>()
        var citations = false
        var database = false
        func read(_ path: String, depth: Int) {
            guard depth < 64, path.hasSuffix(".aux"), BuildInput.validPath(path),
                visited.insert(path).inserted,
                let text = try? String(contentsOf: folder.appendingPathComponent(path), encoding: .utf8)
            else { return }
            for line in text.split(whereSeparator: \.isNewline) {
                if line.hasPrefix("\\@input{"), let end = line.firstIndex(of: "}") {
                    let child = String(line[..<end].dropFirst(8))
                    read(child.hasPrefix("./") ? String(child.dropFirst(2)) : child, depth: depth + 1)
                    continue
                } else if collectLabels && line.hasPrefix("\\newlabel{") {
                    collect(line)
                    continue
                } else if line.hasPrefix("\\citation{") {
                    citations = true
                } else if line.hasPrefix("\\bibdata{") {
                    database = true
                } else if !line.hasPrefix("\\bibstyle{") {
                    continue
                }
                hash.update(data: Data(line.utf8))
                hash.update(data: Data([10]))
            }
        }
        read(input.job + ".aux", depth: 0)
        guard input.automaticBibTeX && database && citations else { return (nil, numbers) }
        for file in input.source.keys.sorted() {
            let ext = (file as NSString).pathExtension.lowercased()
            guard ext == "bib" || ext == "bst" else { continue }
            hash.update(data: Data(file.utf8))
            hash.update(data: SHA256.hash(data: input.source[file]!).withUnsafeBytes { Data($0) })
        }
        return (Data(hash.finalize()), numbers)
    }
}
