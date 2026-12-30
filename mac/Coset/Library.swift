import AppKit
import SwiftUI

extension LibrarySection {
    var symbol: String {
        switch self {
        case .projects: return "square.grid.2x2"
        case .shared: return "person.2"
        case .invitations: return "tray"
        case .local: return "laptopcomputer"
        case .archived: return "archivebox"
        }
    }
}
enum LibrarySheet: Identifiable {
    case new(ProjectPicker.Destination), account, devices
    case password(PasswordForm.Action)
    case recovery(RecoveryMode)
    case people(WorkspaceProject)
    var id: String {
        switch self {
        case .new(let destination): return "new-" + destination.rawValue
        case .account: return "account"
        case .password(let action): return "password-" + action.rawValue
        case .devices: return "devices"
        case .recovery(let mode): return "recovery-" + mode.rawValue
        case .people(let p): return p.id
        }
    }
}

final class ProjectLibrary: ObservableObject {
    static let shared = ProjectLibrary()
    @Published var section = LibrarySection.projects { didSet { if oldValue != section { search = "" } } }
    @Published var sheet: LibrarySheet?
    weak var recoverySession: RecoverySession?
    var recovering: Bool {
        if case .recovery = sheet { return true }
        return false
    }
    @Published var search = ""
    @Published var account: Account?
    @Published private(set) var deviceSupport = false
    @Published private(set) var projectSupport = false
    @Published private(set) var accessRemoved = false
    @Published private(set) var computers: [AccountDevice] = []
    @Published private(set) var checkingDevices = false
    @Published var deviceIssue = ""
    @Published var deviceToRemove: AccountDevice?
    @Published private(set) var pendingRemoval: RemovalRequest?
    @Published private(set) var reconnectingFolders = false
    @Published private(set) var remainingFolders = 0
    @Published private(set) var projects = [WorkspaceProject]()
    @Published private(set) var locations = [String: WorkingFolder]()
    @Published private(set) var loaded = false
    // A project warning can be dismissed independently of a failed Keychain read.
    @Published private(set) var accountIssue: String?
    @Published private(set) var refreshing = false
    @Published var busy = false
    @Published var issue = ""
    @Published var unavailable = ""
    @Published var lastUpdate: Date?
    @Published var info = ""
    private var generation = 0
    private var loading = false
    private var timer: Timer?
    private var newWhenReady = false
    private var needsRefresh = false
    private var prefs: UserDefaults {
        #if COSET_QA
            return UserDefaults(suiteName: "studio.coset.check.\(ProcessInfo.processInfo.processIdentifier)")!
        #elseif COSET_NIGHTLY
            // Use the existing folder bindings without changing editor preferences.
            return UserDefaults(suiteName: "studio.coset.editor") ?? .standard
        #else
            return .standard
        #endif
    }
    var active: Bool { !(account?.username ?? "").isEmpty }
    var accountStage: AccountUI {
        AccountUI(active: active, registering: staged, pending: account?.pendingDevice != nil,
                  removed: accessRemoved, enrolled: account?.device != nil)
    }
    var accountStatus: String {
        if active { return "Account" }
        if !loaded { return accountIssue == nil ? "Checking Keychain…" : "Account unavailable" }
        return staged ? "Activation pending" : "Sign In"
    }
    var username: String { account?.username ?? "" }
    var picker: ProjectPicker.Context {
        ProjectPicker.Context(viewer: username, online: client != nil && unavailable.isEmpty,
                              canManage: projectSupport)
    }
    var canRestore: Bool { loaded && !loading && account == nil && !busy }
    var staged: Bool { !(account?.pendingKey ?? "").isEmpty }
    var pending: [WorkspaceProject] { projects.filter(\.pending).sorted { $0.invited > $1.invited } }
    var mine: [WorkspaceProject] { projects.filter { !$0.pending } }
    var client: DirectoryClient? {
        guard let a = account, active, !accessRemoved, a.pendingDevice == nil else { return nil }
        return DirectoryClient(a)
    }
    private var cacheKey: String { "directory.v2." + username }
    // A replacement may be on a recovered Mac. Do not reconnect folders
    // from a previous installation or publish its old outbox.
    private var locationKey: String {
        if let account, account.passwordAccount, let key = try? account.publicKey {
            return ".locations.account." + Data(key.utf8).cosetHash
        }
        guard let device = account?.device, !device.first else { return ".locations" }
        return ".locations." + device.id
    }
    private func cache<T: Codable>(_ value: T, _ suffix: String) {
        if let data = try? JSONEncoder().encode(value) { prefs.set(data, forKey: cacheKey + suffix) }
    }
    private func cached<T: Codable>(_ suffix: String, _ fallback: T) -> T {
        guard let data = prefs.data(forKey: cacheKey + suffix) else { return fallback }
        return (try? JSONDecoder().decode(T.self, from: data)) ?? fallback
    }
    @MainActor func start(interactive: Bool = false) {
        guard !loading, !busy else { return }
        if loaded {
            refresh()
            return
        }
        loading = true
        accountIssue = nil
        Task {
            defer { loading = false }
            do {
                let stored = try await Task.detached(priority: .userInitiated) {
                    try AccountStore.read(interactive: interactive)
                }.value
                account = stored
                loaded = true
                if active {
                    locations = cached(locationKey, [:])
                    projects = cached(".projects", [])
                    if let stored, stored.pendingDevice != nil {
                        await checkPendingDevice()
                    } else {
                        loadComputerState()
                        refresh()
                        reconnectLegacyFolders()
                    }
                    if newWhenReady {
                        sheet = .new(.shared)
                        newWhenReady = false
                    }
                }
            } catch { accountIssue = error.localizedDescription }
        }
        if timer == nil && !Application.testing {
            timer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in
                Task { @MainActor in
                    let model = ProjectLibrary.shared
                    guard NSApp.isActive, model.sheet == nil else { return }
                    model.refresh()
                }
            }
        }
    }

    @MainActor func requestNew() {
        guard !recovering else { return }
        section = .projects
        if active {
            sheet = .new(.shared)
        } else {
            newWhenReady = true
            section = .invitations
            if !loaded { start() }
        }
    }
    @MainActor func register(name: String, key: String) async throws {
        guard loaded else { throw CosetError("Check your account in Coset.") }
        let draft = try (account ?? Account()).preparingRegistration(name: name, key: key)
        try await Task.detached { try AccountStore.save(draft) }.value
        account = draft
        let result = try await DirectoryClient(draft).register()
        try await Task.detached { try AccountStore.save(result) }.value
        account = result
        loaded = true
        issue = ""
        section = .projects
        locations = cached(locationKey, [:])
        projects = cached(".projects", [])
        if newWhenReady {
            sheet = .new(.shared)
            newWhenReady = false
        }
    }
    /// An authenticated preview has no side effects. Check again at the
    /// point of explicit confirmation, then add a new Keychain item only.
    @MainActor func restoreAccount(_ candidate: Account) async throws {
        guard canRestore, candidate.activated else {
            throw CosetError("This Mac already has an account or a pending activation. Nothing was replaced.")
        }
        busy = true
        defer { busy = false }
        try await DirectoryClient(candidate).confirmRecovery()
        try Task.checkCancellation()
        guard account == nil, loaded else { throw CosetError("The account on this Mac changed. Reopen Projects.") }
        try await Task.detached(priority: .userInitiated) { try AccountStore.addRestored(candidate) }.value
        account = candidate
        issue = ""
        unavailable = ""
        info = ""
        search = ""
        section = .projects
        newWhenReady = false
        // Restore never opens or changes a working folder. Existing
        // bookmarks still have to pass the usual directory identity check.
        locations = cached(locationKey, [:])
        projects = []
        markRecoveryVerified(candidate)
    }

    private var recoveryCheckKey: String? {
        guard let account, account.activated, let key = try? account.publicKey else { return nil }
        let version = account.device == nil ? "v1" : "v2"
        return "recovery.checked." + version + "." + Data(key.utf8).cosetHash
    }
    var recoveryChecked: Date? {
        recoveryCheckKey.flatMap { prefs.object(forKey: $0) as? Date }
    }
    func markRecoveryVerified(_ candidate: Account) {
        guard account?.matches(candidate) == true, let key = recoveryCheckKey else { return }
        prefs.set(Date(), forKey: key)
    }

    @MainActor func refresh() {
        guard let api = client, !busy else { return }
        if refreshing {
            needsRefresh = true
            return
        }
        needsRefresh = false
        generation += 1
        let id = generation
        refreshing = true
        Task {
            defer {
                if id == generation { refreshing = false }
                if needsRefresh && !refreshing { refresh() }
            }
            do {
                let list = try await api.request("list")
                guard id == generation else { return }
                apply(list)
            } catch {
                guard id == generation else { return }
                if (error as? CosetError)?.accessRemoved == true {
                    recordRemoval(for: api.account)
                    return
                }
                unavailable = error.localizedDescription
            }
        }
    }
    @MainActor func apply(_ value: JSON) {
        guard value.str("username") == username else { return }
        guard value["projects"] is [JSON] else { return }
        deviceSupport = value.int("deviceAccess") >= 1
        projectSupport = value.int("projectAccess") >= 1
        generation += 1
        refreshing = false
        let prior = mine
        projects = value.array("projects").map(WorkspaceProject.init)
        cache(projects, ".projects")
        if projectSupport && !accessRemoved {
            // Only a successful authenticated list can retire a binding. A
            // network outage or a removed device never implies a project exit.
            for old in prior where project(old.id) == nil {
                if let location = locations.removeValue(forKey: old.id) {
                    var item = LocalProjects.entries.first { $0.location == location } ?? LocalProject(location: location)
                    let before = item
                    item.retiredRoom = old.id
                    item.alias = old.name
                    LocalProjects.update(before, to: item)
                }
                for w in CosetApp.shared.windows where w.project.sync.str("room") == old.id && w.project.sync.str("username") == username {
                    w.project.finishDisconnect(old.id)
                }
            }
            cache(locations, locationKey)
        }
        for w in CosetApp.shared.windows {
            let paper = w.project
            if let remote = project(paper.sync.str("room")), paper.sync.str("username") == username {
                paper.remote = remote
                connectSignedInFolder(paper)
                if paper.name != remote.name { paper.name = remote.name }
            }
        }
        lastUpdate = Date()
        unavailable = ""
    }
    func project(_ id: String) -> WorkspaceProject? { projects.first { $0.id == id && !$0.pending } }
    func project(at url: URL) -> WorkspaceProject? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        return mine.first { locations[$0.id]?.path == path && locations[$0.id]?.url != nil }
    }
    @MainActor func create(name: String, body: String? = nil) async throws -> WorkspaceProject {
        guard let api = client else { throw CosetError("Sign in to Coset first.") }
        let (room, list) = try await api.create(name, text: body)
        apply(list)
        search = ""
        section = .projects
        guard let created = project(room) else { throw CosetError("Refresh Projects to open your new project.") }
        return created
    }
    @MainActor func respond(_ p: WorkspaceProject, accept: Bool) {
        guard let api = client, !busy else { return }
        busy = true
        issue = ""
        Task {
            defer { busy = false }
            do {
                let list = try await api.respond(p.id, accept: accept)
                apply(list)
                if accept {
                    section = .projects
                    search = ""
                    message("Joined “\(p.name)”. Open it to choose a folder.")
                }
            } catch { issue = error.localizedDescription }
        }
    }

    @MainActor func message(_ text: String) {
        info = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.info == text { self?.info = "" }
        }
    }
    @MainActor func bind(_ id: String, username: String, folder: URL) {
        guard self.username == username, active else { return }
        do {
            locations[id] = try WorkingFolder(folder)
            cache(locations, locationKey)
        } catch { issue = error.localizedDescription }
    }

    /// The directory commit is complete before this panel is shown. Cancelling
    /// leaves an unopened project in the account and no partial download.
    @MainActor func open(_ project: WorkspaceProject, chooseExisting: Bool = false) {
        guard !busy, let project = self.project(project.id), !project.pending else { return }
        issue = ""
        info = ""
        if let existing = locations[project.id]?.url {
            CosetApp.shared.open(existing, remote: project)
            return
        }
        if project.uploading == true {
            issue = "Finish sharing “\(project.name)” from its original folder before downloading it here."
            refresh()
            return
        }
        let target: URL?
        do {
            if chooseExisting {
                let panel = NSOpenPanel()
                panel.canCreateDirectories = true
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.message = "Choose an empty folder for “\(project.name)”."
                panel.prompt = "Use Folder"
                target = panel.runModal() == .OK ? panel.url : nil
            } else {
                target = try CosetApp.shared.createFolder(title: "Open “\(project.name)”", name: project.name)
            }
        } catch {
            issue = error.localizedDescription
            return
        }
        guard let folder = target else {
            message("“\(project.name)” is available in Projects.")
            return
        }
        busy = true
        Task {
            defer { busy = false }
            do { _ = try await attach(project, to: folder) } catch { issue = error.localizedDescription }
        }
    }

    @MainActor @discardableResult
    func attach(_ p: WorkspaceProject, to folder: URL) async throws -> Project {
        guard let api = client, let current = project(p.id), current.uploading != true, !current.pending,
            locations[p.id]?.url == nil else {
            throw CosetError("Refresh your project list.")
        }
        let local = try WorkingFolder(folder)
        let localRoot = local.path + "/"
        let otherRoots = CosetApp.shared.knownRoots.map(\.path)
        guard !otherRoots.contains(where: { localRoot.hasPrefix($0 + "/") || ($0 + "/").hasPrefix(localRoot) })
        else {
            throw CosetError(
                "Choose a separate folder outside existing projects so files don’t sync to two projects.")
        }
        guard let url = local.url, url.path != "/",
            url.path != FileManager.default.homeDirectoryForCurrentUser.path,
            !locations.contains(where: { $0.value.path == local.path && $0.key != p.id }),
            !CosetApp.shared.windows.contains(where: { $0.project.root.path == url.path })
        else {
            throw CosetError("Choose a separate folder for this project.")
        }
        guard try FileManager.default.contentsOfDirectory(atPath: local.path).allSatisfy({ $0 == ".DS_Store" })
        else {
            throw CosetError("That folder contains files. Choose a new or empty folder.")
        }
        let access = try await api.access(p.id)
        guard client?.account == api.account, let latest = project(p.id), !latest.pending,
            latest.uploading != true, locations[p.id]?.url == nil
        else { throw CosetError("Refresh your project list.") }
        guard local.url != nil, try FileManager.default.contentsOfDirectory(atPath: local.path)
            .allSatisfy({ $0 == ".DS_Store" }),
            let editor = CosetApp.shared.open(url, remote: latest, access: access) else {
            throw CosetError("The destination changed. Choose a new folder.")
        }
        return editor
    }
}

