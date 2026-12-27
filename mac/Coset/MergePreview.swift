import AppKit
import CosetTypeset
import PDFKit
import SwiftUI

/// A review owns its own compiler, files, and PDF. Even if the open draft
/// has a file by the same name, its bytes are never a preview input.
final class MergePreview: ObservableObject {
    struct Location: Equatable {
        let id = UUID()
        let hit: SyncTeXIndex.Hit
    }
    @Published private(set) var pdf: Data?
    @Published private(set) var location: Location?
    private var navigation: SyncTeXIndex?
    private var pending: (String, Int)?
    @Published private(set) var problem = ""
    @Published private(set) var building = false
    private var generation = 0
    private var job: Task<Void, Never>?
    private var cache = [String: Data]()
    private let queue = DispatchQueue(label: "studio.coset.merge-pdf", qos: .userInitiated)

    func cancel() {
        generation += 1
        job?.cancel()
        job = nil
        cache = [:]
        building = false
        problem = ""
        pdf = nil
        location = nil
        navigation = nil
        pending = nil
    }

    func focus(_ path: String, line: Int) {
        pending = (path, line)
        if !building { reveal() }
    }

    private func reveal() {
        guard let (path, line) = pending, let navigation else { return }
        pending = nil
        let (before, after) = navigation.neighbors(path, line: line)
        if let hit = navigation.jump(path, line: line) ?? after ?? before {
            location = Location(hit: hit)
        }
    }

    @MainActor static func fetch(_ hash: String, from p: Project) async throws -> String {
        let reply: JSON = try await withCheckedThrowingContinuation { next in
            p.service.send(MergeUI.figure(hash)) { next.resume(with: $0) }
        }
        try Task.checkCancellation()
        return reply.str("data")
    }

    @MainActor static func committedFigure(_ hash: String, in review: BranchMerge) async throws -> JSON {
        guard let p = review.project, review.current else { throw CancellationError() }
        let request = MergeUI.figure(hash, from: review.source.id, to: review.target.id, gitToken: review.git.token)
        let reply: JSON = try await withCheckedThrowingContinuation { next in
            p.service.send(request) { next.resume(with: $0) }
        }
        try Task.checkCancellation()
        return reply
    }

    func render(_ p: Project, files: [MergeDocument], master: String?) {
        generation += 1
        let request = generation
        job?.cancel()
        building = true
        problem = ""
        job = Task { @MainActor [weak self, weak p] in
            do {
                try await Task.sleep(nanoseconds: 260_000_000)
                guard let self, let p, self.generation == request else { return }
                var figures = [String: Data]()
                for hash in Set(files.compactMap(\.blob)) {
                    if let saved = self.cache[hash] {
                        figures[hash] = saved
                    } else {
                        let encoded = try await Self.fetch(hash, from: p)
                        let data = try await Task.detached(priority: .userInitiated) {
                            try VersionAsset.decode(encoded, digest: hash)
                        }.value
                        try Task.checkCancellation()
                        figures[hash] = data
                        if self.cache.values.reduce(data.count, { $0 + $1.count }) < 96 * 1024 * 1024 {
                            self.cache[hash] = data
                        }
                    }
                }
                let result: (Data, SyncTeXIndex?) = try await withCheckedThrowingContinuation { next in
                    self.queue.async { [figures] in
                        next.resume(with: Result { try Self.build(files, figures: figures, master: master) })
                    }
                }
                guard self.generation == request else { return }
                self.navigation = result.1
                self.pdf = result.0
                self.building = false
                self.reveal()
            } catch {
                guard let self, self.generation == request else { return }
                self.pdf = nil
                self.problem = error.localizedDescription
                self.building = false
            }
        }
    }

