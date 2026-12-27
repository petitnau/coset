#if os(Linux)
import Glibc
#elseif os(macOS)
import Darwin
#endif
import Foundation

/// A temporary drawing source for the requested pages. The PDF may end at
/// the last visible page. It must never become the document or an export.
public struct PagePreview: Sendable {
    public let pdf: Data
    public let pages: ClosedRange<Int>
    public let duration: Int
    /// The page came from an invocation prepared in advance at a source
    /// boundary. A fresh process that merely reused a format returns false.
    public let usedPreparedInput: Bool

    /// Compare just the requested pages at the same bounded resolution as
    /// the cache admission check. Call away from the editor's main thread.
    public func matches(_ reference: Data) -> Bool {
        FastPreview.equivalent(reference, pdf, pages: pages)
    }
}

#if !os(Windows)
/// An isolated pdfTeX session. Access only on the page queue. The worker
/// has no access to the project, editor, Git repository or sync database.
final class PageWorker {
    private let workspace: Scratch
    private let process = Tool.Child()
    private let commands = Pipe()
    private let replies = Pipe()
    private let finished = DispatchGroup()
    private var file: String
    private let job: String
    private let anchor: (id: UUID, input: BuildInput, position: ReadAhead.Boundary)?
    private static let move = UInt32.max - 2
    private var seed: URL { workspace.url.appendingPathComponent("seed", isDirectory: true) }
    private var cursor: URL { workspace.url.appendingPathComponent("cursor", isDirectory: true) }
    private var run: URL { workspace.url.appendingPathComponent("run", isDirectory: true) }
    private var whole: URL { workspace.url.appendingPathComponent("whole", isDirectory: true) }
    private var runningWhole = false
    private(set) var reference = Data()
    private(set) var readyPages: ClosedRange<Int> = 1...1

    #if !os(Linux)
    private static var profile: URL {
        #if SWIFT_PACKAGE
            return Bundle.module.url(forResource: "Pages", withExtension: "sb")!
        #else
            return Tool.profile.deletingLastPathComponent().appendingPathComponent("Pages.sb")
        #endif
    }

    #endif

