#if os(Windows)
import Foundation

/// A one-shot alternative to a forked pdfTeX checkpoint. In a disposable
/// copy only, read through the last complete line before the likely edit,
/// wait for a newline, then read the updated suffix from the reserved file.
/// Never use the modified source as the final PDF, navigation or export.
private final class ParkedPage {
    private let work: Scratch
    private let child: WindowsTeXRun
    private let padding: Data
    private let boundary: ReadAhead.Boundary
    private let target: URL

    init?(_ input: BuildInput, at boundary: ReadAhead.Boundary, from seed: Scratch) throws {
        guard var master = input.source[input.master], let header = FastPreview.preamble(input),
            let start = FastPreview.bodyStart(in: master, after: header),
            let file = input.source[boundary.path], boundary.count < file.count,
            boundary.count == 0 || file[boundary.count - 1] == 10,
            boundary.path != input.master || boundary.count > start
        else { return nil }

        let work = try Scratch(copying: seed.url, as: "page")
        self.work = work
        self.boundary = boundary
        target = work.url.appendingPathComponent(input.job + ".pdf")
        let prefix = file.prefix(boundary.count)
        // Comment-only lines leave TeX's line number unchanged even when
        // the cursor is in a paragraph. Never expand the user's suffix.
        padding = Data(String(repeating: "%\n", count: prefix.count { $0 == 10 }).utf8)
        let pause = #"\begingroup\scrollmode\readline-1 to\CosetPageGate\nonstopmode\endgroup"#
            + #"\csname @@input\endcsname ./CosetPageTail.tex\relax%"#
        let staged = prefix + Data(pause.utf8)
        if boundary.path == input.master {
            master = staged
        } else {
            try staged.write(to: work.url.appendingPathComponent(boundary.path), options: .atomic)
        }
        let hook = #"\gdef\CosetPageLimit{0}"# + PageWorker.hook(limit: #"\CosetPageLimit"#)
        master.insert(contentsOf: hook.utf8, at: start)
        try master.write(to: work.url.appendingPathComponent(input.master), options: .atomic)
        try FileManager.default.removeItem(at: target)
        child = try WindowsTeXRun(
            "pdflatex", PageWorker.arguments(input), folder: work.url, timeout: 8,
            environment: PreviewFiles.environment, parkPage: true)
    }

    deinit { child.cancel() } // Reap the job before releasing the scratch folder.

    func finish(_ input: BuildInput, limit: Int, continuing: () -> Bool) throws -> Data? {
        guard continuing(), child.isRunning, let file = input.source[boundary.path],
              file.count >= boundary.count else { return nil }
        var body = Data(#"\gdef\CosetPageLimit{\#(limit)}"#.utf8)
        body.append(padding)
        body.append(file.dropFirst(boundary.count))
        guard child.finishPage(body) else { return nil }
        let (status, log) = try child.result(continuing: continuing)
        guard status == 0, continuing(), log.contains("CosetPageTail.tex") else { return nil }
        return try Data(contentsOf: target)
    }
}

/// Launch at most one replacement while the preceding page is finishing.
/// Only the page queue takes the result, after scheduling delivery. Waiting
/// for delivery before starting the next prefix adds the previous edit's
/// render time to every subsequent edit near the end of a long document.
private final class PendingPage {
    private let started = DispatchGroup()
    private var page: ParkedPage?

    init(_ input: BuildInput, at boundary: ReadAhead.Boundary, from seed: Scratch) {
        DispatchQueue.global(qos: .utility).async(group: started) {
            self.page = try? ParkedPage(input, at: boundary, from: seed)
        }
    }

    func take() -> ParkedPage? {
        started.wait()
        defer { page = nil }
        return page
    }
}

/// Windows TeX Live cannot fork. Reuse an admitted private format and
/// stop at the last requested shipout. If splitting an input changes its
/// output, keep the ordinary page path without the speculative prefix.
final class PageWorker {
    private var seed: Scratch
    private var standby: Scratch?
    private var parked: ParkedPage?
    private var pending: PendingPage?
    private var canPark = false
    private let snapshot: BuildInput
    private var boundary: ReadAhead.Boundary
    private let cache: UUID?
    private(set) var readyPages: ClosedRange<Int> = 1...1

    init(
        engine: URL, copy: Scratch, input: BuildInput, boundary: ReadAhead.Boundary,
        anchor: (UUID, ReadAhead.Boundary)? = nil, continuing: () -> Bool
    ) throws {
        guard engine == Typesetter.installedPageEngine else { throw TypesetError("Unknown page engine.") }
        seed = copy
        snapshot = input
        self.boundary = boundary
        cache = anchor?.0
        let pdf = try reference()
        guard let count = FastPreview.pageCount(pdf), count > 0 else { throw TypesetError("No pages to verify.") }
        readyPages = 1...count
        guard let first = try pass(input, pages: 1...1, continuing: continuing),
            continuing(), first.matches(pdf)
        else { throw TypesetError("The page preview differs from the complete document.") }
        prepare(at: pdf, continuing: continuing)
    }

