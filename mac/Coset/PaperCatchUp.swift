import AppKit
import SwiftUI

/// A private reading point. Sequence numbers are for display only. In
/// particular, the last named milestone need not be the latest paper.
final class PaperCatchUp: ObservableObject {
    typealias Point = ReviewPoint
    typealias Item = ReviewFile

    struct Pair {
        let item: Item
        let old: String
        let new: String
        let diff: HistoryDiff
        let passages: [Int: String]
        var before: CGImage?
        var after: CGImage?

        /// Both lists are sorted in approved-source order. Walk them once,
        /// translating past earlier proposals and skipping covered passages.
        /// Neither an outdated approved file nor a pending alternative can
        /// silently redirect the reader to different text.
        func destinations(in p: Project) -> [Int: NSRange] {
            guard let file = item.after, file.isSource, p.sources[file.id]?.sameSource(as: new) == true
            else { return [:] }
            let projection = p.projection(file.id)
            if let projection, !projection.original.sameSource(as: new) { return [:] }
            let spans = projection?.spans ?? []
            var destinations = [Int: NSRange]()
            var i = 0, shift = 0
            for (change, range) in zip(diff.changes, diff.afterHighlights) {
                while i < spans.count, NSMaxRange(spans[i].original) <= range.location {
                    shift += spans[i].shown.length - spans[i].original.length
                    i += 1
                }
                if i < spans.count, spans[i].original.location < NSMaxRange(range) { continue }
                destinations[change.id] = NSRange(location: range.location + shift, length: range.length)
            }
            return destinations
        }
    }

    private weak var project: Project?
    let storageKey: String
    private var ticket = 0
    private var fileTicket = 0
    private var saved: Data?
    @Published private(set) var from: Point?
    @Published private(set) var through: Point?
    @Published private(set) var files = [Item]()
    @Published private(set) var conversations = [Suggestion]()
    @Published private(set) var unread = Set<String>()
    @Published private(set) var selected = ""
    @Published private(set) var pair: Pair?
    @Published private(set) var versions = [ProjectVersion]()
    @Published private(set) var more = false
    @Published private(set) var busy = false
    @Published private(set) var marking = false
    @Published private(set) var problem = ""
    @Published private(set) var loadError = ""
    @Published private(set) var needsStart = false
    @Published private(set) var changeStart = false

    static func scope(_ p: Project) -> String {
        let room = p.sync.str("room")
        let identity = [p.sync.str("username"), room.isEmpty ? p.key : room, p.liveID]
        return "review.point.v1." + Data(identity.joined(separator: "/").utf8).cosetHash
    }

    init(_ p: Project) {
        project = p
        storageKey = Self.scope(p)
        saved = p.defaults.data(forKey: storageKey)
        if let saved {
            from = try? JSONDecoder().decode(Point.self, from: saved)
            needsStart = from == nil
        }
    }

    var newer: Bool {
        guard let p = project, let through else { return false }
        let position = p.shared ? p.sync.int("historyThrough") : p.status.int("seq")
        return position > through.through
    }
    var selectedFile: Item? { files.first { $0.id == selected } }

    @MainActor private func send(_ value: JSON, ticket number: Int) async throws -> JSON {
        guard let p = project, p.catchUp === self, Self.scope(p) == storageKey, ticket == number else {
            throw CancellationError()
        }
        let response: JSON = try await withCheckedThrowingContinuation { next in
            p.service.send(value) { next.resume(with: $0) }
        }
        guard p.catchUp === self, ticket == number, Self.scope(p) == storageKey else {
            throw CosetError("The paper changed. Reopen Since Last Review.")
        }
        return response
    }

