import Foundation

/// Swift 6.3.2's Windows UserDefaults can trap on a read from a new
/// profile. Each value instead has its own atomically replaced file. Keep
/// project paths and project keys out of filenames. Account credentials
/// are never stored here. They go through the separate DPAPI vault.
final class DesktopDefaults {
    static let standard = DesktopDefaults()
    private let folder = DesktopStorage.support.appendingPathComponent("Preferences", isDirectory: true)
    private let lock = NSLock()
    private enum Change { case save(Data), remove }
    private var pending = [String: Change]()

    private func file(_ key: String) -> URL {
        folder.appendingPathComponent(Data(key.utf8).cosetHash + ".pref")
    }

    func data(forKey key: String) -> Data? {
        lock.withLock {
            if let value = pending[key] {
                if case .save(let bytes) = value { return bytes }
                return nil
            }
            let url = file(key)
            guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
                size <= 64 * 1024 * 1024 else { return nil }
            return try? Data(contentsOf: url)
        }
    }

    func bool(forKey key: String) -> Bool { data(forKey: key) == Data([1]) }
    func stringArray(forKey key: String) -> [String]? {
        data(forKey: key).flatMap { try? JSONDecoder().decode([String].self, from: $0) }
    }
    func set(_ flag: Bool, forKey key: String) { set(Data([flag ? 1 : 0]), forKey: key) }
    func set(_ strings: [String], forKey key: String) {
        if let bytes = try? JSONEncoder().encode(strings) { set(bytes, forKey: key) }
    }
    func set(_ data: Data?, forKey key: String) {
        lock.withLock {
            pending[key] = data.map(Change.save) ?? .remove
            flush()
        }
    }

    func removeObject(forKey key: String) { set(nil, forKey: key) }
    @discardableResult
    func synchronize() -> Bool {
        lock.withLock {
            flush()
            return pending.isEmpty
        }
    }

    private func flush() {
        guard !pending.isEmpty else { return }
        let manager = FileManager.default
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            guard WindowsPaths.identity(folder.path) != nil else { return }
            for (key, change) in pending {
                let target = file(key)
                switch change {
                case .save(let bytes):
                    try bytes.write(to: target, options: .atomic)
                case .remove:
                    if manager.fileExists(atPath: target.path) { try manager.removeItem(at: target) }
                }
                pending.removeValue(forKey: key)
            }
        } catch {
            // Keep unwritten values for retry. A device operation requires
            // a confirmed flush before it can change access on the server.
        }
    }
}
