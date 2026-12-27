import AppKit
import PDFKit
import SwiftUI

// PDFKit also asks the page to draw directly when a view leaves the
// hierarchy. A queued tile can outlive its document and has no current
// surface at that point. Avoid sending it back into the PDF renderer.
final class PaperPage: PDFPage {
    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        guard let owner = document else { return }
        withExtendedLifetime(owner) { super.draw(with: box, to: context) }
    }
}
private final class PaperPages: NSObject, PDFDocumentDelegate {
    static let shared = PaperPages()
    func classForPage() -> AnyClass { PaperPage.self }
}

final class PaperView: PDFView {
    weak var project: Project?
    private(set) var displayed: Data?
    var map: ReadingMap?
    var pin: ReadingPin?
    private var resizeSpot: Spot?
    private var preserving = false
    struct Reading: Equatable {
        let origin: CGPoint
        let size: CGSize
        let scale: CGFloat
        let fit: Bool
    }
    var reading: Reading {
        Reading(
            origin: documentView?.enclosingScrollView?.contentView.bounds.origin ?? .zero,
            size: bounds.size, scale: scaleFactor, fit: usingFitWidth)
    }
    var tileDrawn: ((ObjectIdentifier, CGRect, CGFloat) -> Void)?
    // PDFKit draws page tiles concurrently. Only pass immutable geometry and
    // identity to the main queue. A draw at the old scale isn't a ready tile.
    override func draw(_ page: PDFPage, to context: CGContext) {
        let area = context.boundingBoxOfClipPath
        let scale = hypot(context.ctm.a, context.ctm.b)
        let id = ObjectIdentifier(page)
        // A canceled PDF can still have outstanding tiles on PDFKit's queue.
        guard let owner = page.document else { return }
        withExtendedLifetime(owner) { super.draw(page, to: context) }
        DispatchQueue.main.async { [weak self] in self?.tileDrawn?(id, area, scale) }
    }
    func align(to position: Reading) {
        resizeSpot = nil
        applying = true
        fitWidth = position.fit
        if fitWidth { fit() } else if abs(scaleFactor - position.scale) > 0.0001 { scaleFactor = position.scale }
        layoutDocumentView()
        restore(position.origin)
        applying = false
        report()
    }
    func copySelection(from old: PaperView) {
        guard let source = old.document, let selected = old.currentSelection, let document,
            !selected.pages.isEmpty
        else { return }
        let restored = PDFSelection(document: document)
        for previous in selected.pages {
            let index = source.index(for: previous)
            guard index < document.pageCount, let page = document.page(at: index) else { return }
            for i in 0..<selected.numberOfTextRanges(on: previous) {
                let range = selected.range(at: i, on: previous)
                guard range.location != NSNotFound, NSMaxRange(range) <= page.numberOfCharacters,
                    let part = page.selection(for: range)
                else { return }
                restored.add(part)
            }
        }
        if restored.string == selected.string { currentSelection = restored }
    }
    private var fitWidth = true
    private var fittedScale: CGFloat?
    // PDFKit has native zoom commands and trackpad gestures that do not
    // pass through the toolbar. A scale changed that way belongs to the
    // reader even if a replacement is staged before the notification arrives.
    private var usingFitWidth: Bool {
        guard fitWidth else { return false }
        guard !applying, !preserving, let fittedScale else { return true }
        return abs(fittedScale - scaleFactor) < 0.001
    }
    private var lastWidth: CGFloat = 0
    private var applying = false
    private var pendingUpdate = false
    func configure(_ project: Project?) {
        self.project = project
        displaysPageBreaks = true
        pageBreakMargins = NSEdgeInsets(top: 14, left: 16, bottom: 9, right: 16)
        displayMode = .singlePageContinuous
        displayDirection = .vertical
        autoScales = false
        minScaleFactor = 0.15
        maxScaleFactor = 6
        backgroundColor = .pair(0xe9ebee, 0x15181b)
        setAccessibilityLabel("PDF preview")
        setAccessibilityIdentifier("coset.preview")
        NotificationCenter.default.addObserver(
            self, selector: #selector(changed(_:)), name: .PDFViewPageChanged, object: self)
        NotificationCenter.default.addObserver(
            self, selector: #selector(changed(_:)), name: .PDFViewScaleChanged, object: self)
    }
    deinit { NotificationCenter.default.removeObserver(self) }
    private var focusSpot: Spot? {
        if let pin, pin.map === map, let actual = fraction(pin.hit),
            abs(actual - pin.fraction) < 0.005 {
            return Spot(page: pin.hit.page, y: pin.hit.y, fraction: pin.fraction)
        }
        return spot(at: 0.5)
    }
    override func setFrameSize(_ newSize: NSSize) {
        if !applying && !preserving && project != nil && bounds.size != newSize && resizeSpot == nil {
            resizeSpot = focusSpot
        }
        super.setFrameSize(newSize)
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { project?.reading.paperReady(self) }
    }
    override func layout() {
        super.layout()
        if abs(bounds.width - lastWidth) > 0.5, usingFitWidth && bounds.width > 90 {
            lastWidth = bounds.width
            fit()
        }
        if let position = resizeSpot, !applying, !preserving {
            resizeSpot = nil
            place(position)
        }
        project?.reading.paperReady(self)
    }
    private func zoomKeepingPlace(_ change: () -> Void) {
        let position = applying || preserving ? nil : (resizeSpot ?? focusSpot)
        preserving = true
        change()
        if let position {
            layoutDocumentView()
            place(position)
        }
        preserving = false
        report()
    }
    func fit() {
        guard let page = document?.page(at: 0) else { return }
        fitWidth = true
        let w = page.bounds(for: .mediaBox).width
        let next = max(minScaleFactor, min(maxScaleFactor, (bounds.width - 36) / max(1, w)))
        fittedScale = next
        if abs(next - scaleFactor) > 0.0001 { zoomKeepingPlace { scaleFactor = next } }
        else { report() }
    }
    func magnify(_ factor: Double) {
        fitWidth = false
        zoomKeepingPlace { scaleFactor *= factor }
    }
    func fitPage() {
        fitWidth = false
        zoomKeepingPlace { scaleFactor = scaleFactorForSizeToFit }
    }
    func actual() {
        fitWidth = false
        zoomKeepingPlace { scaleFactor = 1 }
    }
    override func magnify(with event: NSEvent) {
        fitWidth = false
        zoomKeepingPlace { super.magnify(with: event) }
    }
    /// PDFKit may still have queued tiles when a preview leaves the hierarchy.
    /// Drop its callbacks, but never clear the document out from under them.
    func retire() {
        tileDrawn = nil
        project = nil
        removeFromSuperview()
        guard let retiring = document else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            withExtendedLifetime(retiring) {}
        }
    }

    /// Each view is bound to one PDF for its entire life. A tile callback
    /// on a background queue must always see the document for its page.
    func load(_ data: Data?, at previous: Reading? = nil) {
        guard document == nil, let data, let doc = PDFDocument(data: data) else { return }
        doc.delegate = PaperPages.shared
        guard doc.pageCount > 0 else { return }
        applying = true
        displayed = data
        document = doc
        if let previous {
            align(to: previous)
        } else {
            fit()
            layoutDocumentView()
            // In an unflipped PDFKit clip the origin is the bottom of the
            // final page. A new paper starts at the visual top on both axes.
            if let clip = readingClip {
                let top = clip.isFlipped ? clip.documentRect.minY : clip.documentRect.maxY - clip.bounds.height
                restore(CGPoint(x: 0, y: top))
            }
            applying = false
            report()
        }
    }
    func restore(_ point: CGPoint) {
        guard let scroll = documentView?.enclosingScrollView else { return }
        scroll.automaticallyAdjustsContentInsets = false
        let clip = scroll.contentView
        let target = clip.constrainBoundsRect(NSRect(origin: point, size: clip.bounds.size))
        clip.scroll(to: target.origin)
        scroll.reflectScrolledClipView(clip)
        report()
    }
    @objc private func changed(_ n: Notification) {
        if n.name == .PDFViewScaleChanged, !usingFitWidth { fitWidth = false }
        report()
    }
    func report() {
        guard !applying, !pendingUpdate, project != nil else { return }
        pendingUpdate = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingUpdate = false
            guard let p = self.project, p.preview === self else { return }
            let count = self.document?.pageCount ?? 0
            let n = self.spot(at: 0.5).map { $0.page - 1 }
                ?? self.currentPage.flatMap { self.document?.index(for: $0) } ?? 0
            let z = Int((self.scaleFactor * 100).rounded())
            if p.pageCount != count { p.pageCount = count }
            if n >= 0 && n < count && p.page != n + 1 { p.page = n + 1 }
            if p.zoom != z { p.zoom = z }
        }
    }
    func turn(to page: Int) {
        guard let document, page > 0, page <= document.pageCount, let target = document.page(at: page-1)
        else { return }
        project?.reading.input(.pdf)
        go(to: target)
        project?.reading.moved(.pdf)
    }
    func stepPage(_ forward: Bool) {
        project?.reading.input(.pdf)
        if forward { goToNextPage(nil) } else { goToPreviousPage(nil) }
        project?.reading.moved(.pdf)
    }
    override func mouseDown(with event: NSEvent) {
        let whereInView = convert(event.locationInWindow, from: nil)
        if let project, event.modifierFlags.contains(.command) || event.clickCount == 2,
            let page = page(for: whereInView, nearest: false), let index = document?.index(for: page)
        {
            let hit = convert(whereInView, to: page)
            project.reading.toSource(from: self, page: index + 1, x: hit.x,
                y: page.bounds(for: .mediaBox).maxY - hit.y, fraction: visibleFraction(at: whereInView))
        } else {
            stack?.surface.clear()
            super.mouseDown(with: event)
        }
    }
}

