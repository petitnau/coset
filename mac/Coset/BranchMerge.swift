import Foundation
#if canImport(AppKit)
import AppKit
import SwiftUI
#endif

struct MergeDocument {
    let path: String
    var text: String?
    let blob: String?

    init?(_ value: JSON) {
        guard let path = value["path"] as? String else { return nil }
        self.path = path
        text = value["text"] as? String
        blob = value["blob"] as? String
    }
    var file: ProjectFile { ProjectFile(["path": path, "blob": blob ?? ""]) }
}

enum MergeChoice: Equatable {
    case ours, theirs, draft(String), edit(String)
    var confirmed: Bool {
        if case .draft = self { return false }
        return true
    }
    var packet: JSON {
        switch self {
        case .ours: return ["choice": "ours"]
        case .theirs: return ["choice": "theirs"]
        case .draft: return [:]
        case .edit(let text): return ["choice": "edit", "text": text]
        }
    }
}

struct MergePart: Identifiable {
    let id: String
    let line: Int
    let base: String
    let ours: String
    let theirs: String
    let fixed: String?

    init(_ data: JSON) {
        id = data.str("key")
        line = data.int("line")
        base = data.str("base")
        ours = data.str("ours")
        theirs = data.str("theirs")
        fixed = data["text"] as? String
    }
    func resolved(_ choice: MergeChoice?) -> String {
        if let fixed { return fixed }
        switch choice {
        case .ours, nil: return ours
        case .theirs: return theirs
        case .edit(let text), .draft(let text): return text
        }
    }
}

struct MergeFile: Identifiable {
    let id: String
    let path: String
    let base: MergeDocument?
    let ours: MergeDocument?
    let theirs: MergeDocument?
    let result: MergeDocument?
    let fileKey: String?
    let parts: [MergePart]
    var conflicts: [MergePart] { parts.filter { $0.fixed == nil } }
    var keys: [String] { fileKey.map { [$0] } ?? conflicts.map(\.id) }
    var isConflict: Bool { fileKey != nil || !parts.isEmpty }
    var asset: Bool { ours?.blob != nil || result?.blob != nil || theirs?.blob != nil }
    var renaming: Bool { ours != nil && result != nil && ours?.path != result?.path }
    var action: String {
        if isConflict { return "Conflict" }
        if ours == nil { return "Added" }
        if result == nil { return "Deleted" }
        if renaming { return "Renamed" }
        return "Modified"
    }
    init(_ row: JSON) {
        id = row.str("id")
        path = row.str("path")
        base = MergeDocument(row.obj("base"))
        ours = MergeDocument(row.obj("ours"))
        theirs = MergeDocument(row.obj("theirs"))
        result = MergeDocument(row.obj("result"))
        fileKey = row["key"] as? String
        parts = row.array("parts").map(MergePart.init)
    }
    func resolved(_ answers: [String: MergeChoice]) -> MergeDocument? {
        if let fileKey { return answers[fileKey] == .theirs ? theirs : ours }
        var document = result
        if !parts.isEmpty { document?.text = parts.map { $0.resolved(answers[$0.id]) }.joined() }
        return document
    }
    func remaining(_ answers: [String: MergeChoice]) -> Int {
        keys.reduce(0) { $0 + (answers[$1]?.confirmed == true ? 0 : 1) }
    }

    /// A Git-only conflict can borrow wording from the live result if we
    /// know its exact boundaries. Never include a nearby uncommitted edit
    /// by guessing from a line number or the first occurrence of a phrase.
    func wording(_ part: MergePart, in paper: String) -> String? {
        guard conflicts.count == 1, conflicts.first?.id == part.id,
            let cut = parts.firstIndex(where: { $0.id == part.id }) else { return nil }
        let prefix = parts[..<cut].compactMap(\.fixed).joined().utf8
        let suffix = parts[(cut + 1)...].compactMap(\.fixed).joined().utf8
        let bytes = paper.utf8
        guard prefix.count + suffix.count <= bytes.count, bytes.starts(with: prefix),
            bytes.suffix(suffix.count).elementsEqual(suffix) else { return nil }
        return String(decoding: bytes.dropFirst(prefix.count).dropLast(suffix.count), as: UTF8.self)
    }
}

struct MergeLayer {
    let token: String
    let files: [MergeFile]
    let unchanged: [MergeDocument]
    let source: String
    let target: String
    let from: String
    let to: String
    let mode: String
    let reason: String

    init(_ data: JSON = [:]) {
        token = data.str("token")
        files = data.array("files").map(MergeFile.init)
        unchanged = data.array("unchanged").compactMap(MergeDocument.init)
        source = data.str("source")
        target = data.str("target")
        from = data.str("from")
        to = data.str("to")
        mode = data.str("mode")
        reason = data.str("reason")
    }
    var available: Bool { mode == "merge" || mode == "fastForward" }
    var fastForward: Bool { mode == "fastForward" }
    var keys: Set<String> { Set(files.flatMap(\.keys)) }
}

