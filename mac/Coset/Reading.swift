import AppKit
import CosetTypeset
import PDFKit

/// Capture identity at submission, not when a compiler callback happens
/// to run. A map always travels with the exact PDF it was generated for.
struct ReadingBuild {
    struct Context: Equatable {
        let session: String
        let branch: String
        let master: String
        let proposed: Bool
        init(_ project: Project) {
            session = project.session
            branch = project.liveID
            master = project.masterID
            proposed = project.showingProposals
        }
    }
    let context: Context
    let version: Int
    let files: [String: String]
    init(_ project: Project) {
        context = Context(project)
        version = project.pageVersion
        files = Dictionary(
            project.files.filter(\.isSource).map { ($0.path, $0.id) },
            uniquingKeysWith: { _, _ in "" })
    }
    func matches(_ project: Project) -> Bool {
        version == project.pageVersion && context == Context(project) && !project.switchingBranch
    }
}

final class ReadingMap {
    let build: ReadingBuild
    let index: SyncTeXIndex
    init(_ build: ReadingBuild, _ index: SyncTeXIndex) {
        self.build = build
        self.index = index
    }
}

struct ReadingPin {
    let map: ReadingMap
    let file: String
    let hit: SyncTeXIndex.Hit
    let fraction: CGFloat
    let mark: AnchorPair?
}

/// Local state for one open paper. Never write a selection, presence
/// update or review event in response to passive following.
final class ReadingCoordinator {
    typealias Hit = SyncTeXIndex.Hit
    enum Side { case source, pdf }
    private weak var project: Project?
    fileprivate private(set) var generation = 0
    private var pending: (() -> Void)?
    private var waitingForEditor: (() -> Void)?
    private var hiddenPDF: (PaperView.Reading, PaperView.Spot?, ReadingPin?)?
    private var hiddenSource: (String, AnchorPair, CGFloat)?
    private(set) var leader: Side?
    private var sourceObserver: ReadingObserver?
    private var paperObserver: ReadingObserver?
    private weak var queuedPaper: PaperView?
    private var frame: Timer?
    private var moving = false
    private var settle: Timer?
    private var needsFollow = false
    #if COSET_QA
        var deferJump: ((@escaping () -> Void) -> Void)?
        private(set) var followCount = 0
        private(set) var inputCount = 0
    #endif

    init(_ project: Project) { self.project = project }

    func cancel() {
        generation += 1
        pending = nil
        waitingForEditor = nil
        frame?.invalidate()
        frame = nil
        needsFollow = false
        settle?.invalidate()
        settle = nil
    }
    func reset() {
        cancel()
        hiddenPDF = nil
        hiddenSource = nil
        leader = nil
        project?.preview?.pin = nil
        if project?.holdingPDF == true { project?.holdingPDF = false }
    }
    func close() {
        cancel()
        sourceObserver = nil
        paperObserver = nil
        project = nil
    }

    func toggleLink() {
        guard let p = project else { return }
        cancel()
        p.linkScrolling.toggle()
        p.defaults.set(p.linkScrolling, forKey: p.projectKey + ".linkScrolling")
        leader = nil
    }

    func toggleHold() {
        guard let p = project else { return }
        cancel()
        if p.holdingPDF {
            p.holdingPDF = false
            if p.layout == .paper {
                p.layout = .split
                whenReady(source: true) { coordinator, _ in coordinator.toPDF(writing: true) }
            } else {
                toPDF(writing: true)
            }
        } else {
            if p.layout == .source { p.layout = .split }
            if let pdf = p.preview { pdf.pin = bookmark(pdf) }
            p.holdingPDF = true
        }
    }

    /// A new intentional action, file, edition, revision or gesture invalidates
    /// the previous request even when its completion is already queued.
    private struct Ticket {
        let generation: Int
        let file: String
        let view: ReviewView
        let context: ReadingBuild.Context
        let version: Int

        init(_ project: Project, _ generation: Int) {
            self.generation = generation
            file = project.activeID
            view = project.reviewView
            context = ReadingBuild.Context(project)
            version = project.pageVersion
        }
        func current(in coordinator: ReadingCoordinator) -> Project? {
            guard let p = coordinator.project, coordinator.generation == generation,
                p.activeID == file, p.reviewView == view, context == ReadingBuild.Context(p),
                p.pageVersion == version, !p.switchingBranch
            else { return nil }
            return p
        }
    }

