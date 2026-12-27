import Foundation

/// One session per open document. The preview, authoritative build, and
/// cache preparation have separate serial queues and private workspaces.
/// Submissions supersede older pending snapshots. UI callbacks default to the main queue.
public final class Typesetter {
    private struct Request {
        let id: Int
        let generation: Int
        let burst: Bool
        let input: BuildInput
        let completion: (TypesetResult) -> Void
    }

    private let preview = DispatchQueue(label: "studio.coset.preview", qos: .userInitiated)
    private let regular = DispatchQueue(label: "studio.coset.regular", qos: .userInitiated)
    private let warming = DispatchQueue(label: "studio.coset.warm", qos: .utility)
    private let intermediateMap = DispatchSemaphore(value: 1)
    private let compiler: Compiler
    private let delivery: DispatchQueue
    private let warmPreviews: Bool
    private let pages: LivePages?
    public var folder: URL { compiler.folder }

    private let lock = NSLock()
    private var wanted = 0
    private var prefetchedFor = -1
    private var lastSubmission = -Double.infinity
    private var generation = 0
    private var closed = false
    private var ready = false
    private var master = ""
    private var root: URL?
    // At most one waiting snapshot per queue. The queued closures themselves
    // don't retain stale source buffers, PDFs, or host callbacks.
    private var waiting: (Request, TypesetFocus?)?
    private var waitingRegular: Request?
    private var verification: (request: Request, pdf: Data, milliseconds: Int)?
    public var isReadyForPreview: Bool { lock.withLock { ready && !closed } }

    // Owned by the preview queue.
    private var cache: FastPreview? {
        didSet { lock.withLock { ready = cache != nil } }
    }
    private var rejected: Data?
    private var preparing: UUID?
    private var latest: BuildInput?
    private var activeGeneration = 0
    private var focus: TypesetFocus?
    private var pendingFocus: DispatchWorkItem?

    // Owned by the serial delivery queue (the main queue on macOS).
    private var lastPublished = -Double.infinity
    private var lastID = 0

    public init(pageEngine: URL? = nil, delivery: DispatchQueue = .main, warmPreviews: Bool = true,
                assetDigest: @escaping (Data) -> String = BuildInput.digest) {
        self.delivery = delivery
        self.warmPreviews = warmPreviews
        compiler = Compiler(digest: assetDigest)
        pages = LivePages(pageEngine)
    }

    /// Physical page numbers, starting at one. Only advertised after an
    /// unmodified preview matches the corresponding regular pages.
    public var preparedPages: ClosedRange<Int>? { pages?.available }
    public var hasPageCheckpoint: Bool { pages?.preparingOrReady == true }
    public var canResumeDocument: Bool { pages?.canFinishDocument == true && preparedPages != nil }

