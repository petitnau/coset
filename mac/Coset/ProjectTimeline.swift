import AppKit
import Foundation
import ImageIO

final class ProjectTimeline: ObservableObject {
    struct Comparison {
        let entry: VersionFile
        let version: String
        let reference: String
        let diff: HistoryDiff
        let seq: Int
        let image: CGImage?
        let referenceImage: CGImage?
        var stamp: String { entry.reference?.revision ?? "" }
        var different: Bool {
            if entry.reference == nil { return true }
            if entry.file.isSource { return !version.utf8.elementsEqual(reference.utf8) }
            return entry.selected?.asset != entry.reference?.asset
        }
    }

    private weak var project: Project?
    private var ticket = 0
    private var generation = ""
    private var through = 0
    private var listing = 0
    private var compareEditsToCurrent = false
    @Published private(set) var details = [Int: [ProjectVersion]]()
    @Published private(set) var readingSteps = Set<Int>()
    private var currentSeq = 0
    private var pendingName: (name: String, heads: [String])?
    private var cached: FileHistory.Proposal?
    @Published private(set) var versions = [ProjectVersion]()
    @Published private(set) var selected: ProjectVersion?
    @Published private(set) var other: ProjectVersion?
    @Published private(set) var files = [VersionFile]()
    @Published private(set) var fileID = ""
    @Published private(set) var comparison: Comparison?
    @Published private(set) var more = false
    @Published private(set) var expanded = false
    @Published private(set) var namedOnly = false
    @Published private(set) var loading = false
    @Published private(set) var applying = false
    @Published private(set) var saved: URL?
    @Published private(set) var problem = ""
    @Published private(set) var notice = ""
    @Published var display = FileHistory.Display.changes
    @Published var chosen = Set<Int>() { didSet { cached = nil } }

    init(project: Project) { self.project = project }

    var newerAvailable: Bool {
        guard let p = project else { return false }
        return (p.shared ? p.sync.int("historyThrough") : p.status.int("seq")) > through
    }
    var changed: Bool {
        guard other == nil, let p = project, let pair = comparison else { return false }
        return (p.file(fileID)?.revision ?? "") != pair.stamp
            || (pair.stamp.isEmpty && p.status.int("seq") > pair.seq)
    }
    var canWrite: Bool {
        guard let p = project else { return false }
        return !p.reviewer && !loading && !applying && p.isConnected && p.unsent == 0 && p.syncError.isEmpty
            && !p.checkoutBlocked && !p.switchingBranch && !p.exporting
    }
    private var actions: HistoryUI.Actions {
        let pair = comparison
        let a = pair?.entry.reference, b = pair?.entry.selected
        return HistoryUI.Actions(
            ready: pair != nil && problem.isEmpty, writable: canWrite, current: other == nil,
            stale: changed, conflicted: a?.conflicted == true || b?.conflicted == true,
            selected: b != nil, different: pair?.different == true,
            sourcePair: a?.isSource == true && b?.isSource == true)
    }
    var canRestoreFile: Bool { actions.restoreFile }
    var canChoose: Bool { actions.choose }
    var canExport: Bool {
        guard let p = project else { return false }
        return selected != nil && !loading && !applying && !p.exporting && p.isConnected
            && !p.switchingBranch && p.unsent == 0
    }
    var proposal: FileHistory.Proposal? {
        guard canChoose, !changed, !chosen.isEmpty, let pair = comparison else { return nil }
        if let cached { return cached }
        let preview = FileHistory.Proposal.prepare(pair.diff, current: pair.reference, chosen: chosen)
        cached = preview
        return preview
    }

    /// Keep a user's comparison stable while new edits arrive. Each selection
    /// invalidates every outstanding read from the previous selection.
    private func read(_ operation: @escaping @MainActor (ProjectTimeline, Int) async throws -> Void) {
        guard !applying else { return }
        ticket += 1
        let request = ticket
        loading = true
        problem = ""
        Task { @MainActor [weak self] in
            guard let self, self.ticket == request else { return }
            do { try await operation(self, request) } catch {
                if self.ticket == request { self.problem = error.localizedDescription }
            }
            if self.ticket == request { self.loading = false }
        }
    }
    @MainActor private func send(_ command: JSON, ticket request: Int) async throws -> JSON {
        guard ticket == request, let p = project, p.timeline === self else { throw CancellationError() }
        let reply: JSON = try await withCheckedThrowingContinuation { next in
            p.service.send(command) { next.resume(with: $0) }
        }
        guard ticket == request, p.timeline === self else { throw CancellationError() }
        return reply
    }