extension MergeLayer {
    func wording(_ file: MergeFile, _ part: MergePart, answers liveAnswers: [String: MergeChoice]) -> String? {
        if let choice = liveAnswers[part.id], choice.confirmed { return part.resolved(choice) }
        let incoming = files.first { $0.path == file.path }
        if let incoming {
            // Uncommitted text earlier in the file sometimes changes only
            // the line number of an otherwise identical conflict.
            let same = incoming.conflicts.filter {
                $0.base.utf8.elementsEqual(part.base.utf8) && $0.ours.utf8.elementsEqual(part.ours.utf8)
                    && $0.theirs.utf8.elementsEqual(part.theirs.utf8)
            }
            if same.count == 1, let match = same.first, let choice = liveAnswers[match.id], choice.confirmed {
                return match.resolved(choice)
            }
        }
        guard incoming?.remaining(liveAnswers) ?? 0 == 0 else { return nil }
        let document = incoming?.resolved(liveAnswers) ?? unchanged.first { $0.path == file.path }
        guard let text = document?.text else { return nil }
        return file.wording(part, in: text)
    }

    func resolved(_ answers: [String: MergeChoice]) -> [MergeDocument] {
        unchanged + files.compactMap { $0.resolved(answers) }
    }
}

#if canImport(AppKit)
final class BranchMerge: ObservableObject {
    enum Display: String { case conflicts = "Resolve", changes = "Changes", result = "Result" }
    weak var project: Project?
    let origin: String
    @Published private(set) var source: LiveBranch
    @Published private(set) var target: LiveBranch
    @Published private(set) var paper = MergeLayer()
    @Published private(set) var git = MergeLayer()
    @Published private(set) var includeGit = false
    @Published private(set) var showingGit = false
    @Published private(set) var record = false
    @Published private(set) var liveAnswers = [String: MergeChoice]()
    @Published private(set) var gitAnswers = [String: MergeChoice]()
    @Published var display = Display.changes
    @Published private(set) var selection: MergeFile?
    @Published private(set) var loading = false
    @Published private(set) var submitting = false
    @Published private(set) var problem = ""
    @Published private(set) var notice = ""
    @Published private(set) var showPDF = false
    @Published private(set) var locateConflict = 0
    private(set) var conflictKey: String?
    let preview = MergePreview()
    private var token = ""
    private var ticket = 0
    private(set) var sequence = 0

    init(_ project: Project, from: LiveBranch, to: LiveBranch) {
        self.project = project
        origin = project.liveID
        source = from
        target = to
    }

    var from: String { project?.branchTitle(source) ?? source.name }
    var to: String { project?.branchTitle(target) ?? target.name }
    var layer: MergeLayer { showingGit ? git : paper }
    var answers: [String: MergeChoice] { showingGit ? gitAnswers : liveAnswers }
    var sourceLabel: String { showingGit ? git.source : from }
    var targetLabel: String { showingGit ? git.target : to }
    var busy: Bool { loading || submitting }
    var hasChoices: Bool { !liveAnswers.isEmpty || !gitAnswers.isEmpty }
    var hasChanges: Bool { record || includeGit }
    private var decision: MergeUI {
        MergeUI(
            source: source.id, target: target.id, token: token, record: record, paper: paper, git: git,
            liveAnswers: liveAnswers, gitAnswers: gitAnswers, includeGit: includeGit)
    }
    var paperRemaining: Int { decision.paperRemaining }
    var gitRemaining: Int { decision.gitRemaining }
    var remaining: Int { decision.remaining }
    var current: Bool {
        guard let p = project else { return false }
        return p.branchMerge === self && p.sheet == .branches && p.liveID == origin
    }
    private var submission: JSON? {
        guard let p = project, !busy, problem.isEmpty else { return nil }
        let session = MergeUI.Session(
            saved: p.isConnected && p.unsent == 0 && !p.git.busy && !p.checkoutBlocked
                && p.reviews.isEmpty && p.warnings.isEmpty && p.syncError.isEmpty,
            current: current && !p.reviewer && !p.switchingBranch,
            synced: !p.shared || p.synced, unchanged: p.status.int("seq") == sequence)
        return session.hold == nil ? decision.command : nil
    }
    var canApply: Bool { submission != nil }

    func close() {
        ticket += 1
        preview.cancel()
    }
    func back() {
        guard current, !submitting, let p = project else { return }
        p.branchMerge = nil
        p.git.refresh()
    }
    func cancel() {
        guard current, !submitting else { return }
        project?.sheet = nil
    }
    func reverse(discard: Bool = false) {
        guard current, !busy, !hasChoices || discard else { return }
        liveAnswers.removeAll()
        gitAnswers.removeAll()
        conflictKey = nil
        let from = source
        source = target
        target = from
        token = ""
        sequence = 0
        record = false
        selection = nil
        paper = MergeLayer()
        git = MergeLayer()
        showingGit = false
        includeGit = false
        preview.cancel()
        refresh()
    }

