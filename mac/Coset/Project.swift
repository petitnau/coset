import AppKit
import CosetTypeset
import PDFKit
import SwiftUI

enum PresentedSheet: String, Identifiable {
    case share, log, git, branches, newFile, rename, delete, settings, marks, history, projectHistory, catchUp, external, addLabel, replaceProject
    var id: String { rawValue }
}
struct Peer: Identifiable, Equatable {
    let id: String
    let name: String
    let file: String
    let mark: AnchorPair
    let seq: Int
    let seen: Date
    let replacing: Bool
    var initials: String {
        name.split(separator: " ").prefix(2).compactMap { $0.first }.map(String.init).joined().uppercased()
    }
}
struct Location: Identifiable, Equatable {
    let id: String
    let file: String
    let line: Int
    let title: String
    let level: Int
}

final class Project: ObservableObject {
    let root: URL
    @Published var name: String
    private(set) var replica = Replica()
    private(set) var undoPositions = UndoPositions()
    let service: ServiceClient
    private static func makeTypesetter() -> Typesetter {
        let worker = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/coset-tex")
        return Typesetter(pageEngine: worker, assetDigest: { $0.cosetHash })
    }
    private(set) var typesetter = Project.makeTypesetter()
    let references = ReferenceNavigation()
    lazy var reading = ReadingCoordinator(self)
    lazy var searchPDF = PaperSearch(self)
    @Published var findingPDF = false
    private(set) var readingMap: ReadingMap?
    @Published var linkScrolling = false
    var linkScrollingKey: String { projectKey + ".linkScrolling" }
    let vimStatus = VimStatus()
    private(set) lazy var vimMarks = VimMarks(defaults: defaults, projectKey: draftKey)
    let git: GitController
    let session = UUID().uuidString
    let key: String
    let defaults = UserDefaults.standard
    private(set) var state: URL?
    private var outbox: [String: String] = [:]
    private var pendingOrder = [String]()
    private var presenceCounter = 0
    private var presencePending = false
    private var deferred: [JSON] = []
    private var deferredWork: DispatchWorkItem?
    private let indexQueue = DispatchQueue(label: "studio.coset.outline", qos: .utility)
    private var indexWork: DispatchWorkItem?
    private var indexRevision = 0
    private var typesetWork: DispatchWorkItem?
    private enum HeldPreview { case local, incoming }
    private var heldPreview: HeldPreview?
    private var heartbeat: Timer?
    private var buildTiming = BuildTiming()
    private var lastLocalTyping = -Double.infinity
    private var syncIssue = ""
    @Published private var journalFailure = ""
    // A local service receipt can still arrive after a failed journal
    // write. Until one of the two succeeds, this window is the only copy.
    @Published private var memoryOnly = Set<String>()
    private static let retrySave = "An edit is only in memory. Check the available disk space and choose File › Save."
    var journalIssue: String {
        if !journalFailure.isEmpty { return journalFailure }
        return memoryOnly.isEmpty ? "" : Self.retrySave
    }
    private var buildSerial = 0
    private var latestApplied = 0
    // These track unscheduled source edits too. An older full PDF must
    // never paint over a newer visible page while a writer is typing.
    private(set) var pageVersion = 0
    private(set) var pdfVersion = 0
    @Published var pageMilliseconds: Int?
    private var paper: PaperStack? { preview?.superview as? PaperStack }
    private var verifiedPDF: Data?
    @Published var exporting = false
    private var assetRetries = 0
    private var gitRefresh: DispatchWorkItem?
    private var desiredPath: String?
    private var pendingAccess: FolderAccess?
    @Published var remote: WorkspaceProject?
    private(set) var sources = [String: String]()
    private var histories = [String: UndoManager]()
    private var savedMarks = [String: AnchorPair]()
    private var savedPositions = [String: NSRange]()
    private struct DraftView {
        let openIDs: [String]
        let marks: [String: AnchorPair]
        let positions: [String: NSRange]
        let scroll: [String: CGPoint]
    }
    private var draftViews = [String: DraftView]()
    func history(for id: String) -> UndoManager {
        if let prior = histories[id] { return prior }
        let h = UndoManager()
        // Commands may span several event-loop turns, and a single key mapping
        // may perform more than one edit. SourceView sets explicit boundaries.
        h.groupsByEvent = false
        h.levelsOfUndo = 500
        histories[id] = h
        return h
    }
    func savedPosition(_ id: String) -> NSRange? {
        resolve(id, savedMarks[id]) ?? savedPositions[id]
    }
    var scrollPositions = [String: CGPoint]()
    weak var editor: SourceView?
    let reviewFields = NSHashTable<ReviewFieldTarget>.weakObjects()
    var reviewInputArea: ReviewFieldTarget? {
        guard let window else { return nil }
        return reviewFields.allObjects.first {
            $0.key == suggestionPanel?.cardID && $0.window === window && $0.focus != nil
        }
    }
    weak var preview: PaperView?
    weak var window: NSWindow?

    @Published var displayName: String
    @Published var ready = false
    @Published var files = [ProjectFile]() {
        didSet {
            if !files.elementsEqual(oldValue, by: { $0.id == $1.id && $0.path == $1.path }) {
                cachedFileTree = nil
            }
        }
    }
    private var cachedFileTree: [SidebarUI.FileNode]?
    var fileTree: [SidebarUI.FileNode] {
        if let cachedFileTree { return cachedFileTree }
        let rows = SidebarUI.tree(files, master: masterID)
        cachedFileTree = rows
        return rows
    }
    @Published var openIDs = [String]()
    @Published var activeID = "" {
        didSet { if activeID != oldValue { reading.cancel() } }
    }
    @Published private(set) var automaticBibTeX = true
    @Published var masterID = "" {
        didSet {
            if masterID != oldValue {
                cachedFileTree = nil
                reading.reset()
            }
        }
    }
    @Published var sidebar = true
    @Published var compactWindow = false
    var showsDiscussion: Bool {
        suggestionPanel?.cardID != nil || openDiscussions.contains { discussionAnchor(for: $0)?.file == activeID }
    }
    func chooseLayout(_ next: WorkspaceMode) {
        guard !switchingBranch, editor?.hasMarkedText() != true else { return }
        if next == .paper && showsDiscussion { leaveDiscussionFocus() }
        layout = next
    }
    @Published var showLineAuthors = false
    @Published var suggesting = false
    @Published var reviewView: ReviewView = .suggestions {
        didSet { if reviewView != oldValue { reading.cancel() } }
    }
    var reviewTexts = [String: ReviewText]()
    @Published var suggestions = [Suggestion]()
    let reviewInbox = ReviewInbox()
    @Published var unreadReviewIDs = Set<String>()
    private var requestedReply: String?
    var revealReplyID: String?
    @Published var reviewFilter = ReviewFilter()
    @Published var reviewingVersions = [String: String]()
    var reviewIndex: [String: ReviewLocation]?
    lazy var reviewNotebook: ReviewNotebook = {
        let account = ProjectLibrary.shared.account
        let signedIn = remote != nil && account?.username == sync.str("username") && !sync.str("username").isEmpty
        return ReviewNotebook(account: signedIn ? account : nil, scope: (remote?.id ?? "") + "/" + key)
    }()
    // The active card is the keyboard/navigation target. Changing it must
    // neither collapse another card nor accept a newer version on its behalf.
    @Published private var discussionFocus: SuggestionPanelMode?
    @Published private(set) var openDiscussions = [SuggestionPanelMode]()
    var suggestionPanel: SuggestionPanelMode? {
        get { discussionFocus }
        set {
            if let panel = newValue, let key = panel.cardID {
                if let i = openDiscussions.firstIndex(where: { $0.cardID == key }) {
                    if case .comment = panel { openDiscussions[i] = panel }
                } else {
                    openDiscussions.append(panel)
                }
                if case .thread(let id) = panel, reviewingVersions[id] == nil {
                    reviewingVersions[id] = suggestions.first { $0.id == id }?.version
                }
            } else if newValue == nil {
                openDiscussions.removeAll()
                reviewingVersions.removeAll()
            }
            focusDiscussion(newValue, reveal: newValue?.cardID != nil)
        }
    }

    private func focusDiscussion(_ panel: SuggestionPanelMode?, reveal: Bool) {
        if reveal { reading.cancel() }
        discussionFocus = panel
        requestedReply = nil
        revealReplyID = nil
        if let editor {
            editor.discussion.refresh(editor, reveal: reveal)
            editor.needsDisplay = true
        }
    }

    func leaveDiscussionFocus() {
        reviewNotebook.flush()
        focusDiscussion(nil, reveal: false)
    }

