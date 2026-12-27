import Foundation
#if os(Linux)
import Glibc
#elseif os(Windows)
import CosetPlatform
#else
import Darwin
#endif

enum PrivateCopy {
    #if os(Windows)
    static func recoveryFolder(_ home: URL) throws -> URL {
        guard WindowsPaths.local(home.path), coset_recovered_copy(home.path, nil, nil, 0) == 0 else {
            throw CosetError("Check the permissions of Recovered Files before continuing.")
        }
        return home.appendingPathComponent("Recovered", isDirectory: true)
    }

    static func writeCopy(_ text: String, path: String, home: URL) throws -> URL {
        let name = "\(UUID().uuidString.prefix(8))-\((path as NSString).lastPathComponent)"
        let status = Data(text.utf8).withUnsafeBytes { data in
            coset_recovered_copy(home.path, name, data.bindMemory(to: UInt8.self).baseAddress, data.count)
        }
        guard status == 0 else { throw CosetError("Couldn’t create a private copy. Check Recovered Files.") }
        return home.appendingPathComponent("Recovered").appendingPathComponent(name)
    }
    #else
    /// Bind private writes to the actual directory, even if a Finder operation
    /// changes its name. Older versions could create this directory with 0755.
    private static func withRecoveryFolder<T>(_ home: URL, use: (Int32, URL) throws -> T) throws -> T {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = open(home.path, flags)
        let problem = CosetError("Check the permissions of Recovered Files before continuing.")
        guard root >= 0 else { throw problem }
        defer { close(root) }
        guard mkdirat(root, "Recovered", 0o700) == 0 || errno == EEXIST else { throw problem }
        let dir = openat(root, "Recovered", flags)
        guard dir >= 0 else { throw problem }
        defer { close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == geteuid(),
            info.st_mode & 0o777 == 0o700 || fchmod(dir, 0o700) == 0
        else { throw problem }
        return try use(dir, home.appendingPathComponent("Recovered", isDirectory: true))
    }

    static func recoveryFolder(_ home: URL) throws -> URL {
        try withRecoveryFolder(home) { _, url in url }
    }

    static func writeCopy(_ text: String, path: String, home: URL) throws -> URL {
        try withRecoveryFolder(home) { dir, folder in
            let name = "\(UUID().uuidString.prefix(8))-\((path as NSString).lastPathComponent)"
            let fd = openat(dir, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CosetError("Couldn’t create a private copy. Check Recovered Files.") }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try file.write(contentsOf: Data(text.utf8))
                try file.synchronize()
                try file.close()
            } catch {
                unlinkat(dir, name, 0)
                throw error
            }
            return folder.appendingPathComponent(name)
        }
    }
    #endif
}