    private func whenReady(source: Bool = false, _ action: @escaping (ReadingCoordinator, Project) -> Void) {
        guard let p = project else { return }
        cancel()
        let ticket = Ticket(p, generation)
        let deliver = { [weak self] in
            guard let self, let p = ticket.current(in: self) else { return }
            if source && (p.editor?.window == nil || self.sourceObserver == nil) {
                self.waitingForEditor = { [weak self] in
                    guard let self, let p = ticket.current(in: self) else { return }
                    action(self, p)
                }
            } else {
                action(self, p)
            }
        }
        #if COSET_QA
            if let deferJump {
                deferJump(deliver)
                return
            }
        #endif
        DispatchQueue.main.async(execute: deliver)
    }

    func toPDF(offset: Int? = nil, fraction: CGFloat? = nil, writing: Bool = false) {
        guard let p = project, let editor = p.editor, editor.fileID == p.activeID,
            let file = p.active, file.isSource
        else { return }
        let caret = offset ?? editor.selectedRange().location
        let place = offset == nil ? editor.visiblePassage(caret: true) : editor.passage(at: caret)
        let at = writing ? (place?.offset ?? caret) : caret
        jump(
            file: file.id, offset: at, fraction: fraction ?? place?.fraction ?? 0.5,
            definition: false, writing: writing)
    }
    func showDefinition(_ target: ReferenceTarget) {
        jump(
            file: target.file, offset: target.label.range.location, fraction: 0.32,
            definition: true, writing: false)
    }
    private func jump(file: String, offset: Int, fraction: CGFloat, definition: Bool, writing: Bool) {
        guard let p = project else { return }
        if p.layout == .source { p.layout = .split }
        whenReady { coordinator, project in
            coordinator.finishJump(
                file: file, offset: offset, fraction: fraction,
                definition: definition, writing: writing)
        }
    }
    private func finishJump(file: String, offset: Int, fraction: CGFloat, definition: Bool, writing: Bool) {
        guard let p = project, let path = p.file(file)?.path, p.layout != .source else { return }
        guard let pdf = p.preview, pdf.window != nil, let map = pdf.map, map.build.matches(p),
            map.build.files[path] == file, pdf.readingClip?.bounds.height ?? 0 > 1,
            pdf.stack?.surface.version ?? -1 < 0
        else {
            if (p.live && p.pdfVersion != p.pageVersion && (p.result?.pdf != nil || p.building))
                || p.building || p.preview?.stack?.staging != nil
                || (p.lastPDF != nil
                    && (p.preview?.document == nil || p.preview?.window == nil
                        || (p.preview?.readingClip?.bounds.height ?? 0) <= 1
                        || p.readingMap !== p.preview?.map))
            {
                // Only the latest command waits for a matching complete build.
                // A fast page overlay is never a substitute for its SyncTeX.
                let ticket = Ticket(p, generation)
                pending = { [weak self] in
                    guard let self, ticket.current(in: self) != nil else { return }
                    self.finishJump(
                        file: file, offset: offset, fraction: fraction,
                        definition: definition, writing: writing)
                }
            } else {
                p.notify("Typeset successfully to locate this passage in the PDF.")
            }
            return
        }
        let index = map.index
        guard let line = index.line(path, at: offset), let range = index.range(path, line: line) else {
            p.notify("This file has no matching typeset location.")
            return
        }
        let progress = Double(offset - range.location) / Double(max(range.length, 1))
        var hit = index.jump(path, line: line, progress: progress)
        var height = fraction
        if hit == nil {
            let (a, b) = index.neighbors(path, line: line)
            let nearby = [b, a].compactMap { $0 }.sorted { abs($0.line - line) < abs($1.line - line) }
            if definition {
                // A standalone \label often emits no glyph. Only use the
                // adjoining heading or statement, never a distant match.
                hit = nearby.first { abs($0.line - line) <= 1 }
            } else if writing, let editor = p.editor {
                for row in nearby {
                    if let at = editor.offset(for: row, in: index), let place = editor.passage(at: at) {
                        hit = row
                        height = place.fraction
                        break
                    }
                }
            }
        }
        guard let hit else {
            p.notify(
                definition ? "No unique typeset statement for this label." : "No typeset location for this line.")
            return
        }
        if definition { p.holdingPDF = true }
        leader = definition ? .pdf : .source
        moving = true
        restoreHiddenPDF(pdf)
        pdf.stack?.surface.clear()
        pdf.layoutDocumentView()
        pdf.reveal(hit, at: height, highlight: true)
        pdf.pin = pin(hit, in: pdf)
        moving = false
    }