    deinit { _ = pending?.take() }

    private func reference() throws -> Data {
        try Data(contentsOf: seed.url.appendingPathComponent(snapshot.job + ".pdf"))
    }

    func canMove(_ input: BuildInput, cache: UUID) -> Bool {
        self.cache == cache && snapshot.root == input.root && input.master == snapshot.master
            && snapshot.source == input.source && snapshot.assets == input.assets
    }

    func move(_ input: BuildInput, at boundary: ReadAhead.Boundary, cache: UUID, copy: Scratch,
              continuing: () -> Bool) throws {
        guard canMove(input, cache: cache), continuing() else { throw TypesetError("Source changed.") }
        self.boundary = boundary
        _ = pending?.take()
        pending = nil
        parked = nil
        standby = nil
        seed = copy
        prepare(at: try reference(), continuing: continuing)
    }

    private func prepare(at reference: Data, continuing: () -> Bool) {
        // A TeX input can be read multiple times, in verbatim mode, or
        // with unusual category codes. Qualify this exact split by checking
        // all pages with the original suffix and no early stop.
        canPark = false
        if continuing(), !Tool.savingPower,
            let candidate = try? ParkedPage(snapshot, at: boundary, from: seed)
        {
            // Read the prefix while a separate copy verifies the split.
            // Starting this job only after validation forces the first edit
            // in a new chapter to redraw every earlier illustration.
            if continuing(), let probe = try? ParkedPage(snapshot, at: boundary, from: seed),
                let bytes = try? probe.finish(snapshot, limit: 0, continuing: continuing),
                FastPreview.equivalent(reference, bytes, continuing: continuing), continuing()
            {
                canPark = true
                parked = candidate
            }
        }
        if continuing() { prepareNextPage() }
    }

    // This runs after delivery, off the edit's critical path. Never
    // recycle writable render files or the previous process.
    func prepareNextPage() {
        if let pending {
            parked = pending.take()
            self.pending = nil
        }
        guard parked == nil, standby == nil else { return }
        if canPark, !Tool.savingPower, let next = try? ParkedPage(snapshot, at: boundary, from: seed) {
            parked = next
        } else {
            standby = try? Scratch(copying: seed.url, as: "page")
        }
    }

    fileprivate static func arguments(_ input: BuildInput) -> [String] {
        Tool.flags + ["-fmt=./CosetPre", "./" + input.master]
    }

    // End only after the output routine has left internal vertical mode.
    fileprivate static func hook(limit: String) -> String {
        #"\expandafter\let\expandafter\CosetPageEnd\csname @@end\endcsname"#
            + #"\gdef\CosetPageFinish{\ifinner\aftergroup\CosetPageFinish\else\expandafter\CosetPageEnd\fi}"#
            + #"\AddToHook{shipout/after}{\ifnum\ReadonlyShipoutCounter=\#(limit)\relax\CosetPageFinish\fi}"#
    }

    func pass(_ input: BuildInput, pages: ClosedRange<Int>, continuing: () -> Bool) throws -> PagePreview? {
        let timer = Stopwatch()
        guard continuing(), ReadAhead.canResume(snapshot, input, at: boundary),
            readyPages.contains(pages.upperBound), let header = FastPreview.preamble(input),
            var master = input.source[input.master], let start = FastPreview.bodyStart(in: master, after: header)
        else { return nil }

        if let next = parked {
            parked = nil
            if canPark, !Tool.savingPower {
                pending = PendingPage(snapshot, at: boundary, from: seed)
            }
            if let bytes = try? next.finish(input, limit: pages.upperBound, continuing: continuing),
                FastPreview.pageCount(bytes) == pages.upperBound
            {
                return PagePreview(pdf: bytes, pages: pages, duration: timer.milliseconds, usedPreparedInput: true)
            }
        }
        guard continuing() else { return nil }
        master.insert(contentsOf: Self.hook(limit: String(pages.upperBound)).utf8, at: start)
        let work = try standby ?? Scratch(copying: seed.url, as: "page")
        standby = nil
        if boundary.path != input.master, let data = input.source[boundary.path] {
            try data.write(to: work.url.appendingPathComponent(boundary.path), options: .atomic)
        }
        try master.write(to: work.url.appendingPathComponent(input.master), options: .atomic)
        let target = work.url.appendingPathComponent(input.job + ".pdf")
        try FileManager.default.removeItem(at: target)
        let (status, _) = try Tool.run(
            "pdflatex", Self.arguments(input), folder: work.url, timeout: 8,
            environment: PreviewFiles.environment, continuing: continuing)
        guard status == 0, continuing(), let bytes = try? Data(contentsOf: target),
              bytes.starts(with: "%PDF-".utf8), FastPreview.pageCount(bytes) == pages.upperBound
        else { return nil }
        return PagePreview(pdf: bytes, pages: pages, duration: timer.milliseconds, usedPreparedInput: false)
    }
}
#endif