    func filter(named: Bool) {
        guard !applying else { return }
        namedOnly = named
        load()
    }

    func toggleGrouping() {
        guard !applying else { return }
        expanded.toggle()
        load()
    }

    /// Disclosure is a separate read. It must not interrupt a file comparison
    /// or silently switch the selected step to the latest state of a session.
    func toggleMembers(_ group: ProjectVersion) {
        guard !applying, group.count > 1 else { return }
        if let members = details.removeValue(forKey: group.id) {
            if let selected, members.contains(where: { $0.id == selected.id && $0.first == selected.first }) {
                select(group)
            }
        } else {
            details[group.id] = []
            earlierSteps(group)
        }
    }

    func earlierSteps(_ group: ProjectVersion) {
        guard let p = project, !applying, let prior = details[group.id], prior.count < group.count,
              readingSteps.insert(group.id).inserted else { return }
        let epoch = listing
        let before = prior.last?.id ?? (group.id + 1)
        let command: JSON = ["op": "timeline", "expanded": true, "before": before, "generation": generation]
        p.service.send(command) { [weak self] result in
            guard let self, self.listing == epoch, self.project?.timeline === self else { return }
            self.readingSteps.remove(group.id)
            guard self.details[group.id]?.count == prior.count else { return }
            do {
                let more = try result.get().array("versions").map(ProjectVersion.init)
                    .prefix { $0.id >= group.first }
                guard !more.isEmpty, more.count <= group.count - prior.count else {
                    throw CosetError("These edits are unavailable. Refresh versions.")
                }
                self.details[group.id]?.append(contentsOf: more)
            } catch {
                if prior.isEmpty { self.details.removeValue(forKey: group.id) }
                self.problem = error.localizedDescription
            }
        }
    }

    func load(older: Bool = false) {
        guard !applying else { return }
        var packet: JSON = ["op": "timeline", "named": namedOnly, "expanded": expanded, "sessions": true]
        if older, let last = versions.last {
            packet["before"] = last.first
            packet["generation"] = generation
        } else {
            listing += 1
            details.removeAll()
            readingSteps.removeAll()
            versions = []
            saved = nil
            if pendingName == nil { notice = "" }
            more = false
            selected = nil
            other = nil
            resetFiles()
        }
        read { browser, request in
            let response = try await browser.send(packet, ticket: request)
            let rows = response.array("versions").map(ProjectVersion.init)
            browser.versions += rows
            browser.more = response.flag("more")
            guard !older else { return }
            browser.generation = response.str("generation")
            browser.through = response.int("through")
            var focus: ProjectVersion?
            if let pending = browser.pendingName,
                let saved = rows.first(where: { $0.name == pending.name && $0.heads == pending.heads })
            {
                browser.pendingName = nil
                focus = saved
            }
            // Start with a useful comparison instead of the current text twice.
            if focus == nil, !browser.namedOnly, let newest = rows.first, newest.name.isEmpty,
                newest.kind != "edit" || browser.compareEditsToCurrent {
                focus = rows.dropFirst().first
            }
            if let version = focus ?? rows.first { browser.select(version) }
        }
    }

    func historyAdvanced() {
        // Only a pending name can trigger automatic refresh. Never clear a
        // comparison or a selection the writer is currently working on.
        if pendingName != nil && !loading && !applying && newerAvailable && chosen.isEmpty {
            load()
        }
    }

    private func resetFiles() {
        files = []
        comparison = nil
        currentSeq = 0
        display = .changes
        chosen = []
    }

    func select(_ version: ProjectVersion) {
        guard !applying else { return }
        if selected?.id != version.id || selected?.first != version.first {
            saved = nil
            if pendingName == nil { notice = "" }
        }
        selected = version
        // Explicit comparisons with a particular version stay pinned. A
        // session baseline, in contrast, travels with the selected edit.
        if let other, other.kind != "before", other.id != version.id {
            readComparison(with: other)
        } else {
            let previous = version.kind == "merge" || (version.kind == "edit" && !compareEditsToCurrent)
            readComparison(with: previous ? version.previous : nil)
        }
    }

