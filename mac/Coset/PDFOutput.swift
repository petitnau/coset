import AppKit
import PDFKit

enum PDFAction: String {
    case copy = "Copy"
    case printPDF = "Print"
    case share = "Share"
}

extension Project {
    var pdfFileName: String {
        let stem = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return (stem.isEmpty ? "Paper" : stem) + ".pdf"
    }

    @MainActor func outputPDF(_ action: PDFAction) {
        guard !exporting, !switchingBranch, let window, window.attachedSheet == nil,
            let plan = ReviewExport(self)
        else { return }
        let render: (PDFEdition) -> Void = { [weak self] edition in
            self?
                .preparePDF(plan.input(edition)) { [weak self] data in
                    self?.deliverPDF(data, for: action)
                }
        }
        guard plan.hasEdits else {
            render(.original)
            return
        }
        let prompt = NSAlert()
        prompt.messageText = action.rawValue + " PDF"
        prompt.informativeText =
            plan.proposed == nil
            ? "Only the original is available. All pending edits are held for review."
            : "The original contains approved text. "
                + (plan.held == 0
                    ? "The proposed PDF includes pending edits."
                    : "The proposed PDF excludes \(plan.held) held for review.")
        prompt.addButton(withTitle: action.rawValue + " Original")
        if plan.proposed != nil { prompt.addButton(withTitle: action.rawValue + " Proposed") }
        prompt.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        prompt.beginSheetModal(for: window) { answer in
            if answer == .alertFirstButtonReturn { render(.original) }
            if answer == .alertSecondButtonReturn, plan.proposed != nil { render(.proposed) }
        }
    }

    @MainActor private func deliverPDF(_ data: Data, for action: PDFAction) {
        guard let window, window.isVisible, let view = window.contentView else { return }
        switch action {
        case .copy:
            NSPasteboard.general.clearContents()
            notify(NSPasteboard.general.setData(data, forType: .pdf) ? "PDF copied" : "Couldn’t copy the PDF")
        case .printPDF:
            guard
                let operation = PDFDocument(data: data)?
                    .printOperation(
                        for: .shared, scalingMode: .pageScaleToFit, autoRotate: true)
            else {
                error(CosetError("Couldn’t prepare this PDF for printing."))
                return
            }
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        case .share:
            do { try PDFShare.show(data, named: pdfFileName, from: view) } catch { self.error(error) }
        }
    }
}

/// Keep each handoff alive until the share service finishes or the user cancels.
/// The file never enters the working folder, project history or sync service.
@MainActor
private final class PDFShare: NSObject, @preconcurrency NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private static var pending = Set<PDFShare>()
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("Coset-PDF-" + UUID().uuidString, isDirectory: true)
    private var picker: NSSharingServicePicker?

    static func show(_ pdf: Data, named name: String, from view: NSView) throws {
        let handoff = PDFShare()
        try FileManager.default.createDirectory(
            at: handoff.directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let file = handoff.directory.appendingPathComponent(name)
        do { try pdf.write(to: file, options: .atomic) } catch {
            handoff.finish()
            throw error
        }
        let picker = NSSharingServicePicker(items: [file])
        handoff.picker = picker
        picker.delegate = handoff
        pending.insert(handoff)
        picker.show(
            relativeTo: NSRect(
                x: view.bounds.width - 45, y: view.isFlipped ? 1 : view.bounds.height - 2,
                width: 24, height: 2), of: view, preferredEdge: .minY)
    }

    func sharingServicePicker(_ picker: NSSharingServicePicker, delegateFor sharingService: NSSharingService)
        -> NSSharingServiceDelegate?
    { self }

    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        if service == nil { finish() }
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish() }
    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: Error) {
        finish()
    }
    private func finish() {
        try? FileManager.default.removeItem(at: directory)
        Self.pending.remove(self)
    }
}