extension ProjectLibrary {
    private var computerKey: String {
        ".computer." + (account?.device?.id ?? "original")
    }
    private var migrationKey: String { computerKey + ".folders" }
    private var removedMessage: String { "Access removed. This Mac’s files and unsent edits stay here." }
    private var pendingMessage: String { "Setup unconfirmed. Open Account to check this computer." }

    @MainActor private func loadComputerState() {
        accessRemoved = prefs.bool(forKey: cacheKey + computerKey + ".removed")
        if accessRemoved { unavailable = removedMessage }
        pendingRemoval = cached(computerKey + ".removal", Optional<RemovalRequest>.none)
        let queued: [String: WorkingFolder] = cached(migrationKey, [:])
        remainingFolders = queued.count
    }

    @MainActor func recordRemoval(for prior: Account) {
        guard account == prior, prior.pendingDevice == nil else { return }
        generation += 1
        refreshing = false
        needsRefresh = false
        accessRemoved = true
        prefs.set(true, forKey: cacheKey + computerKey + ".removed")
        unavailable = removedMessage
        computers = []
        deviceIssue = ""
    }

    @MainActor func loadDevices() async {
        guard let api = client, api.account.device != nil, !checkingDevices else { return }
        checkingDevices = true
        defer { checkingDevices = false }
        deviceIssue = ""
        do {
            let attempt = pendingRemoval
            let result = try await AccountUI.devices(api, checking: attempt)
            guard api.account == account, attempt == pendingRemoval else { return }
            if attempt != nil && result.outstanding == nil { clearRemoval() }
            computers = result.computers
        } catch {
            if (error as? CosetError)?.accessRemoved == true { recordRemoval(for: api.account) }
            else { deviceIssue = error.localizedDescription }
        }
    }

