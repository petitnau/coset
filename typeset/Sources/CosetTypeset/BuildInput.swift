#if os(Linux) || os(Windows)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// A snapshot is complete. Paths are relative to the project root. Only the
/// opaque assets are read from disk, with their contents checked on first use.
public struct BuildInput: Sendable {
    public let root: URL
    public let master: String
    public let source: [String: Data]
    public let assets: [String: String]
    /// The host may keep a verified live figure outside the working copy
    /// while an external save is being reviewed. Keys are project-relative
    /// asset paths. The actual filename must equal the requested digest.
    public let assetCopies: [String: URL]
    public let full: Bool
    public let automaticBibTeX: Bool

    public init(
        root: URL, master: String, source: [String: Data], assets: [String: String] = [:],
        assetCopies: [String: URL] = [:], full: Bool = false, automaticBibTeX: Bool = true
    ) {
        self.root = root
        self.master = master
        self.source = source
        self.assets = assets
        self.assetCopies = assetCopies
        self.full = full
        self.automaticBibTeX = automaticBibTeX
    }

    /// The standalone library defaults to SHA-256. A host with an existing
    /// content-addressed asset store can supply its own digest to Typesetter.
    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The base name of the PDF and auxiliary files in the session's working directory.
    public var job: String { ((master as NSString).lastPathComponent as NSString).deletingPathExtension }

    public var hasMaster: Bool {
        source[master] != nil && Self.validPath(master) && !job.isEmpty && !job.hasPrefix("-")
    }

    static func validPath(_ name: String) -> Bool {
        #if os(Windows)
        guard WindowsTeX.validRelativePath(name) else { return false }
        #endif
        return !name.isEmpty && !name.hasPrefix("/") && !name.contains("\0")
            && name.split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") }
    }
}