    func toSource(from pdf: PaperView, page: Int, x: Double, y: Double, fraction: CGFloat) {
        guard let p = project, pdf === p.preview, let map = pdf.map, map.build.matches(p),
            pdf.stack?.surface.version ?? -1 < 0,
            let hit = map.index.reverse(page: page, x: x, y: y, within: 23),
            let file = map.build.files[hit.path], p.file(file)?.path == hit.path
        else {
            project?.notify("No matching source here in the current build.")
            return
        }
        cancel()
        hiddenPDF = nil
        pdf.pin = pin(hit, in: pdf)
        let clicked = pdf.document?.page(at: page - 1)
        let word = clicked.flatMap { page in
            page.selectionForWord(at: CGPoint(x: x, y: page.bounds(for: .mediaBox).maxY - y))?.string
        }
        if p.layout == .paper { p.layout = .split }
        p.select(file)
        leader = .pdf
        whenReady(source: true) { coordinator, p in
            guard let editor = p.editor, editor.fileID == file, p.preview?.map === map,
                map.build.matches(p), let offset = editor.offset(for: hit, in: map.index, word: word)
            else { return }
            coordinator.moving = true
            editor.layoutManager?.ensureLayout(for: editor.textContainer!)
            editor.place(.init(offset: offset, fraction: fraction), select: true)
            coordinator.moving = false
        }
    }

    func failed(version: Int) {
        guard let p = project, version == p.pageVersion, pending != nil else { return }
        pending = nil
        p.notify("Fix the typesetting error to locate this passage.")
    }
    func sourceReady(_ editor: SourceView) {
        guard let p = project, p.editor === editor, let clip = editor.readingClip else { return }
        sourceObserver = ReadingObserver(clip, side: .source, coordinator: self)
        if let (file, mark, height) = hiddenSource, file == editor.fileID, let range = p.resolve(file, mark) {
            editor.place(.init(offset: range.location, fraction: height))
        }
        hiddenSource = nil
        let resume = waitingForEditor
        waitingForEditor = nil
        resume?()
    }
    func paperReady(_ pdf: PaperView) {
        guard let p = project, p.preview === pdf, p.layout != .source,
            let clip = pdf.readingClip
        else { return }
        if paperObserver?.clip !== clip {
            paperObserver = ReadingObserver(clip, side: .pdf, coordinator: self)
        }
        // SwiftUI can load a document several run loops before its view joins
        // a window. Attachment and layout retry the same unconsumed request.
        // Coalesce callbacks and only read the latest intent when delivering.
        guard hiddenPDF != nil || pending != nil || needsFollow,
            queuedPaper !== pdf, pdf.window != nil, pdf.document != nil,
            pdf.bounds.width > 1, pdf.bounds.height > 1, clip.bounds.height > 1
        else { return }
        queuedPaper = pdf
        DispatchQueue.main.async { [weak self, weak pdf] in
            guard let self, let pdf, self.queuedPaper === pdf else { return }
            defer { self.queuedPaper = nil }
            guard self.project?.preview === pdf, self.project?.layout != .source,
                pdf.window != nil, pdf.document != nil
            else { return }
            self.restoreHiddenPDF(pdf)
            if let action = self.pending {
                self.pending = nil
                action()
            } else if self.needsFollow {
                self.schedule()
            }
        }
    }

    private func restoreHiddenPDF(_ pdf: PaperView) {
        guard let (position, spot, pin) = hiddenPDF, pdf.bounds.height > 1,
            pdf.readingClip?.bounds.height ?? 0 > 1
        else { return }
        hiddenPDF = nil
        moving = true
        pdf.align(to: position)
        if let pin { restore(pin, in: pdf) } else if let spot { pdf.place(spot) }
        moving = false
    }

    func layoutChanging(to mode: WorkspaceMode) {
        guard let p = project else { return }
        cancel()
        if mode == .source, let pdf = p.preview, pdf.document != nil {
            hiddenPDF = (pdf.reading, pdf.spot(at: 0.5), bookmark(pdf))
            paperObserver = nil
        }
        if mode == .paper, let editor = p.editor, let place = editor.visiblePassage(caret: true),
            let mark = p.anchor(editor.fileID, NSRange(location: place.offset, length: 0))
        {
            hiddenSource = (editor.fileID, mark, place.fraction)
            sourceObserver = nil
        }
    }