    /// Request a temporary rendering, independently of `submit`. Coalesces
    /// typing, so a superseded request need not call back. Always schedule
    /// an ordinary whole-document pass as the source of truth. A host that
    /// tracks committed edit versions can opt into intermediate frames to
    /// make progress when typing outpaces the renderer.
    @discardableResult
    public func previewPages(
        _ input: BuildInput, visible: ClosedRange<Int>, delivery: DispatchQueue = .main,
        progress: Bool = false, completion: @escaping (PagePreview?) -> Void
    ) -> Bool {
        guard visible.lowerBound > 0, let pages,
            pages.request(input, visible: visible, delivery: delivery, progress: progress, completion: completion)
        else { return false }
        // Use the time before the host submits its settled snapshot to
        // prepare the full, navigable PDF. Start only after a real edit.
        // A whole-document pass still checks all input bytes before reuse.
        if pages.available != nil && !pages.canFinishDocument && !Tool.savingPower {
            let ticket = lock.withLock { () -> Int? in
                guard !closed, prefetchedFor != wanted else { return nil }
                prefetchedFor = wanted
                return wanted
            }
            guard let id = ticket else { return true }
            preview.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self, self.lock.withLock({ !self.closed && self.wanted == id }),
                    self.pages?.available != nil, let cache = self.cache,
                    let focus = self.focus
                else { return }
                cache.prepare(input, focus: focus)
                self.expireReadAhead()
            }
        }
        return true
    }

    /// Synchronous canonical compilation for a command-line caller or a
    /// separate export session. Interactive clients should call submit.
    public func build(_ input: BuildInput) -> TypesetResult {
        regular.sync { compiler.build(input) }
    }

    public func submit(
        _ input: BuildInput, focus: TypesetFocus? = nil, completion: @escaping (TypesetResult) -> Void
    ) {
        let enqueue: Bool = lock.withLock {
            guard !closed else { return false }
            if input.full || master != input.master || root != input.root {
                pages?.reset()
                generation += 1
                master = input.master
                root = input.root
                ready = false
            }
            wanted += 1
            verification = nil
            let enqueue = waiting == nil
            let now = ProcessInfo.processInfo.systemUptime
            let burst = now - lastSubmission < 0.35
            lastSubmission = now
            waiting = (
                Request(id: wanted, generation: generation, burst: burst, input: input, completion: completion),
                focus
            )
            return enqueue
        }
        guard enqueue else { return }
        preview.async { [weak self] in
            guard let self else { return }
            let next = self.lock.withLock {
                defer { self.waiting = nil }
                return self.waiting
            }
            if let (request, hint) = next { self.start(request, focus: hint) }
        }
    }

    /// Prepare a likely edit location after cursor movement has settled.
    /// Passing nil releases the parked job, e.g. when live preview is off.
    public func anticipate(_ location: TypesetFocus?) {
        if location == nil { pages?.reset() }
        preview.async { [weak self] in
            guard let self else { return }
            if self.focus == location {
                // A click on the same line after a long pause can revive
                // an expired job. Keep existing timers and live jobs.
                guard location != nil, self.pendingFocus == nil, self.cache?.hasReadAhead == false,
                    self.pages?.preparingOrReady != true
                else { return }
            }
            self.focus = location
            self.scheduleReadAhead(delay: self.pages == nil ? 0.18 : 0.02)
        }
    }

    private func scheduleReadAhead(delay: TimeInterval) {
        pendingFocus?.cancel()
        pendingFocus = nil
        guard let focus else {
            cache?.cancelReadAhead()
            pages?.reset()
            return
        }
        guard cache != nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, let input = self.latest, self.focus == focus, self.isReadyForPreview else { return }
            self.pendingFocus = nil
            if let cache = self.cache, self.pages?.prepare(cache, input: input, focus: focus) == true {
                return
            }
            self.cache?.prepare(input, focus: focus)
            self.expireReadAhead()
        }
        pendingFocus = work
        preview.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func expireReadAhead() {
        // Stop retaining a pipe and private copy when the user has left
        // the editor idle. The process also has its own hard timeout.
        preview.asyncAfter(deadline: .now() + 8.1) { [weak self] in
            guard let cache = self?.cache, !cache.hasReadAhead else { return }
            cache.cancelReadAhead()
        }
    }

    private func current(_ request: Request) -> Bool {
        lock.withLock { !closed && wanted == request.id }
    }

    private func sameProject(_ request: Request) -> Bool {
        lock.withLock { !closed && generation == request.generation }
    }

    // Let an ordinary in-flight pass finish during continuous typing. A
    // superseded, stuck macro must yield once the writer pauses to see the
    // correction. Closing or switching projects always cancels immediately.
    private func canFinish(_ request: Request) -> Bool {
        lock.withLock {
            guard !closed, generation == request.generation else { return false }
            return wanted == request.id || ProcessInfo.processInfo.systemUptime - lastSubmission < 0.75
        }
    }

    private func deliver(_ result: TypesetResult, for request: Request, verified: Bool = false) {
        delivery.async { [weak self] in
            guard let self, self.sameProject(request), request.id >= self.lastID else { return }
            // Avoid starvation during continuous typing. Outdated diagnostics
            // and verification results must never replace a newer snapshot.
            let now = ProcessInfo.processInfo.systemUptime
            guard self.current(request) || (!verified && result.pdf != nil && now - self.lastPublished > 0.18)
            else { return }
            self.lastID = request.id
            self.lastPublished = now
            request.completion(result)
        }
    }

    private func start(_ request: Request, focus: TypesetFocus?) {
        guard current(request) else { return }
        let input = request.input
        pendingFocus?.cancel()
        pendingFocus = nil
        self.focus = focus
        latest = input
        if activeGeneration != request.generation {
            activeGeneration = request.generation
            cache = nil
            rejected = nil
            preparing = nil
        }
        if let cache, !cache.matches(input) {
            self.cache = nil
            pages?.reset()
        }
        let next = request.burst && !Tool.savingPower
            && pages?.preparingOrReady != true ? focus : nil
        var deferred: SyncTeXIndex.Snapshot?
        if let cache,
            let quick = try? cache.pass(
                input, anticipating: next, checkpoint: { self.pages?.finishDocument(input, cache: cache) },
                indexing: { snapshot in
                    if self.current(request) { return SyncTeXIndex(snapshot) }
                    deferred = snapshot
                    return nil
                }, continuing: { self.canFinish(request) }),
            let pdf = quick.pdf
        {
            if let snapshot = deferred {
                // A newer edit is already waiting. Let it compile while we
                // prepare at most one intermediate preview. The usual
                // generation and publication checks still apply on main.
                guard sameProject(request), intermediateMap.wait(timeout: .now()) == .success else { return }
                warming.async { [weak self, intermediateMap] in
                    defer { intermediateMap.signal() }
                    guard let self, self.sameProject(request) else { return }
                    var frame = quick
                    frame.navigation = SyncTeXIndex(snapshot)
                    self.deliver(frame, for: request)
                }
                return
            }
            deliver(quick, for: request)
            guard current(request) else { return }
            pages?.check(input, pdf: pdf, reran: quick.passes > 1)
            scheduleReadAhead(delay: 0.025)
            verify(request, pdf: pdf, milliseconds: quick.duration)
            return
        }
        // Keep an admitted cache through temporary syntax errors. A successful
        // normal run can refresh it with new dependencies or a new bibliography.
        ordinary(request)
    }

    private func ordinary(_ request: Request) {
        let enqueue = lock.withLock {
            guard !closed, wanted == request.id else { return false }
            let enqueue = waitingRegular == nil
            waitingRegular = request
            return enqueue
        }
        guard enqueue else { return }
        regular.async { [weak self] in
            guard let self else { return }
            let next = self.lock.withLock {
                defer { self.waitingRegular = nil }
                return self.waitingRegular
            }
            guard let request = next, self.current(request) else { return }
            let input = request.input
            let result = self.compiler.build(input) { self.canFinish(request) }
            self.deliver(result, for: request)
            guard self.warmPreviews, self.sameProject(request), let pdf = result.pdf,
                let warnings = FastPreview.allowedWarnings(result.problems),
                FastPreview.canAttempt(input)
            else { return }
            // Clone on the canonical queue so no subsequent build can change
            // the recorder or .aux halfway through making this snapshot.
            guard let seed = try? Scratch(copying: self.folder, as: "seed") else { return }
            self.preview.async { [weak self] in self?.admit(request, seed: seed, reference: pdf, warnings: warnings) }
        }
    }

    private func admit(_ request: Request, seed: Scratch, reference: Data, warnings: [String]) {
        guard sameProject(request), preparing == nil, rejected != FastPreview.key(request.input) else { return }
        let id = UUID()
        preparing = id
        warming.async { [weak self] in
            guard let self, self.sameProject(request) else { return }
            let candidate = self.preparePreview(request, seed: seed, reference: reference, warnings: warnings)
            self.preview.async { [weak self] in
                guard let self, self.preparing == id else { return }
                self.preparing = nil
                guard self.sameProject(request), let latest = self.latest else { return }
                guard let candidate else {
                    if warnings.isEmpty { self.rejected = FastPreview.key(request.input) }
                    return
                }
                guard candidate.matches(latest) else { return }
                self.pages?.reset()
                self.cache = candidate
                self.scheduleReadAhead(delay: 0)
            }
        }
    }

    private func preparePreview(
        _ request: Request, seed: Scratch, reference: Data, warnings: [String]
    ) -> FastPreview? {
        // Preambles can dump successfully yet change the output, for example
        // with packages that inspect the job name. Try the original format
        // in a fresh copy if the precompiled one fails its comparison.
        if FastPreview.preamble(request.input) != nil,
            let candidate = try? FastPreview(
                input: request.input, seed: Scratch(copying: seed.url, as: "format-seed"),
                reference: reference, warnings: warnings, continuing: { self.sameProject(request) })
        {
            return candidate
        }
        guard sameProject(request) else { return nil }
        return try? FastPreview(
            input: request.input, seed: seed, reference: reference,
            warnings: warnings, dumpPreamble: false, continuing: { self.sameProject(request) })
    }

    private func verify(_ request: Request, pdf: Data, milliseconds: Int) {
        let id = request.id
        lock.withLock {
            if !closed, wanted == id { verification = (request, pdf, milliseconds) }
        }
        regular.asyncAfter(deadline: .now() + 0.75) { [weak self] in
            guard let self else { return }
            let pending = self.lock.withLock { () -> (Request, Data, Int)? in
                guard self.verification?.request.id == id else { return nil }
                defer { self.verification = nil }
                return self.verification
            }
            guard let (request, pdf, milliseconds) = pending, self.current(request) else { return }
            var result = self.compiler.build(request.input) { self.canFinish(request) }
            guard self.current(request) else { return }
            let matched =
                result.pdf.map { normal in
                    FastPreview.equivalent(normal, pdf, continuing: { self.current(request) })
                } ?? false
            guard self.current(request) else { return }
            if matched {
                result.previewDuration = milliseconds
                result.log =
                    "Preview in \(milliseconds) ms. Matched the regular build in \(result.duration) ms.\n"
                    + result.log
            } else {
                result.log = "Fast preview disabled for this preamble.\n" + result.log
            }
            let verified = result
            self.preview.async { [weak self] in
                guard let self, self.current(request) else { return }
                if !matched {
                    self.pages?.reset()
                    self.rejected = FastPreview.key(request.input)
                    self.cache = nil
                    self.preparing = nil
                }
                self.deliver(verified, for: request, verified: true)
            }
        }
    }

    public func synctex(_ args: [String], in directory: URL, completion: @escaping ([String: String]) -> Void) {
        preview.async { [weak self] in
            guard let self else { return }
            if let cache = self.cache, directory.path == cache.folder.path {
                self.lookup(args, in: directory, completion: completion)
            } else {
                self.regular.async { [weak self] in
                    guard let self else { return }
                    self.lookup(args, in: self.folder, completion: completion)
                }
            }
        }
    }

    private func lookup(_ args: [String], in directory: URL, completion: @escaping ([String: String]) -> Void) {
        let log =
            (try? Tool.run("synctex", args, folder: directory, timeout: 5) { self.lock.withLock { !self.closed } }.1)
            ?? ""
        var info = [String: String]()
        for line in log.components(separatedBy: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = String(line[..<colon])
            if info[name] == nil { info[name] = String(line[line.index(after: colon)...]) }
        }
        let result = info
        delivery.async { completion(result) }
    }

    public func close(_ completion: @escaping () -> Void = {}) {
        pages?.reset(closing: true)
        lock.withLock {
            closed = true
            waiting = nil
            waitingRegular = nil
            verification = nil
            wanted += 1
            generation += 1
        }
        // Drain in dependency order, including callbacks posted by the
        // workers. TeX jobs and their folders are gone before completion.
        preview.async {
            self.pendingFocus?.cancel()
            self.cache = nil
            self.latest = nil
            self.regular.async {
                try? FileManager.default.removeItem(at: self.folder)
                self.warming.async {
                    self.preview.async {
                        let done = { self.delivery.async { completion() } }
                        if let pages = self.pages { pages.drain(done) } else { done() }
                    }
                }
            }
        }
    }
}