    // Two cards can redraw independently. Deliver a focus request to the
    // attached input, even if its card skipped the intervening selection.
    func requestReplyFocus() {
        requestedReply = suggestionPanel?.cardID
        focusPendingReply()
    }

    func focusPendingReply() {
        guard let key = requestedReply else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.requestedReply == key, let input = self.reviewInputArea,
                input.key == key, let focus = input.focus else { return }
            self.requestedReply = nil
            focus()
        }
    }

    func focusDiscussionField(_ key: String) {
        guard suggestionPanel?.cardID != key,
            let panel = openDiscussions.first(where: { $0.cardID == key }) else { return }
        // SwiftUI may publish focus from the previous field after the user
        // has requested a reply in another card. Keep the newer request.
        if let requestedReply, requestedReply != key { return }
        if let field = window?.firstResponder as? NSTextView,
            let host = editor?.discussion.host(containing: field),
            !reviewFields.allObjects.contains(where: { $0.key == key && $0.isDescendant(of: host) })
        { return }
        focusDiscussion(panel, reveal: false)
    }

    func discussionOpen(_ id: String) -> Bool {
        openDiscussions.contains { $0.threadID == id }
    }

    func dismissDiscussion(_ panel: SuggestionPanelMode, returnToEditor: Bool = true) {
        guard let key = panel.cardID else { return }
        let focused = key == discussionFocus?.cardID
        openDiscussions.removeAll { $0.cardID == key }
        if let id = panel.threadID { reviewingVersions.removeValue(forKey: id) }
        reviewNotebook.flush()
        if focused {
            let other = openDiscussions.last { discussionAnchor(for: $0)?.file == activeID }
            focusDiscussion(other, reveal: false)
            if returnToEditor { window?.makeFirstResponder(editor) }
        } else if let editor {
            editor.discussion.refresh(editor)
            editor.needsDisplay = true
        }
    }

    func reconcileDiscussions() {
        guard !openDiscussions.isEmpty else { return }
        let available = Set(suggestions.map(\.id))
        for panel in openDiscussions {
            guard let id = panel.threadID, !available.contains(id) else { continue }
            let focused = discussionFocus?.cardID == panel.cardID
            dismissDiscussion(panel, returnToEditor: false)
            if focused {
                suggestionPanel = reviewNotebook.find(id, liveID) == nil ? .list : .privateDraft(id)
            }
        }
    }

    @Published var pane: NavigationPane = .files
    @Published var layout: WorkspaceMode = .split {
        willSet {
            guard newValue != layout else { return }
            if newValue == .paper, let editor, editor.fileID == activeID {
                savedPositions[activeID] = editor.selectedRange()
                savedMarks[activeID] = anchor(activeID, editor.selectedRange())
                scrollPositions[activeID] = editor.visibleRect.origin
            }
            if newValue == .source {
                goToPage = false
                if findingPDF { searchPDF.close() }
            }
            reading.layoutChanging(to: newValue)
        }
        didSet { if layout != oldValue { references.dismiss() } }
    }
    #if COSET_QA
        var onRecentEdits: ((String, [FileRevision]) -> Void)?
    #endif
    private(set) var historyBrowser: FileHistory?
    private(set) var timeline: ProjectTimeline?
    private(set) var catchUp: PaperCatchUp?
    private(set) var externalReview: ExternalReview?
    @Published var editorWindowIsKey = false
    var shownOutside = Set<String>()
    var lastInteraction: TimeInterval = 0
    var labelDraft: ReferenceLabelDraft?
    @Published var branchMerge: BranchMerge? {
        didSet { if oldValue !== branchMerge { oldValue?.close() } }
    }
    var creatingBranch = false
    @Published var sheet: PresentedSheet? {
        didSet {
            if sheet != nil { references.dismiss() }
            if sheet != .addLabel { labelDraft = nil }
            if sheet != .branches { branchMerge = nil; creatingBranch = false }
            if sheet != .history { historyBrowser = nil }
            if sheet != .projectHistory { timeline = nil }
            if sheet != .catchUp { catchUp = nil }
            if sheet != .external { externalReview = nil }
        }
    }
    @Published var targetID = ""
    @Published var issue = ""
    @Published var notice = ""
    @Published var status = JSON() {
        didSet {
            if reviewer {
                suggesting = true
                if reviewView == .original && !oldValue.obj("sync").flag("reviewer") { reviewView = .suggestions }
            }
            let registered = status.obj("sync").str("username")
            if !registered.isEmpty && registered != displayName { displayName = registered }
        }
    }
    @Published var isConnected = false
    @Published var unsent = 0
    @Published var peers = [Peer]()
    @Published var branchVisitors = [String: BranchVisitor]()
    @Published var line = 1
    @Published var column = 1
    @Published var words = 0
    @Published var goToLine = false
    @Published var goToPage = false
    func promptForPage() {
        guard lastPDF != nil, !switchingBranch else { return }
        if layout == .source { chooseLayout(.split) }
        if layout != .source { goToPage = true }
    }
    @Published var outline = [OutlineLocation]() {
        didSet { headings = SidebarUI.headings(outline) }
    }
    private(set) var headings = [SidebarUI.Heading]()
    @Published var result: TypesetResult?
    @Published var lastPDF: Data?
    @Published var building = false
    @Published var needsTeX = !TeXSetup.has("pdflatex")
    @Published var live = true
    @Published var page = 1
    @Published var pageCount = 0
    @Published var zoom = 100
    @Published var fontSize = Double(WorkspaceUI.Platform.mac.initialTextSize)
    @Published var search = ""
    @Published var matches = [Location]()
    var replacementLabel: String?
    var replacementFile: String?
    @Published var lineNumbers = true
    @Published var softWrap = true
    @Published var highlightPairs = true {
        didSet {
            if highlightPairs != oldValue {
                editor?.updatePairHover(at: nil)
                editor?.needsDisplay = true
            }
        }
    }
    @Published var spelling = false {
        didSet {
            guard editor?.isContinuousSpellCheckingEnabled != spelling else { return }
            editor?.isContinuousSpellCheckingEnabled = spelling
        }
    }
    @Published var linkEnvironments = true
    @Published var automaticCommands = true
    @Published var continueLists = true
    @Published var assetRevision = 0
    @Published var joinInProgress = false
    var authorizingFolder = false
    var declinedReconnect = false
    @Published private(set) var switchingBranch = false

    var active: ProjectFile? { file(activeID) }
    var master: ProjectFile? { file(masterID) }
    var projectKey: String { "project." + key }
    var liveID: String { status.obj("live").str("id") }
    var liveName: String { status.obj("live").str("name") }
    var liveBranches: [LiveBranch] { status.obj("live").array("branches").map(LiveBranch.init) }
    var switchPending: Bool { status.flag("switchPending") }
    private var editSession: EditSession {
        EditSession(
            ready: !closed && journal != nil && journalIssue.isEmpty, switching: switchingBranch,
            pending: switchPending, blocked: checkoutBlocked)
    }
    var canEdit: Bool {
        active?.isSource == true && editSession.canEdit(suggesting: suggesting, visible: reviewView != .original)
    }
    private var draftKey: String { liveID.isEmpty ? projectKey : projectKey + ".branch." + liveID }
    private var journal: EditQueue?
    var sync: JSON { status.obj("sync") }
    var reviewer: Bool { shared ? sync.flag("reviewer") : remote?.reviewer == true && joinInProgress }
    var computerRemoved: Bool { sync.flag("removed") }
    var accessEnded: Bool { EditSession.accessEnded(sync) }
    var shared: Bool { !sync.str("mode").isEmpty && sync.str("mode") != "local" }
    var online: Bool { sync.flag("online") }
    var paused: Bool { sync.flag("paused") }
    var pendingUploads: Int { sync.int("pending") }
    var uploadCount: String { EditSession.uploadCount(pendingUploads) }
    var checkoutBlocked: Bool { status.flag("checkoutBlocked") }
    var syncError: String {
        if !journalIssue.isEmpty { return journalIssue }
        if !isConnected {
            if syncIssue.contains("MissingOps") {
                return
                    "The folder service stopped while importing an external save. Coset will reconnect and retry your queued edits."
            }
            return syncIssue
        }
        return status.str("error")
    }
    var warnings: [String] { status["warnings"] as? [String] ?? [] }
    var reviews: [FileRevision] { status.array("reviews").map(FileRevision.init) }
    var synced: Bool {
        reviews.isEmpty && !dirty && syncError.isEmpty && isConnected && online && sync.flag("synced")
    }
    var dirty: Bool { unsent > 0 || status.str("disk") == "writing" }
    var saveLabel: String { saveStatus.label }
    var saveStatus: EditSession.Status {
        EditSession(ready: isConnected, switching: switchingBranch, pending: switchPending, blocked: checkoutBlocked)
            .status(sync: sync, opening: !ready, stopped: false, journalIssue: !journalIssue.isEmpty,
                    error: !syncError.isEmpty, outside: !reviews.isEmpty, saving: dirty,
                    hidden: suggesting && reviewView == .original, platform: .mac)
    }
    func showSaveDetails() {
        let status = saveStatus
        if status == .signIn || (status == .removed && sync.flag("signInRequired")) {
            MainActor.assumeIsolated {
                let library = ProjectLibrary.shared
                if library.client?.account.username == sync.str("username") {
                    declinedReconnect = false
                    library.connectSignedInFolder(self)
                } else {
                    CosetApp.shared.showProjects()
                    library.sheet = .account
                }
            }
            return
        }
        if status == .review {
            if canReviewOutside && !externalChanges.isEmpty { showExternalReview(); return }
            if let draft = reviews.first(where: { !$0.external }) { showHistory(draft.fileID); return }
        }
        sheet = .share
    }
    func file(_ id: String) -> ProjectFile? { files.first { $0.id == id } }
    func byPath(_ path: String) -> ProjectFile? { files.first { $0.path == path } }
    func openFile(_ path: String) {
        if let file = byPath(path) ?? files.first(where: { $0.path.caseInsensitiveCompare(path) == .orderedSame }) {
            select(file.id)
        } else if !ready { desiredPath = path }
        else { notify("This file is outside the project’s included files.") }
    }
    var activeText: String { visibleSource(activeID) ?? "" }
    var isPreviewStale: Bool { lastPDF != nil && (result?.pdf == nil || buildSerial > latestApplied) }
    init(root: URL, initialFile: String? = nil, remote: WorkspaceProject? = nil, access: FolderAccess? = nil) {
        self.root = root
        self.remote = remote
        self.name = remote?.name ?? LocalProjects.record(root)?.name ?? root.lastPathComponent
        key = LocalProjects.editorKey(for: root)
        service = ServiceClient(root: root)
        git = GitController(folder: root)
        desiredPath = initialFile
        pendingAccess = access
        displayName = access?.username ?? (NSFullUserName().isEmpty ? "Writer" : NSFullUserName())
        if let size = defaults.object(forKey: WorkspaceUI.macTextSizeKey) as? Double, size.isFinite {
            let limits = WorkspaceUI.textSizes
            fontSize = min(Double(limits.upperBound), max(Double(limits.lowerBound), size))
        }
        for option in WorkspaceUI.Option.allCases {
            let binding = option.binding
            self[keyPath: binding.property] = defaults.object(forKey: binding.key) as? Bool ?? option.initial
        }
        suggesting = defaults.bool(forKey: projectKey + ".suggesting")
        linkScrolling = defaults.bool(forKey: linkScrollingKey)
        live = defaults.object(forKey: projectKey + ".live") as? Bool ?? true
        service.received = { [weak self] v in self?.receive(v) }
        service.disconnected = { [weak self] why in
            self?.isConnected = false
            self?.syncIssue = why
        }
    }
    func start() {
        service.start()
        git.refresh()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.branchVisitors.values.contains(where: { Date().timeIntervalSince($0.seen) > 12 }) {
                self.branchVisitors = self.branchVisitors.filter { Date().timeIntervalSince($0.value.seen) <= 12 }
            }
            if self.peers.contains(where: { Date().timeIntervalSince($0.seen) > 12 }) {
                self.peers.removeAll { Date().timeIntervalSince($0.seen) > 12 }
                self.resumePreviewIfReady()
                self.redrawPeers()
            }
            self.announce()
        }
    }
    private var closed = false
    func close(_ completion: @escaping () -> Void = {}) {
        guard !closed else {
            completion()
            return
        }
        editor?.vim.reset()
        reviewNotebook.flush()
        closed = true
        searchPDF.close(forget: true)
        reading.close()
        resetPages()
        heartbeat?.invalidate()
        heartbeat = nil
        typesetWork?.cancel()
        cancelIndex()
        references.reset()
        gitRefresh?.cancel()
        deferredWork?.cancel()
        histories.values.forEach { $0.removeAllActions() }
        if let f = active { defaults.set(f.path, forKey: draftKey + ".active") }
        let pending = DispatchGroup()
        pending.enter()
        typesetter.close { pending.leave() }
        if service.connected {
            pending.enter()
            service.send(["op": "presence", "value": ["session": session, "leave": true] as JSON])
            service.send(["op": "flush"]) { _ in pending.leave() }
        }
        var done = false
        let finish = {
            guard !done else { return }
            done = true
            self.service.close()
            completion()
        }
        pending.notify(queue: .main, execute: finish)
        // The atomic recovery journal handles service crashes and sudden exits.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: finish)
    }
    deinit { heartbeat?.invalidate() }
    func notify(_ message: String) {
        notice = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [weak self] in
            if self?.notice == message { self?.notice = "" }
        }
    }
    func error(_ error: Error) { issue = error.localizedDescription }
    private func receive(_ msg: JSON) {
        guard !closed else { return }
        do {
            switch msg.str("type") {
            case "hello":
                let newStatus = msg.obj("status")
                let destination = newStatus.obj("live").str("id")
                if destination != liveID {
                    guard outbox.isEmpty else {
                        journalFailure = "The branch changed with edits still queued. Reopen this folder to recover them."
                        editor?.isEditable = false
                        throw CosetError(journalIssue)
                    }
                    // A snapshot from a different branch must never be merged
                    // into the replica currently in memory.
                    let fresh = Replica()
                    _ = try fresh.receive(msg.str("data"))
                    resetDraft(to: destination)
                    replica = fresh
                    status = newStatus
                    vimMarks = VimMarks(defaults: defaults, projectKey: draftKey)
                } else {
                    _ = try replica.receive(msg.str("data"))
                    status = newStatus
                }
                switchingBranch = false
                isConnected = true
                syncIssue = ""
                let draftHome = URL(fileURLWithPath: msg.str("state"))
                state = msg.str("projectState").isEmpty ? draftHome : URL(fileURLWithPath: msg.str("projectState"))
                do {
                    try replayLocal(draftHome)
                    journalFailure = ""
                } catch {
                    journalFailure =
                        "Coset couldn’t restore all queued edits. Keep the existing folder and its recovery files. "
                        + error.localizedDescription
                    throw CosetError(journalIssue)
                }
                try refresh()
                ready = true
                editor?.isEditable = canEdit
                if let access = pendingAccess {
                    joinInProgress = true
                    sharing(access.request) { [weak self] _ in
                        guard let self else { return }
                        self.joinInProgress = false
                        self.pendingAccess = nil
                        MainActor.assumeIsolated {
                            ProjectLibrary.shared.bind(access.room, username: access.username, folder: self.root)
                        }
                        self.announce()
                    }
                } else if let room = LocalProjects.record(root)?.retiredRoom, room == sync.str("room") {
                    finishDisconnect(room)
                } else if let remote, sync.str("room") != remote.id {
                    issue =
                        "This folder is no longer connected to this project. Open Projects to choose a new folder."
                }
                if sync.flag("signInRequired") {
                    MainActor.assumeIsolated { ProjectLibrary.shared.connectSignedInFolder(self) }
                }
                announce()
            case "status":
                guard msg.obj("live").str("id") == liveID else { return }
                let old = status
                status = msg
                let previousGit = old.obj("sharedGit")
                let currentGit = msg.obj("sharedGit")
                if previousGit.int("revision") != currentGit.int("revision")
                    || previousGit.str("tag") != currentGit.str("tag") {
                    if pane == .git || sheet == .git || sheet == .branches { git.refresh() }
                }
                if previousGit.str("error") != currentGit.str("error"),
                   !currentGit.str("error").isEmpty, pane != .git {
                    notify(currentGit.str("error"))
                }
                if old.str("rules") != msg.str("rules") { try refresh() }
                if old.obj("sync").str("username") != sync.str("username")
                    || old.obj("sync").str("room") != sync.str("room")
                {
                    refreshReviewInbox()
                }
                if old.flag("checkoutBlocked") != checkoutBlocked || old.flag("switchPending") != switchPending {
                    editor?.isEditable = canEdit
                    git.refresh()
                }
                if journalIssue.isEmpty && !old.str("error").isEmpty && msg.str("error").isEmpty && !outbox.isEmpty
                {
                    for token in pendingOrder {
                        if let data = outbox[token] { deliver(data, token: token) }
                    }
                }
                if msg.str("disk") == "saved", old.str("disk") != "saved" || old.int("seq") != msg.int("seq") {
                    if result?.waitingForAsset == true { queueBuild() }
                    assetRevision += 1
                    if pane == .git || sheet == .git {
                        gitRefresh?.cancel()
                        let refresh = DispatchWorkItem { [weak self] in self?.git.refresh() }
                        gitRefresh = refresh
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: refresh)
                    }
                }
                if !sync.flag("online") && old.obj("sync").flag("online") {
                    peers = []
                    branchVisitors = [:]
                    resumePreviewIfReady()
                    redrawPeers()
                }
            case "branchPresence":
                let id = msg.str("session")
                if !id.isEmpty && id != session { receiveVisitor(msg) }
            case "presence": updatePeer(msg.obj("value"))
            case "change":
                deferred.append(msg)
                if deferredWork == nil {
                    let job = DispatchWorkItem { [weak self] in self?.flushDeferred() }
                    deferredWork = job
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.009, execute: job)
                }
            case "reply":
                if !msg.flag("ok") { issue = msg.str("error") }
            default: break
            }
        } catch { self.error(error) }
    }
    func flushDeferred() {
        guard !deferred.isEmpty else { return }
        deferredWork?.cancel()
        deferredWork = nil
        if editor?.hasMarkedText() == true {
            let item = DispatchWorkItem { [weak self] in self?.flushDeferred() }
            deferredWork = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: item)
        } else {
            let batch = deferred
            deferred = []
            do { try applyIncoming(batch) } catch { self.error(error) }
        }
    }
    private func applyIncoming(_ events: [JSON]) throws {
        editor?.vim.flushMapping()
        let selected = editor?.selectedRange() ?? NSRange(location: 0, length: 0)
        // Automerge's end cursor follows the end of the file. Preserve
        // this position directly instead of scanning a large bibliography
        // for its UTF-16 length twice for every incoming keystroke. A caret
        // in a suggestion still needs its relative position in that draft.
        let followsEnd =
            selected.length == 0 && editor?.fileID == activeID
            && editor?.textStorage?.length == selected.location && activeReview == nil
            && sources[activeID]?.utf16.count == selected.location
        let saved = followsEnd ? nil : anchor(activeID, selected)
        var changed = false
        for e in events { if try replica.receive(e.str("data")) { changed = true } }
        if changed { try refresh(anchored: saved, incoming: true, followsEnd: followsEnd) }
    }
    private func replayLocal(_ home: URL) throws {
        let queue = EditQueue(branch: liveID)
        let pending = try queue.open(home)
        // The journal is authoritative for persisted order. Retain any
        // in-memory edits that survived a failed disk write during reconnect.
        let prior = pendingOrder
        var ordered = [String]()
        for edit in pending {
            let token = edit.str("token")
            outbox[token] = edit.str("data")
            ordered.append(token)
        }
        let persisted = Set(ordered)
        ordered.append(contentsOf: prior.filter { !persisted.contains($0) && outbox[$0] != nil })
        pendingOrder = ordered
        unsent = outbox.count
        journal = queue
        memoryOnly = Set(ordered).subtracting(persisted)
        _ = protectLocalEdits()
        for token in ordered {
            guard let data = outbox[token] else { continue }
            _ = try replica.receive(data)
        }
        for token in ordered {
            if let data = outbox[token] { deliver(data, token: token) }
        }
    }

    // Called by Save and before closing. Normal offline edits were already
    // journaled and can close immediately without a network connection.
    func protectLocalEdits() -> Bool {
        guard !memoryOnly.isEmpty else { return true }
        for token in pendingOrder where memoryOnly.contains(token) {
            guard let journal, let data = outbox[token] else { break }
            do {
                try journal.remember(data, token: token, branch: liveID)
                memoryOnly.remove(token)
            } catch { break }
        }
        editor?.isEditable = canEdit
        if !memoryOnly.isEmpty { notify(Self.retrySave) }
        else if notice == Self.retrySave { notice = "" }
        return memoryOnly.isEmpty
    }

    private func deliver(_ data: String, token: String) {
        guard service.connected else { return }
        let scope = liveID
        service.send(["op": "change", "data": data, "token": token]) { [weak self] response in
            guard let self, self.liveID == scope else { return }
            switch response {
            case .success(let value):
                guard value.str("token") == token else {
                    self.issue = "Unexpected save receipt. Reopen this folder to recover queued edits."
                    return
                }
                do { try self.journal?.acknowledge(token, branch: scope) }
                catch {
                    self.issue = "Couldn’t clear a saved edit from the recovery queue. " + error.localizedDescription
                    return
                }
                if self.memoryOnly.contains(token) {
                    self.memoryOnly.remove(token)
                    self.editor?.isEditable = self.canEdit
                    if self.memoryOnly.isEmpty && self.notice == Self.retrySave { self.notice = "" }
                }
                self.outbox[token] = nil
                self.pendingOrder.removeAll { $0 == token }
                self.unsent = self.outbox.count
            case .failure(let e): if self.service.connected && !self.checkoutBlocked { self.error(e) }
            }
        }
    }
    @discardableResult func change(_ request: JSON) throws -> String {
        try changeResult(request).str("id")
    }

    private func changeResult(_ request: JSON) throws -> JSON {
        guard editSession.canAct else {
            if switchingBranch || switchPending { throw CosetError("Wait for the branch switch to finish.") }
            throw CosetError(syncError.isEmpty ? "Editing is paused." : syncError)
        }
        guard !reviewer || request.str("op").withCString(coset_reviewer_action) else {
            throw CosetError("Reviewers can suggest changes and comment.")
        }
        try replica.setWriter(sync.str("username"))
        let result = try replica.call(request)
        let token = result.str("token")
        let delta = result.str("data")
        if !delta.isEmpty {
            if outbox[token] == nil { pendingOrder.append(token) }
            outbox[token] = delta
            unsent = outbox.count
            do {
                guard let journal else { throw CosetError("Open the working folder again.") }
                try journal.remember(delta, token: token, branch: liveID)
            } catch {
                memoryOnly.insert(token)
                editor?.isEditable = false
                notify(Self.retrySave)
            }
            deliver(delta, token: token)
        }
        return result
    }

    func refresh(
        selection: NSRange? = nil, anchored: AnchorPair? = nil, incoming: Bool = false, followsEnd: Bool = false
    ) throws {
        let priorInput = visibleSources
        let hadDrafts = !reviewTexts.isEmpty
        let saved =
            anchored
            ?? (selection == nil && !followsEnd ? editor.flatMap { anchor(activeID, $0.selectedRange()) } : nil)
        let newFiles = try replica.entries(rules: status.str("rules"))
        let old = files
        if newFiles != files { files = newFiles }
        let prior = Dictionary(uniqueKeysWithValues: old.map { ($0.id, $0.revision) })
        var fresh = [String: String]()
        for f in newFiles where f.isSource {
            if !f.revision.isEmpty && prior[f.id] == f.revision, let cached = sources[f.id] {
                fresh[f.id] = cached
            } else {
                fresh[f.id] = try replica.text(f.id)
            }
        }
        sources = fresh
        try reloadSuggestions()
        let available = Set(files.map(\.id))
        openIDs.removeAll { !available.contains($0) }
        histories = histories.filter { available.contains($0.key) }
        let configuration = try replica.call(["op": "buildSettings"])
        let priorMaster = masterID
        let priorBib = automaticBibTeX
        if let configured = file(configuration.str("master")), configured.isTeX, masterID != configured.id {
            masterID = configured.id
        }
        let bib = configuration["bibliography"] as? Bool ?? true
        if bib != automaticBibTeX { automaticBibTeX = bib }
        if file(masterID) == nil {
            let saved = defaults.string(forKey: draftKey + ".master") ?? ""
            let directed = desiredPath.flatMap { path -> ProjectFile? in
                guard let target = byPath(path), target.isTeX, let source = sources[target.id],
                    let main = LocalProjects.mainDirective(source, nextTo: root.appendingPathComponent(path)),
                    main.path.hasPrefix(root.path + "/") else { return nil }
                return byPath(String(main.path.dropFirst(root.path.count + 1)))
            }
            let candidate =
                byPath(saved).flatMap { $0.isTeX ? $0 : nil } ?? directed ?? byPath("main.tex")
                ?? files.first { $0.isTeX && LocalProjects.containsClass(sources[$0.id]) }
            masterID = candidate?.id ?? files.first(where: \.isTeX)?.id ?? ""
        }
        if file(activeID) == nil {
            let target = desiredPath ?? defaults.string(forKey: draftKey + ".active") ?? ""
            let chosen = byPath(target) ?? master ?? files.first
            if let chosen {
                select(chosen.id)
                desiredPath = nil
            } else {
                activeID = ""
                editor?.display(id: "", text: "", selection: nil)
            }
        } else {
            let approved =
                followsEnd ? sources[activeID].map { NSRange(location: $0.utf16.count, length: 0) } : selection
            let mapped =
                approved.map { activeReview?.range($0, toOriginal: false) ?? $0 } ?? resolve(activeID, saved)
            editor?
                .display(id: activeID, text: activeText, selection: mapped, selectEvenIfUnchanged: selection != nil)
        }
        editor?.updateReviewDecorations(ifNeeded: true)
        if old.filter({ !$0.isSource }) != files.filter({ !$0.isSource }) { assetRevision += 1 }
        updateIndex()
        if ready && (masterID != priorMaster || priorBib != automaticBibTeX) {
            resetPages()
            verifiedPDF = nil
            lastPDF = nil
            result = nil
            if live { build(full: true) }
        } else if hadDrafts || !reviewTexts.isEmpty {
            // Accepting an already visible suggestion often leaves every TeX
            // input unchanged. Keep both previews, zoom and scroll positions.
            let structural =
                old.map(\.path) != files.map(\.path)
                || old.filter { !$0.isSource } != files.filter { !$0.isSource }
            if !ready || structural
                || files.contains(where: { file in
                    guard file.isSource else { return false }
                    guard let prior = priorInput[file.id], let next = visibleSource(file.id) else { return true }
                    return !prior.sameSource(as: next)
                })
            {
                queueBuild(incoming: incoming)
            }
        } else if !incoming || old != newFiles {
            queueBuild(incoming: incoming)
        }
        redrawPeers()
    }

    /// Called only with approved-source offsets, including when undo runs
    /// after a view or writing mode change. Draft text never goes to disk.
    func writeApproved(_ edits: [SourceEdit], text: String, preview: String?) throws {
        guard let current = active, current.isSource, editSession.canAct, !edits.isEmpty else {
            throw CosetError("The source changed during editing.")
        }
        let deleting = edits.contains { $0.range.length >= 32 && $0.text.isEmpty }
        let started = preview.map { beginPageEdit(file: current.id, text: $0, removingPassage: deleting) }
        do {
            if edits.count == 1, let edit = edits.first {
                try change([
                    "op": "edit", "id": current.id, "start": edit.range.location,
                    "delete": edit.range.length, "text": edit.text,
                ])
            } else {
                let changes: [JSON] = edits.map {
                    ["start": $0.range.location, "delete": $0.range.length, "text": $0.text]
                }
                try change(["op": "batchEdit", "id": current.id, "edits": changes])
            }
        } catch {
            pageVersion += 1
            paper?.surface.committed(nil)
            throw error
        }
        sources[current.id] = text
        reviewIndex = nil
        if suggestions.contains(where: { $0.pending && !$0.isComment && $0.anchor.file == current.id }) {
            rebuildReviewText(current.id)
        }
        let exact = preview?.sameSource(as: activeText) == true
        queueBuild(removingPassage: deleting, startedPage: exact ? started : nil)
        scheduleIndex()
        redrawPeers()
    }

    /// The author gets the normal preview timing. All review metadata,
    /// including undo, uses the same durable journal as approved edits.
    func writeProposals(_ commands: [JSON], preview: String?, deleting: Bool) throws -> [String] {
        let started = preview.map { beginPageEdit(file: activeID, text: $0, removingPassage: deleting) }
        let before = activeText
        do {
            let response = try changeResult([
                "op": "track", "id": activeID, "edits": commands,
                "time": Int(Date().timeIntervalSince1970 * 1000),
            ])
            let changed = response["threads"] as? [String]
            try reloadSuggestions(tracked: changed)
            let exact = preview?.sameSource(as: activeText) == true
            if started != nil || !before.sameSource(as: activeText) {
                queueBuild(removingPassage: deleting, startedPage: exact ? started : nil)
                scheduleIndex()
            }
            redrawPeers()
            return changed ?? []
        } catch {
            pageVersion += 1
            paper?.surface.committed(nil)
            throw error
        }
    }

    /// One local journal record and one editor refresh for a reference
    /// and its definition. File IDs align with commands and the returned
    /// thread IDs, including on undo and redo in a different review view.
    @discardableResult
    func writeReference(_ files: [String], commands: [JSON], tracked: Bool, cursor: AnchorPair?) throws -> [String]
    {
        guard files.count == commands.count, !files.isEmpty, editSession.canAct,
            files.allSatisfy({ file($0)?.isSource == true })
        else {
            throw CosetError("A source file is no longer available.")
        }
        let now = Int(Date().timeIntervalSince1970 * 1000)
        var groups = [JSON]()
        var i = 0
        while i < files.count {
            let start = i
            repeat { i += 1 } while i < files.count && files[i] == files[start]
            groups.append(["id": files[start], "edits": Array(commands[start..<i]), "time": now])
        }
        let response = try changeResult(["op": tracked ? "trackFiles" : "editFiles", "files": groups])
        try refresh(anchored: cursor)
        return response["threads"] as? [String] ?? []
    }

    func changePreviewSource() {
        reading.cancel()
        updateIndex()
        // An export fallback or a late result must never cross from the
        // proposed version to Original, or back, after a failed compilation.
        verifiedPDF = nil
        buildSerial += 1
        latestApplied = buildSerial
        building = false
        queueBuild()
    }

    func makeFile(_ path: String, text: String = "") throws {
        try validateName(path)
        guard text.utf8.count <= 4 * 1024 * 1024, !text.utf8.contains(0) else {
            throw CosetError("Use UTF-8 source files up to 4 MiB.")
        }
        let id = try change(["op": "create", "path": path, "text": text])
        try refresh()
        select(id)
    }
    func rename(_ id: String, to path: String) throws {
        try validateName(path, source: file(id)?.isSource ?? true)
        try change(["op": "rename", "id": id, "path": path])
        try refresh()
        if id == masterID { defaults.set(path, forKey: draftKey + ".master") }
    }
    func validateName(_ p: String, source: Bool = true) throws {
        _ = try replica.call(["op": "checkPath", "path": p, "asset": !source, "rules": status.str("rules")])
    }
    func remove(_ id: String) throws {
        try change(["op": "delete", "id": id])
        try refresh()
    }
    func select(_ id: String) {
        guard let f = file(id) else { return }
        if activeID != id {
            if suggestionPanel?.cardID != nil, discussionAnchor?.file != id { leaveDiscussionFocus() }
            editor?.vim.reset()
            if let editor, !activeID.isEmpty {
                if editor.vim.enabled { vimMarks.set("\"", at: editor.selectedRange().location, in: self) }
                savedPositions[activeID] = editor.selectedRange()
                savedMarks[activeID] = anchor(activeID, editor.selectedRange())
                scrollPositions[activeID] = editor.visibleRect.origin
            }
            activeID = id
            if !openIDs.contains(id) { openIDs.append(id) }
            editor?.display(id: id, text: activeText, selection: savedPosition(id))
            if layout == .paper { layout = .split }
            redrawPeers()
            updateIndex()
        }
        defaults.set(f.path, forKey: draftKey + ".active")
        announce()
    }
    func adjacentTab(backward: Bool) {
        guard let index = openIDs.firstIndex(of: activeID),
              let target = ReadingUI.adjacentTab(index, count: openIDs.count, backward: backward)
        else { return }
        select(openIDs[target])
    }
    func closeTab(_ id: String) {
        guard openIDs.count > 1, let index = openIDs.firstIndex(of: id) else { return }
        openIDs.remove(at: index)
        if id == activeID { select(openIDs[min(openIDs.count - 1, index)]) }
    }
    /// A jump from an asset or PDF-only mode has to wait for SwiftUI to mount
    /// the editor. Cancel the request if another navigation wins before then.
    func withSourceEditor(_ id: String, perform: @escaping (SourceView) -> Void) {
        let branch = liveID
        func apply(_ attempt: Int) {
            guard !closed, activeID == id, liveID == branch, !switchingBranch, layout != .paper else { return }
            if let editor, editor.window != nil, editor.fileID == id {
                perform(editor)
            } else if attempt < 8 {
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { apply(attempt + 1) }
            }
        }
        apply(0)
    }
    func visitFile(_ id: String, remember: Bool = true) {
        guard file(id) != nil, !switchingBranch, editor?.hasMarkedText() != true else { return }
        if remember && id != activeID { references.rememberPosition() }
        if showsDiscussion { leaveDiscussionFocus() }
        if layout == .paper { layout = .split }
        select(id)
    }
    func navigate(_ id: String, line: Int) {
        guard file(id)?.isSource == true, !switchingBranch, editor?.hasMarkedText() != true else { return }
        references.rememberPosition()
        visitFile(id, remember: false)
        withSourceEditor(id) { $0.jump(to: line) }
    }
    func setMaster(_ file: ProjectFile, automatic: Bool? = nil) {
        guard file.isTeX, !reviewer, !switchingBranch, !checkoutBlocked else { return }
        let automatic = automatic ?? automaticBibTeX
        do {
            try change(["op": "setBuildSettings", "id": file.id, "bibliography": automatic])
        } catch { self.error(error); return }
        resetPages()
        automaticBibTeX = automatic
        masterID = file.id
        updateIndex()
        defaults.set(file.path, forKey: draftKey + ".master")
        lastPDF = nil
        verifiedPDF = nil
        result = nil
        build(full: true)
    }
    func choosePane(_ p: NavigationPane) {
        if p != .discussions, case .list = suggestionPanel { focusDiscussion(nil, reveal: false) }
        pane = p
        sidebar = true
        if p == .git { git.refresh() }
        if p == .references || p == .issues { references.updateReport() }
    }
    func reveal(_ f: ProjectFile? = nil) {
        if let f {
            NSWorkspace.shared.activateFileViewerSelecting([root.appendingPathComponent(f.path)])
        } else {
            NSWorkspace.shared.open(root)
        }
    }
    func showRecovery() {
        guard let state else { return }
        do {
            NSWorkspace.shared.open(try FileHistory.recoveryFolder(state))
        } catch { self.error(error) }
    }
    func showHistory(_ id: String, revision: Int? = nil, session: Int? = nil) {
        guard sheet == nil, isConnected else { return }
        let draft = reviews.first { !$0.external && $0.fileID == id }
        guard let path = file(id).flatMap({ $0.isSource ? $0.path : nil }) ?? draft?.path else {
            notify("Select a source file to view its history.")
            return
        }
        guard prepareHistory() else { return }
        let browser = FileHistory(project: self, file: id, path: path, revision: revision, session: session)
        historyBrowser = browser
        sheet = .history
        browser.load()
    }
    func showProjectHistory() {
        guard sheet == nil, isConnected, prepareHistory() else { return }
        let browser = ProjectTimeline(project: self)
        timeline = browser
        sheet = .projectHistory
        browser.load()
    }
    func showCatchUp() {
        guard sheet == nil, isConnected, !switchingBranch, prepareHistory() else { return }
        let browser = PaperCatchUp(self)
        catchUp = browser
        sheet = .catchUp
        browser.refresh()
    }

    var outsidePrompt: OutsideReviewPrompt {
        OutsideReviewPrompt(reviews, shown: shownOutside, active: activeID)
    }

    var canReviewOutside: Bool {
        ready && isConnected && editSession.canAct && !exporting && !joinInProgress
    }

    func showExternalReview(_ row: FileRevision? = nil) {
        guard sheet == nil, canReviewOutside else { return }
        let prompt = outsidePrompt
        guard let first = row ?? prompt.first, prompt.tokens.contains(first.token), prepareHistory() else { return }
        shownOutside = prompt.tokens
        let browser = ExternalReview(self)
        externalReview = browser
        sheet = .external
        browser.compare(first)
    }
    private func prepareHistory() -> Bool {
        editor?.vim.flushMapping()
        flushDeferred()
        // Local typing updates the text cache immediately. Refresh the list's
        // revision markers before comparing one against the agent's stamp.
        do {
            let latest = try replica.entries(rules: status.str("rules"))
            if latest != files { files = latest }
        } catch {
            self.error(error)
            return false
        }
        return true
    }
    func saveNow(_ completion: (() -> Void)? = nil) {
        editor?.vim.flushMapping()
        let retry = memoryOnly
        let protected = protectLocalEdits()
        for token in pendingOrder where retry.contains(token) {
            if let data = outbox[token] { deliver(data, token: token) }
        }
        guard protected else { return }
        guard service.connected else {
            notify("Waiting for the local service")
            return
        }
        service.send(["op": "flush"]) { [weak self] response in
            guard let self else { return }
            switch response {
            case .success(let s):
                self.status = s
                guard self.outbox.isEmpty else {
                    self.issue = "Some edits have not been accepted by the project service."
                    return
                }
                if let completion {
                    completion()
                } else if !self.externalChanges.isEmpty {
                    self.notify("External changes still need review")
                } else if self.checkoutBlocked || self.switchPending || !self.syncError.isEmpty {
                    self.notify(self.saveLabel)
                } else {
                    self.notify("Saved to \(self.name)")
                }
            case .failure(let e): self.error(e)
            }
        }
    }
    func sharing(_ request: JSON, done: ((JSON) -> Void)? = nil) {
        service.send(request) { [weak self] response in
            guard let self else { return }
            switch response {
            case .success(let data): done?(data)
            case .failure(let e):
                self.joinInProgress = false
                self.error(e)
            }
        }
    }
    var canSavePrivateCopy: Bool {
        ready && isConnected && !switchingBranch && !dirty && !exporting && journalIssue.isEmpty
    }
    func exportPrivateCopy() {
        guard canSavePrivateCopy else {
            notify("Wait for the local save to finish.")
            return
        }
        service.send(["op": "exportLocalCopy"]) { [weak self] result in
            do {
                let path = try result.get().str("folder")
                guard !path.isEmpty else { throw CosetError("Couldn’t save a private copy.") }
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path, isDirectory: true)])
            } catch { self?.error(error) }
        }
    }
}