    // MARK: Reflow

    private func pin(_ hit: Hit, in pdf: PaperView, anchored: Bool = true) -> ReadingPin? {
        guard let p = project, let map = pdf.map, let file = map.build.files[hit.path],
            let height = pdf.fraction(hit), let range = map.index.range(hit.path, line: hit.line)
        else { return nil }
        let mark = anchored && map.build.matches(p) ? p.anchor(file, range) : nil
        return ReadingPin(map: map, file: file, hit: hit, fraction: height, mark: mark)
    }
    private func bookmark(_ pdf: PaperView) -> ReadingPin? {
        guard let map = pdf.map, let clip = pdf.readingClip else { return nil }
        if let pin = pdf.pin, pin.map === map, let visible = pdf.fraction(pin.hit),
            abs(visible - pin.fraction) * clip.bounds.height < 2
        {
            return pin.mark == nil ? self.pin(pin.hit, in: pdf) : pin
        }
        // Use the actual visible line and its height, not a page number.
        // At a page gap the nearest printed line may be on either page.
        for fraction in [0.5, 0.35, 0.65, 0.2, 0.8] {
            guard let spot = pdf.spot(at: fraction),
                let hit = map.index.reverse(page: spot.page, x: nil, y: spot.y, within: clip.bounds.height * 0.24)
            else { continue }
            if let pin = pin(hit, in: pdf) { return pin }
        }
        return nil
    }
    private func restore(_ old: ReadingPin, in pdf: PaperView) {
        guard let p = project, let map = pdf.map, map.build.context == old.map.build.context,
            map.build.context == ReadingBuild.Context(p), let path = p.file(old.file)?.path,
            map.build.files[path] == old.file
        else { return }
        var hit: Hit?
        if map === old.map {
            hit = old.hit
        } else if map.build.matches(p), let range = p.resolve(old.file, old.mark), range.length > 0,
            let line = map.index.line(path, at: range.location)
        {
            hit = map.index.jump(path, line: line, progress: old.hit.progress)
        }
        if hit == nil { hit = map.index.relocated(old.hit, from: old.map.index, to: path) }
        guard let hit else { return }
        pdf.reveal(hit, at: old.fraction)
        pdf.pin = pin(hit, in: pdf)
    }
    func reflow(from front: PaperView, to next: PaperView) {
        guard let p = project, let map = next.map, map.build.context == ReadingBuild.Context(p),
            front.map?.build.context == map.build.context
        else { return }
        if p.linkScrolling && !p.holdingPDF && leader == .source && p.layout == .split,
            map.build.matches(p), let editor = p.editor, let path = p.active?.path,
            front.pin?.file == editor.fileID, let pin = front.pin,
            let range = p.resolve(editor.fileID, pin.mark), range.length > 0,
            let line = map.index.line(path, at: range.location),
            let hit = map.index.jump(path, line: line, progress: pin.hit.progress),
            let at = editor.offset(for: hit, in: map.index), let place = editor.passage(at: at)
        {
            next.reveal(hit, at: place.fraction)
            next.pin = self.pin(hit, in: next)
        } else if let pin = bookmark(front) {
            restore(pin, in: next)
        }
    }

    // MARK: Following

    private var linked: Bool {
        guard let p = project else { return false }
        return p.linkScrolling && !p.holdingPDF && p.layout == .split && p.active?.isSource == true
    }

    /// Explicit wheel, scroller, page and Vim input are the only sources of
    /// leadership. Bounds changes from typing or a follower never take over.
    @discardableResult
    func input(_ side: Side, momentum: Bool = false) -> Bool {
        guard !moving, let p = project else { return false }
        if momentum, linked, let leader, leader != side { return false }
        if side != leader {
            cancel()
            if side == .pdf && linked { p.editor?.vimScroll.stop() }
        }
        generation += 1
        pending = nil
        waitingForEditor = nil
        leader = side
        if side == .pdf {
            p.preview?.pin = nil
            hiddenPDF = nil
        }
        #if COSET_QA
            inputCount += 1
        #endif
        return true
    }

