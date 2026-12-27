import Foundation
#if os(Windows)
import CosetTypeset
#endif

/// Local catalogue of the LaTeX and generic files in MacTeX's filename
/// database. Resolve only literal names in the distribution. No commands,
/// package code, user search paths, filesystem walks or network requests.
final class TeXPackages {
    struct Package {
        let declarations: TeXDeclarations
        let bytes: Int

        init(_ text: String, installed: String? = nil) {
            let source = TeXReferences(text, package: true, library: installed)
            bytes = text.utf8.count
            var value = source.declarations
            for name in source.includes.prefix(96) where TeXDeclarations.literalPath(name) {
                // An installed package can mention hundreds of encodings,
                // conditional drivers or compatibility files. Only follow
                // public package wrappers and literal code modules here.
                if installed != nil && !name.hasSuffix(".code.tex") && !name.hasSuffix(".sty")
                    && !name.hasSuffix(".cls")
                {
                    continue
                }
                switch (name as NSString).pathExtension {
                case "tex", "sty", "def", "cls": value.imports.append(name)
                case "": value.imports.append(name + ".tex")
                default: break
                }
            }
            declarations = value
        }
    }

    private struct Resource {
        let root: URL
        let path: String
    }
    private static let installed: [String: Resource] = {
        var entries = [String: Resource]()
        let manager = FileManager.default
        #if os(Windows)
        let roots = WindowsTeX.root.map { [$0.appendingPathComponent("texmf-dist").path] } ?? []
        #elseif os(Linux)
        let roots = ["/usr/share/texlive/texmf-dist", "/usr/share/texmf"]
        #else
        let roots = ["/Library/TeX/Local", "/Library/TeX/Root/texmf-dist"]
        #endif
        for base in roots {
            let dir = URL(fileURLWithPath: base, isDirectory: true).resolvingSymlinksInPath()
            let database = dir.appendingPathComponent("ls-R").resolvingSymlinksInPath()
            #if os(Windows)
            let trusted = WindowsTeX.installed(database.path)
            #elseif os(Linux)
            let index = base == roots.first ? "/var/lib/texmf/ls-R-TEXLIVEDIST" : "/var/lib/texmf/ls-R-TEXMFMAIN"
            let trusted = dir.path == base && (database.path == index || database.path == base + "/ls-R")
            #else
            let trusted = dir.path.hasPrefix("/usr/local/texlive/") && database.path.hasPrefix(dir.path + "/")
            #endif
            guard trusted, let size = (try? manager.attributesOfItem(atPath: database.path)[.size]) as? NSNumber,
                size.intValue <= 32 * 1024 * 1024,
                let data = try? Data(contentsOf: database, options: .mappedIfSafe)
            else { continue }
            // Avoid decoding the names of all the fonts, manuals and source
            // archives. Only the tex/latex and tex/generic trees are useful.
            var folder: String?
            // Walk one line at a time. Materializing a Data slice for
            // every entry of a full MacTeX install delays the first query.
            let bytes = [UInt8](data)
            var cursor = 0
            while cursor < bytes.count {
                let start = cursor
                while cursor < bytes.count && bytes[cursor] != 10 { cursor += 1 }
                let line = bytes[start..<cursor]
                cursor += 1
                if line.last == 58 && line.first == 46 {
                    let path = String(decoding: line.dropFirst(2).dropLast(), as: UTF8.self)
                    folder =
                        (path.hasPrefix("tex/latex/") || path.hasPrefix("tex/generic/"))
                            && TeXDeclarations.literalPath(path) ? path : nil
                } else if let folder, line.count >= 5, line[line.endIndex - 4] == 46 {
                    let name = String(decoding: line, as: UTF8.self)
                    guard
                        name.hasSuffix(".sty") || name.hasSuffix(".cls") || name.hasSuffix(".tex")
                            || name.hasSuffix(".def") || name.hasSuffix(".cbx"), !name.contains("/"),
                        !name.hasPrefix("."),
                        TeXDeclarations.literalPath(name)
                    else { continue }
                    if entries[name] == nil
                        || (folder.hasPrefix("tex/latex/")
                            && entries[name]?.path.hasPrefix("tex/generic/") == true && entries[name]?.root == dir)
                    {
                        entries[name] = Resource(root: dir, path: folder + "/" + name)
                    }
                }
            }
        }
        return entries
    }()

    /// The reference worker owns this cache. Release it when the master,
    /// branch or window changes.
    private var packages = [String: Package]()
    private var missing = Set<String>()
    private let useInstalled: Bool
    private(set) var scans = 0

    init(useInstalled: Bool = true) { self.useInstalled = useInstalled }

    func read(_ name: String) -> Package? {
        guard useInstalled, !missing.contains(name) else { return nil }
        if let result = packages[name] { return result }
        guard let item = Self.installed[name] else {
            if missing.count < 1024 { missing.insert(name) }
            return nil
        }
        let url = item.root.appendingPathComponent(item.path).resolvingSymlinksInPath()
        guard url.path.hasPrefix(item.root.path + "/tex/"), url.lastPathComponent == name,
            let attrs = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
            attrs.isRegularFile == true, let size = attrs.fileSize, size <= 2 * 1024 * 1024,
            let data = try? Data(contentsOf: url), data.count <= 2 * 1024 * 1024
        else { return nil }
        let result = Package(String(decoding: data, as: UTF8.self), installed: name)
        if packages.count >= 384 { packages.removeAll(keepingCapacity: true) }
        packages[name] = result
        scans += 1
        return result
    }
}
