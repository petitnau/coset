import AppKit
import LocalAuthentication
import SwiftUI

enum RecoveryMode: String { case create, verify, restore, setup, resume, removeDevice }

/// One sheet owns the recovery code and the unconfirmed account. Neither
/// object is put in preferences, project state, a URL or the shared log.
@MainActor
final class RecoverySession: ObservableObject {
    enum Step { case intro, keep, enter, confirm, finished }
    let mode: RecoveryMode
    let library: ProjectLibrary
    @Published private(set) var step: Step
    @Published private(set) var file: URL?
    @Published private(set) var working = ""
    @Published private(set) var issue = ""
    @Published private(set) var copied = false
    @Published var revealed = false
    @Published var savedCode = false
    @Published private(set) var typed = ""

    private var closed = false
    private var code: RecoveryCode?
    private var createdDigest: String?
    private var candidate: Account?
    private var kit: DeviceKit?
    private var setup: DeviceEnrollment?
    let removing: AccountDevice?
    @Published var computerName = String((Host.current().localizedName ?? "My Mac").prefix(48))
    @Published var replacing = ""
    @Published private(set) var computers: [AccountDevice] = []
    @Published private(set) var completedChange = ""
    private var work: Task<Void, Never>?
    private var context: LAContext?
    private var copyNumber: Int?
    private var expiry: DispatchWorkItem?
    #if COSET_QA
        let board = NSPasteboard.withUniqueName()
        var permitExport = true
        var copyLifetime: TimeInterval = 60
    #else
        private let board = NSPasteboard.general
        private let copyLifetime: TimeInterval = 60
    #endif

    init(_ mode: RecoveryMode, library: ProjectLibrary) {
        self.mode = mode
        self.library = library
        self.removing = mode == .removeDevice ? library.deviceToRemove : nil
        self.step = (mode == .create || mode == .setup) ? .intro : .enter
    }

    var busy: Bool { !working.isEmpty }
    var hasUnverifiedFile: Bool { code != nil }
    var ready: Bool { file != nil && RecoveryCode(typed) != nil && !busy }
    var username: String { candidate?.username ?? kit?.account.username ?? library.username }
    var usingDevices: Bool { setup != nil || mode == .removeDevice }
    var migrating: Bool { setup?.credential.first == true }
    var setupCode: String? {
        guard let setup, setup.credential.first else { return nil }
        return kit?.setupCode(for: setup)
    }
    var resuming: Bool { library.account?.pendingDevice != nil }
    var confirmationTitle: String {
        if removing != nil { return "Remove Computer" }
        if migrating { return resuming ? "Finish Setup" : "Turn On Device Access" }
        if setup != nil { return replacing.isEmpty ? "Add This Mac" : "Replace Computer" }
        return "Restore Account"
    }
    var displayed: String {
        if revealed, let code { return code.formatted }
        return Array(repeating: "••••", count: 8).joined(separator: "-")
    }

    /// A native secure field can commit its existing text a second time
    /// on focus loss. Only an edit may clear a failed verification. Never
    /// let a late callback repopulate a closed or confirmed sheet.
    func editCode(_ value: String) {
        guard !closed, step == .enter, !busy, value != typed else { return }
        guard value.utf8.count <= 160 else {
            typed = ""
            issue = "That’s too much text. Enter just the 32-character recovery code."
            return
        }
        typed = value
        issue = ""
    }

    private func run(_ message: String, _ operation: @escaping @MainActor () async throws -> Void) {
        guard !closed, work == nil else { return }
        issue = ""
        working = message
        work = Task {
            defer {
                working = ""
                work = nil
            }
            do {
                try Task.checkCancellation()
                try await operation()
            } catch {
                if !Task.isCancelled {
                    issue = (error as? CosetError)?.message ?? "Couldn’t complete recovery. Try again."
                }
            }
        }
    }

    private func verifyOwner(_ name: String) async throws {
        #if COSET_QA
            guard permitExport else { throw CosetError("Test authentication was cancelled.") }
        #else
            let check = LAContext()
            context = check
            defer { context = nil }
            let granted = try? await check.evaluatePolicy(
                .deviceOwnerAuthentication, localizedReason: "Create a Coset account recovery file for @\(name).")
            guard granted == true else {
                throw CosetError("Confirm your identity on this Mac to create a recovery file. No file was saved.")
            }
        #endif
    }

    func create(at destination: URL) {
        guard mode == .create || mode == .setup, step == .intro, let account = library.account,
            account.activated, account.device == nil, account.pendingDevice == nil,
            mode != .setup || (library.deviceSupport && !library.accessRemoved) else { return }
        run("Creating recovery file…") { [self] in
            try await verifyOwner(account.username)
            try Task.checkCancellation()
            guard library.account?.matches(account) == true else {
                throw CosetError("The account on this Mac changed.")
            }
            let exclusions = library.recoveryExclusions()
            let kit = try mode == .setup ? DeviceKit.make(for: account) : account.recovery()
            try await Task.detached(priority: .userInitiated) {
                try RecoveryFile.write(kit.file, to: destination, excluding: exclusions)
            }
            .value
            try Task.checkCancellation()
            issue = ""
            code = kit.code
            file = destination
            createdDigest = kit.file.cosetHash
            step = .keep
        }
    }