    @MainActor private func clearRemoval() {
        prefs.removeObject(forKey: cacheKey + computerKey + ".removal")
        pendingRemoval = nil
    }

    @MainActor func removeComputer(_ target: AccountDevice, kit: DeviceKit) async throws {
        guard let current = account, !busy, !accessRemoved else { throw CosetError("Check the current device list.") }
        let request = try RemovalRequest.prepare(target, account: current, pending: pendingRemoval, kit: kit)
        busy = true
        defer { busy = false }
        pendingRemoval = request
        cache(request, computerKey + ".removal")
        do {
            try await request.submit(current, kit: kit)
            guard account == current else { throw CosetError("The account on this Mac changed.") }
        } catch {
            if (error as? CosetError)?.accessRemoved == true { recordRemoval(for: current) }
            throw error
        }
        clearRemoval()
        computers.removeAll { $0.id == target.id }
        deviceToRemove = nil
    }

    @MainActor func installDevice(_ setup: DeviceEnrollment, kit: DeviceKit) async throws {
        let prior = account
        guard loaded, !busy, prior?.matches(kit.account) ?? true else {
            throw CosetError("The account on this Mac changed. Reopen Projects.")
        }
        busy = true
        defer { busy = false }
        let staged = try await setup.prepare(kit: kit, prior: prior, firstSupported: deviceSupport, replacing: accessRemoved)
        guard account == prior else { throw CosetError("The account on this Mac changed.") }
        if prior?.pendingDevice == nil {
            if setup.credential.first {
                // Capture only the folders approved on this Mac. A later
                // enrollment will never inherit this list or the old queue.
                cache(locations, ".computer." + setup.credential.id + ".folders")
            }
            try await Task.detached { try AccountStore.transition(from: prior, to: staged) }.value
            generation += 1
            refreshing = false
            account = staged
            unavailable = pendingMessage
        }
        do { try await finishDevice(staged, try await setup.complete(staged, kit: kit)) }
        catch {
            unavailable = pendingMessage
            throw error
        }
    }

