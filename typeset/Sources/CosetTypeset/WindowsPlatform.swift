#if os(Windows)
import CWindowsTeX
import Foundation

/// Windows and the Qt front end share the same TeX Live discovery policy.
/// Only a known installation is eligible. A paper can never select an engine.
public enum WindowsTeX {
    public static var preparationCount: Int32 { coset_tex_preparation() }
    public static func stopPreparation() { coset_tex_shutdown() }

    public static var root: URL? {
        guard let path = coset_tex_root() else { return nil }
        defer { coset_tex_free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    public static func executable(_ name: String) -> URL? {
        guard ["pdflatex", "bibtex"].contains(name),
            let url = root?.appendingPathComponent("bin/windows/" + name + ".exe"),
            FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        return url
    }

    static var onBattery: Bool { coset_tex_on_battery() != 0 }

    static func path(_ string: String) -> String {
        var path = string.replacingOccurrences(of: "\\", with: "/")
        if path.hasPrefix("/"), path.dropFirst(2).hasPrefix(":/") { path.removeFirst() }
        return path
    }

    /// Only SyncTeX uses the local code page. A file's on-disk name and
    /// UTF-8 recorder entry stay unchanged.
    static func spelling(_ path: String) -> String? {
        guard path.utf8.contains(where: { $0 >= 128 }),
            let value = coset_tex_synctex_name(path, 1)
        else { return nil }
        defer { coset_tex_free(value) }
        return String(validatingUTF8: value)
    }

    static func inputName(_ bytes: Slice<UnsafeBufferPointer<UInt8>>) -> String? {
        guard bytes.contains(where: { $0 >= 128 }) else { return nil }
        var name = bytes.map { CChar(bitPattern: $0) }
        name.append(0)
        guard let value = coset_tex_synctex_name(name, 0) else { return nil }
        defer { coset_tex_free(value) }
        return String(validatingUTF8: value)
    }

    private static let runtime: String? = {
        guard let value = coset_tex_cache() else { return nil }
        defer { coset_tex_free(value) }
        return path(String(cString: value)).lowercased()
    }()

    public static func installed(_ file: String) -> Bool {
        guard let base = root.map({ path($0.path).lowercased() }),
              !file.utf8.contains(0), !file.split(omittingEmptySubsequences: true,
                  whereSeparator: { $0 == "/" || $0 == "\\" }).contains("..") else { return false }
        let name = path(file).lowercased()
        return ["texmf-dist", "texmf-var", "texmf-config", "texmf-local"].contains {
            let directory = "/" + $0 + "/"
            return name.hasPrefix(base + directory) || (runtime.map { name.hasPrefix($0 + directory) } ?? false)
        }
    }

    static func validRelativePath(_ path: String) -> Bool {
        guard !path.utf8.contains(where: { $0 < 32 || [34, 42, 58, 60, 62, 63, 92, 124].contains($0) })
        else { return false }
        for item in path.split(separator: "/") {
            guard !item.hasSuffix("."), !item.hasSuffix(" ") else { return false }
            let stem = String(item.prefix { $0 != "." }).trimmingCharacters(in: .whitespaces).uppercased()
            if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(stem) { return false }
            if stem.count == 4, stem.hasPrefix("COM") || stem.hasPrefix("LPT"),
                let last = stem.last, "0123456789¹²³".contains(last) { return false }
        }
        return true
    }
}

extension Typesetter {
    public static var installedPageEngine: URL? { WindowsTeX.executable("pdflatex") }
}

/// The native job owns all inherited handles and the process deadline. A
/// canceled job is reaped before Swift can remove or recycle its scratch copy.
final class WindowsTeXRun {
    private let job: UnsafeMutableRawPointer
    private let tool: String
    var isRunning: Bool { coset_tex_wait(job, 0) == 0 }

    init(_ name: String, _ arguments: [String], folder: URL, timeout: Double,
         environment: [String: String], parkPage: Bool = false) throws {
        guard WindowsTeX.executable(name) != nil else {
            throw TypesetError("Install TeX Live for Windows to use \(name). You can keep editing and sharing without it.")
        }
        let job = try Tool.job(name, arguments)
        guard job.count == 2, BuildInput.validPath(job[1]), !job[1].hasPrefix("-"),
            !arguments.isEmpty, arguments.allSatisfy({ !$0.utf8.contains(0) }),
            environment.isEmpty || environment == PreviewFiles.environment,
            !parkPage || (job[0] == "pages" && !environment.isEmpty)
        else { throw TypesetError("Unsupported typesetting options.") }
        var error: UInt32 = 0
        let request = arguments.flatMap { Array($0.utf8) + [UInt8(0)] }
        // A cold full document can still be embedding fonts after the
        // preview budget. Extra time is conditional on continued output.
        let quiet = UInt32(timeout * 1000)
        let limit: UInt32
        switch job[0] {
        case "live", "latex": limit = UInt32(COSET_TEX_DOCUMENT_LIMIT_MS)
        case "fonts", "bibtex": limit = quiet
        default: limit = 3 * quiet
        }
        let mode: Int32 = parkPage ? 2 : environment.isEmpty ? 0 : 1
        guard let child = coset_tex_start(name == "bibtex" ? 1 : 0, folder.path,
            request, request.count, mode, quiet, limit, &error)
        else { throw TypesetError("Windows could not start the isolated typesetter (error \(error)).") }
        self.job = child
        tool = name == "bibtex" ? "BibTeX" : "pdfLaTeX"
    }

    deinit { coset_tex_destroy(job) }

    func cancel() { coset_tex_cancel(job) }

    func finishPage(_ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let start = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            return coset_tex_finish_page(job, start, raw.count) != 0
        }
    }

    func result(continuing: () -> Bool = { true }) throws -> (Int32, String) {
        while isRunning {
            if !continuing() {
                cancel()
                throw TypesetError("Typesetting canceled.")
            }
            _ = coset_tex_wait(job, 50)
        }
        var log: UnsafePointer<CChar>?
        var count = 0
        let status = coset_tex_status(job, &log, &count)
        let output = log.map { String(decoding: Data(bytes: $0, count: count), as: UTF8.self) } ?? ""
        let text = output.replacingOccurrences(of: "\r\n", with: "\n")
        if status == COSET_TEX_QUIET {
            throw TypesetError("\(tool) stopped producing output. Check where the build log ends.", log: text)
        }
        if status == COSET_TEX_LIMIT {
            throw TypesetError("\(tool) reached the time limit for one pass.", log: text)
        }
        guard status >= 0 else {
            throw TypesetError("\(tool) stopped unexpectedly. Check the build log.", log: text)
        }
        return (status, text)
    }
}
#endif