extension Project {
    func showLiveBranches(creating: Bool = false) {
        guard sheet == nil, !switchingBranch, ready else { return }
        git.refresh()
        creatingBranch = creating && !reviewer
        sheet = .branches
    }

    func createBranch(_ name: String) {
        guard !reviewer, let request = LiveBranch.change("createBranch", name) else { return }
        changeBranch(request)
    }

    func switchBranch(to id: String) {
        guard liveID != id, let request = LiveBranch.change("switchBranch", id) else { return }
        changeBranch(request)
    }

    func retryBranch() {
        guard switchPending, let request = LiveBranch.change("retryBranch") else { return }
        changeBranch(request)
    }

    private func changeBranch(_ request: JSON) {
        guard !closed, !switchingBranch, ready else { return }
        reviewNotebook.flush()
        guard !joinInProgress, isConnected, !git.busy, !exporting, editor?.hasMarkedText() != true else {
            issue = "Finish editing and wait for any active Git operation or export to complete."
            return
        }
        guard journalIssue.isEmpty, !checkoutBlocked || request.str("op") == "retryBranch" else {
            issue = syncError
            return
        }
        editor?.vim.reset()
        flushDeferred()
        references.dismiss()
        switchingBranch = true
        editor?.isEditable = false
        issue = ""
        func finish(_ response: Result<JSON, Error>) {
            guard !closed else { return }
            switch response {
            case .success(let snapshot):
                receive(snapshot)
                guard !switchingBranch else { return }
                git.didSwitchBranch()
                if sheet == .branches { sheet = nil }
                notify("On \(liveName)")
                window?.makeFirstResponder(editor)
            case .failure(let problem):
                // If the pipe broke after Git moved, the next hello tells us
                // which branch won. Keep editing paused until then.
                switchingBranch = !service.connected
                editor?.isEditable = canEdit
                if service.connected { error(problem) }
                announce()
            }
        }
        if request.str("op") == "retryBranch" {
            service.send(request, finish)
            return
        }
        // A flush also orders all edit acknowledgements before the switch.
        // Remote uploads may continue after we leave a draft.
        service.send(["op": "flush"]) { [weak self] result in
            guard let self, !self.closed else { return }
            if case .failure(let problem) = result { return finish(.failure(problem)) }
            guard self.outbox.isEmpty else {
                return finish(.failure(CosetError("Wait for the local service to save your edits.")))
            }
            self.service.send(["op": "presence", "value": ["session": self.session, "leave": true] as JSON])
            self.service.send(request, finish)
        }
    }