struct PaperPreview: NSViewRepresentable {
    @ObservedObject var project: Project
    func makeNSView(context: Context) -> PaperStack { PaperStack(project: project) }
    func updateNSView(_ view: PaperStack, context: Context) { view.update(project.lastPDF) }
}

struct AssetViewer: NSViewRepresentable {
    let url: URL
    let revision: Int
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        v.setAccessibilityLabel("Project asset")
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {
        let id = NSUserInterfaceItemIdentifier(url.path + ":" + String(revision))
        guard v.identifier != id else { return }
        v.identifier = id
        for child in v.subviews {
            if let pdf = child as? PaperView { pdf.retire() } else { child.removeFromSuperview() }
        }
        let child: NSView
        if url.pathExtension.lowercased() == "pdf" {
            let pdf = PaperView(frame: v.bounds)
            pdf.configure(nil)
            pdf.load(try? Data(contentsOf: url))
            child = pdf
        } else if let image = NSImage(contentsOf: url) {
            let img = NSImageView(frame: v.bounds)
            img.imageScaling = .scaleProportionallyDown
            img.image = image
            child = img
        } else {
            let label = NSTextField(labelWithString: "Preview unavailable")
            label.frame = v.bounds
            label.alignment = .center
            child = label
        }
        child.autoresizingMask = [.width, .height]
        v.addSubview(child)
    }
}
