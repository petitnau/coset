import Foundation

/// A single reusable checkpoint and one latest-only request. No UI thread
/// waits for a typesetter, file copy, process exit or comparison. Closing or
/// changing the project invalidates replies before dismantling the process.
final class LivePages {
    private struct Checkpoint {
        let id = UUID()
        let prepared = DispatchGroup()
        let cache: UUID
        let input: BuildInput
        let boundary: ReadAhead.Boundary
        var pages: ClosedRange<Int>?
        var used = ProcessInfo.processInfo.systemUptime
    }
    private struct Request {
        let id: UUID
        let sequence: Int
        let input: BuildInput
        let pages: ClosedRange<Int>
        let delivery: DispatchQueue
        let progress: Bool
        let completion: (PagePreview?) -> Void
    }

    private let engine: URL
    private let queue = DispatchQueue(label: "studio.coset.pages", qos: .userInitiated)
    private let validation = DispatchQueue(label: "studio.coset.page-validation", qos: .utility)
    private let lock = NSLock()
    private var checkpoint: Checkpoint?
    private var failed: ReadAhead.Boundary?
    private var verified: UUID?
    private var incompatible: UUID?
    private var pending: Request?
    private var sequence = 0
    private var last: (input: BuildInput, frame: PagePreview)?
    private var closed = false
    private var worker: PageWorker?  // page queue only

    init?(_ engine: URL?) {
        guard let engine, FileManager.default.isExecutableFile(atPath: engine.path) else { return nil }
        self.engine = engine
        #if os(Linux)
        // Overlap the once-per-process format build with the first regular
        // typeset. Only page requests wait for it, never the first PDF.
        queue.async(qos: .utility) { _ = Tool.linuxPageFormat }
        #endif
    }

    var available: ClosedRange<Int>? { lock.withLock { checkpoint?.pages } }
    var preparingOrReady: Bool { lock.withLock { checkpoint != nil } }
    var canFinishDocument: Bool { lock.withLock { verified != nil && checkpoint?.cache == verified } }

    private func current(_ id: UUID) -> Bool { lock.withLock { checkpoint?.id == id && !closed } }