    private func resetDraft(to id: String) {
        branchMerge = nil
        let nextKey = id.isEmpty ? projectKey : projectKey + ".branch." + id
        if ready {
            if let editor, !activeID.isEmpty {
                savedPositions[activeID] = editor.selectedRange()
                savedMarks[activeID] = anchor(activeID, editor.selectedRange())
                scrollPositions[activeID] = editor.visibleRect.origin
            }
            draftViews[liveID] = DraftView(
                openIDs: openIDs, marks: savedMarks, positions: savedPositions, scroll: scrollPositions)
            desiredPath = defaults.string(forKey: nextKey + ".active") ?? active?.path
            if defaults.string(forKey: nextKey + ".master") == nil, let master {
                defaults.set(master.path, forKey: nextKey + ".master")
            }
        }
        ready = false
        searchPDF.close(forget: true)
        reading.reset()
        readingMap = nil
        deferredWork?.cancel()
        deferredWork = nil
        deferred.removeAll()
        cancelIndex()
        references.reset()
        gitRefresh?.cancel()
        cancelBuildTimer()
        buildSerial += 1
        latestApplied = buildSerial
        building = false
        assetRetries = 0
        typesetter.close {}
        resetPages()
        typesetter = Self.makeTypesetter()
        result = nil
        lastPDF = nil
        verifiedPDF = nil
        page = 1
        goToPage = false
        pageCount = 0
        assetRevision += 1
        editor?.authorRuler?.synchronize(visible: false)
        editor?.display(id: "", text: "", selection: nil)
        histories.values.forEach { $0.removeAllActions() }
        histories.removeAll()
        undoPositions = UndoPositions()
        reviewTexts.removeAll()
        reviewIndex = nil
        reviewFilter = ReviewFilter()
        unreadReviewIDs = []
        suggestions = []
        suggestionPanel = nil
        peers = []
        journal = nil
        outbox.removeAll()
        pendingOrder.removeAll()
        unsent = 0
        activeID = ""
        masterID = ""
        targetID = ""
        files = []
        sources = [:]
        let prior = draftViews[id]
        openIDs = prior?.openIDs ?? []
        savedMarks = prior?.marks ?? [:]
        savedPositions = prior?.positions ?? [:]
        scrollPositions = prior?.scroll ?? [:]
    }
}

