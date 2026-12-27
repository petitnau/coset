import AppKit
import PDFKit
import SwiftUI

/// A search belongs to one paper. Pages, selections and in-flight work
/// belong to the displayed edition, never to a replacement being staged.
final class PaperSearch: NSObject, NSSearchFieldDelegate {
    private weak var project: Project?
    weak var field: NSSearchField?
    private weak var edition: PDFDocument?
    private var request: Task<Void, Never>?
    private var query = ""
    private(set) var hit: PDFSearch.Hit?

    init(_ project: Project) { self.project = project }

    var hasFocus: Bool {
        guard let field, let window = field.window else { return false }
        return window.firstResponder === field
            || field.currentEditor() === window.firstResponder && field.currentEditor() != nil
    }

    func present() {
        guard let p = project, p.lastPDF != nil, !p.switchingBranch else { return }
        if p.layout == .source { p.chooseLayout(.split) }
        guard p.layout != .source else { return }
        p.goToPage = false
        if let selected = p.preview?.currentSelection?.string, !selected.isEmpty,
            selected.utf16.count <= PDFSearch.selectionLimit, hit == nil
        {
            query = selected.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        p.findingPDF = true
        focus()
    }

    fileprivate func focus() {
        guard project?.findingPDF == true, let field, let window = field.window else { return }
        field.stringValue = query
        window.makeFirstResponder(field)
        field.selectText(nil)
    }

    func close(returnFocus: Bool = false, forget: Bool = false) {
        request?.cancel()
        if forget { query = "" }
        if let p = project, p.findingPDF {
            p.findingPDF = false
            if hit != nil { p.preview?.clearSelection() }
            if returnFocus, let pdf = p.preview { pdf.window?.makeFirstResponder(pdf) }
        }
        hit = nil
        edition = nil
    }

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSSearchField else { return }
        change(field.stringValue)
    }

    func change(_ value: String) {
        guard query != value else { return }
        request?.cancel()
        query = value
        hit = nil
        project?.preview?.clearSelection()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch command {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            change(control.stringValue)
            step(backward: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
        case #selector(NSResponder.cancelOperation(_:)):
            close(returnFocus: true)
        default: return false
        }
        return true
    }

    func step(backward: Bool) {
        request?.cancel()
        guard let p = project, p.findingPDF, let view = p.preview, let document = view.document else { return }
        let previous = edition === document && view.currentSelection != nil ? hit : nil
        let near = view.spot(at: 0.5)?.page ?? p.page
        guard
            var search = PDFSearch(
                query, pages: document.pageCount, near: near - 1, previous: previous, backward: backward)
        else { return }
        request = Task { @MainActor [weak self, weak p, weak view] in
            // Yield between pages to keep a long miss cancellable without
            // using a live PDFKit view or its document off the main thread.
            while let index = search.nextPage() {
                guard !Task.isCancelled, let p, let view, p.preview === view, view.document === document,
                    p.findingPDF, let page = document.page(at: index)
                else { return }
                if let text = page.string, let range = search.range(in: text),
                    NSMaxRange(range) <= page.numberOfCharacters, let selection = page.selection(for: range)
                {
                    self?.hit = .init(page: index, range: range)
                    self?.edition = document
                    p.reading.input(.pdf)
                    view.stack?.surface.clear()
                    view.currentSelection = selection
                    let box = selection.bounds(for: page)
                    if box.isFiniteForSearch {
                        view.place(
                            .init(
                                page: index + 1, y: page.bounds(for: .mediaBox).maxY - box.midY,
                                fraction: PDFSearch.position))
                        if let clip = view.readingClip {
                            let rect = clip.convert(view.convert(box, from: page), from: view)
                            if rect.maxX < clip.bounds.minX || rect.minX > clip.bounds.maxX {
                                view.restore(CGPoint(x: rect.midX - clip.bounds.width * 0.5, y: clip.bounds.minY))
                            }
                        }
                    } else {
                        view.go(to: selection)
                    }
                    p.reading.moved(.pdf)
                    return
                }
                await Task.yield()
            }
            guard !Task.isCancelled, let p, let view, p.preview === view, p.findingPDF else { return }
            self?.hit = nil
            view.clearSelection()
            p.notify(PDFSearch.missing)
        }
    }
}

extension CGRect {
    fileprivate var isFiniteForSearch: Bool {
        !isEmpty && !isInfinite && !isNull && midX.isFinite && midY.isFinite
    }
}

private final class PDFQueryField: NSSearchField {
    private var needsInitialFocus = true

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard needsInitialFocus, window != nil else { return }
        // SwiftUI can construct the search bar well before it joins the split view.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.needsInitialFocus, self.window != nil,
                let search = self.delegate as? PaperSearch, search.field === self
            else { return }
            self.needsInitialFocus = false
            search.focus()
        }
    }
}

private struct PaperSearchField: NSViewRepresentable {
    let search: PaperSearch
    func makeNSView(context: Context) -> NSSearchField {
        let field = PDFQueryField()
        field.placeholderString = ReadingUI.searchPDF
        field.setAccessibilityLabel(ReadingUI.searchPDF)
        field.identifier = .init("pdfQuery")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = search
        search.field = field
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {}
}

struct PaperSearchBar: View {
    let search: PaperSearch
    var body: some View {
        HStack(spacing: 2) {
            PaperSearchField(search: search).frame(minWidth: 60, maxWidth: .infinity).padding(.trailing, 4)
            Glyph("chevron.up", PDFSearch.previous + "  ⇧↩", false, 12) { search.step(backward: true) }
            Glyph("chevron.down", PDFSearch.next + "  ↩", false, 12) { search.step(backward: false) }
            Glyph("xmark", PDFSearch.close + "  Esc", false, 12) { search.close(returnFocus: true) }
        }
        .padding(.horizontal, 8).frame(height: 35)
    }
}

extension Project {
    var focusInPDF: Bool {
        if layout == .paper || searchPDF.hasFocus { return true }
        guard let view = window?.firstResponder as? NSView, let preview else { return false }
        return view === preview || view.isDescendant(of: preview)
    }
}