    func moved(_ side: Side) {
        guard !moving, side == leader else { return }
        if linked {
            needsFollow = true
            schedule()
        }
        if side == .pdf || linked {
            if let settle {
                settle.fireDate = Date(timeIntervalSinceNow: 0.12)
                return
            }
            let timer = Timer(timeInterval: 0.12, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.settle = nil
                guard let pdf = self.project?.preview else { return }
                pdf.pin = self.bookmark(pdf)
            }
            settle = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    private func schedule() {
        guard frame == nil else { return }
        // One replaceable frame, including while a scroller tracks in the
        // event-tracking run loop. No process or background queue per tick.
        let timer = Timer(timeInterval: 1 / 60.0, repeats: false) { [weak self] _ in
            self?.frame = nil
            self?.follow()
        }
        frame = timer
        RunLoop.main.add(timer, forMode: .common)
    }
    private func follow() {
        guard linked, needsFollow, let p = project, let pdf = p.preview, let map = pdf.map,
            map.build.matches(p), pdf.stack?.surface.version ?? -1 < 0,
            let editor = p.editor, let path = p.active?.path, map.build.files[path] == editor.fileID,
            let source = editor.readingClip, let paper = pdf.readingClip
        else { return }
        needsFollow = false
        moving = true
        defer { moving = false }
        #if COSET_QA
            followCount += 1
        #endif
        let index = map.index
        switch leader {
        case .source:
            guard let center = editor.visiblePassage(caret: false) else { return }
            let line = editor.row(containing: center.offset) + 1
            let span = index.range(path, line: line)
            let progress = Double(center.offset - (span?.location ?? 0)) / Double(max(span?.length ?? 1, 1))
            let (a, b) = index.neighbors(path, line: line)
            let middle = index.forward(path, line: line, progress: progress)
            let rows = [a, middle, b].compactMap { $0 }
            let points = rows.compactMap { hit -> (CGFloat, CGFloat)? in
                guard let at = editor.offset(for: hit, in: index), let box = editor.position(at),
                    let y = pdf.coordinate(page: hit.page, y: hit.y)
                else { return nil }
                return (source.convert(box, from: editor).midY, y)
            }
            guard let target = Self.interpolate(points, in: Viewport(source), other: Viewport(paper)) else {
                return
            }
            pdf.pin = nil
            pdf.alignCoordinate(target.0, at: target.1)
        case .pdf:
            guard let spot = pdf.spot(at: 0.5),
                let hit = index.reverse(page: spot.page, x: nil, y: spot.y, within: paper.bounds.height * 0.48),
                hit.path == path
            else { return }
            // Never open another file just to follow a scroll. The explicit
            // reverse jump is the only path which calls Project.select.
            let (a, b) = index.neighbors(path, line: hit.line)
            let rows = [a, hit, b].compactMap { $0 }
            let points = rows.compactMap { row -> (CGFloat, CGFloat)? in
                guard let at = editor.offset(for: row, in: index), let box = editor.position(at),
                    let y = pdf.coordinate(page: row.page, y: row.y)
                else { return nil }
                return (y, source.convert(box, from: editor).midY)
            }
            guard let target = Self.interpolate(points, in: Viewport(paper), other: Viewport(source)) else {
                return
            }
            let origin = Viewport(source).origin(target.0, at: target.1)
            if abs(origin.y - source.bounds.minY) > 0.5 { editor.restore(origin) }
        case nil: break
        }
    }

    // TextKit usually counts down the page. PDFKit can count up. Reflect
    // each axis about its own centre before comparing the order of the
    // passages, then reflect the destination back. Keep offscreen points
    // intact so they can still bracket a gap.
    static func interpolate(_ points: [(CGFloat, CGFloat)], in source: Viewport, other target: Viewport)
        -> (CGFloat, CGFloat)?
    {
        func reflect(_ y: CGFloat, _ view: Viewport) -> CGFloat {
            view.flipped ? y : view.rect.midY * 2 - y
        }
        let rows = points.map { (reflect($0.0, source), reflect($0.1, target)) }
        guard let (y, fraction) = interpolate(rows, in: source.rect, other: target.rect) else { return nil }
        return (reflect(y, target), fraction)
    }

    // Interpolate *between real adjacent correspondences* through a figure
    // or comment. If ordering reverses (a float) use one visible match.
    static func interpolate(_ points: [(CGFloat, CGFloat)], in rect: CGRect, other: CGRect)
        -> (CGFloat, CGFloat)?
    {
        let sorted = points.sorted { $0.0 < $1.0 }
        let mid = rect.midY
        if let lower = sorted.last(where: { $0.0 <= mid }), let upper = sorted.first(where: { $0.0 > mid }),
            upper.0 - lower.0 > 1, upper.1 >= lower.1, upper.1 - lower.1 < 3 * other.height
        {
            let weight = (mid - lower.0) / (upper.0 - lower.0)
            return (lower.1 + weight * (upper.1 - lower.1), 0.5)
        }
        guard let pair = sorted.min(by: { abs($0.0 - mid) < abs($1.0 - mid) }),
            rect.minY...rect.maxY ~= pair.0
        else { return nil }
        return (pair.1, Viewport(rect, flipped: true).fraction(pair.0))
    }
}

/// NSScrollView can consume wheel and scrollbar events before either
/// document view sees them. Scope the local monitor to this window and
/// clip. It marks intent only; the clip's bounds supply the actual motion.
private final class ReadingObserver: NSObject {
    private weak var coordinator: ReadingCoordinator?
    private(set) weak var clip: NSClipView?
    private let side: ReadingCoordinator.Side
    private var monitor: Any?
    private var tracking = false
    private var paging: (generation: Int, until: TimeInterval)?
    private var serial = 0
    private var bounds: CGRect

    init(_ clip: NSClipView, side: ReadingCoordinator.Side, coordinator: ReadingCoordinator) {
        self.clip = clip
        self.side = side
        self.coordinator = coordinator
        bounds = clip.bounds
        super.init()
        clip.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(changed), name: NSView.boundsDidChangeNotification, object: clip)
        if let scroll = clip.enclosingScrollView {
            center.addObserver(
                self, selector: #selector(live(_:)), name: NSScrollView.willStartLiveScrollNotification,
                object: scroll)
            center.addObserver(
                self, selector: #selector(live(_:)), name: NSScrollView.didLiveScrollNotification,
                object: scroll)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .leftMouseDown, .keyDown]) {
            [weak self] event in self?.receive(event) == false ? nil : event
        }
    }
    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        NotificationCenter.default.removeObserver(self)
    }
    private func receive(_ event: NSEvent) -> Bool {
        guard let clip, let window = clip.window, window === event.window,
            let scroll = clip.enclosingScrollView, let coordinator
        else { return true }
        if event.type == .scrollWheel && event.scrollingDeltaY == 0 && event.scrollingDeltaX != 0 { return true }
        if event.type != .scrollWheel { paging = nil }
        if event.type == .keyDown {
            guard let first = window.firstResponder as? NSView,
                first === scroll || first.isDescendant(of: scroll) || scroll.isDescendant(of: first),
                [116, 121, 115, 119].contains(event.keyCode)
                    || (side == .pdf && [49, 125, 126].contains(event.keyCode))
            else { return true }
        } else {
            let point = scroll.convert(event.locationInWindow, from: nil)
            guard scroll.bounds.contains(point) else { return true }
            if event.type == .leftMouseDown {
                guard let bar = scroll.verticalScroller, bar.frame.contains(point) else { return true }
            }
        }
        let momentum = event.type == .scrollWheel && !event.momentumPhase.isEmpty
        guard coordinator.input(side, momentum: momentum) else { return !momentum }
        if event.type == .keyDown {
            // AppKit can animate a Page Up or Page Down entirely after
            // keyDown returns, without posting live-scroll notifications.
            // Track only that command, including its asynchronously drawn
            // frames. A new gesture, jump, key or layout cancels it.
            paging = (coordinator.generation, ProcessInfo.processInfo.systemUptime + 0.65)
        }
        track()
        return true
    }
    private func track() {
        tracking = true
        serial += 1
        let ticket = serial
        DispatchQueue.main.async { [weak self] in
            guard let self, self.serial == ticket else { return }
            self.tracking = false
        }
    }
    @objc private func live(_ note: Notification) {
        let event = NSApp.currentEvent
        if event?.type == .scrollWheel && event?.scrollingDeltaY == 0 && event?.scrollingDeltaX != 0 { return }
        let momentum = event?.type == .scrollWheel && event?.momentumPhase.isEmpty == false
        guard coordinator?.input(side, momentum: momentum) == true else { return }
        track()
        coordinator?.moved(side)
    }
    @objc private func changed() {
        guard let clip else { return }
        let previous = bounds
        bounds = clip.bounds
        guard previous.size == bounds.size, abs(bounds.minY - previous.minY) > 0.01 else { return }
        if tracking {
            coordinator?.moved(side)
        } else if let paging, let coordinator, paging.generation == coordinator.generation,
            ProcessInfo.processInfo.systemUptime <= paging.until
        {
            coordinator.moved(side)
        }
    }
}
