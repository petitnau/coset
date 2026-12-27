import AppKit
import CosetTypeset
import PDFKit

/// Capture only geometry on the main thread. A Core Graphics document on
/// the drawing queue owns its own pages and never touches a PDFKit object.
struct PageViewport: Equatable {
    struct Area: Equatable {
        let page: Int
        let crop: Bool
        let box: CGRect
        let frame: CGRect
        let part: CGRect
    }
    let areas: [Area]
    let reading: PaperView.Reading
    let scale: CGFloat
    var range: ClosedRange<Int> { areas.first!.page...areas.last!.page }

    /// While a cursor is moving, TeX hasn't reported which pages were
    /// already shipped. Leave those earlier rectangles to PDFKit.
    private init(areas: [Area], reading: PaperView.Reading, scale: CGFloat) {
        self.areas = areas
        self.reading = reading
        self.scale = scale
    }

    func restricted(to pages: ClosedRange<Int>) -> PageViewport? {
        if pages == range { return self }
        let visible = areas.filter { pages.contains($0.page) }
        guard !visible.isEmpty else { return nil }
        return PageViewport(areas: visible, reading: reading, scale: scale)
    }

    init?(_ stack: PaperStack, ready: ClosedRange<Int>) {
        self.init(stack.front, in: stack, ready: ready)
    }

    init?(_ view: PaperView, in stack: NSView, ready: ClosedRange<Int>) {
        guard let window = stack.window, let document = view.document, view.currentSelection == nil,
            !stack.isHiddenOrHasHiddenAncestor, !stack.bounds.isEmpty
        else { return nil }
        scale = window.backingScaleFactor
        reading = view.reading
        var parts = [Area]()
        for page in view.visiblePages {
            let index = document.index(for: page)
            guard index < document.pageCount, page.rotation == 0 else { return nil }
            let box = page.bounds(for: view.displayBox)
            let frame = stack.convert(view.convert(box, from: page), from: view)
            let clipped = frame.intersection(stack.bounds)
            if clipped.isEmpty { continue }
            let part = stack.backingAlignedRect(clipped, options: .alignAllEdgesInward)
            guard part.width > 1, part.height > 1 else { continue }
            guard index + 1 <= ready.upperBound else { return nil }
            if index + 1 < ready.lowerBound { continue }  // already shipped, unchanged
            parts.append(Area(page: index + 1, crop: view.displayBox == .cropBox, box: box, frame: frame, part: part))
        }
        guard !parts.isEmpty else { return nil }
        areas = parts.sorted { $0.page < $1.page }
    }

    struct Tile {
        let rect: CGRect
        let image: CGImage
    }

    /// NSClipView rounds a restored origin to a device pixel. Keep the
    /// original raster grid for these subpixel differences, never for a
    /// change in zoom, page size, rotation or visible page numbers.
    func covers(_ stack: PaperStack) -> Bool {
        guard let current = PageViewport(stack, ready: range), current.scale == scale,
            current.reading.scale == reading.scale, current.reading.size == reading.size,
            current.areas.count == areas.count
        else { return false }
        let tolerance = 1.01 / scale
        return zip(areas, current.areas).allSatisfy { a, b in
            a.page == b.page && a.box == b.box && a.crop == b.crop
                && abs(a.frame.minX - b.frame.minX) <= tolerance && abs(a.frame.minY - b.frame.minY) <= tolerance
                && abs(a.frame.width - b.frame.width) < 0.001 && abs(a.frame.height - b.frame.height) < 0.001
        }
    }

    func draw(_ pdf: Data) -> [Tile]? {
        guard let source = CGDataProvider(data: pdf as CFData), let doc = CGPDFDocument(source) else {
            return nil
        }
        var result = [Tile]()
        var pixels = 0
        for area in areas {
            guard let page = doc.page(at: area.page), page.rotationAngle == 0,
                page.getBoxRect(area.crop ? .cropBox : .mediaBox) == area.box
            else { return nil }
            let w = (area.part.width * scale).rounded()
            let h = (area.part.height * scale).rounded()
            guard w > 0, h > 0, w * h <= 16_000_000 else { return nil }
            let width = Int(w), height = Int(h)
            pixels += width * height
            guard pixels <= 16_000_000,
                let context = CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { return nil }
            context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: area.frame.minX - area.part.minX, y: area.frame.minY - area.part.minY)
            context.scaleBy(x: area.frame.width / area.box.width, y: area.frame.height / area.box.height)
            context.translateBy(x: -area.box.minX, y: -area.box.minY)
            context.drawPDFPage(page)
            guard let image = context.makeImage() else { return nil }
            result.append(Tile(rect: area.part, image: image))
        }
        return result
    }
}

