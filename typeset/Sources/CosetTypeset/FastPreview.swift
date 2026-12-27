#if os(Linux) || os(Windows)
import Crypto
#else
import CryptoKit
#endif
import Foundation

/// A speculative compiler. Its first run must agree with the canonical PDF
/// on every page before anything is shown. Both the directory and all the
/// compiler state are separate from regular builds, SyncTeX and export.
final class FastPreview {
    let id = UUID()
    private let baseline: BuildInput
    private let header: Data?
    private let dependencies: Set<String>
    private let loaded: Set<String>
    private let bibliography: Data?
    private let referenceWarnings: [String]
    private let arguments: [String]
    private let recorderName: String?
    private var last: Scratch
    private var previous: BuildInput
    private var spare: (job: Scratch, snapshot: BuildInput)?
    private var prepared: ReadAhead?
    var folder: URL { last.url }
    var hasReadAhead: Bool { prepared?.live == true }

    private static let begin = try! NSRegularExpression(
        pattern: #"(?m)^[ \t]*\\begin\{document\}[ \t]*(?:%[^\r\n]*)?\r?$"#)

    static func preamble(_ input: BuildInput) -> Data? {
        guard let data = input.source[input.master], let text = String(data: data, encoding: .utf8),
            let match = begin.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
            let line = Range(match.range, in: text)
        else { return nil }
        return Data(text[..<line.upperBound].utf8)
    }

    /// ICU stops its multiline match before a CRLF pair. Keep the original
    /// source bytes intact when positioning a page checkpoint or preview hook.
    static func bodyStart(in source: Data, after header: Data) -> Int? {
        guard source.count > header.count, source.starts(with: header) else { return nil }
        var end = header.count
        if source[end] == 13 { end += 1 }
        guard source.count > end, source[end] == 10 else { return nil }
        return end + 1
    }

    static func key(_ input: BuildInput) -> Data {
        var hash = SHA256()
        hash.update(data: Data(input.master.utf8))
        hash.update(data: Data([input.automaticBibTeX ? 1 : 0]))
        hash.update(data: preamble(input) ?? Data())
        for path in input.source.keys.sorted() where path != input.master {
            hash.update(data: Data(path.utf8))
            if !path.hasSuffix(".tex") || path.lowercased().contains("preamble") {
                hash.update(data: input.source[path]!)
            }
        }
        for path in input.assets.keys.sorted() { hash.update(data: Data((path + "=" + input.assets[path]!).utf8)) }
        return Data(hash.finalize())
    }

    static func canAttempt(_ input: BuildInput) -> Bool {
        guard BuildInput.validPath(input.master), input.source[input.master] != nil,
            input.master.lowercased().hasSuffix(".tex")
        else { return false }
        let paths = input.source.keys + Array(input.assets.keys)
        return paths.allSatisfy {
            let path = $0.lowercased()
            return !path.hasPrefix("cosetlookups/") && !path.hasPrefix("cosetpre.") && BuildInput.validPath($0)
        }
    }

    /// A draft can have an incomplete bibliography for weeks. Admit a
    /// stable set of unresolved references only if the ordinary build and
    /// the cache agree on the warnings as well as the visible pages.
    static func allowedWarnings(_ issues: [Diagnostic]) -> [String]? {
        guard issues.allSatisfy({
            $0.line == 1 && ($0.message.contains("undefined") || $0.message.contains("multiply defined"))
        }) else { return nil }
        return issues.map(\.message).sorted()
    }

    /// Normalize TeX's ./path, repeated slashes, and case aliases before
    /// consulting the dependency list on case-insensitive volumes.
    private static func localFiles(_ paths: [String], in folder: URL) -> Set<String> {
        let root = folder.standardizedFileURL.path + "/"
        return Set(
            paths.compactMap { path -> String? in
                let absolute = URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL.path
                guard absolute.hasPrefix(root) else { return nil }
                return String(absolute.dropFirst(root.count)).lowercased()
            })
    }

    /// Build a project-specific format outside the seed. A failed format
    /// dump cannot leave partial auxiliary files in the next preview.
    private static func dump(_ input: BuildInput, in seed: Scratch, continuing: () -> Bool) throws -> Set<String> {
        let scratch = try Scratch(copying: seed.url, as: "format")
        let folder = scratch.url
        let (status, _) = try Tool.run(
            "pdflatex",
            Tool.flags + [
                "-ini", "-recorder", "-jobname=CosetPre", "&pdflatex", "mylatexformat.ltx",
                "./" + input.master,
            ],
            folder: folder, continuing: continuing)
        guard status == 0 else { throw TypesetError("No compatible preamble format.") }
        let paths = try PreviewFiles.recorder(folder.appendingPathComponent("CosetPre.fls"))
        try FileManager.default.moveItem(
            at: folder.appendingPathComponent("CosetPre.fmt"),
            to: seed.url.appendingPathComponent("CosetPre.fmt"))
        return localFiles(paths, in: folder)
    }

    convenience init(input: BuildInput, from normal: URL, reference: Data) throws {
        try self.init(input: input, seed: Scratch(copying: normal, as: "seed"), reference: reference)
    }

    init(
        input: BuildInput, seed: Scratch, reference: Data, warnings: [String] = [], dumpPreamble: Bool = true,
        continuing: () -> Bool = { true }
    ) throws {
        guard Self.canAttempt(input) else { throw TypesetError("Cannot cache this project.") }
        let folder = seed.url
        let files = try PreviewFiles.recorder(folder.appendingPathComponent(input.job + ".fls"))
        baseline = input
        previous = input
        last = seed
        loaded = Self.localFiles(files, in: folder)
        bibliography = Bibliography.signature(input, in: folder)
        referenceWarnings = warnings
        header = Self.preamble(input)
        let fonts = try? FontSample(input, header: header, seed: seed)
        let format = folder.appendingPathComponent("CosetPre.fmt")
        if dumpPreamble, header != nil,
            input.master.range(of: #"^[A-Za-z0-9_][A-Za-z0-9_-]*\.tex$"#, options: .regularExpression) != nil,
            let inputs = try? Self.dump(input, in: seed, continuing: continuing)
        {
            dependencies = inputs
        } else {
            // Some document classes cannot be dumped. Still use the indexed
            // dependencies and read-ahead with the system format.
            guard
                let path = files.first(where: {
                    $0.hasSuffix("/pdflatex.fmt") && Tool.installed($0)
                })
            else { throw TypesetError("Missing TeX installation format.") }
            let original = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            guard Tool.installed(original.path) else { throw TypesetError("Unknown format.") }
            try FileManager.default.copyItem(at: original, to: format)
            dependencies = []
        }
        guard continuing() else { throw TypesetError("Preview canceled.") }
        try PreviewFiles.unpack(format)
        let extra = fonts?.files(continuing: continuing) ?? []
        guard continuing() else { throw TypesetError("Preview canceled.") }
        try PreviewFiles.index(files, fonts: extra, in: folder)
        // Two different Windows paths can have the same legacy SyncTeX
        // spelling. Only those projects need a fresh input trace on every
        // preview. matches(_:) guarantees the set of paths stays the same.
        #if os(Windows)
        let names = SyncTeXIndex.RecordedNames(roots: [], source: input.source, spelling: WindowsTeX.spelling)
        recorderName = names.hasAmbiguousNames ? input.job + ".fls" : nil
        #else
        recorderName = nil
        #endif
        let options = recorderName == nil ? ["-synctex=-1"] : ["-synctex=-1", "-recorder"]
        arguments = Tool.flags + options + ["-fmt=./CosetPre", "./" + input.master]
        let result = try pass(input, continuing: continuing)
        guard let pdf = result.pdf, Self.equivalent(reference, pdf, continuing: continuing) else {
            throw TypesetError("Preview differs from the regular build.")
        }
    }

    func matches(_ next: BuildInput) -> Bool {
        guard baseline.root == next.root, baseline.master == next.master, next.assets == baseline.assets,
            baseline.automaticBibTeX == next.automaticBibTeX,
            next.source.count == baseline.source.count, Self.preamble(next) == header
        else { return false }
        for (path, data) in next.source {
            guard let old = baseline.source[path] else { return false }
            if path != next.master, data != old,
                dependencies.contains(path.lowercased()) || !path.lowercased().hasSuffix(".tex")
            {
                return false
            }
        }
        return true
    }

    private func workspace(for input: BuildInput, streaming: String? = nil) throws -> Scratch {
        // Rewriting only changed sources avoids cloning and deleting every
        // package, font and figure on the critical path. A failed or
        // interrupted job never returns to the pool.
        let prior = spare
        spare = nil
        let copy = try prior?.job ?? Scratch(copying: folder, as: "preview")
        let base = prior?.snapshot ?? previous
        for (path, data) in input.source where path != streaming && data != base.source[path] {
            try data.write(to: copy.url.appendingPathComponent(path), options: .atomic)
        }
        if let recorderName {
            // A recycled directory can contain a trace from a different edit.
            let trace = copy.url.appendingPathComponent(recorderName)
            if FileManager.default.fileExists(atPath: trace.path) { try FileManager.default.removeItem(at: trace) }
        }
        for ext in ["pdf", "synctex", "synctex.gz"] {
            try? FileManager.default.removeItem(at: copy.url.appendingPathComponent(input.job + "." + ext))
        }
        return copy
    }

    func cancelReadAhead() { prepared = nil }

    /// Once the real master reaches the first line of the document body,
    /// the package loader and TeX's file index need not run again on every
    /// cursor movement. Require a standalone begin line and an exact seed.
    func pageAnchor(_ input: BuildInput) -> ReadAhead.Boundary? {
        guard let header, let bytes = input.source[input.master],
            let start = Self.bodyStart(in: bytes, after: header), start < bytes.count,
            loaded.contains(input.master.lowercased()), previous.root == input.root,
            previous.master == input.master, previous.automaticBibTeX == input.automaticBibTeX, previous.source == input.source, previous.assets == input.assets
        else { return nil }
        return ReadAhead.Boundary(path: input.master, count: start)
    }

    /// Only checkpoint a file opened in the verified document. Never
    /// resume a dumped preamble across an edit inside that preamble.
    func pageBoundary(_ input: BuildInput, focus: TypesetFocus) -> ReadAhead.Boundary? {
        guard loaded.contains(focus.path.lowercased()),
            focus.path == input.master || !dependencies.contains(focus.path.lowercased()),
            previous.root == input.root, previous.master == input.master, previous.automaticBibTeX == input.automaticBibTeX,
            previous.source == input.source, previous.assets == input.assets,
            let here = ReadAhead.Boundary(focus, in: input)
        else { return nil }
        let minimum = focus.path == input.master ? header?.count ?? 0 : 0
        guard here.count >= minimum else { return nil }
        // A little room for backspacing across a newline and editing the
        // previous sentence. Bound the extra work on long TeX source lines.
        let earlier = TypesetFocus(path: focus.path, line: max(1, focus.line - 3))
        if let prior = ReadAhead.Boundary(earlier, in: input),
            prior.count >= minimum, here.count - prior.count <= 1024
        {
            return prior.advanced(toward: here, in: input)
        }
        return here
    }

    func prepare(_ input: BuildInput, focus: TypesetFocus) {
        guard matches(input), loaded.contains(focus.path.lowercased()),
            let boundary = ReadAhead.Boundary(focus, in: input)
        else {
            cancelReadAhead()
            return
        }
        if let old = prepared, old.live, old.boundary.path == boundary.path,
            old.boundary.count <= boundary.count, boundary.count - old.boundary.count < 4096,
            ReadAhead.canResume(old.snapshot, input, at: old.boundary)
        {
            return
        }
        cancelReadAhead()
        prepared = try? ReadAhead(
            input, at: boundary, workspace: workspace(for: input, streaming: boundary.path),
            arguments: arguments)
    }

    func pass(
        _ input: BuildInput, anticipating focus: TypesetFocus? = nil, checkpoint: (() -> Scratch?)? = nil,
        indexing: (SyncTeXIndex.Snapshot) -> SyncTeXIndex? = { SyncTeXIndex($0) },
        continuing: () -> Bool = { true }
    ) throws -> TypesetResult {
        let timer = Stopwatch()
        guard matches(input) else { throw TypesetError("Source dependencies have changed.") }
        let job: Scratch
        let resumed: Bool
        var output: (Int32, String)
        func launch(in work: Scratch) throws -> Tool.Running {
            guard continuing() else { throw TypesetError("Preview canceled.") }
            return try Tool.start(
                "pdflatex", arguments, folder: work.url, timeout: 10, environment: PreviewFiles.environment)
        }
        // During continuous typing the next job can read the prefix while
        // this job renders the suffix. One extra private copy is sufficient.
        // Both workers read snapshots. Neither writes the other's aux files.
        var settled = false
        defer { if !settled { cancelReadAhead() } }
        func resume() -> (Scratch, Int32, String)? {
            let active = prepared
            prepared = nil
            guard let active, active.live,
                ReadAhead.canResume(active.snapshot, input, at: active.boundary)
            else { return nil }
            if let focus { prepare(input, focus: focus) }
            guard let output = try? active.finish(input, continuing: continuing) else { return nil }
            return (active.workspace, output.0, output.1)
        }
        var native = false
        if let complete = checkpoint?() {
            cancelReadAhead()
            job = complete
            resumed = true
            native = true
            let log = job.url.appendingPathComponent(input.job + ".log")
            let info = try log.resourceValues(forKeys: [.fileSizeKey])
            guard let size = info.fileSize, size <= 2_000_000, Self.hasNavigation(in: job, job: input.job) else {
                throw TypesetError("No complete navigation data.")
            }
            output = (0, String(decoding: try Data(contentsOf: log), as: UTF8.self))
        } else if let result = resume() {
            job = result.0
            #if os(Windows)
            resumed = false
            #else
            resumed = true
            #endif
            output = (result.1, result.2)
        } else {
            job = try workspace(for: input)
            resumed = false
            let task = try launch(in: job)
            if let focus, prepared == nil { prepare(input, focus: focus) }
            output = try task.result(continuing: continuing)
        }
        var passes = 1
        if output.0 == 0 && Compiler.needsRerun(output.1)
            && bibliography == Bibliography.signature(input, in: job.url)
        {
            cancelReadAhead()
            output = try launch(in: job).result(continuing: continuing)
            passes += 1
        }
        let log = output.1
        let issues = referenceWarnings.isEmpty && !log.contains("undefined") && !log.contains("multiply defined")
            ? [] : Compiler.parse(log, file: input.master, success: true)
        let aux = Bibliography.auxiliary(input, in: job.url)
        guard output.0 == 0, log.contains("Output written on"), !Compiler.needsRerun(log),
            Self.allowedWarnings(issues) == referenceWarnings,
            !referenceWarnings.isEmpty || (!log.contains("undefined references") && !log.contains("undefined citations")),
            !log.contains("Missing character:"), !log.contains("not loadable"),
            bibliography == aux.signature
        else { throw TypesetError("Normal typeset required.") }
        let url = job.url.appendingPathComponent(input.job + ".pdf")
        let bytes = try Data(contentsOf: url)
        guard bytes.starts(with: [37, 80, 68, 70]) else { throw TypesetError("Invalid preview.") }
        // If counters or references moved, seed the next job with that
        // settled state. Never reuse the previous, stale auxiliary files.
        spare = passes == 1 ? (last, previous) : nil
        last = job
        previous = input
        settled = true
        let label = native ? "Fast preview · complete from saved TeX state"
            : resumed ? "Fast preview · resumed at the edit" : "Fast preview"
        let recorder = recorderName.map { job.url.appendingPathComponent($0) }
        let navigation = SyncTeXIndex.Snapshot(
            pdf: url, input: input, previousRoots: job.navigationRoots, recorder: recorder
        ).flatMap(indexing)
        return TypesetResult(
            pdf: bytes, log: label + "\n" + log, problems: issues, duration: timer.milliseconds, passes: passes,
            bibliography: false,
            pdfFile: url, navigation: navigation, labelNumbers: aux.numbers,
            accelerated: true, resumed: resumed, fromCheckpoint: native)
    }

    static func hasNavigation(in folder: Scratch, job: String) -> Bool {
        let sidecar = folder.url.appendingPathComponent(job + ".synctex")
        guard let file = try? FileHandle(forReadingFrom: sidecar) else { return false }
        defer { try? file.close() }
        guard let start = try? file.read(upToCount: 64), start.starts(with: "SyncTeX Version:".utf8),
            let end = try? file.seekToEnd(), end > 128, (try? file.seek(toOffset: end - 128)) != nil,
            let tail = try? file.readToEnd()
        else { return false }
        return tail.range(of: Data("Postamble:".utf8)) != nil
    }
}