    @MainActor func checkPendingDevice() async {
        guard let staged = account, let setup = staged.pendingDevice, !busy else { return }
        busy = true
        do {
            let confirmed = try await setup.confirmed(staged)
            try await finishDevice(staged, confirmed)
            busy = false
            refresh()
        } catch {
            busy = false
            unavailable = pendingMessage
        }
    }

    @MainActor private func finishDevice(_ staged: Account, _ verified: Account) async throws {
        guard account == staged else { throw CosetError("The account on this Mac changed.") }
        try await Task.detached { try AccountStore.transition(from: staged, to: verified) }.value
        account = verified
        generation += 1
        refreshing = false
        projects = cached(".projects", [])
        locations = cached(locationKey, [:])
        unavailable = ""
        issue = ""
        deviceIssue = ""
        computers = []
        deviceSupport = true
        section = .projects
        loadComputerState()
        markRecoveryVerified(verified)
        reconnectLegacyFolders()
    }

    @MainActor func reconnectLegacyFolders() {
        guard let api = client, api.account.device?.first == true, !reconnectingFolders else { return }
        var pending: [String: WorkingFolder] = cached(migrationKey, [:])
        guard !pending.isEmpty else { return }
        reconnectingFolders = true
        remainingFolders = pending.count
        Task {
            defer { reconnectingFolders = false }
            for (id, binding) in pending.sorted(by: { $0.key < $1.key }) {
                guard account == api.account, !accessRemoved else { return }
                guard let url = binding.url, locations[id]?.url == url else { continue }
                do {
                    let access = try await api.access(id, rebind: true)
                    guard account == api.account, !accessRemoved, binding.url == url else { return }
                    try await FolderEnrollment().connect(binding, access: access)
                    pending[id] = nil
                    cache(pending, migrationKey)
                    remainingFolders = pending.count
                } catch {
                    if (error as? CosetError)?.accessRemoved == true {
                        recordRemoval(for: api.account)
                        return
                    }
                }
            }
            if !pending.isEmpty {
                unavailable = "Some folders haven’t reconnected. Check Devices in Account."
            }
        }
    }
}