/// Temporary views never own input or affect PDFKit's document, page count,
/// selection, scroll position or SyncTeX. Remove on any viewport interaction.
private final class PageTile: NSView {
    let image: CGImage
    init(_ tile: PageViewport.Tile) {
        image = tile.image
        super.init(frame: tile.rect)
        wantsLayer = true
        layer?.contents = image
        layer?.contentsGravity = .resize
    }
    required init?(coder: NSCoder) { fatalError("No storyboard") }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.contents = image }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class PageSurface: NSObject {
    private let queue = DispatchQueue(label: "studio.coset.draw-pages", qos: .userInitiated)
    private var views = [PageTile]()
    private var viewport: PageViewport?
    private var generation = 0
    private var accepted = -1
    private var presentedAt = -Double.infinity
    private(set) var version = -1
    #if COSET_QA
        private(set) var presentations = 0
        private(set) var documentAtPresentation: Data?
        private(set) var lastFrame: PagePreview?
        private(set) var lastTiles = [PageViewport.Tile]()
    #endif

    func request(_ project: Project, in stack: PaperStack, proposed: (String, String)? = nil) -> Bool {
        guard project.typesetter.hasPageCheckpoint,
            let viewport = PageViewport(stack, ready: project.typesetter.preparedPages ?? 1...Int.max),
            let input = project.buildInput(full: false, proposed: proposed)
        else { return false }
        let edit = project.pageVersion
        let token = generation
        let start = DispatchTime.now().uptimeNanoseconds
        return project.typesetter.previewPages(input, visible: viewport.range, delivery: queue, progress: true) {
            [weak self, weak project, weak stack] frame in
            guard let frame, let viewport = viewport.restricted(to: frame.pages),
                let tiles = autoreleasepool(invoking: { viewport.draw(frame.pdf) })
            else { return }
            DispatchQueue.main.async {
                let now = ProcessInfo.processInfo.systemUptime
                guard let self, let project, let stack, project.preview === stack.front,
                    self.generation == token, self.accepted == project.pageVersion, edit <= self.accepted,
                    edit > self.version, project.pdfVersion < edit,
                    edit == self.accepted || now - self.presentedAt >= 0.075,
                    viewport.covers(stack), project.live
                else { return }
                self.presentedAt = now
                self.present(tiles, viewport: viewport, in: stack, edit: edit)
                project.pageMilliseconds = Int((DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
                #if COSET_QA
                    self.presentations += 1
                    self.documentAtPresentation = project.lastPDF
                    self.lastFrame = frame
                    self.lastTiles = tiles
                #endif
            }
        }
    }

    /// Only consecutive, accepted local edits may share a
    /// stream of intermediate frames. A remote edit, failed edit, deletion
    /// or Vim composition boundary interrupts the stream immediately.
    func committed(_ edit: Int?) {
        if let edit { accepted = edit }
        else {
            accepted = -1
            generation += 1
        }
    }

    private func present(_ tiles: [PageViewport.Tile], viewport: PageViewport, in stack: PaperStack, edit: Int) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        detach()
        version = edit
        self.viewport = viewport
        views = tiles.map { PageTile($0) }
        for view in views { stack.addSubview(view, positioned: .above, relativeTo: nil) }
        CATransaction.commit()
        observe(stack)
    }

    private func observe(_ stack: PaperStack) {
        let center = NotificationCenter.default
        if let clip = stack.front.documentView?.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            center.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: clip)
        }
        center.addObserver(self, selector: #selector(moved), name: .PDFViewScaleChanged, object: stack.front)
        center.addObserver(self, selector: #selector(moved), name: .PDFViewSelectionChanged, object: stack.front)
        center.addObserver(self, selector: #selector(moved), name: NSView.frameDidChangeNotification, object: stack)
        center.addObserver(
            self, selector: #selector(moved), name: NSWindow.didChangeBackingPropertiesNotification,
            object: stack.window)
    }

    @objc private func moved(_ note: Notification) { clear() }

    func willSwap() {
        NotificationCenter.default.removeObserver(self)
    }

    /// Keep a stationary page pixel-aligned across the handoff. Redraw it
    /// from the new *complete* PDF with the same renderer. No speculative
    /// data survives scrolling, a changed layout, or a failed render.
    func didSwap(in stack: PaperStack, version fullVersion: Int) {
        guard let viewport else { return }
        guard fullVersion == version, let data = stack.front.displayed, viewport.covers(stack)
        else { clear(); return }
        observe(stack)
        version = -1
        let token = generation
        queue.async { [weak self, weak stack] in
            let tiles = autoreleasepool { viewport.draw(data) }
            DispatchQueue.main.async {
                guard let self, let stack, self.generation == token, self.version < 0,
                    stack.front.displayed == data
                else { return }
                guard let tiles else { self.clear(); return }
                self.present(tiles, viewport: viewport, in: stack, edit: -1)
            }
        }
    }

    private func detach() {
        NotificationCenter.default.removeObserver(self)
        for view in views { view.removeFromSuperview() }
        views.removeAll()
        viewport = nil
        version = -1
    }

    func clear() {
        generation += 1
        detach()
    }
}