    private static func build(_ files: [MergeDocument], figures: [String: Data], master: String?) throws -> (Data, SyncTeXIndex?) {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("Coset-Merge-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        var source = [String: Data]()
        var assets = [String: String]()
        var seen = Set<String>()
        for file in files {
            let path = file.path
            guard path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains(":") && !$0.contains("\\")
            }), seen.insert(path.lowercased()).inserted else {
                throw CosetError("Two files would use the same path or the path is invalid.")
            }
            if let text = file.text { source[path] = Data(text.utf8) }
            if let hash = file.blob, let data = figures[hash] {
                let url = folder.appendingPathComponent(path)
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .withoutOverwriting)
                assets[path] = hash
            }
        }
        guard let path = [master, "main.tex"].compactMap({ $0 }).first(where: { source[$0] != nil })
            ?? files.first(where: { $0.file.isTeX && $0.text?.contains("\\documentclass") == true })?.path else {
            throw CosetError("No master TeX file in the merged paper.")
        }
        let engine = Typesetter(assetDigest: { $0.cosetHash })
        defer { engine.close() }
        let input = BuildInput(root: folder, master: path, source: source, assets: assets, full: true)
        let result = engine.build(input)
        guard let pdf = result.pdf else {
            if let issue = result.problems.first {
                let location = issue.path.isEmpty ? "" : "\(issue.path), line \(issue.line)\n"
                throw CosetError(location + issue.message)
            }
            throw CosetError("Coset couldn’t typeset this version.")
        }
        return (pdf, result.navigation)
    }
}

struct MergePDFPane: View {
    @ObservedObject var preview: MergePreview
    let provisional: String?
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "doc.richtext")
                Text("Merged PDF").fontWeight(.medium)
                Spacer()
                if preview.building { ProgressView().controlSize(.small) }
            }
            .padding(.horizontal, 14).frame(height: 42)
            Divider()
            if let provisional {
                Text("Unresolved passages use \(provisional).")
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
            }
            if let data = preview.pdf {
                MergePDFView(data: data, location: preview.location)
            } else if preview.building {
                ProgressView("Typesetting…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 9) {
                    Image(systemName: "exclamationmark.triangle").font(.title2)
                    Text(preview.problem).textSelection(.enabled).multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary).padding().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct MergePDFView: NSViewRepresentable {
    let data: Data
    let location: MergePreview.Location?

    func makeNSView(context: Context) -> MergePaper { MergePaper() }
    func updateNSView(_ view: MergePaper, context: Context) {
        view.show(data, at: location)
    }
    static func dismantleNSView(_ view: MergePaper, coordinator: ()) { view.close() }
}

/// A sheet can receive its first PDF before it has a window or a usable
/// viewport. Keep the latest jump until the page is laid out. Bind each
/// document to its own PaperView just as the editor does, with no project,
/// so a private review never participates in linked scrolling.
private final class MergePaper: NSView {
    private var paper: PaperView?
    private var incoming: Data?
    private var pending: MergePreview.Location?
    private var delivered: UUID?
    private var scheduled = false

    func show(_ data: Data, at location: MergePreview.Location?) {
        incoming = data == paper?.displayed ? nil : data
        pending = location?.id == delivered ? nil : location
        schedule()
    }
    func close() {
        incoming = nil
        pending = nil
        paper?.retire()
        paper = nil
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        schedule()
    }
    override func layout() {
        super.layout()
        paper?.frame = bounds
        schedule()
    }

    private var ready: Bool { window != nil && bounds.width > 90 && bounds.height > 1 }

    private func schedule() {
        guard ready, !scheduled, incoming != nil || pending != nil else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in self?.displayPending() }
    }
    private func displayPending() {
        scheduled = false
        guard ready else { return }
        if let data = incoming {
            incoming = nil
            let previous = paper
            let place = previous?.spot(at: 0.5)
            let next = PaperView(frame: bounds)
            next.configure(nil)
            next.setAccessibilityLabel("Merged PDF")
            addSubview(next)
            next.load(data, at: previous?.reading)
            if let place, pending == nil { next.place(place) }
            previous?.retire()
            paper = next
        }
        guard let destination = pending, let paper, paper.window != nil,
            let clip = paper.readingClip, clip.bounds.height > 1 else { return }
        pending = nil
        delivered = destination.id
        paper.layoutSubtreeIfNeeded()
        paper.layoutDocumentView()
        paper.reveal(destination.hit, at: 0.34)
    }
}