extension Project {
    // MARK: Transient, session-scoped presence
    func cursorChanged(_ range: NSRange) {
        let text = activeText as NSString
        let n = min(text.length, range.location)
        let l: Int
        if let editor, editor.fileID == activeID {
            l = editor.row(containing: n) + 1
        } else {
            l = text.substring(to: n).utf8.lazy.filter { $0 == 10 }.count + 1
        }
        let start = text.lineRange(for: NSRange(location: n, length: 0)).location
        if line != l {
            line = l
            if live, !closed { typesetter.anticipate(typesetFocus) }
        }
        let col = n - start + 1
        if column != col { column = col }
        if presencePending { return }
        presencePending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            self?.presencePending = false
            self?.announce()
            if let self, self.live, !self.closed { self.typesetter.anticipate(self.typesetFocus) }
        }
    }
    func announce() {
        guard !closed, ready, !switchingBranch, service.connected, let f = active else { return }
        presenceCounter += 1
        var info: JSON = [
            "file": f.id, "name": String(displayName.prefix(50)), "session": session, "seq": presenceCounter,
        ]
        if editor?.vim.awaitingReplacement == true { info["replacing"] = true }
        if f.isSource, let mark = anchor(f.id, editor?.selectedRange() ?? NSRange(location: 0, length: 0)) {
            info["a"] = mark.a
            info["b"] = mark.b
            if let pin = mark.first { info["first"] = ["thread": pin.thread, "offset": pin.offset] as JSON }
            if let pin = mark.last { info["last"] = ["thread": pin.thread, "offset": pin.offset] as JSON }
        }
        service.send(["op": "presence", "value": info])
    }
    private func updatePeer(_ v: JSON) {
        let key = v.str("session")
        guard !key.isEmpty, key != session else { return }
        if branchVisitors[key] != nil { branchVisitors.removeValue(forKey: key) }
        if v.flag("leave") {
            peers.removeAll { $0.id == key }
            resumePreviewIfReady()
            redrawPeers()
            return
        }
        let seq = v.int("seq")
        if peers.contains(where: { $0.id == key && $0.seq >= seq }) { return }
        let label = String(v.str("name").filter { !$0.isNewline }.prefix(50))
        let peer = Peer(
            id: key, name: label.isEmpty ? "Coauthor" : label, file: v.str("file"), mark: AnchorPair(v), seq: seq,
            seen: Date(), replacing: v.flag("replacing"))
        if let n = peers.firstIndex(where: { $0.id == key }) {
            peers[n] = peer
        } else {
            peers.append(peer)
            announce()
        }
        resumePreviewIfReady()
        redrawPeers()
    }
    func redrawPeers() {
        editor?.remoteSelections = peers.filter { $0.file == activeID }
            .compactMap { peer in
                guard let range = resolve(activeID, peer.mark) else { return nil }
                return (peer, range)
            }
    }
    func locate(_ peer: Peer) {
        guard editor?.hasMarkedText() != true, let current = presentPeers.first(where: { $0.id == peer.id }),
            let file = file(current.file) else { notify("This coauthor’s location is unavailable"); return }
        references.rememberPosition()
        visitFile(file.id, remember: false)
        guard file.isSource else { return }
        withSourceEditor(file.id) { [weak self] editor in
            guard let range = self?.resolve(file.id, current.mark) else { return }
            editor.showRange(range, select: true)
        }
    }

    // MARK: Live typesetting, log and source navigation
    private func resetPages() {
        pageVersion += 1
        paper?.surface.clear()
        if pageMilliseconds != nil { pageMilliseconds = nil }
    }
    func toggleLive() {
        live.toggle()
        defaults.set(live, forKey: projectKey + ".live")
        if live {
            build()
        } else {
            // Pausing a current preview does not invalidate its source map.
            if lastPDF != nil && pageVersion == pdfVersion {
                paper?.surface.clear()
                pageMilliseconds = nil
            } else {
                resetPages()
            }
            cancelBuildTimer()
            typesetter.anticipate(nil)
        }
    }
    private func cancelBuildTimer() {
        typesetWork?.cancel()
        typesetWork = nil
        heldPreview = nil
        buildTiming = BuildTiming()
    }
    func replacementChanged() {
        // The presence hint is transient, just like a cursor. A client that
        // misses it still receives every source change in the usual order.
        announce()
        resumePreviewIfReady()
    }
    private func shouldHoldPreview(incoming: Bool) -> Bool {
        lastPDF != nil && (editor?.vim.awaitingReplacement == true || (incoming && peers.contains { $0.replacing }))
    }
    func resumePreviewIfReady() {
        guard let heldPreview else { return }
        let incoming = heldPreview == .incoming
        guard !shouldHoldPreview(incoming: incoming) else { return }
        cancelBuildTimer()
        queueBuild(incoming: incoming)
    }
    /// Begin rendering the immutable proposed text while the main thread
    /// journals the edit. Publication waits on the main queue and checks
    /// this exact version. A rejected edit invalidates it synchronously.
    private func beginPageEdit(file: String, text: String, removingPassage: Bool = false) -> Bool {
        pageVersion += 1
        guard live, !closed, !removingPassage, lastPDF != nil, layout != .source, let paper,
            !shouldHoldPreview(incoming: false)
        else { return false }
        return paper.surface.request(self, in: paper, proposed: (file, text))
    }

    func queueBuild(incoming: Bool = false, removingPassage: Bool = false, startedPage: Bool? = nil) {
        if startedPage == nil { pageVersion += 1 }
        guard master != nil else {
            resetPages()
            cancelBuildTimer()
            lastPDF = nil
            verifiedPDF = nil
            result = nil
            building = false
            return
        }
        guard live, !needsTeX else {
            buildSerial += 1
            return
        }
        if shouldHoldPreview(incoming: incoming) {
            paper?.surface.committed(nil)
            guard heldPreview == nil else { return }
            cancelBuildTimer()
            heldPreview = incoming ? .incoming : .local
            // A lost cursor update must not leave the reader waiting for a
            // coauthor indefinitely. Local change commands end explicitly.
            if incoming {
                let limit = DispatchWorkItem { [weak self] in self?.build() }
                typesetWork = limit
                DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: limit)
            }
            return
        }
        if heldPreview != nil { cancelBuildTimer() }
        var renderingPage = startedPage ?? false
        if startedPage == nil, !incoming, !removingPassage, lastPDF != nil, let paper, layout != .source {
            renderingPage = paper.surface.request(self, in: paper)
        }
        if !renderingPage, pageMilliseconds != nil { pageMilliseconds = nil }
        paper?.surface.committed(renderingPage ? pageVersion : nil)
        let now = ProcessInfo.processInfo.systemUptime
        let isolated = !incoming && now - lastLocalTyping > 0.35
        if !incoming { lastLocalTyping = now }
        guard
            let delay = buildTiming.delay(
                remote: incoming && lastPDF != nil, removingPassage: removingPassage,
                warm: typesetter.isReadyForPreview, busy: building,
                page: renderingPage && typesetter.preparedPages != nil,
                resumeNow: isolated && renderingPage && typesetter.canResumeDocument, now: now)
        else { return }
        if delay <= 0 {
            build()
            return
        }
        typesetWork?.cancel()
        let op = DispatchWorkItem { [weak self] in
            guard let self else { return }
            if self.shouldHoldPreview(incoming: incoming) {
                self.queueBuild(incoming: incoming)
            } else {
                self.build()
            }
        }
        typesetWork = op
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: op)
    }
    private var typesetFocus: TypesetFocus? {
        guard live, let active, active.isTeX else { return nil }
        return TypesetFocus(path: active.path, line: line)
    }
    func buildInput(
        full: Bool, proposed: (file: String, text: String)? = nil,
        edition: PDFEdition? = nil
    ) -> BuildInput? {
        guard let master else { return nil }
        var source = [String: Data]()
        var assets = [String: String]()
        var copies = [String: URL]()
        for f in files {
            if f.isSource {
                let include = edition.map { $0 == .proposed } ?? (reviewView != .original)
                let preview = include ? reviewTexts[f.id]?.text : nil
                let text = proposed.flatMap { $0.file == f.id ? $0.text : nil } ?? preview ?? sources[f.id] ?? ""
                source[f.path] = Data(text.utf8)
            } else {
                assets[f.path] = f.asset
                // The compiler verifies live figures off the UI thread and
                // reuses the same digest while the outside file is pending.
                if let cached = heldAsset(f) { copies[f.path] = cached }
            }
        }
        return BuildInput(root: root, master: master.path, source: source, assets: assets,
                          assetCopies: copies, full: full, automaticBibTeX: automaticBibTeX)
    }
    func build(full: Bool = false) {
        guard !closed else { return }
        if needsTeX || full {
            let missing = !TeXSetup.has("pdflatex")
            if needsTeX != missing { needsTeX = missing }
            if missing {
                if full { notify("Install MacTeX for PDF preview. See Help → Get MacTeX.") }
                return
            }
        }
        if full { resetPages() }
        let version = pageVersion
        cancelBuildTimer()
        guard let input = buildInput(full: full) else {
            if ready { notify("Add a .tex file to start typesetting") }
            return
        }
        building = true
        buildSerial += 1
        let serial = buildSerial
        let containsDrafts = showingProposals
        let readingBuild = ReadingBuild(self)
        let sourceRevision = indexRevision
        typesetter.submit(input, focus: typesetFocus) { [weak self] result in
            guard let self, !self.closed, self.master?.path == input.master else { return }
            if serial == self.buildSerial { self.building = false }
            guard serial >= self.latestApplied else { return }
            // Avoid flashing an error from a partial remote edit already superseded by newer input.
            if !full && result.pdf == nil && self.lastPDF != nil && self.typesetWork != nil { return }
            if result.waitingForAsset && self.assetRetries < 3 && serial == self.buildSerial && self.live {
                self.assetRetries += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3 * Double(self.assetRetries)) { [weak self] in
                    guard let self, self.buildSerial == serial, self.live else { return }
                    self.build()
                }
                return
            }
            self.assetRetries = 0
            self.result = result
            if let pdf = result.pdf {
                if result.previewDuration == nil || self.latestApplied != serial {
                    self.readingMap = result.navigation.map { ReadingMap(readingBuild, $0) }
                    self.pdfVersion = version
                    self.lastPDF = pdf
                }
                // A failed future export of approved text must never use
                // a PDF containing suggestions that were later rejected.
                if !result.accelerated && !containsDrafts {
                    self.verifiedPDF = pdf
                    if serial == self.buildSerial, sourceRevision == self.indexRevision,
                        let packages = result.installedPackages
                    {
                        self.references.compiled(with: packages)
                    }
                }
                self.latestApplied = serial
            } else if version == self.pageVersion {
                self.reading.failed(version: version)
                self.paper?.surface.clear()
                self.pageMilliseconds = nil
            }
            self.editor?.needsDisplay = true
        }
    }
    func jumpToPDF() { reading.toPDF() }
    func export() {
        guard !exporting, let plan = ReviewExport(self) else { return }
        guard TeXSetup.has("pdflatex") else {
            notify("Install MacTeX to export a PDF. See Help → Get MacTeX.")
            return
        }
        let choice = PDFExportChoice(plan)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = pdfFileName
        let fallback = result?.pdf == nil && !plan.hasEdits ? verifiedPDF : nil
        panel.title = fallback == nil ? "Export PDF" : "Export last successful PDF"
        if plan.proposed != nil {
            panel.message = "Choose which version of the paper to typeset."
            let options = NSHostingView(rootView: PDFExportOptions(choice: choice))
            options.frame = NSRect(x: 0, y: 0, width: 384, height: 94)
            panel.accessoryView = options
        } else if plan.held > 0 {
            panel.message = "Exporting the approved paper. All pending changes are held for review."
        } else {
            panel.message =
                fallback == nil
                ? "Coset will typeset a clean copy of this version."
                : "The current source has errors. This exports the previous successful build."
        }
        let done: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.preparePDF(plan.input(choice.edition), fallback: fallback, saveTo: url) { _ in
                self.notify("PDF exported")
            }
        }
        if let window {
            panel.beginSheetModal(for: window, completionHandler: done)
        } else {
            done(panel.runModal())
        }
    }

    /// Export, copying, printing and system sharing use the same frozen inputs.
    /// Only the save sheet can authorize writing a previous successful PDF.
    func preparePDF(_ input: BuildInput, fallback: Data? = nil, saveTo url: URL? = nil,
                    deliver: @escaping (Data) -> Void) {
        guard !closed, !exporting, !switchingBranch, fallback == nil || url != nil else { return }
        exporting = true
        notify(fallback == nil ? "Preparing PDF…" : "Exporting previous PDF…")
        DispatchQueue.global(qos: .userInitiated).async {
            let prepared = Result<Data, Error> {
                let data: Data
                if let fallback {
                    data = fallback
                } else {
                    let engine = Typesetter(assetDigest: { $0.cosetHash })
                    defer { engine.close() }
                    let clean = engine.build(input)
                    guard let pdf = clean.pdf else {
                        throw CosetError(clean.problems.first?.message ?? "No PDF was produced.")
                    }
                    data = pdf
                }
                if let url { try data.write(to: url, options: .atomic) }
                return data
            }
            DispatchQueue.main.async {
                self.exporting = false
                guard !self.closed else { return }
                self.notice = ""
                switch prepared {
                case .success(let pdf): deliver(pdf)
                case .failure(let e): self.error(e)
                }
            }
        }
    }

    // MARK: Source index
    private func cancelIndex() {
        indexRevision += 1
        indexWork?.cancel()
        indexWork = nil
    }
    private func updateIndex() { scheduleIndex(after: 0) }
    private func scheduleIndex(after delay: TimeInterval = 0.19) {
        cancelIndex()
        references.invalidate(self, after: delay)
        let revision = indexRevision
        let text = activeText
        let work = DispatchWorkItem { [weak self] in
            let count = SourceFormat.wordCount(text)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.indexRevision == revision, !self.closed else { return }
                self.indexWork = nil
                if self.words != count { self.words = count }
                if !self.search.isEmpty { self.searchAll() }
            }
        }
        indexWork = work
        indexQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }
    static func headings(in order: [ProjectFile], sources: [String: String]) -> [Location] {
        let pattern =
            #"(?m)^[ \t]*\\(title|chapter|part|section|subsection|subsubsection)\*?(?:\[[^\]\n]*\])?\{([^}\n]+)\}"#
        let regex = try! NSRegularExpression(pattern: pattern)
        var locations = [Location]()
        for f in order where f.isTeX {
            let str = sources[f.id] ?? ""
            let ns = str as NSString
            var line = 1
            var offset = 0
            for m in regex.matches(in: str, range: NSRange(location: 0, length: ns.length)) {
                let gap = NSRange(location: offset, length: m.range.location - offset)
                line += ns.substring(with: gap).utf8.lazy.filter { $0 == 10 }.count
                offset = m.range.location
                let kind = ns.substring(with: m.range(at: 1))
                locations.append(
                    Location(
                        id: f.id + ":" + String(line), file: f.id, line: line,
                        title: ns.substring(with: m.range(at: 2)),
                        level: kind == "title" ? -1 : (kind == "subsection" ? 1 : (kind == "subsubsection" ? 2 : 0))
                    ))
            }
        }
        return locations
    }
    func searchAll() {
        guard !search.isEmpty else {
            matches = []
            return
        }
        var list = [Location]()
        for f in files where f.isSource {
            let rows = (visibleSource(f.id) ?? "").components(separatedBy: "\n")
            for (i, s) in rows.enumerated() where s.localizedCaseInsensitiveContains(search) {
                list.append(
                    Location(
                        id: f.id + ":" + String(i), file: f.id, line: i + 1,
                        title: String(s.trimmingCharacters(in: .whitespaces).prefix(180)), level: 0))
                if list.count >= 300 {
                    matches = list
                    return
                }
            }
        }
        matches = list
    }
}