    init(
        engine: URL, copy: Scratch, input: BuildInput, boundary: ReadAhead.Boundary,
        anchor base: (UUID, ReadAhead.Boundary)? = nil,
        continuing: () -> Bool
    ) throws {
        workspace = try Scratch(empty: "pages")
        anchor = base.map { ($0.0, input, $0.1) }
        file = boundary.path
        job = input.job
        let fm = FileManager.default
        let root = workspace.url
        let binary = engine.resolvingSymlinksInPath()
        #if os(Linux)
        let tex = URL(fileURLWithPath: "/usr/share/texlive")
        guard binary.path == Typesetter.installedPageEngine?.path,
              continuing(), let physical = realpath(root.path, nil)
        else { throw TypesetError("Page engine unavailable.") }
        #else
        let tex = Tool.directory.appendingPathComponent("pdftex").resolvingSymlinksInPath()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard tex.path.hasPrefix("/usr/local/texlive/"), fm.isExecutableFile(atPath: binary.path),
            continuing(), let physical = realpath(root.path, nil)
        else { throw TypesetError("Page engine unavailable.") }
        #endif
        let directory = String(cString: physical)
        free(physical)
        try fm.moveItem(at: copy.url, to: seed)
        reference = try Data(contentsOf: seed.appendingPathComponent(job + ".pdf"))
        for ext in ["pdf", "synctex", "synctex.gz", "log", "fls"] {
            try? fm.removeItem(at: seed.appendingPathComponent(job + "." + ext))
        }
        // Keep the immutable format and potentially hundreds of lookup links
        // out of the directory cloned at each keystroke.
        var pageFormat = "CosetPre.fmt"
        #if os(Linux)
        // Keep the system format for pollWhole(): subsequent ordinary
        // passes must never be handed a format built by a different engine.
        if let bytes = Tool.linuxPageFormat {
            pageFormat = "Worker.fmt"
            try bytes.write(to: root.appendingPathComponent(pageFormat), options: .withoutOverwriting)
        }
        #endif
        for name in ["CosetLookups", "CosetPre.fmt"] {
            let item = seed.appendingPathComponent(name)
            try fm.moveItem(at: item, to: root.appendingPathComponent(name))
            let target = name == "CosetPre.fmt" ? pageFormat : name
            try fm.createSymbolicLink(atPath: item.path, withDestinationPath: "../" + target)
        }
        process.currentDirectoryURL = seed
        #if os(Linux)
        process.executableURL = try Tool.linuxRunner()
        process.arguments = ["pages", input.master]
        #else
        process.qualityOfService = .userInitiated
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = [
            "-D", "BUILD_DIR=\(directory)", "-D", "ENGINE=\(binary.path)",
            "-D", "SEED=\(directory)/seed", "-D", "RUN=\(directory)/run",
            "-D", "CURSOR=\(directory)/cursor",
            "-D", "WHOLE=\(directory)/whole",
            "-f", Self.profile.path, binary.path, "-progname=pdflatex",
        ] + Tool.flags + ["-synctex=-1", "-fmt=./CosetPre", "./" + input.master]
        #endif
        // A newly typed symbol can need a font program that was not
        // embedded in the reference. Consult the installed font trees
        // after the index, still within the read-only TeX sandbox.
        var index = PreviewFiles.environment
        index.removeValue(forKey: "TEXMFDBS")
        for key in ["T1FONTS", "TFMFONTS", "ENCFONTS", "VFFONTS"] { index[key] = ".:CosetLookups:" }
        let start = anchor?.position ?? boundary
        if anchor != nil { index["COSET_ANCHOR"] = "1" }
        process.environment = Tool.environment(directory: directory)
            .merging(index) { _, rhs in rhs }
            .merging([
                "COSET_FOCUS": start.path, "COSET_OFFSET": String(start.count),
                "TEXMFROOT": tex.path, "TEXMFCNF": tex.path + ":" + tex.path + "/texmf-dist/web2c",
                "TEXMFOUTPUT": ".",
            ]) { _, rhs in rhs }
        process.standardInput = commands
        process.standardOutput = replies
        process.standardError = FileHandle.nullDevice
        guard Tool.preparePipe(commands.fileHandleForWriting.fileDescriptor) else {
            throw TypesetError("No page command pipe.")
        }
        let group = finished
        group.enter()
        process.terminationHandler = { _ in group.leave() }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            group.leave()
            throw error
        }
        let reply = try receive(timeout: 8000, continuing: continuing)
        if anchor != nil {
            guard reply.0 == 6 else { throw TypesetError("Could not save the start of the body.") }
            try position(input, at: boundary, continuing: continuing)
        } else {
            try validate(input, reply: reply, continuing: continuing)
        }
    }

    /// Only a new master suffix is allowed. Other sources, assets, format
    /// and all earlier master bytes must still be identical. In particular
    /// a preamble that read from a chapter cannot retain an old chapter.
    func canMove(_ input: BuildInput, cache: UUID) -> Bool {
        guard let anchor, anchor.id == cache, !runningWhole, process.isRunning else { return false }
        return ReadAhead.canResume(anchor.input, input, at: anchor.position)
    }

    func move(_ input: BuildInput, at boundary: ReadAhead.Boundary, cache: UUID, copy: Scratch,
              continuing: () -> Bool) throws {
        guard canMove(input, cache: cache), continuing(), try send(Self.move) == 6 else {
            throw TypesetError("The previous checkpoint could not be retired.")
        }
        try FileManager.default.removeItem(at: cursor)
        reference = try Data(contentsOf: copy.url.appendingPathComponent(job + ".pdf"))
        try position(input, at: boundary, continuing: continuing)
    }

    private func position(_ input: BuildInput, at boundary: ReadAhead.Boundary, continuing: () -> Bool) throws {
        guard let anchor, continuing(),
            let master = input.source[input.master]
        else { throw TypesetError("Cannot create the temporary cursor copy.") }
        try Scratch.copy(seed, cursor)
        if master != anchor.input.source[input.master] {
            try master.write(to: cursor.appendingPathComponent(input.master), options: .atomic)
        }
        file = boundary.path
        let message = "\(boundary.count)\n\(file)"
        try Data(message.utf8).write(to: workspace.url.appendingPathComponent("coordinate"), options: .atomic)
        try writeCommand(Self.move)
        let reply = try receive(timeout: 8000, continuing: continuing)
        try validate(input, reply: reply, continuing: continuing)
    }

    private func validate(_ input: BuildInput, reply: (Int, Int), continuing: () -> Bool) throws {
        let (status, shipped) = reply
        guard let count = FastPreview.pageCount(reference) else {
            throw TypesetError("No reference for the page preview.")
        }
        guard status == 1, shipped >= 0, shipped < count else {
            throw TypesetError("The page checkpoint was not reached.")
        }
        readyPages = (shipped + 1)...min(count, shipped + 4)
        guard let baseline = try pass(input, pages: readyPages, continuing: continuing),
            FastPreview.equivalent(reference, baseline.pdf, pages: readyPages, continuing: continuing)
        else { throw TypesetError("Page preview differs from the reference.") }
    }

    deinit {
        try? Data().write(to: workspace.url.appendingPathComponent("cancel"))
        try? commands.fileHandleForWriting.close()
        if process.isRunning, finished.wait(timeout: .now() + (runningWhole ? 2.2 : 0.1)) == .timedOut {
            Tool.stop(process, group: true)
            finished.wait()
        }
    }

    /// Messages fit within PIPE_BUF and are exchanged as a single write.
    private func receive(timeout: Int, continuing: () -> Bool) throws -> (Int, Int) {
        let timer = Stopwatch()
        let reader = replies.fileHandleForReading.fileDescriptor
        var interest = pollfd(fd: reader, events: Int16(POLLIN), revents: 0)
        while timer.milliseconds < timeout && continuing() {
            let rc = poll(&interest, 1, 25)
            if rc == 0 || (rc < 0 && errno == EINTR) { continue }
            var packet: (UInt32, UInt32) = (0, 0)
            guard rc > 0, read(reader, &packet, 8) == 8 else { break }
            return (Int(UInt32(littleEndian: packet.0)), Int(UInt32(littleEndian: packet.1)))
        }
        throw TypesetError("Page worker stopped or canceled.")
    }

    private func writeCommand(_ word: UInt32) throws {
        var value = word.littleEndian
        guard Tool.writePipe(commands.fileHandleForWriting.fileDescriptor, &value, 4) == 4 else {
            throw TypesetError("Cannot contact the page worker.")
        }
    }

    private func send(_ word: UInt32) throws -> Int {
        try writeCommand(word)
        // After sending a command, drain its reply even on cancellation.
        // This keeps the protocol aligned and accounts for the child
        // before any working directory is removed.
        return try receive(timeout: 2400, continuing: { true }).0
    }

    private func prepare(_ input: BuildInput, in directory: URL) throws {
        let source = anchor == nil ? seed : cursor
        guard let data = input.source[file]
        else { throw TypesetError("Cannot create the temporary page copy.") }
        try Scratch.copy(source, directory)
        try data.write(to: directory.appendingPathComponent(file), options: .atomic)
    }

    /// Begin a separate run to the real end of the document. The control
    /// channel remains free to service visible pages between status polls.
    func beginWhole(_ input: BuildInput) throws {
        guard !runningWhole else { throw TypesetError("Another full pass is still active.") }
        try prepare(input, in: whole)
        guard try send(.max) == 5 else { throw TypesetError("Could not start the full pass.") }
        runningWhole = true
    }

    enum Completion { case running, failed, finished(Scratch) }

    func pollWhole() throws -> Completion {
        guard runningWhole else { throw TypesetError("No outstanding full pass.") }
        let state = try send(UInt32.max - 1)
        if state == 5 { return .running }
        runningWhole = false
        let copy = try Scratch(taking: whole, as: "whole", navigationRoots: [seed, cursor, run])
        guard state == 3 else { return .failed }
        // A successful job can outlive this checkpoint and become the
        // next preview seed. Give it its own lookup tree and format.
        for name in ["CosetLookups", "CosetPre.fmt"] {
            let link = copy.url.appendingPathComponent(name)
            let source = workspace.url.appendingPathComponent(name)
            guard unlink(link.path) == 0 else {
                throw TypesetError("Cannot detach the full preview.")
            }
            try Scratch.copy(source, link)
        }
        return .finished(copy)
    }

    /// An error in the user's unfinished TeX invalidates this run only.
    /// A timeout or broken control channel throws and retires the worker.
    func pass(
        _ input: BuildInput, pages: ClosedRange<Int>, continuing: () -> Bool
    ) throws -> PagePreview? {
        let timer = Stopwatch()
        guard readyPages.contains(pages.lowerBound), readyPages.contains(pages.upperBound),
            continuing()
        else { throw TypesetError("Cannot create the temporary page copy.") }
        try prepare(input, in: run)
        defer { try? FileManager.default.removeItem(at: run) }
        let status = try send(UInt32(pages.upperBound))
        guard status == 2 || status == 3 else { return nil }
        let url = run.appendingPathComponent(job + ".pdf")
        let bytes = try Data(contentsOf: url)
        guard bytes.starts(with: "%PDF-".utf8), bytes.suffix(6).elementsEqual("%%EOF\n".utf8),
            FastPreview.pageCount(bytes) == pages.upperBound
        else { return nil }
        return PagePreview(pdf: bytes, pages: pages, duration: timer.milliseconds, usedPreparedInput: true)
    }
}
#endif
