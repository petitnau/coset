import AppKit

extension Project {
    var externalChanges: [FileRevision] {
        reviews.filter(\.external).sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    func heldAsset(_ file: ProjectFile) -> URL? {
        guard !file.isSource, !status.array("reviews").isEmpty,
            externalChanges.contains(where: {
                $0.fileID == file.id || $0.path == file.path || $0.originalPath == file.path
            }) else { return nil }
        return state?.appendingPathComponent("LiveAssets").appendingPathComponent(file.asset)
    }
}

final class ExternalReview: ObservableObject {
    enum Display: String, CaseIterable { case changes = "Changes", live = "Live", outside = "External", result = "Result" }
    typealias Decision = OutsideReviewUI.Decision
    struct Comparison {
        let row: FileRevision
        let liveFile: ProjectFile?
        let version: [String]
        let live: String
        let outside: String
        let diff: HistoryDiff
        let save: [JSON]
        let passages: [Int: String]
        let oldImage: CGImage?
        let newImage: CGImage?
        let size: Int
        var selectable: Bool {
            !row.deleted && !row.asset && liveFile?.isSource == true && !save.isEmpty
        }
        var requiresWholeFile: Bool { diff.tooLarge || (!diff.changes.isEmpty && save.isEmpty) }
        var fileChoice: ExternalFileChoice { ExternalFileChoice(row: row, live: liveFile) }
        var wholeTitle: String { fileChoice.adopt }
    }

    private weak var project: Project?
    private var ticket = 0
    private let branch: String
    @Published private(set) var row: FileRevision?
    @Published private(set) var comparison: Comparison?
    @Published private(set) var busy = false
    @Published private(set) var resolving = false
    @Published private(set) var problem = ""
    @Published var display: Display = .changes
    @Published private(set) var choosing = false
    @Published var chosen = Set<Int>() { didSet { cached = nil } }
    @Published var rename = false
    private var cached: FileHistory.Proposal?

    init(_ p: Project) {
        project = p
        branch = p.liveID
    }

    var proposal: FileHistory.Proposal? {
        guard let pair = comparison, !chosen.isEmpty else { return nil }
        if let cached { return cached }
        let value = FileHistory.Proposal.prepare(pair.diff, current: pair.live, chosen: chosen)
        cached = value
        return value
    }

    var changedOnDisk: Bool {
        guard let p = project, let row else { return false }
        return !p.externalChanges.contains { $0.token == row.token }
    }

    func chooseChanges(_ value: Bool) {
        guard comparison?.selectable == true, !resolving else { return }
        display = .changes
        choosing = value
    }

    var changedLive: Bool {
        guard let p = project, let pair = comparison else { return false }
        if let f = pair.liveFile {
            return p.file(f.id)?.path != f.path || (f.isSource
                ? p.sources[f.id]?.sameSource(as: pair.live) != true : p.file(f.id)?.asset != f.asset)
        }
        return p.byPath(pair.row.path) != nil
    }

    func refresh() {
        guard let p = project, p.externalReview === self, p.liveID == branch, !resolving else { return }
        let rows = p.externalChanges
        if let next = rows.first(where: { $0.fileID == row?.fileID }) ?? rows.first {
            compare(next)
        } else {
            p.sheet = nil
        }
    }

    func compare(_ row: FileRevision) {
        guard let p = project, p.liveID == branch, p.externalReview === self, !resolving else { return }
        ticket += 1
        let request = ticket
        self.row = row
        busy = true
        comparison = nil
        problem = ""
        display = .changes
        choosing = false
        rename = row.renamed && !p.reviewer
        chosen = []
        p.service.send(["op": "compareExternal", "id": row.fileID, "review": row.token]) {
            [weak self, weak p] response in
            guard let self, let p, self.ticket == request, p.externalReview === self, p.liveID == self.branch else { return }
            do {
                let value = try response.get()
                guard value.str("id") == row.fileID, value.str("token") == row.token else {
                    throw CosetError("The external file was saved again. Compare the latest copy.")
                }
                let file = (value["file"] as? JSON).map(ProjectFile.init)
                let current = value.str("live")
                let outside = value.str("externalText")
                let heads = value["version"] as? [String] ?? []
                let url = file.flatMap { p.heldAsset($0) }
                let preview = value.str("preview")
                let hash = value.str("hash")
                let size = value.int("size")
                DispatchQueue.global(qos: .userInitiated).async {
                    let diff = HistoryDiff(current: current, selected: outside)
                    let save: [JSON] = !row.deleted && !row.asset && file?.isSource == true
                        ? OutsideReviewUI.savePacket(diff, live: current, outside: outside) : []
                    var before: CGImage?
                    var after: CGImage?
                    if row.asset {
                        if let file, let url, let data = try? Data(contentsOf: url), data.count <= 8 * 1024 * 1024 {
                            before = ProjectTimeline.thumbnail(data.base64EncodedString(), file: file)
                        }
                        if !preview.isEmpty {
                            after = ProjectTimeline.thumbnail(preview, file: ProjectFile([
                                "id": row.fileID, "path": row.path, "blob": hash,
                            ]))
                        }
                    }
                    let passages = file.map { diff.passages(file: $0, before: current, after: outside) } ?? [:]
                    let pair = Comparison(row: row, liveFile: file, version: heads, live: current,
                                          outside: outside, diff: diff, save: save, passages: passages,
                                          oldImage: before, newImage: after, size: size)
                    DispatchQueue.main.async { [weak self, weak p] in
                        guard let self, let p, self.ticket == request, p.externalReview === self else { return }
                        self.busy = false
                        self.comparison = pair
                        if !pair.selectable && !row.asset { self.display = row.deleted ? .live : .outside }
                    }
                }
            } catch {
                self.busy = false
                self.problem = error.localizedDescription
            }
        }
    }

    func actions(_ pair: Comparison) -> OutsideReviewUI {
        let ready = project.map {
            $0.canReviewOutside && $0.externalReview === self && $0.liveID == branch && $0.unsent == 0
        } ?? false
        return OutsideReviewUI(
            choice: pair.fileChoice,
            current: ready && !busy && !resolving && !changedOnDisk && pair.row.token == row?.token,
            reviewer: project?.reviewer ?? true, changedLive: changedLive, partial: pair.selectable,
            tooLarge: pair.requiresWholeFile, hasSelection: choosing && proposal != nil,
            wantsRename: rename, choosing: choosing)
    }

    func resolve(_ decision: Decision) {
        guard let p = project, let pair = comparison else { return }
        guard let command = actions(pair).command(
            decision, version: pair.version, selection: choosing ? (proposal?.packet ?? []) : [], save: pair.save)
        else {
            if changedOnDisk || changedLive { problem = "Compare again before changing this file." }
            return
        }
        resolving = true
        problem = ""
        p.service.send(command) { [weak self, weak p] response in
            guard let self, let p, p.externalReview === self, p.liveID == self.branch else { return }
            self.resolving = false
            do {
                let value = try response.get()
                let warning = value.str("warning")
                p.git.refresh()
                if !warning.isEmpty {
                    p.sheet = nil
                    p.issue = warning
                } else if let next = p.externalChanges.first(where: { $0.token != pair.row.token }) {
                    self.compare(next)
                } else {
                    p.sheet = nil
                    if decision == .suggest { p.notify("Suggestions added") }
                }
            } catch {
                self.problem = error.localizedDescription
            }
        }
    }
}
