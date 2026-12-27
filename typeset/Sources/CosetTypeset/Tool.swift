import Foundation

/// Every engine invocation, including a parked job, runs in its own sandbox.
enum Tool {
    #if os(Windows)
    typealias Running = WindowsTeXRun
    static var savingPower: Bool { WindowsTeX.onBattery }
    static func installed(_ path: String) -> Bool { WindowsTeX.installed(path) }
    #elseif os(Linux)
    typealias Child = LinuxTeXProcess
    static let directory = URL(fileURLWithPath: "/usr/bin")
    static let savingPower = false
    static let texRoots = ["/usr/share/texlive/", "/usr/share/texmf/", "/var/lib/texmf/",
                           "/etc/texmf/", "/usr/share/fonts/"]
    static func installed(_ path: String) -> Bool { texRoots.contains(where: path.hasPrefix) }
    static func preparePipe(_ fd: Int32) -> Bool { fd >= 0 }
    #else
    typealias Child = Process
    static let directory = URL(fileURLWithPath: "/Library/TeX/texbin")
    static var savingPower: Bool { ProcessInfo.processInfo.isLowPowerModeEnabled }
    static func installed(_ path: String) -> Bool { path.hasPrefix("/usr/local/texlive/") }
    static func preparePipe(_ fd: Int32) -> Bool { fcntl(fd, F_SETNOSIGPIPE, 1) == 0 }
    static func writePipe(_ fd: Int32, _ data: UnsafeRawPointer, _ count: Int) -> Int { write(fd, data, count) }
    static var profile: URL {
        #if SWIFT_PACKAGE
            return Bundle.module.url(forResource: "Typeset", withExtension: "sb")!
        #else
            #if COSET_QA
                if let path = ProcessInfo.processInfo.environment["COSET_PROFILE"] {
                    return URL(fileURLWithPath: path)
                }
            #endif
            return Bundle.main.resourceURL!.appendingPathComponent("Typeset.sb")
        #endif
    }

    #endif

    #if !os(Windows)
    static func stop(_ process: Child, group: Bool = false) {
        #if os(Linux)
        process.stop()
        #else
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        // Signal a whole group only if its leader is this exact helper.
        if pid > 1 { kill(group && getpgid(pid) == pid ? -pid : pid, SIGKILL) }
        #endif
    }

    #endif

    static let flags = [
        "-no-shell-escape", "-no-parse-first-line", "-halt-on-error",
        "-interaction=nonstopmode", "-file-line-error",
    ]

    /// Both desktop launchers restrict builds to these fixed jobs. The
    /// compiler never accepts commands or options from a project.
    static func job(_ name: String, _ arguments: [String]) throws -> [String] {
        if name == "bibtex", arguments.count == 1 { return [name] + arguments }
        guard name == "pdflatex", arguments.starts(with: flags),
              let master = arguments.last, master.hasPrefix("./")
        else { throw TypesetError("Unsupported typesetting command.") }
        let mode: String
        switch Array(arguments.dropFirst(flags.count).dropLast()) {
        case ["-draftmode"]: mode = "draft"
        case ["-recorder"]: mode = "fonts"
        case ["-synctex=-1", "-recorder"]: mode = "live"
        case ["-synctex=1", "-recorder"]: mode = "latex"
        case ["-synctex=-1", "-fmt=./CosetPre"]: mode = "preview"
        #if os(Windows)
        case ["-synctex=-1", "-recorder", "-fmt=./CosetPre"]: mode = "preview"
        case ["-fmt=./CosetPre"]: mode = "pages"
        #endif
        case ["-ini", "-recorder", "-jobname=CosetPre", "&pdflatex", "mylatexformat.ltx"]: mode = "format"
        default: throw TypesetError("Unsupported typesetting options.")
        }
        return [mode, String(master.dropFirst(2))]
    }

