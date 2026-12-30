import Foundation

/// The host loads credentials and presents the native dialogs. The stages
/// and receipt checks are independent of Keychain and Secret Service.
enum AccountUI: String {
    case inactive, activating, pending, removed, legacy, managed

    init(active: Bool, registering: Bool, pending: Bool, removed: Bool, enrolled: Bool) {
        if !active {
            self = registering ? .activating : .inactive
        } else if pending {
            self = .pending
        } else if removed {
            self = .removed
        } else {
            self = enrolled ? .managed : .legacy
        }
    }

    var recovery: Bool { self == .legacy || self == .managed }
    var restore: Bool { self == .inactive || self == .removed }
    static let copyID = "Copy Public ID"
    static let publicIDHelp =
        "Send this ID directly to a coauthor. They can paste it instead of your username to check your account before sharing."
    static let activation = "Activate Account…"
    static let continueActivation = "Continue Activation…"
    static let restoreAccount = "Restore Account…"
    static let finishSetup = "Finish Setup…"
    static let checkSetup = "Check Setup"
    static let createFile = "Create Recovery File…"
    static let verifyFile = "Check Recovery File…"
    static let pendingDetail =
        "Check whether the server added this computer. If it didn’t, finish with the same recovery file."
    static let removedDetail =
        "Local copies and unsent edits stay here. Restore your account to open shared papers in new folders."
    static let addDetail =
        "On the new computer, choose Restore Account, select your recovery file, enter its code and name the computer. You can also remove a missing computer during setup."

    static func ordered(_ list: [AccountDevice], current: String?) -> [AccountDevice] {
        list.filter { $0.id == current } + list.filter { $0.id != current }
    }

    struct DeviceList {
        let computers: [AccountDevice]
        let outstanding: RemovalRequest?
    }

    /// The same request may have been accepted without a response, or
    /// another computer may already have removed the missing device.
    static func devices(_ api: DirectoryClient, checking pending: RemovalRequest?) async throws -> DeviceList {
        var outstanding = pending
        if let pending, try await pending.confirmed(api) { outstanding = nil }
        let list = try await api.devices()
        if let pending, !list.contains(where: { $0.id == pending.target.id }) { outstanding = nil }
        return DeviceList(computers: ordered(list, current: api.account.device?.id), outstanding: outstanding)
    }

    static func canRemove(_ id: String, current: String?, pending: String?) -> Bool {
        guard let current, !current.isEmpty, !id.isEmpty, current != id else { return false }
        return pending == nil || pending == id
    }
}

extension DeviceEnrollment {
    /// A retry uses the exact staged device and target. No new credential is
    /// persisted until the current account and any replacement are verified.
    func prepare(kit: DeviceKit, prior: Account?, firstSupported: Bool, replacing: Bool) async throws -> Account {
        try kit.check(prior ?? kit.account, credential: credential)
        if let prior, let pending = prior.pendingDevice {
            guard pending == self else { throw CosetError("Finish the current setup first.") }
            return prior
        }
        if credential.first {
            guard prior != nil, firstSupported, !replacing else { throw CosetError("Check the current account.") }
            try await kit.checkSetup(self)
        } else {
            guard prior == nil || replacing else { throw CosetError("Another account is active on this computer.") }
            let list = try await kit.devices()
            if let device = prior?.device, list.contains(where: { $0.id == device.id }) {
                throw CosetError("This computer is already active. Open Devices to manage it.")
            }
            if let target, !list.contains(where: { $0.id == target }) {
                throw CosetError("That computer is no longer active. Check Devices again.")
            }
        }
        try Task.checkCancellation()
        return try staged(over: prior ?? kit.account)
    }

    func complete(_ staged: Account, kit: DeviceKit) async throws -> Account {
        do { try await kit.send(staged) } catch {
            // Recover a lost reply using the recorded transaction. Never
            // enroll twice simply because the connection dropped.
            if let result = try? await confirmed(staged) { return result }
            throw CosetError("Setup unconfirmed. Reopen Account to check the result. " + error.localizedDescription)
        }
        return try await confirmed(staged)
    }
}

/// Persist only the existing device description and idempotency key. A
/// retry still requires the recovery file and code in the native dialog.
struct RemovalRequest: Codable, Equatable {
    let target: AccountDevice
    let operation: String

    static func prepare(
        _ target: AccountDevice, account: Account, pending: RemovalRequest?, kit: DeviceKit
    ) throws -> RemovalRequest {
        guard let current = account.device, account.pendingDevice == nil,
            AccountUI.canRemove(target.id, current: current.id, pending: pending?.target.id)
        else { throw CosetError("Check the current device list before removing a computer.") }
        try kit.check(account, credential: current)
        return pending ?? RemovalRequest(target: target, operation: DeviceEnrollment.operationID())
    }

    func confirmed(_ api: DirectoryClient) async throws -> Bool {
        try await api.confirmed(operation: operation, device: nil, target: target.id)
    }

    func submit(_ account: Account, kit: DeviceKit) async throws {
        do { try await kit.remove(target, from: account, operation: operation) } catch {
            if (error as? CosetError)?.accessRemoved == true { throw error }
            guard (try? await confirmed(DirectoryClient(account))) == true else {
                throw CosetError("Removal unconfirmed. Check Devices before trying again.")
            }
        }
    }
}

/// A different login needs confirmation before releasing an older queue.
/// The helper checks both values again inside the folder's command loop.
struct FolderReconnect {
    let previous: String
    let through: Int
    let removed: Bool
    let pending: Int
    var title: String { "Reconnect this folder?" }
    var message: String {
        if pending > 0 {
            return "This folder has unsent edits from a previous sign-in. Reconnecting will share them with your coauthors."
        }
        return "Access was removed from the previous sign-in. Reconnecting will resume sync for this folder."
    }
    var fields: JSON { ["confirmReconnect": previous, "confirmThrough": through] }
    init?(sync: JSON, device: String, through: Int) {
        previous = sync.str("device")
        removed = sync.flag("removed")
        pending = sync.int("pending")
        guard sync.flag("signInRequired"), !previous.isEmpty, !device.isEmpty,
              removed || (device != previous && pending > 0) else { return nil }
        self.through = through
    }
}