    private func expire(_ id: UUID, after delay: Double = 60) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let remaining: Double? = self.lock.withLock {
                guard let entry = self.checkpoint, entry.id == id else { return nil }
                let seconds = 60 - (ProcessInfo.processInfo.systemUptime - entry.used)
                if seconds <= 0 { self.forget() }
                return seconds
            }
            guard let remaining else { return }
            if remaining > 0 { self.expire(id, after: remaining) } else { self.worker = nil }
        }
    }

    // Called with lock held. Never release a worker on the main thread.
    private func forget() {
        checkpoint = nil
        pending = nil
        last = nil
        sequence += 1
    }

    func reset(closing: Bool = false) {
        lock.withLock {
            if closing { closed = true }
            failed = nil
            forget()
            queue.async { [weak self] in self?.worker = nil }
        }
    }

    func drain(_ completion: @escaping () -> Void) {
        validation.async { self.queue.async { self.worker = nil; completion() } }
    }

    /// The caller is the owner of the last successful full preview folder.
    /// Copy it before releasing that queue. All TeX work happens elsewhere.
    @discardableResult
    func prepare(_ cache: FastPreview, input: BuildInput, focus: TypesetFocus) -> Bool {
        let anchor = cache.pageAnchor(input)
        // The default caret on a freshly opened master is usually in its
        // preamble. Use that time to verify a checkpoint at the first
        // body line. Editing anything before it still invalidates it.
        let first = focus.path == input.master ? anchor : nil
        guard let boundary = cache.pageBoundary(input, focus: focus) ?? first else {
            reset()
            return false
        }
        let entry = Checkpoint(cache: cache.id, input: input, boundary: boundary)
        let reused = lock.withLock { () -> Bool? in
            guard !closed, failed != boundary else { return false }
            if let old = checkpoint, old.cache == cache.id, old.boundary.path == boundary.path,
                old.boundary.count <= boundary.count, boundary.count - old.boundary.count < 4096,
                old.boundary.advanced(toward: boundary, in: input) == old.boundary,
                ReadAhead.canResume(old.input, input, at: old.boundary)
            {
                return true
            }
            forget()
            entry.prepared.enter()
            checkpoint = entry
            failed = nil
            return nil
        }
        if let reused { return reused }
        guard let copy = try? Scratch(copying: cache.folder, as: "checkpoint") else {
            reset()
            entry.prepared.leave()
            return false
        }
        let id = entry.id
        queue.async { [weak self] in
            defer { entry.prepared.leave() }
            guard let self, self.current(id) else { return }
            do {
                let worker: PageWorker
                if let existing = self.worker, existing.canMove(input, cache: entry.cache) {
                    try existing.move(input, at: boundary, cache: entry.cache, copy: copy,
                                      continuing: { self.current(id) })
                    worker = existing
                } else {
                    self.worker = nil
                    worker = try PageWorker(
                        engine: self.engine, copy: copy, input: input, boundary: boundary,
                        anchor: anchor.map { (entry.cache, $0) }, continuing: { self.current(id) })
                }
                self.lock.withLock {
                    guard self.checkpoint?.id == id else { return }
                    self.worker = worker
                    self.checkpoint?.pages = worker.readyPages
                    if self.pending?.id == id {
                        self.queue.async { [weak self] in self?.render(id) }
                    }
                }
                self.expire(id)
                #if !os(Windows)
                self.qualify(entry, reference: worker.reference)
                #endif
            } catch {
                self.worker = nil
                self.reject(id)
            }
        }
        return true
    }

    #if os(Windows)
    // The Windows page process can terminate at shipout. Only the normal
    // complete pass is eligible to update navigation or become the document.
    func finishDocument(_ input: BuildInput, cache: FastPreview) -> Scratch? { nil }
    #else
    /// Validate the complete output once per admitted format, in addition
    /// to the visible-page check at each new location. A failed full pass
    /// leaves an independent, verified page checkpoint available.
    private func qualify(_ entry: Checkpoint, reference: Data) {
        guard lock.withLock({ verified != entry.cache && incompatible != entry.cache }) else { return }
        validation.async { [weak self] in
            guard let self, self.current(entry.id) else { return }
            let job = entry.input.job
            let complete = self.complete(entry.input, id: entry.id)
            let matches: Bool
            if let complete, FastPreview.hasNavigation(in: complete, job: job),
                let pdf = try? Data(contentsOf: complete.url.appendingPathComponent(job + ".pdf"))
            {
                matches = FastPreview.equivalent(reference, pdf, continuing: { self.current(entry.id) })
            } else {
                matches = false
            }
            self.lock.withLock {
                guard self.checkpoint?.id == entry.id else { return }
                if matches { self.verified = entry.cache } else { self.incompatible = entry.cache }
            }
        }
    }

    /// Called only on the whole-preview queue. A superseding checkpoint
    /// retires the previous process and its private files independently.
    func finishDocument(_ input: BuildInput, cache: FastPreview) -> Scratch? {
        guard let entry = lock.withLock({ checkpoint?.cache == verified ? checkpoint : nil }),
            entry.cache == cache.id,
            ReadAhead.canResume(entry.input, input, at: entry.boundary)
        else { return nil }
        // A click and immediate keystroke can arrive just as TeX reaches
        // the cursor. Give that already verified format a bounded head
        // start on the background queue. Foreground edits never wait here.
        if entry.pages == nil, entry.prepared.wait(timeout: .now() + 0.12) != .success { return nil }
        return complete(input, id: entry.id)
    }

    /// Only the short protocol exchanges run on the page queue. The full
    /// child runs concurrently with the visible-page child, using a distinct
    /// font cache, output files, input stream positions and SyncTeX file.
    private func complete(_ input: BuildInput, id: UUID) -> Scratch? {
        do {
            let launched = try queue.sync {
                guard current(id), let worker else { return false }
                try worker.beginWhole(input)
                return true
            }
            guard launched else { return nil }
            while current(id) {
                Thread.sleep(forTimeInterval: 0.004)
                let result = try queue.sync { () throws -> PageWorker.Completion in
                    guard current(id), let worker else { return .failed }
                    return try worker.pollWhole()
                }
                switch result {
                case .running: continue
                case .failed: return nil
                case .finished(let job): return job
                }
            }
        } catch { reject(id) }
        return nil
    }

    #endif

    private func reject(_ id: UUID) {
        lock.withLock {
            guard checkpoint?.id == id else { return }
            failed = checkpoint?.boundary
            forget()
            queue.async { [weak self] in self?.worker = nil }
        }
    }

    /// The host can keep the ordinary build timing if this returns false.
    /// A cursor hint never authorizes reuse. All bytes before the checkpoint,
    /// every other source and all the asset identities must still agree.
    func request(
        _ input: BuildInput, visible: ClosedRange<Int>, delivery: DispatchQueue, progress: Bool,
        completion: @escaping (PagePreview?) -> Void
    ) -> Bool {
        lock.withLock {
            guard let current = checkpoint,
                current.pages?.contains(visible.upperBound) != false,
                ReadAhead.canResume(current.input, input, at: current.boundary)
            else { return false }
            checkpoint?.used = ProcessInfo.processInfo.systemUptime
            sequence += 1
            // Until the private copy and comparison finish, a worker on
            // the queue may still point at an earlier file. Preparation
            // schedules the first pending edit when it publishes readiness.
            let enqueue = pending == nil && current.pages != nil
            pending = Request(
                id: current.id, sequence: sequence, input: input, pages: visible, delivery: delivery,
                progress: progress, completion: completion)
            if enqueue {
                let id = current.id
                queue.async { [weak self] in self?.render(id) }
            }
            return true
        }
    }

    private func render(_ id: UUID) {
        let next = lock.withLock { () -> Request? in
            guard pending?.id == id, checkpoint?.id == id, checkpoint?.pages != nil else { return nil }
            defer { pending = nil }
            return pending
        }
        guard let next, let worker, current(next.id) else { return }
        #if os(Windows)
        defer { if current(next.id) { worker.prepareNextPage() } }
        #endif
        do {
            // A click followed by immediate typing can arrive before the
            // checkpoint has reported how many pages it already shipped.
            let ready = worker.readyPages
            guard ready.contains(next.pages.upperBound) else { return }
            let range = max(ready.lowerBound, next.pages.lowerBound)...next.pages.upperBound
            let frame = try worker.pass(next.input, pages: range, continuing: { self.current(next.id) })
            let latest = lock.withLock {
                guard checkpoint?.id == next.id else { return false }
                if sequence == next.sequence, let frame { last = (next.input, frame) }
                return sequence == next.sequence || (next.progress && frame != nil)
            }
            guard latest else { return }
            next.delivery.async { [weak self] in
                guard let self, self.lock.withLock({
                    self.checkpoint?.id == next.id && (next.progress || self.sequence == next.sequence)
                }) else { return }
                next.completion(frame)
            }
        } catch {
            reject(next.id)
        }
    }

    /// Check the exact edit on the next successful whole-document pass.
    /// A second pass also means cross-reference state may have changed.
    func check(_ input: BuildInput, pdf: Data, reran: Bool) {
        if reran { reset(); return }
        let candidate = lock.withLock { () -> (UUID, PagePreview)? in
            guard let last, let entry = checkpoint, last.input.root == input.root,
                last.input.master == input.master, last.input.assets == input.assets,
                last.input.automaticBibTeX == input.automaticBibTeX,
                last.input.source == input.source
            else { return nil }
            self.last = nil
            return (entry.id, last.frame)
        }
        guard let (id, frame) = candidate else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.current(id) else { return }
            if !FastPreview.equivalent(pdf, frame.pdf, pages: frame.pages, continuing: { self.current(id) }) {
                self.reject(id)
            }
        }
    }
}