/// A temporary local connection can migrate closed folders.
/// The folder service proves its old room and account before it can rebind.
/// No account login, code or recovery key crosses the folder socket.
@MainActor private final class FolderEnrollment {
    private var service: ServiceClient?
    private var continuation: CheckedContinuation<Void, Error>?

    func connect(_ folder: WorkingFolder, access: FolderAccess) async throws {
        guard let url = folder.url else { throw CosetError("Folder unavailable.") }
        let service = ServiceClient(root: url)
        self.service = service
        defer { service.close() }
        try await withCheckedThrowingContinuation { (next: CheckedContinuation<Void, Error>) in
            continuation = next
            service.received = { [weak self, weak service] event in
                guard let self, let service, event.str("type") == "hello" else { return }
                let sync = event.obj("status").obj("sync")
                guard folder.url == url, event.obj("status").int("diskVersion") >= ServiceClient.minimumDiskVersion,
                    sync.str("room") == access.room, sync.str("username") == access.username
                else { self.finish(.failure(CosetError("Folder identity changed."))); return }
                if sync.str("device") == access.request.str("device") && !sync.flag("removed") {
                    self.finish(.success(()))
                    return
                }
                guard sync.str("device").isEmpty else {
                    self.finish(.failure(CosetError("Another computer already uses this folder.")))
                    return
                }
                service.send(access.request) { [weak self] answer in self?.finish(answer.map { _ in () }) }
            }
            service.disconnected = { [weak self] message in self?.finish(.failure(CosetError(message))) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                self?.finish(.failure(CosetError("Folder did not respond.")))
            }
            service.start()
        }
    }
    private func finish(_ result: Result<Void, Error>) {
        let next = continuation
        continuation = nil
        next?.resume(with: result)
    }
}