    #if os(Windows)
    static func start(
        _ name: String, _ arguments: [String], folder: URL, timeout: Double = 18,
        environment: [String: String] = [:]
    ) throws -> Running {
        try WindowsTeXRun(name, arguments, folder: folder, timeout: timeout, environment: environment)
    }
    #else
    /// Start draining output immediately, even when TeX is still working its
    /// way to an edit. Waiting for the process via its exit notification avoids
    /// a run-loop polling delay at the end of every pass.
    final class Running {
        private let process: Child
        private let timer: DispatchWorkItem
        private let finished = DispatchGroup()
        private var output = Data()
        var isRunning: Bool { process.isRunning }

        init(_ process: Child, timeout: Double) throws {
            self.process = process
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            let timer = DispatchWorkItem { [weak process] in
                if let p = process { Tool.stop(p) }
            }
            self.timer = timer
            let group = finished
            group.enter()
            process.terminationHandler = { _ in
                timer.cancel()
                group.leave()
            }
            do {
                try process.run()
            } catch {
                process.terminationHandler = nil
                group.leave()
                throw error
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timer)
            DispatchQueue.global(qos: .userInitiated)
                .async(group: group) {
                    let reader = pipe.fileHandleForReading
                    while let data = try? reader.read(upToCount: 65536), !data.isEmpty {
                        if self.output.count < 2_000_000 { self.output.append(data) }
                    }
                }
        }

        func cancel() {
            Tool.stop(process)
            finished.wait()
        }

        func result(continuing: () -> Bool = { true }) throws -> (Int32, String) {
            // The group wakes immediately on exit. During a long TeX pass
            // also observe a project switch, close, or superseding edit.
            while finished.wait(timeout: .now() + 0.1) == .timedOut {
                if !continuing() {
                    cancel()
                    throw TypesetError("Typesetting canceled.")
                }
            }
            guard process.terminationReason == .exit else {
                throw TypesetError(
                    "The typesetter stopped or exceeded its time limit. Check the source and try again.")
            }
            return (process.terminationStatus, String(decoding: output, as: UTF8.self))
        }
    }

    static func start(
        _ name: String, _ arguments: [String], folder: URL, timeout: Double = 18,
        environment: [String: String] = [:]
    ) throws -> Running {
        let process = Child()
        let exe = directory.appendingPathComponent(name)
        guard FileManager.default.isExecutableFile(atPath: exe.path) else {
            #if os(Linux)
            throw TypesetError("Install TeX Live to use \(name). You can keep editing and sharing without it.")
            #else
            throw TypesetError("Install MacTeX to use \(name). You can keep editing and sharing without it.")
            #endif
        }
        guard let canonical = realpath(folder.path, nil) else { throw TypesetError("Missing typesetting folder.") }
        let path = String(cString: canonical)
        free(canonical)
        process.currentDirectoryURL = folder
        #if os(Linux)
        process.executableURL = try linuxRunner()
        process.arguments = try job(name, arguments)
        #else
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = ["-D", "BUILD_DIR=\(path)", "-f", profile.path, exe.path] + arguments
        #endif
        process.environment = Self.environment(directory: path).merging(environment) { _, value in value }
        return try Running(process, timeout: timeout)
    }

    static func environment(directory path: String) -> [String: String] {
        [
            "PATH": directory.path + ":/usr/bin:/bin", "HOME": path, "TMPDIR": path,
            "LANG": "en_US.UTF-8", "openin_any": "p", "openout_any": "p", "shell_escape": "f",
            "MKTEXPK": "0", "MKTEXMF": "0", "MKTEXTFM": "0", "MKTEXTEX": "0", "MKTEXFMT": "0",
            "max_print_line": "1000", "TEXMFOUTPUT": path,
        ]
    }

    #endif

    static func run(
        _ name: String, _ arguments: [String], folder: URL, timeout: Double = 18,
        environment: [String: String] = [:], continuing: () -> Bool = { true }
    ) throws -> (Int32, String) {
        guard continuing() else { throw TypesetError("Typesetting canceled.") }
        return try start(name, arguments, folder: folder, timeout: timeout, environment: environment)
            .result(continuing: continuing)
    }
}