    func enterCode() {
        guard step == .keep, savedCode, !busy else { return }
        revealed = false
        step = .enter
    }
    func select(_ url: URL) {
        guard step == .enter, !busy else { return }
        file = url
        issue = ""
    }
    func check() {
        guard step == .enter, let file, ready else { return }
        let input = typed
        run(mode == .restore ? "Checking account…" : "Verifying file…") { [self] in
            let data = try await Task.detached(priority: .userInitiated) { try RecoveryFile.read(file) }.value
            try Task.checkCancellation()
            if let createdDigest, data.cosetHash != createdDigest {
                throw CosetError("Choose the recovery file you just saved.")
            }
            if mode == .verify || mode == .create {
                guard let current = library.account else { throw AccountRecovery.invalid }
                try AccountRecovery.verify(data, code: input, for: current)
                library.markRecoveryVerified(current)
                finish()
            } else if mode == .restore && data.count == AccountRecovery.size {
                let recovered = try Account(recovering: data, code: input)
                guard library.canRestore else {
                    throw CosetError("This Mac already has an account or a pending activation.")
                }
                try await DirectoryClient(recovered).confirmRecovery()
                try Task.checkCancellation()
                guard library.canRestore else { throw CosetError("The account on this Mac changed.") }
                // The user must see the authenticated name and explicitly
                // choose to save it. A correct code alone never imports.
                candidate = recovered
                typed = ""
                step = .confirm
            } else {
                let verified = try DeviceKit(file: data, code: input)
                try await prepareDevice(verified)
                try Task.checkCancellation()
                kit = verified
                typed = ""
                code = nil
                clearCopy()
                step = .confirm
            }
        }
    }
    private func prepareDevice(_ verified: DeviceKit) async throws {
        if let current = library.account, !current.matches(verified.account) {
            throw CosetError("This recovery file belongs to a different Coset account.")
        }
        switch mode {
        case .setup:
            guard library.account != nil, createdDigest != nil else { throw AccountRecovery.invalid }
            setup = DeviceEnrollment(kit: verified, first: true, name: computerName)
        case .resume:
            guard let prior = library.account, let pending = prior.pendingDevice else { throw AccountRecovery.invalid }
            try verified.check(prior, credential: pending.credential)
            setup = pending
            computerName = pending.name
            replacing = pending.target ?? ""
            if !pending.credential.first { computers = try await verified.devices() }
        case .restore:
            guard library.canRestore || library.accessRemoved else {
                throw CosetError("This Mac already has an account or a pending activation.")
            }
            computers = try await verified.devices()
            setup = DeviceEnrollment(kit: verified, first: false, name: computerName)
        case .removeDevice:
            guard let current = library.account, let device = current.device, let removing,
                device.id != removing.id else { throw AccountRecovery.invalid }
            try verified.check(current, credential: device)
        default: throw AccountRecovery.invalid
        }
    }
    func install() {
        if let kit, step == .confirm {
            if let removing {
                run("Removing computer…") { [self] in
                    try await library.removeComputer(removing, kit: kit)
                    completedChange = "Computer removed"
                    finish()
                }
            } else if var request = setup {
                if !resuming {
                    request.name = computerName
                    request.target = replacing.isEmpty ? nil : replacing
                }
                run("Checking device access…") { [self, request] in
                    try await library.installDevice(request, kit: kit)
                    completedChange = request.credential.first ? "Device access is on" :
                        (request.target == nil ? "This Mac is connected" : "Computer replaced")
                    finish()
                    library.refresh()
                }
            }
            return
        }
        guard mode == .restore, step == .confirm, let candidate else { return }
        run("Restoring account…") { [self] in
            try await library.restoreAccount(candidate)
            finish()
            library.refresh()
        }
    }

    func back() {
        guard !busy else { return }
        issue = ""
        typed = ""
        candidate = nil
        kit = nil
        setup = nil
        replacing = ""
        computers = []
        if step == .confirm {
            step = .enter
        } else if step == .enter && code != nil {
            step = .keep
        }
    }
    private func finish() {
        issue = ""
        clearSecrets()
        step = .finished
    }
    /// A restart or a menu command must not dismiss the only copy of a
    /// code while it is being saved. Cancelling via the sheet is explicit.
    func deferQuit() -> Bool {
        guard hasUnverifiedFile || busy else { return false }
        if hasUnverifiedFile {
            issue = "Before quitting, verify this file or choose Close to leave without verifying."
        } else {
            issue = "Finish account recovery before quitting."
        }
        return true
    }
    func close() {
        closed = true
        if library.recoverySession === self { library.recoverySession = nil }
        work?.cancel()
        context?.invalidate()
        clearSecrets()
    }
    private func clearSecrets() {
        clearCopy()
        revealed = false
        typed = ""
        code = nil
        candidate = nil
        kit = nil
        setup = nil
        computers = []
        createdDigest = nil
        savedCode = false
    }

    /// Copy only on request. Limit Universal Clipboard and mark this as
    /// sensitive for clipboard managers that honor the concealed type.
    func copyCode() {
        guard step == .keep, let code else { return }
        let item = NSPasteboardItem()
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        item.setString(code.formatted, forType: .string)
        clearCopy()
        board.prepareForNewContents(with: .currentHostOnly)
        guard board.writeObjects([item]) else {
            issue = "Couldn’t copy the code. Reveal it to save it by hand."
            return
        }
        issue = ""
        copied = true
        copyNumber = board.changeCount
        let clear = DispatchWorkItem { [weak self] in self?.clearCopy() }
        expiry = clear
        DispatchQueue.main.asyncAfter(deadline: .now() + copyLifetime, execute: clear)
    }
    func clearCopy() {
        expiry?.cancel()
        expiry = nil
        if let n = copyNumber, n == board.changeCount { board.clearContents() }
        copyNumber = nil
        copied = false
    }
}