extension ProjectLibrary {
    private var hasOpenSharedPapers: Bool {
        CosetApp.shared.windows.contains { window in
            let p = window.project
            return p.joinInProgress || (p.shared && p.sync.str("username") == username)
        }
    }

    @MainActor private func showAccount(_ value: Account?) {
        generation += 1
        refreshing = false
        needsRefresh = false
        account = value
        accountIssue = nil
        loaded = true
        accessRemoved = false
        pendingRemoval = nil
        remainingFolders = 0
        deviceToRemove = nil
        deviceIssue = ""
        unavailable = ""
        lastUpdate = nil
        deviceSupport = false
        projectSupport = false
        computers = []
        projects = []
        locations = active ? cached(locationKey, [:]) : [:]
        if active { loadComputerState() }
        section = active && section == .invitations ? .invitations : .projects
        search = ""
        sheet = nil
    }

    @MainActor func signIn(_ form: PasswordAccount.Pending) async throws {
        guard !busy, !loading else { throw CosetError("Wait for the account check to finish.") }
        if form.action != .change && active && !accessRemoved && hasOpenSharedPapers {
            throw CosetError("Close your shared papers before switching accounts.")
        }
        guard form.action == .change || account?.passwordAccount != true || accessRemoved else {
            throw CosetError("Sign out before switching accounts.")
        }
        busy = true
        defer { busy = false }
        let prior = account
        let result = try await PasswordAccount.confirm(form, current: prior)
        guard account == prior else { throw CosetError("The account on this Mac changed.") }
        if form.action == .change {
            guard result == prior else { throw CosetError("The account changed. Sign in again.") }
            computers = []
            sheet = .account
            message("Password changed. Your other computers were signed out.")
            return
        }
        if let prior, prior.passwordAccount, accessRemoved {
            _ = try await PasswordSession.end(prior, removed: true)
        }
        let warning = try await PasswordSession.begin(result, remember: form.remember)
        showAccount(result)
        if !warning.isEmpty { issue = warning }
        if newWhenReady { sheet = .new(.shared); newWhenReady = false }
        busy = false
        refresh()
    }

