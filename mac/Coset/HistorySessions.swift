import SwiftUI

struct HistoryDay: View {
    let date: Date?
    init(_ date: Date?) { self.date = date }
    var body: some View {
        Text(HistoryTime.day(date)).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.leading, 7).padding(.top, 8).padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }
}

extension ChangeAuthor {
    func historyLabel(shared: Bool) -> String {
        if !shared && username.isEmpty && uploader.isEmpty { return "This Mac" }
        return label
    }

    func historyColor(shared: Bool) -> Color {
        if !shared && username.isEmpty && uploader.isEmpty { return .primary }
        return Color(nsColor: ink)
    }
}

/// Read the endpoints of visible sessions one at a time. This uses exactly
/// the same line diff as the inspector, without loading every intermediate
/// version, retaining old drafts, or queueing a page of reads in the service.
@MainActor final class SessionChanges: ObservableObject {
    struct Total: Equatable {
        let added: Int
        let removed: Int
    }
    struct Request: Hashable {
        let file: String
        let branch: String
        let before: Int
        let after: Int
    }
    @Published private(set) var totals: [Request: Total] = [:]
    private var waiting: [Request] = []
    private var active: Request?
    private var scheduled = false
    private var unavailable = Set<Request>()

    func enqueue(_ request: Request, project: Project) {
        guard request != active, totals[request] == nil, !unavailable.contains(request),
            !waiting.contains(request)
        else { return }
        waiting.append(request)
        guard !scheduled else { return }
        scheduled = true
        Task { [weak self, weak project] in
            // Do no work for rows just scrolled past.
            try? await Task.sleep(for: .milliseconds(130))
            guard let self, let project else { return }
            await self.drain(project)
        }
    }

    func cancel(_ request: Request) {
        waiting.removeAll { $0 == request }
    }

    private func drain(_ p: Project) async {
        defer {
            active = nil
            scheduled = false
        }
        var previous: (Request, String)?
        while !waiting.isEmpty {
            let item = waiting.removeFirst()
            active = item
            guard p.isConnected, !p.switchingBranch, p.liveID == item.branch else { continue }
            do {
                let after: String
                if let (prior, body) = previous, prior.branch == item.branch, prior.file == item.file,
                    prior.before == item.after
                {
                    after = body
                } else {
                    after = try await source(item.after, request: item, project: p)
                }
                let before = try await source(item.before, request: item, project: p)
                previous = (item, before)
                let total =
                    await Task.detached(priority: .utility) { () -> Total? in
                        let diff = HistoryDiff(current: before, selected: after)
                        guard !diff.tooLarge else { return nil }
                        return Total(added: diff.additions, removed: diff.deletions)
                    }
                    .value
                if let total { totals[item] = total } else { unavailable.insert(item) }
            } catch {
                // Optional detail. Opening a version always does its own read
                // and reports a failure there if it is still unavailable.
                continue
            }
        }
    }

    private func source(_ seq: Int, request: Request, project p: Project) async throws -> String {
        guard p.liveID == request.branch, !p.switchingBranch, p.isConnected else { throw CancellationError() }
        let response: JSON = try await withCheckedThrowingContinuation { next in
            p.service.send(["op": "revision", "id": request.file, "revision": seq]) { next.resume(with: $0) }
        }
        guard p.liveID == request.branch, response.int("revision") == seq, let source = response["text"] as? String
        else { throw CancellationError() }
        return source
    }
}

struct HistoryTotals: View {
    @ObservedObject var changes: SessionChanges
    let project: Project
    let request: SessionChanges.Request

    var body: some View {
        HStack(spacing: 4) {
            if let total = changes.totals[request] {
                if total.removed > 0 { Text("−\(total.removed)").foregroundStyle(Paint.alert) }
                if total.added > 0 { Text("+\(total.added)").foregroundStyle(Paint.accent) }
            }
        }
        .font(.system(size: 11, weight: .medium)).monospacedDigit()
        .fixedSize()
        .help("Lines removed and added over this session")
        .onAppear { changes.enqueue(request, project: project) }
        .onDisappear { changes.cancel(request) }
        .id(request)
    }
}
