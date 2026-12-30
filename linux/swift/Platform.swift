import CosetPlatform
import Foundation
#if os(Linux)
import Glibc
#endif

enum SecretVault {
    static func read(session: Bool = false) throws -> Account? {
        var failed: Int32 = 0
        let value = session ? coset_session_read(&failed) : coset_secret_read(&failed)
        defer { coset_secret_release(value) }
        guard failed == 0 else {
            #if os(Windows)
            throw CosetError(
                "Windows couldn’t unlock the saved account. Sign in as the Windows user who saved it. You can still open local papers.")
            #else
            throw CosetError(
                "Unlock your login keyring to use your Coset account. Local papers are still available.")
            #endif
        }
        guard let value else { return nil }
        guard let bytes = Data(base64Encoded: String(cString: value)),
            let user = try? JSONDecoder().decode(Account.self, from: bytes)
        else { throw CosetError("The saved account is unreadable. Nothing was replaced.") }
        return user
    }

    // Serialize read/check/write/readback across all running copies of Coset.
    static func write(_ value: Account, if allowed: (Account?) -> Bool) throws {
        try update(value, session: false, if: allowed)
    }

    static func update(_ value: Account?, session: Bool, if allowed: (Account?) -> Bool) throws {
        #if os(Windows)
        guard let lock = coset_secret_lock() else { throw CosetError("Cannot lock the account settings.") }
        defer { coset_secret_unlock(lock) }
        #else
        let root = try FileManager.default
            .url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            )
            .appendingPathComponent("Coset")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = open(
            root.appendingPathComponent("Account.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw CosetError("Cannot lock the account settings.") }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            throw CosetError("Another copy of Coset is saving the account. Try again.")
        }
        #endif
        guard try allowed(read(session: session)) else {
            throw CosetError("The saved account changed. Reopen Projects before continuing.")
        }
        guard let value else {
            guard session, coset_session_clear() != 0, try read(session: true) == nil else {
                throw CosetError("Couldn’t remove the saved sign-in. Unlock your account storage and try again.")
            }
            return
        }
        let encoded = try JSONEncoder().encode(value).base64EncodedString()
        let saved = session ? coset_session_write(encoded) : coset_secret_write(encoded)
        guard saved != 0, try read(session: session) == value else {
            #if os(Windows)
            throw CosetError("Windows couldn’t save and verify your account. Check that you can write to your user profile and try again.")
            #else
            throw CosetError("Couldn’t save the account. Unlock the desktop keyring and try again.")
            #endif
        }
    }
}

// Use the same fixed WSS endpoint, timeout and trust roots as the folder service.
// Account material travels in private pipes, never argv, URLs, preferences or environment.
final class DirectoryConnection {
    static let shared = DirectoryConnection()
    func call(_ request: JSON) async throws -> JSON {
        let task = Process()
        let input = Pipe()
        let output = Pipe()
        task.executableURL = try DesktopStorage.service
        task.arguments = ["directory"]
        task.standardInput = input
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        let body = try JSONSerialization.data(withJSONObject: request)
        try task.run()
        do {
            try input.fileHandleForWriting.write(contentsOf: body)
            try input.fileHandleForWriting.close()
        } catch {
            task.terminate()
            throw CosetError("Couldn’t contact the account service.")
        }
        #if os(Linux)
        let data = try output.readProcessOutput(then: task.waitUntilExit)
        #else
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        #endif
        guard task.terminationStatus == 0, let reply = try? parseJSON(data) else {
            throw CosetError("Can’t reach Coset. You can still open local projects.")
        }
        guard reply.flag("ok") else {
            let error = reply.str("error")
            throw CosetError(
                error.isEmpty ? "The service could not complete this request." : error,
                accessRemoved: reply.flag("accessRemoved"))
        }
        return reply.obj("result")
    }
}

enum DesktopStorage {
    static var service: URL {
        get throws {
            #if os(Windows)
            guard let path = WindowsPaths.executable else { throw CosetError("Can’t locate the Coset service.") }
            return path.deletingLastPathComponent().appendingPathComponent("coset-service.exe")
            #else
            let path = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
            return URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("coset")
            #endif
        }
    }
    #if os(Windows) && !COSET_QA
    private static let test: String? = nil
    #else
    private static let test = ProcessInfo.processInfo.environment["COSET_HOME"]
    #endif
    static var support: URL {
        #if os(Windows)
        return test.map { URL(fileURLWithPath: $0) } ?? WindowsPaths.support
        #else
        return test.map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/coset")
        #endif
    }
    static func absolute(_ path: String) -> Bool {
        #if os(Windows)
        return WindowsPaths.local(path)
        #else
        return path.hasPrefix("/")
        #endif
    }
    static func contains(_ parent: String, _ path: String) -> Bool {
        #if os(Windows)
        let parent = WindowsPaths.key(parent), path = WindowsPaths.key(path)
        #endif
        return parent == path || path.hasPrefix(parent + "/")
    }
    static let home = test.map { URL(fileURLWithPath: $0) } ?? FileManager.default.homeDirectoryForCurrentUser
    #if os(Windows)
    static let defaults = DesktopDefaults.standard
    #else
    static let defaults: UserDefaults = {
        let suffix = test.map { "." + Data($0.utf8).cosetHash } ?? ""
        return UserDefaults(suiteName: "studio.coset.linux" + suffix)!
    }()
    #endif
}
