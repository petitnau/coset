import CosetPlatform
import Foundation

/// Qt passes slashes, the service passes backslashes, and file URLs can have
/// a slash before the drive. Only accept fully qualified local drive paths.
enum WindowsPaths {
    static func local(_ path: String) -> Bool {
        guard !path.utf8.contains(0) else { return false }
        let bytes = path.utf8
        let parsed = bytes.dropFirst(bytes.first == 47 ? 1 : 0)
        guard parsed.count >= 3, let first = parsed.first,
            (65...90).contains(first) || (97...122).contains(first),
            parsed.dropFirst().first == 58, let separator = parsed.dropFirst(2).first,
            separator == 47 || separator == 92
        else { return false }
        return !parsed.dropFirst(3).contains(58)
    }

    static func key(_ path: String) -> String {
        var result = path.replacingOccurrences(of: "\\", with: "/").lowercased()
        if result.hasPrefix("/"), local(result) { result.removeFirst() }
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }

    static func identity(_ path: String) -> (volume: UInt64, file: UInt64, created: UInt64)? {
        var volume: UInt64 = 0, index: UInt64 = 0, created: UInt64 = 0
        guard local(path), coset_directory_identity(path, &volume, &index, &created) == 0 else { return nil }
        return (volume, index, created)
    }

    private static func location(_ kind: Int32) -> URL? {
        guard let value = coset_windows_path(kind) else { return nil }
        defer { coset_string_free(value) }
        return URL(fileURLWithPath: String(cString: value))
    }

    static let executable = location(0)
    static let support = location(1) ?? FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("AppData/Local/Coset", isDirectory: true)
    static var git: URL? {
        #if COSET_QA
        if let file = ProcessInfo.processInfo.environment["COSET_TEST_GIT"], local(file) {
            return URL(fileURLWithPath: file)
        }
        #endif
        return location(2)
    }

    static func broad(_ url: URL) -> Bool {
        let path = key(url.path)
        let home = key(FileManager.default.homeDirectoryForCurrentUser.path)
        let components = path.split(separator: "/")
        if !local(url.path) || components.count < 2 || path == home || home.hasPrefix(path + "/") { return true }
        if ["windows", "program files", "program files (x86)", "programdata", "recovery"].contains(components[1]) {
            return true
        }
        let protected = ["desktop", "documents", "downloads", "appdata", "pictures", "videos", "music", "onedrive"]
        return protected.contains(where: { path == home + "/" + $0 })
    }
}
