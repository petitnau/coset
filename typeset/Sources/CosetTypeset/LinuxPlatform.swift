#if os(Linux)
import Foundation
import Glibc
import CTeXProcess

extension Typesetter {
    /// The optional worker must be installed beside the host and the confined launcher.
    public static var installedPageEngine: URL? {
        guard let engine = try? Tool.linuxRunner().deletingLastPathComponent().appendingPathComponent("coset-tex"),
            FileManager.default.isExecutableFile(atPath: engine.path) else { return nil }
        return engine
    }

    /// Call once at process exit, after closing all sessions, to cancel outstanding format preparation.
    public static func stopPageFormat() { Tool.stopPageFormat() }
}

/// The TeX launcher closes all non-stdio descriptors before executing a
/// confined job. Observe each child through its own Linux pidfd. A parked
/// page worker can remain alive while BibTeX, a verification pass and
/// unrelated account and Git operations finish independently.
final class LinuxTeXProcess {
    var executableURL: URL?
    var currentDirectoryURL: URL?
    var arguments: [String] = []
    var environment: [String: String] = [:]
    var standardInput: Any?
    var standardOutput: Any?
    var standardError: Any?
    var terminationHandler: ((LinuxTeXProcess) -> Void)?
    private let lock = NSLock()
    private var pid: Int32 = -1
    private var status: Int32 = -1
    var isRunning: Bool { lock.withLock { pid > 1 } }
    var terminationStatus: Int32 { lock.withLock { status } }
    var terminationReason: Process.TerminationReason {
        terminationStatus >= 0 ? .exit : .uncaughtSignal
    }

    func run() throws {
        guard let launcher = executableURL, launcher == (try Tool.linuxRunner()),
              let directory = currentDirectoryURL, arguments.count == 2 else {
            throw TypesetError("Missing typesetter parameters.")
        }
        let input = (standardInput as? Pipe)?.fileHandleForReading
        let output = (standardOutput as? Pipe)?.fileHandleForWriting
        let errors = (standardError as? Pipe)?.fileHandleForWriting
        defer {
            try? input?.close()
            try? output?.close()
            if errors !== output { try? errors?.close() }
        }
        var child: Int32 = -1
        let descriptor = coset_tex_start(
            launcher.path, directory.path, arguments[0], arguments[1],
            input?.fileDescriptor ?? -1, output?.fileDescriptor ?? -1, errors?.fileDescriptor ?? -1,
            "COSET_FOCUS=" + (environment["COSET_FOCUS"] ?? ""),
            "COSET_OFFSET=" + (environment["COSET_OFFSET"] ?? ""),
            environment["COSET_ANCHOR"] == nil ? 0 : 1, &child)
        guard descriptor >= 0 else { throw TypesetError("Could not start the isolated TeX runner.") }
        lock.withLock { pid = child }
        let watch = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global(qos: .userInitiated))
        watch.setCancelHandler { close(descriptor) }
        watch.setEventHandler { [self] in
            watch.cancel()
            lock.withLock {
                // waitpid releases the PID only while stop() cannot use it.
                status = coset_tex_status(pid)
                pid = -1
            }
            terminationHandler?(self)
        }
        watch.resume()
    }

    func stop() {
        lock.withLock { if pid > 1 { kill(-pid, SIGKILL) } }
    }
}

extension Tool {
    static func linuxRunner() throws -> URL {
        let path = try FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe")
        let runner = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent("coset-tex-run")
        guard FileManager.default.isExecutableFile(atPath: runner.path) else {
            throw TypesetError("The isolated TeX runner is missing. Reinstall Coset.")
        }
        return runner
    }

    // The distribution may update pdfTeX between annual TeX Live releases.
    // Even two 2025 binaries can reject each other's format string tables.
    // Prepare the helper's own LaTeX state once, off the UI thread, using
    // only installed files in an empty private folder. No project input,
    // paths or preamble state can enter this process-wide value.
    static let linuxPageFormat: Data? = try? makePageFormat()

    private static let formatLock = NSLock()
    private static var exiting = false

    // This job belongs to the process. Closing a paper must not cancel
    // preparation for other windows, but quitting should not wait for it.
    static func stopPageFormat() {
        formatLock.withLock { exiting = true }
    }

    private static func makePageFormat() throws -> Data {
        let work = try Scratch(empty: "page-format")
        let child = Child()
        child.currentDirectoryURL = work.url
        child.executableURL = try linuxRunner()
        child.arguments = ["page-format", "pdflatex.ini"]
        // A slow first run otherwise disables incremental pages until restart.
        let (status, _) = try Running(child, timeout: 90).result {
            formatLock.withLock { !exiting }
        }
        guard status == 0 else { throw TypesetError("Could not prepare the page engine.") }
        let format = work.url.appendingPathComponent("pdflatex.fmt")
        try PreviewFiles.unpack(format)
        return try Data(contentsOf: format)
    }

    /// Linux has no F_SETNOSIGPIPE. Suppress only the signal from this
    /// write, on this thread. Never change Qt's or the child's signal policy.
    static func writePipe(_ fd: Int32, _ data: UnsafeRawPointer, _ count: Int) -> Int {
        var set = sigset_t(), saved = sigset_t(), pending = sigset_t()
        sigemptyset(&set)
        sigaddset(&set, SIGPIPE)
        guard pthread_sigmask(SIG_BLOCK, &set, &saved) == 0 else { errno = EPIPE; return -1 }
        let previous = sigpending(&pending) != 0 || sigismember(&pending, SIGPIPE) == 1
        let sent = Glibc.write(fd, data, count)
        let code = errno
        if !previous, sent < 0, code == EPIPE {
            var zero = timespec()
            while sigtimedwait(&set, nil, &zero) < 0 && errno == EINTR {}
        }
        pthread_sigmask(SIG_SETMASK, &saved, nil)
        errno = code
        return sent
    }
}
#endif