    func refresh() {
        guard let p = project, !marking else { return }
        ticket += 1
        let number = ticket
        let base = from
        let previous = selected
        selected = ""
        fileTicket += 1
        problem = ""
        pair = nil
        loadError = ""
        through = nil
        busy = true
        files = []
        versions = []
        more = false
        let order = p.references.index?.order ?? p.files.map(\.id)
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        unread = p.unreadReviewIDs
        conversations = p.suggestions.filter {
            ($0.pending && !$0.isComment) || unread.contains($0.id)
        }.sorted { a, b in
            let i = rank[a.anchor.file] ?? Int.max
            let j = rank[b.anchor.file] ?? Int.max
            return i == j ? a.lastActivity > b.lastActivity : i < j
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var query: JSON = ["op": "reviewPoint"]
                if let base {
                    query["generation"] = base.generation
                    query["version"] = base.heads
                }
                let response = try await self.send(query, ticket: number)
                self.through = try Point(response)
                self.files = response.array("files").compactMap(Item.init).sorted { a, b in
                    let i = rank[a.id] ?? Int.max
                    let j = rank[b.id] ?? Int.max
                    return i == j ? a.file.path < b.file.path : i < j
                }
                self.busy = false
                if let row = self.files.first(where: { $0.id == previous }) ?? self.files.first {
                    self.choose(row)
                }
                if base == nil { self.loadVersions() }
            } catch {
                guard self.ticket == number else { return }
                self.problem = error.localizedDescription
                self.needsStart = base != nil
                self.busy = false
            }
        }
    }

    func chooseStart(_ version: ProjectVersion?) {
        guard !marking else { return }
        if let version, let through {
            from = Point(version, generation: through.generation)
        } else { from = nil }
        needsStart = false
        changeStart = false
        refresh()
    }

    func pickAnother() {
        changeStart.toggle()
        if changeStart, versions.isEmpty { loadVersions() }
    }

    func loadVersions() {
        guard let through, !busy else { return }
        busy = true
        let number = ticket
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { if self.ticket == number { self.busy = false } }
            do {
                var request: JSON = [
                    "op": "timeline", "generation": through.generation, "sessions": true,
                    "before": self.versions.last?.first ?? (through.sequence + 1),
                ]
                if self.versions.isEmpty { request["expanded"] = false }
                let page = try await self.send(request, ticket: number)
                self.versions.append(contentsOf: page.array("versions").map(ProjectVersion.init))
                self.more = page.flag("more")
            } catch {
                if self.ticket == number { self.problem = error.localizedDescription }
            }
        }
    }

    func mark() {
        guard let p = project, let through, !busy, !marking, !needsStart, !changeStart,
            loadError.isEmpty, selected.isEmpty || pair != nil else { return }
        let number = ticket
        marking = true
        Task { @MainActor in
            defer { self.marking = false }
            do {
                // Validate that this *exact* immutable version still belongs
                // to the current history. Never use a newer tip on arrival.
                _ = try await self.send([
                    "op": "versionFiles", "generation": through.generation, "version": through.heads,
                ], ticket: number)
                guard p.defaults.data(forKey: self.storageKey) == self.saved else {
                    throw CosetError("The review point moved in another window. Reopen Since Last Review.")
                }
                let bytes = try JSONEncoder().encode(through)
                p.defaults.set(bytes, forKey: self.storageKey)
                guard p.defaults.data(forKey: self.storageKey) == bytes else {
                    throw CosetError("Couldn’t save your review point on this Mac.")
                }
                p.sheet = nil
                p.notify("Reviewed through version #\(through.sequence)")
            } catch {
                self.problem = error.localizedDescription
            }
        }
    }

    func choose(_ item: Item) {
        guard let from, let through else { return }
        pair = nil
        selected = item.id
        loadError = ""
        fileTicket += 1
        let request = fileTicket
        let number = ticket
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                func read(_ file: ProjectFile?, _ point: Point) async throws -> (String, CGImage?) {
                    guard let file else { return ("", nil) }
                    guard self.fileTicket == request else { throw CancellationError() }
                    let data = try await self.send([
                        "op": file.isSource ? "versionFile" : "versionAsset",
                        "id": file.id, "version": point.heads, "generation": point.generation, "hash": file.asset,
                    ], ticket: number)
                    if file.isSource { return (data.str("text"), nil) }
                    let encoded = data.str("data")
                    return ("", await Task.detached {
                        ProjectTimeline.thumbnail(encoded, file: file)
                    }.value)
                }
                let old = try await read(item.before, from)
                let new = try await read(item.after, through)
                let pair = await Task.detached {
                    let diff = HistoryDiff(current: old.0, selected: new.0)
                    let passages = diff.passages(file: item.file, before: old.0, after: new.0)
                    return Pair(item: item, old: old.0, new: new.0, diff: diff,
                                passages: passages, before: old.1, after: new.1)
                }.value
                guard request == self.fileTicket else { return }
                self.pair = pair
            } catch {
                if request == self.fileTicket { self.loadError = error.localizedDescription }
            }
        }
    }

    func history(_ item: Item) {
        guard let p = project, p.catchUp === self, Self.scope(p) == storageKey, !marking else { return }
        p.sheet = nil
        DispatchQueue.main.async { [weak p] in
            guard let p, self.storageKey == Self.scope(p), !p.switchingBranch else { return }
            if p.file(item.id)?.isSource == true { p.showHistory(item.id) }
            else { p.showProjectHistory() }
        }
    }

    func visit(_ row: Suggestion) {
        guard let p = project, p.catchUp === self, Self.scope(p) == storageKey else { return }
        guard let live = p.suggestions.first(where: { $0.id == row.id }), live == row else {
            problem = "This discussion changed. Refresh to see the latest replies."
            return
        }
        p.sheet = nil
        DispatchQueue.main.async { [weak p] in
            guard let p, self.storageKey == Self.scope(p), p.suggestions.contains(live) else { return }
            p.references.rememberPosition()
            p.showSuggestion(live)
        }
    }

    func visit(_ change: HistoryDiff.Change) {
        guard let p = project, p.catchUp === self, let pair, let file = pair.item.after,
            Self.scope(p) == storageKey, pair.destinations(in: p)[change.id] != nil
        else {
            problem = "This passage changed. Review the current file before jumping."
            return
        }
        p.sheet = nil
        DispatchQueue.main.async { [weak p] in
            guard let p, Self.scope(p) == self.storageKey, pair.destinations(in: p)[change.id] != nil
            else { return }
            p.references.rememberPosition()
            p.visitFile(file.id, remember: false)
            p.withSourceEditor(file.id) { editor in
                guard let range = pair.destinations(in: p)[change.id], let visible = p.visibleSource(file.id),
                    editor.string.sameSource(as: visible) else { return }
                editor.showRange(range, select: true)
            }
        }
    }
}