    @MainActor func signOut() async throws {
        guard let current = account, current.passwordAccount, !busy else { return }
        guard !hasOpenSharedPapers else { throw CosetError("Close your shared papers before signing out.") }
        busy = true
        defer { busy = false }
        let warning = try await PasswordSession.end(current, removed: accessRemoved)
        showAccount(nil)
        if !warning.isEmpty { issue = warning }
    }

    @MainActor func signOutComputer(_ target: AccountDevice) async {
        guard let user = account, user.passwordAccount, target.id != user.device?.id, !busy else { return }
        busy = true
        defer { busy = false }
        deviceIssue = ""
        do {
            try await PasswordAccount.signOut(user, target: target.id)
            computers.removeAll { $0.id == target.id }
        } catch { deviceIssue = error.localizedDescription }
    }

    /// The folder agent can open its local history without a login. Only a
    /// verified member with a fresh room grant may start network traffic.
    @MainActor func connectSignedInFolder(_ paper: Project) {
        let sync = paper.sync
        let room = sync.str("room")
        guard sync.flag("signInRequired"), !paper.authorizingFolder, !paper.declinedReconnect,
              paper.ready, paper.isConnected, !paper.joinInProgress, !room.isEmpty else { return }
        guard let api = client, api.account.passwordAccount, let device = api.account.device,
              api.account.username == sync.str("username") else {
            if !loaded && accountIssue == nil { start() }
            return
        }
        if sync.flag("removed") && sync.str("device") == device.id {
            recordRemoval(for: api.account)
            return
        }
        if project(room) == nil {
            if !refreshing && lastUpdate == nil { refresh() }
            return
        }
        if let prompt = FolderReconnect(sync: sync, device: device.id, through: paper.status.int("seq")) {
            guard let window = CosetApp.shared.windows.first(where: { $0.project === paper })?.window,
                  window.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.messageText = prompt.title
            alert.informativeText = prompt.message
            alert.addButton(withTitle: "Keep Local")
            alert.addButton(withTitle: "Reconnect")
            paper.authorizingFolder = true
            alert.beginSheetModal(for: window) { answer in
                paper.authorizingFolder = false
                guard answer == .alertSecondButtonReturn else { paper.declinedReconnect = true; return }
                self.authorize(paper, api: api, room: room, decision: prompt.fields)
            }
            return
        }
        authorize(paper, api: api, room: room, decision: [:])
    }

    @MainActor private func authorize(_ paper: Project, api: DirectoryClient, room: String, decision: JSON) {
        guard !paper.authorizingFolder, account == api.account else { return }
        paper.authorizingFolder = true
        Task {
            defer { paper.authorizingFolder = false }
            do {
                let access = try await api.access(room)
                guard client?.account == api.account, paper.sync.str("room") == room, paper.isConnected,
                      paper.sync.flag("signInRequired"), !paper.joinInProgress else { return }
                _ = try await paper.service.perform(access.request.merging(decision) { _, value in value })
                bind(room, username: api.account.username, folder: paper.root)
            } catch {
                if (error as? CosetError)?.accessRemoved == true { recordRemoval(for: api.account) }
                else if !decision.isEmpty { paper.issue = error.localizedDescription }
            }
        }
    }
}
