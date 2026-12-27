import Foundation
import zlib
#if os(Windows)
import CWindowsTeX
#endif

/// All generated inputs stay inside the private scratch copy. The normal
/// compiler never sees this environment, even on a failed preview.
enum PreviewFiles {
    static let environment = Dictionary(
        uniqueKeysWithValues: [
            "TEXINPUTS", "TEXFORMATS", "TEXFONTMAPS", "TFMFONTS", "ENCFONTS", "T1FONTS", "VFFONTS",
            "TEXPSHEADERS", "TEXPOOL", "TEXCONFIG",
        ]
        .map { ($0, ".:CosetLookups") }
    )
    .merging(["TEXMFDBS": "/dev/null"]) { first, _ in first }

    static func recorder(_ url: URL) throws -> [String] {
        let text = try String(contentsOf: url, encoding: .utf8)
        #if os(Windows)
        let log = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\\", with: "/")
        #else
        let log = text
        #endif
        return log.split(separator: "\n").filter { $0.hasPrefix("INPUT ") }.map { String($0.dropFirst(6)) }
    }

    /// The recorder is already produced by the canonical pass. Treat the
    /// entries strictly as hints, never as paths to read. A missing, partial
    /// or unusually large trace should not affect the PDF or the editor.
    static func recorderData(_ file: URL) -> Data? {
        // pdfTeX rewrites the same URL on subsequent passes. File size and
        // link metadata must belong to this pass, even on a reused URL.
        var url = file
        url.removeAllCachedResourceValues()
        guard let meta = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
            meta.isRegularFile == true, meta.isSymbolicLink != true, let size = meta.fileSize,
            size <= 2 * 1024 * 1024, let data = try? Data(contentsOf: url), data.count == size
        else { return nil }
        return data
    }

    static func installedPackages(_ url: URL) -> Set<String>? {
        guard let data = recorderData(url) else { return nil }
        var names = Set<String>()
        for record in data.split(separator: 10) where record.starts(with: "INPUT ".utf8) {
            #if os(Windows)
            let line = Data(record.filter { $0 != 13 }.map { $0 == 92 ? 47 : $0 })
            #else
            let line = record
            #endif
            guard Tool.installed(String(decoding: line.dropFirst(6), as: UTF8.self)) else { continue }
            guard let slash = line.lastIndex(of: 47), line.endIndex - slash <= 221 else { continue }
            let name = String(decoding: line[(slash + 1)...], as: UTF8.self)
            guard
                name.hasSuffix(".sty") || name.hasSuffix(".cls") || name.hasSuffix(".code.tex")
                    || name.hasSuffix(".cbx") || name == "biblatex.def",
                !name.hasPrefix("."),
                name.utf8.allSatisfy({
                    (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0)
                        || [43, 45, 46, 95].contains($0)
                })
            else { continue }
            names.insert(name)
            if names.count > 192 { return nil }
        }
        return names.isEmpty ? nil : names
    }

    /// pdfTeX accepts a plain format file. Inflate the private format once
    /// instead of paying the gzip cost on every keystroke.
    static func unpack(_ url: URL) throws {
        // Close the reader before replacing the compressed file. Windows
        // forbids the rename while this process still has its handle open.
        let data = try readFormat(url)
        try data.write(to: url, options: .atomic)
    }

    private static func readFormat(_ url: URL) throws -> Data {
        #if os(Windows)
        let fd = coset_tex_fd(url.path)
        guard fd >= 0 else { throw TypesetError("Missing TeX format.") }
        guard let file = gzdopen(fd, "rb") else {
            coset_tex_close(fd)
            throw TypesetError("Invalid TeX format.")
        }
        #else
        guard let file = gzopen(url.path, "rb") else { throw TypesetError("Missing TeX format.") }
        #endif
        defer { gzclose(file) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = gzread(file, &buffer, UInt32(buffer.count))
            guard count >= 0, data.count + Int(count) <= 64 * 1024 * 1024 else {
                throw TypesetError("Invalid or oversized TeX format.")
            }
            if count == 0 { break }
            data.append(buffer, count: Int(count))
        }
        guard !data.isEmpty else { throw TypesetError("Empty TeX format.") }
        return data
    }

    /// Keep the recorded inputs first. A font from the sample cannot shadow
    /// a dependency of the real paper, even on a case-insensitive volume.
    /// Never write through a link to the system TeX distribution.
    static func index(_ paths: [String], fonts: [String] = [], in folder: URL) throws {
        let fm = FileManager.default
        let lookups = folder.appendingPathComponent("CosetLookups")
        try fm.createDirectory(at: lookups, withIntermediateDirectories: false)
        var files: [String: URL] = [:]
        var names = Set<String>()
        let required = Set(paths)
        let extra = Set(fonts).subtracting(required)
        for path in Array(required) + extra.sorted() where Tool.installed(path) {
            // TeX looks up the recorded name. Ubuntu, for instance, points
            // pdftex.map at pdftex_dl14.map. Check the real target while
            // keeping the name TeX will ask for in the isolated index.
            let recorded = URL(fileURLWithPath: path)
            let file = recorded.resolvingSymlinksInPath()
            let name = recorded.lastPathComponent
            guard Tool.installed(file.path), !name.hasPrefix("."), name != "texmf.cnf",
                (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            else { continue }
            if !names.insert(name.lowercased()).inserted && extra.contains(path) { continue }
            if let other = files[name], file != other { throw TypesetError("Ambiguous TeX dependency.") }
            files[name] = file
        }
        for (name, file) in files {
            let target = lookups.appendingPathComponent(name)
            if name == "pdftex.map", let map = fontMap(file, names: Set(files.keys)) {
                try map.write(to: target, options: .withoutOverwriting)
            } else {
                #if os(Windows)
                // No Developer Mode or writable aliases to the installation.
                try fm.copyItem(at: file, to: target)
                #else
                try fm.createSymbolicLink(at: target, withDestinationURL: file)
                #endif
            }
        }
    }

    /// The distribution's font map can be tens of thousands of entries. Keep
    /// every matching metric and all aliases of the embedded font programs,
    /// preserving order and the original byte encoding of each line.
    static func fontMap(_ file: URL, names: Set<String>) -> Data? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count <= 32 * 1024 * 1024 else {
            return nil
        }
        let metrics = Set(names.filter { $0.hasSuffix(".tfm") }.map { String($0.dropLast(4)) })
        let fonts = Set(names.filter { $0.hasSuffix(".pfb") || $0.hasSuffix(".ttf") || $0.hasSuffix(".otf") })
        var subset = Data()
        data.withUnsafeBytes { bytes in
            let bytes = bytes.bindMemory(to: UInt8.self)
            for line in bytes.split(separator: 10) {
                guard let first = line.first, first != 37, first != 35 else { continue }
                let key = line.prefix { $0 > 32 }
                let program = line.reversed().prefix { $0 > 32 && $0 != 60 }.reversed()
                if metrics.contains(String(decoding: key, as: UTF8.self))
                    || fonts.contains(String(decoding: program, as: UTF8.self))
                {
                    subset.append(contentsOf: line)
                    subset.append(10)
                }
            }
        }
        return subset.isEmpty ? nil : subset
    }
}