    func refresh() {
        guard current, let project, !busy else { return }
        loading = true
        problem = ""
        notice = ""
        ticket += 1
        let id = ticket
        project.flushDeferred()
        project.service.send(["op": "previewMerge", "from": source.id, "to": target.id]) { [weak self] result in
            guard let self, self.ticket == id, self.current else { return }
            self.loading = false
            switch result {
            case .failure(let error): self.problem = error.localizedDescription
            case .success(let response):
                let change: MergeUI.Refresh
                do {
                    change = try MergeUI.Refresh(
                        response, from: self.source.id, to: self.target.id, priorGit: self.git.token,
                        liveKeys: Set(self.liveAnswers.keys), gitKeys: Set(self.gitAnswers.keys))
                } catch {
                    self.problem = error.localizedDescription
                    return
                }
                let previous = self.selection?.id
                self.sequence = response.int("seq")
                self.token = response.str("token")
                self.record = response.flag("record")
                self.paper = change.paper
                self.git = change.git
                self.liveAnswers = self.liveAnswers.filter { change.keepLive.contains($0.key) }
                self.gitAnswers = self.gitAnswers.filter { change.keepGit.contains($0.key) }
                if change.resetGit {
                    self.includeGit = false
                    self.showingGit = false
                }
                self.notice = change.notice
                self.choose(self.layer.files.first { $0.id == previous } ?? self.firstFile())
                self.updatePreview()
            }
        }
    }

    private func firstFile() -> MergeFile? {
        layer.files.first { $0.remaining(answers) > 0 } ?? layer.files.first
    }
    func choose(_ file: MergeFile?) {
        selection = file
        conflictKey = file?.keys.first { answers[$0]?.confirmed != true }
        display = file?.isConflict == true ? .conflicts : .changes
        if showPDF && !showingGit { focusPreview() }
    }
    func localGit(_ enabled: Bool) {
        guard !busy, git.available else { return }
        includeGit = enabled
        if enabled || showingGit { selectLayer(git: enabled && paperRemaining == 0) }
    }
    func selectLayer(git: Bool) {
        guard !busy, !git || includeGit, git != showingGit else { return }
        let path = selection?.path
        showingGit = git
        choose(layer.files.first(where: { $0.path == path && $0.remaining(answers) > 0 }) ?? firstFile())
    }
    func nextConflict() {
        guard !busy, let next = decision.nextConflict(showingGit: showingGit, after: conflictKey) else { return }
        showingGit = next.git
        guard let file = layer.files.first(where: { $0.id == next.file }) else { return }
        selection = file
        conflictKey = next.key
        display = .conflicts
        locateConflict += 1
        if showPDF && !showingGit { focusPreview() }
    }
    func decide(_ key: String, _ value: MergeChoice?) {
        guard !busy, layer.keys.contains(key) else { return }
        if showingGit {
            gitAnswers[key] = value
        } else {
            liveAnswers[key] = value
            updatePreview()
        }
    }

    func paperWording(_ file: MergeFile, _ part: MergePart) -> String? {
        guard showingGit else { return nil }
        return paper.wording(file, part, answers: liveAnswers)
    }

    func togglePDF() {
        showPDF.toggle()
        if showPDF {
            updatePreview()
            focusPreview()
        } else { preview.cancel() }
    }
    private func focusPreview() {
        guard let file = selection, let document = file.resolved(liveAnswers), let text = document.text else { return }
        if let part = file.conflicts.first(where: { $0.id == conflictKey && liveAnswers[$0.id]?.confirmed != true })
            ?? file.conflicts.first(where: { liveAnswers[$0.id]?.confirmed != true }) {
            preview.focus(document.path, line: part.line)
            return
        }
        var line = 1
        if let old = file.ours?.text {
            for (a, b) in zip(old.utf8, text.utf8) {
                if a != b { break }
                if a == 10 { line += 1 }
            }
        }
        preview.focus(document.path, line: line)
    }
    func updatePreview() {
        guard showPDF, current, let project else { return }
        let files = paper.resolved(liveAnswers)
        let main = project.master
        let renamed = paper.files.first { $0.id == main?.id }?.resolved(liveAnswers)?.path
        preview.render(project, files: files, master: renamed ?? main?.path)
    }

    func submit() {
        guard let project, current, !busy else { return }
        guard let command = submission else {
            if sequence > 0 && project.status.int("seq") != sequence {
                problem = "The paper changed. Refresh the comparison."
            }
            return
        }
        submitting = true
        project.service.send(command) { [weak self] result in
            guard let self, self.current, let p = self.project else { return }
            self.submitting = false
            switch result {
            case .failure(let error):
                self.problem = error.localizedDescription
            case .success(let response):
                p.flushDeferred()
                p.git.refresh()
                let saved = response.flag("live")
                let warning = response.str("warning")
                let message = saved ? "Merged \(self.from) into \(self.to)" : "Merged into \(self.git.target) in Git"
                p.sheet = nil
                if warning.isEmpty { p.notify(message) } else { p.issue = warning }
            }
        }
    }
}
#endif
