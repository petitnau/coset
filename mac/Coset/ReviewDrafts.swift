import AppKit

struct ReviewDraft: Codable, Identifiable, Equatable {
    let id: String
    let branch: String
    let thread: String?
    let anchor: SuggestionAnchor
    let path: String
    var version: String
    var text: String
}

/// Replies and unposted comments never enter the collaborative document.
/// Only an already-unlocked account can persist them. Standalone folders
/// and sessions without an account keep them in memory.
final class ReviewNotebook: ObservableObject {
    @Published private(set) var notes = [ReviewDraft]()
    @Published private(set) var persistent = false
    private let prefs: UserDefaults
    private let storage: String
    private let key: ReviewDraftCipher?
    private var saveWork: DispatchWorkItem?
    private var pending = false

    init(account: Account?, scope: String, defaults: UserDefaults = .standard) {
        prefs = defaults
        let namespace = (account?.username ?? "") + "/" + scope
        storage = "review.private.v1." + Data(namespace.utf8).cosetHash
        key = account.map { ReviewDraftCipher(account: $0, scope: namespace) }
        guard let key else { return }
        if let blob = prefs.data(forKey: storage) {
            guard let data = try? key.open(blob),
                let saved = try? JSONDecoder().decode([ReviewDraft].self, from: data)
            else { return }  // Never replace a draft we failed to decrypt.
            notes = saved
        }
        persistent = true
    }

    func items(_ branch: String) -> [ReviewDraft] { notes.filter { $0.branch == branch } }

    func find(_ id: String, _ branch: String) -> ReviewDraft? {
        notes.first { $0.id == id && $0.branch == branch }
    }

    func put(_ draft: ReviewDraft) {
        guard !draft.text.isEmpty else {
            forget(draft.id, draft.branch)
            return
        }
        if let i = notes.firstIndex(where: { $0.id == draft.id && $0.branch == draft.branch }) {
            if notes[i] == draft { return }
            notes[i] = draft
        } else {
            notes.insert(draft, at: 0)
        }
        guard persistent else { return }
        pending = true
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func forget(_ id: String, _ branch: String) {
        guard let i = notes.firstIndex(where: { $0.id == id && $0.branch == branch }) else { return }
        notes.remove(at: i)
        pending = true
        flush()
    }

    func flush() {
        saveWork?.cancel()
        saveWork = nil
        guard pending, persistent, let key else { return }
        if notes.isEmpty {
            prefs.removeObject(forKey: storage)
        } else if let data = try? JSONEncoder().encode(notes),
            let encrypted = try? key.seal(data)
        {
            prefs.set(encrypted, forKey: storage)
        } else {
            persistent = false
            return
        }
        pending = false
    }
}

final class CommentDraft: ObservableObject {
    let anchor: SuggestionAnchor
    let branch: String
    let id: String
    private let path: String
    private let book: ReviewNotebook
    private var retired = false
    @Published var text: String {
        didSet {
            guard !retired else { return }
            book.put(
                ReviewDraft(
                    id: id, branch: branch, thread: nil, anchor: anchor, path: path,
                    version: "", text: text))
        }
    }
    func clear() {
        retired = true
        text = ""
        book.forget(id, branch)
    }
    init(anchor: SuggestionAnchor, project p: Project, prior: ReviewDraft? = nil) {
        self.anchor = anchor
        branch = p.liveID
        id = prior?.id ?? UUID().uuidString
        path = p.file(anchor.file)?.path ?? prior?.path ?? "Source"
        text = prior?.text ?? ""
        book = p.reviewNotebook
    }
}

extension Project {
    func setReply(_ text: String, for row: Suggestion, branch: String) {
        guard branch == liveID, !switchingBranch else { return }
        let prior = reviewNotebook.find(row.id, branch)
        let draft = ReviewDraft(
            id: row.id, branch: branch, thread: row.id,
            anchor: row.anchor, path: file(row.anchor.file)?.path ?? prior?.path ?? "Source",
            version: prior?.version ?? row.version, text: text)
        reviewNotebook.put(draft)
    }

    func discardDraft(_ draft: ReviewDraft) {
        guard liveID == draft.branch, !switchingBranch else { return }
        if let panel = openDiscussions.first(where: { $0.composer?.id == draft.id }), let entry = panel.composer {
            entry.clear()
            dismissDiscussion(panel)
        } else {
            // A reply belongs to a posted discussion. Discarding it only
            // empties its input, even if a different discussion has focus.
            reviewNotebook.forget(draft.id, draft.branch)
            let detached = SuggestionPanelMode.privateDraft(draft.id)
            if openDiscussions.contains(where: { $0.cardID == detached.cardID }) {
                dismissDiscussion(detached)
            }
        }
    }

    func openDraft(_ selected: ReviewDraft) {
        guard liveID == selected.branch, !switchingBranch, let draft = reviewNotebook.find(selected.id, liveID)
        else { return }
        if let file = file(draft.anchor.file), file.isSource {
            if layout == .paper { layout = .split }
            if file.id != activeID { select(file.id) }
        }
        defer {
            if unplacedDiscussion { choosePane(.discussions) }
        }
        if let id = draft.thread {
            if let row = suggestions.first(where: { $0.id == id }) {
                showSuggestion(row, fromDraft: true)
            } else {
                suggestionPanel = .privateDraft(draft.id)
            }
        } else if let open = openDiscussions.first(where: { $0.composer?.id == draft.id }) {
            suggestionPanel = open
            requestReplyFocus()
        } else {
            suggestionPanel = .comment(CommentDraft(anchor: draft.anchor, project: self, prior: draft))
            keepReviewVisible()
        }
    }

}