    var comparingPrevious: Bool {
        guard let selected, let other else { return false }
        return other.kind == "before" && other.id == -selected.id
    }

    func compare(with version: ProjectVersion?) {
        guard !applying else { return }
        if selected?.kind == "edit" { compareEditsToCurrent = version == nil }
        readComparison(with: version)
    }

    private func readComparison(with version: ProjectVersion?) {
        guard let selected, !applying else { return }
        other = version
        resetFiles()
        read { browser, request in
            let before = try await browser.send(browser.query("versionFiles", selected), ticket: request)
            let packet = version.map { browser.query("versionFiles", $0) } ?? ["op": "files"]
            let after = try await browser.send(packet, ticket: request)
            browser.currentSeq = after.int("seq")
            let old = Dictionary(
                uniqueKeysWithValues: before.array("files")
                    .map {
                        let item = ProjectFile($0)
                        return (item.id, item)
                    })
            let new = Dictionary(
                uniqueKeysWithValues: after.array("files")
                    .map {
                        let item = ProjectFile($0)
                        return (item.id, item)
                    })
            let rows = Set(old.keys).union(new.keys)
                .map {
                    VersionFile(id: $0, selected: old[$0], reference: new[$0])
                }
                .sorted {
                    if $0.changed != $1.changed { return $0.changed }
                    return $0.file.path.localizedStandardCompare($1.file.path) == .orderedAscending
                }
            browser.files = rows
            let active = browser.project?.activeID
            let preferred =
                rows.first { $0.id == browser.fileID && $0.changed }
                ?? rows.first { $0.id == active && $0.changed }
                ?? rows.first { $0.changed && $0.selected != nil }
                ?? rows.first { $0.changed }
                ?? rows.first { $0.id == active }
                ?? rows.first
            if let item = preferred { browser.open(item) }
        }
    }

    private func query(_ operation: String, _ version: ProjectVersion) -> JSON {
        HistoryUI.query(operation, generation: generation, heads: version.heads)
    }

    @MainActor private func source(_ file: ProjectFile?, version: ProjectVersion?, request: Int) async throws
        -> String
    {
        guard let file, file.isSource else { return "" }
        var packet = version.map { query("versionFile", $0) } ?? ["op": "text"]
        packet["id"] = file.id
        let result = try await send(packet, ticket: request)
        guard let text = result["text"] as? String else { throw CosetError("This version is unavailable.") }
        guard version != nil || result.str("stamp") == file.revision else {
            throw CosetError("The file changed during review. Compare it again.")
        }
        return text
    }

    @MainActor private func image(_ file: ProjectFile?, version: ProjectVersion?, request: Int) async -> CGImage? {
        guard let file, !file.isSource,
            ["pdf", "jpg", "jpeg", "png", "gif", "webp", "tiff", "tif"].contains(file.ext)
        else { return nil }
        var packet = version.map { query("versionAsset", $0) } ?? ["op": "versionAsset"]
        packet["id"] = file.id
        packet["hash"] = file.asset
        guard let answer = try? await send(packet, ticket: request),
            let encoded = answer["data"] as? String
        else { return nil }
        return
            await Task.detached(priority: .userInitiated) {
                Self.thumbnail(encoded, file: file)
            }
            .value
    }

    /// Render once, off the editing thread. Never open a live project path
    /// to preview an old figure, even when its filename is still in use.
    static func thumbnail(_ encoded: String, file: ProjectFile) -> CGImage? {
        guard let data = try? VersionAsset.decode(encoded, digest: file.asset) else { return nil }
        if file.ext != "pdf" {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }
        guard let provider = CGDataProvider(data: data as CFData), let doc = CGPDFDocument(provider),
            let page = doc.page(at: 1)
        else { return nil }
        let box = page.getBoxRect(.cropBox)
        guard box.width.isFinite, box.height.isFinite, box.width > 0, box.height > 0 else { return nil }
        let sideways = page.rotationAngle % 180 != 0
        let longest = max(box.width, box.height)
        let width = max(1, Int((sideways ? box.height : box.width) / longest * 1024))
        let height = max(1, Int((sideways ? box.width : box.height) / longest * 1024))
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(canvas)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: canvas, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(page)
        return context.makeImage()
    }

