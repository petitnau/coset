import Foundation
#if os(Windows)
import CWindowsTeX
#endif

/// A hint about the next likely edit. A wrong or stale hint cannot authorize
/// reusing any bytes of an input.
public struct TypesetFocus: Sendable, Equatable {
    public let path: String
    public let line: Int

    public init(path: String, line: Int) {
        self.path = path
        self.line = line
    }
}

public struct Diagnostic: Identifiable, Sendable {
    public let id = UUID()
    public let path: String
    public let line: Int
    public let message: String
}

public struct TypesetResult: Sendable {
    public internal(set) var pdf: Data?
    public internal(set) var log: String
    public internal(set) var problems: [Diagnostic] = []
    public internal(set) var duration: Int
    public internal(set) var passes: Int
    public internal(set) var bibliography: Bool
    /// A temporary location for SyncTeX. Use pdf for the stable byte snapshot.
    public internal(set) var pdfFile: URL?
    /// Stable source mapping for this PDF, independent of subsequent builds.
    public internal(set) var navigation: SyncTeXIndex?
    /// Basenames reported by a successful normal pass. No project paths
    /// or speculative preview inputs are used to refine editor completions.
    public internal(set) var installedPackages: Set<String>?
    /// Unique, literal reference values from this pass, independent of any previous PDF.
    public internal(set) var labelNumbers: [String: String] = [:]
    public internal(set) var waitingForAsset = false
    public internal(set) var accelerated = false
    public internal(set) var resumed = false
    public internal(set) var fromCheckpoint = false
    public internal(set) var previewDuration: Int?
    public var elapsed: Int { previewDuration ?? duration }
}

struct TypesetError: LocalizedError {
    let message: String
    let log: String?
    init(_ message: String, log: String? = nil) {
        self.message = message
        self.log = log
    }
    var errorDescription: String? { message }
}

struct Stopwatch {
    private let start = DispatchTime.now().uptimeNanoseconds
    var milliseconds: Int { Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000) }
}

/// Session-local, copy-on-write copies on APFS. No shared writable cache or
/// project checkout is ever used as a compiler working directory.
final class Scratch {
    let url: URL
    /// A resumed pdfTeX process may have opened inputs before its completed
    /// scratch directory moved. Only these worker-owned roots are aliases.
    private(set) var navigationRoots = [URL]()

    static func location(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Coset-\(name)-\(UUID().uuidString)", isDirectory: true)
    }

    init(copying original: URL, as name: String) throws {
        url = Self.location(name)
        try Self.copy(original, url)
    }

    static func copy(_ source: URL, _ destination: URL) throws {
        #if os(Windows)
        guard coset_tex_copy_scratch(source.path, destination.path) == 1 else {
            throw TypesetError("Could not copy the temporary typesetting files.")
        }
        #else
        #if os(macOS)
        if clonefile(source.path, destination.path, UInt32(CLONE_NOFOLLOW)) == 0 { return }
        #endif
        try FileManager.default.copyItem(at: source, to: destination)
        #endif
    }

    init(empty name: String) throws {
        url = Self.location(name)
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    init(taking original: URL, as name: String, navigationRoots: [URL] = []) throws {
        url = Self.location(name)
        self.navigationRoots = navigationRoots + [original]
        try FileManager.default.moveItem(at: original, to: url)
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}
