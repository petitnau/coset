import Foundation
#if os(Linux) || os(Windows)
import CosetPlatform
#endif

extension PaperTool {
    /// Scripts and local build inputs are on by default. Everything else
    /// outside the journal requires an explicit selection.
    static func commonInput(_ name: String) -> Bool {
        let path = name as NSString
        return ["Makefile", "GNUmakefile", "latexmkrc"].contains(path.lastPathComponent)
            || ["sh","bash","zsh","pl","lua","awk","bbl","gnuplot","asy","gp","ipe","mp","svgz","ist","bst","lbx"].contains(path.pathExtension.lowercased())
    }

    private static func install(_ temporary: URL, at url: URL) throws {
        #if os(Linux) || os(Windows)
        guard coset_place_new(temporary.path, url.path) == 0 else {
            throw CosetError("Couldn’t save this copy. Choose an unused name and try again.")
        }
        #else
        try FileManager.default.moveItem(at: temporary, to: url)
        #endif
    }

    static func openSuggestions(_ count: Int) -> String {
        if count == 0 { return "" }
        return count == 1 ? "One open suggestion will be left out." : "\(count) open suggestions will be left out."
    }

    static func deliver(_ snapshot: URL, to url: URL, duplicate: Bool) throws {
        let fm = FileManager.default
        defer { try? fm.removeItem(at: snapshot) }
        let parent = url.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent(".coset-\(UUID().uuidString)", isDirectory: duplicate)
        if duplicate {
            guard !fm.fileExists(atPath: url.path) else { throw CosetError("Choose a new folder name.") }
            defer { try? fm.removeItem(at: temporary) }
            try fm.copyItem(at: snapshot, to: temporary)
            try install(temporary, at: url)
        } else {
            let existing = try? fm.attributesOfItem(atPath: url.path)
            #if os(Linux) || os(Windows)
            if existing != nil { throw CosetError("Choose a new ZIP filename.") }
            #endif
            try run(["pack-paper", snapshot.path, temporary.path])
            defer { try? fm.removeItem(at: temporary) }
            #if os(macOS)
            if let existing {
                let current = try fm.attributesOfItem(atPath: url.path)
                guard existing[.type] as? FileAttributeType == .typeRegular,
                      current[.systemFileNumber] as? NSNumber == existing[.systemFileNumber] as? NSNumber,
                      current[.modificationDate] as? Date == existing[.modificationDate] as? Date
                else { throw CosetError("The destination changed. Choose a new name.") }
                _ = try fm.replaceItemAt(url, withItemAt: temporary)
                return
            }
            #endif
            try install(temporary, at: url)
        }
    }
}