    func open(_ item: VersionFile) {
        guard let selected, !applying else { return }
        comparison = nil
        chosen = []
        fileID = item.id
        display = item.selected == nil ? .current : item.reference == nil ? .version : .changes
        read { browser, request in
            let previous = try await browser.source(item.selected, version: selected, request: request)
            let reference = try await browser.source(item.reference, version: browser.other, request: request)
            let diff =
                await Task.detached(priority: .userInitiated) {
                    HistoryDiff(current: reference, selected: previous)
                }
                .value
            guard browser.ticket == request else { return }
            let preview = await browser.image(item.selected, version: selected, request: request)
            let referenceImage: CGImage?
            if item.reference?.asset == item.selected?.asset {
                referenceImage = preview
            } else {
                referenceImage = await browser.image(item.reference, version: browser.other, request: request)
            }
            guard browser.ticket == request else { return }
            browser.comparison = Comparison(
                entry: item, version: previous, reference: reference,
                diff: diff, seq: browser.currentSeq,
                image: preview, referenceImage: referenceImage)
        }
    }

    var latestMerge: Bool {
        guard let selected else { return false }
        return HistoryUI.canRevertMerge(
            merge: selected.kind == "merge", singleHead: selected.heads.count == 1, hasPrior: !selected.prior.isEmpty,
            latest: selected.id == versions.first?.id && !newerAvailable && !namedOnly,
            comparingPrevious: comparingPrevious, changedFiles: selected.fileCount > 0)
    }
    func revertMerge() {
        guard let p = project, let selected, latestMerge, canWrite else { return }
        applying = true
        p.service.send(["op": "revertMerge", "version": selected.heads, "prior": selected.prior]) { [weak self] answer in
            guard let self, let project = self.project else { return }
            self.applying = false
            do {
                let result = try answer.get()
                project.flushDeferred()
                if project.timeline === self { project.sheet = nil }
                if result.str("warning").isEmpty { project.notify("Reverted the merge from \(selected.name)") }
                else { project.issue = result.str("warning") }
            } catch { self.problem = error.localizedDescription }
        }
    }

    func restore(whole: Bool) {
        guard let p = project, let pair = comparison, let selected, canRestoreFile else { return }
        let target = HistoryUI.Target(file: fileID, sequence: pair.seq, stamp: pair.stamp)
        let packet: JSON
        if whole {
            packet = target.fileVersion(selected.heads)
        } else {
            guard actions.restoreSelection, let proposal else { return }
            packet = target.selection(proposal.packet)
        }
        applying = true
        p.service.send(packet) { [weak self] answer in
            guard let self, let project = self.project else { return }
            self.applying = false
            do {
                _ = try answer.get()
                project.flushDeferred()
                if project.timeline === self { project.sheet = nil }
                project.notify(whole ? "Restored the file as a new version." : "Restored the selected changes.")
            } catch { self.problem = error.localizedDescription }
        }
    }

    func name(_ title: String, current: Bool = false) {
        guard let p = project, canWrite else { return }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var packet: JSON = ["op": "nameVersion", "name": name]
        if !current {
            guard let selected else { return }
            packet["version"] = selected.heads
        }
        applying = true
        p.service.send(packet) { [weak self] answer in
            guard let self, let project = self.project else { return }
            self.applying = false
            do {
                let result = try answer.get()
                self.pendingName = (name, result["version"] as? [String] ?? [])
                self.notice = project.shared ? "Name saved on this Mac. It will appear after sync." : ""
                self.load()
            } catch { self.problem = error.localizedDescription }
        }
    }

    func exportProblem(_ error: Error) { problem = error.localizedDescription }
    func exportPaper() {
        guard let p = project, let selected, canExport else { return }
        p.exportPaper(version: query("stagePaper", selected))
    }

    func export() {
        guard let p = project, let selected, canExport else { return }
        applying = true
        p.service.send(query("exportVersion", selected)) { [weak self] answer in
            guard let self else { return }
            self.applying = false
            do {
                let value = try answer.get()
                guard !value.str("folder").isEmpty else { throw CosetError("The copy is unavailable.") }
                self.saved = URL(fileURLWithPath: value.str("folder"), isDirectory: true)
                self.notice =
                    "Saved a private folder with \(value.int("count")) file\(value.int("count") == 1 ? "" : "s")."
            } catch { self.problem = error.localizedDescription }
        }
    }
}
