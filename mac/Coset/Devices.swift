#if os(Linux) || os(Windows)
import Crypto
#else
import CryptoKit
#endif
import Foundation

private func deviceID(_ context: String) -> String {
    SHA256.hash(data: Data(context.utf8)).map { String(format: "%02x", $0) }.joined()
}

private func randomKey() -> Data {
    SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
}

private func deviceKey(_ material: Data, _ context: String) -> String {
    HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: material), salt: Data("Coset device access v1".utf8),
        info: Data(context.utf8), outputByteCount: 32
    ).withUnsafeBytes { Data($0).web64 }
}

/// One credential per installation. The public ID never authorizes a
/// connection. Neither the login token nor any ticket opens another room.
struct DeviceCredential: Codable, Equatable, CustomDebugStringConvertible {
    private let secret: Data
    fileprivate let kitID: String?
    private let passwordVersion: Int?
    let first: Bool
    var debugDescription: String { "<private computer credential>" }
    var passwordAccount: Bool { passwordVersion == 1 && kitID == nil && !first }
    var valid: Bool { secret.count == 32 && (passwordAccount || (passwordVersion == nil && kitID?.count == 64)) }
    static func forPassword() -> DeviceCredential { DeviceCredential(kitID: nil, first: false) }
    fileprivate init(kitID: String?, first: Bool) {
        self.passwordVersion = kitID == nil ? 1 : nil
        self.secret = randomKey()
        self.kitID = kitID
        self.first = first
    }
    var login: String { deviceKey(secret, "login") }
    var id: String { deviceID("Coset/device/v1/" + login) }
    func ticket(_ room: String) -> String { deviceKey(secret, "folder/" + room) }
}

struct AccountDevice: Identifiable, Equatable, Codable {
    let id: String
    let name: String
    let platform: String
    let joined: Date
    let seen: Date
    var shortID: String { String(id.prefix(8)).uppercased() }
    var symbol: String { platform == "macOS" ? "laptopcomputer" : "desktopcomputer" }
    init(_ value: JSON) throws {
        id = value.str("id")
        name = value.str("name")
        platform = value.str("platform")
        guard id.utf8.count == 64 && id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
            !name.isEmpty, !platform.isEmpty, value.int("joined") > 0, value.int("seen") > 0
        else { throw CosetError("Couldn’t read this computer’s details.") }
        joined = Date(timeIntervalSince1970: TimeInterval(value.int("joined")))
        seen = Date(timeIntervalSince1970: TimeInterval(value.int("seen")))
    }
}

/// Persist only the proposed computer and an operation identifier before
/// the first write to the server. A lost reply can then be checked after
/// a restart. No code or authorization to add more computers is saved.
struct DeviceEnrollment: Codable, Equatable {
    let credential: DeviceCredential
    var name: String
    var target: String?
    let operation: String
    init(kit: DeviceKit, first: Bool, name: String, target: String? = nil) {
        credential = DeviceCredential(kitID: kit.id, first: first)
        operation = Self.operationID()
        self.name = name
        self.target = target
    }
    static func operationID() -> String { randomKey().cosetHash }
    static func valid(_ name: String) -> Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !clean.isEmpty && clean.unicodeScalars.count <= 48
            && clean.rangeOfCharacter(from: .controlCharacters) == nil
            && clean.range(of: #"[\u202A-\u202E\u2066-\u2069]"#, options: .regularExpression) == nil
    }
    func staged(over account: Account) throws -> Account {
        guard account.activated, account.pendingDevice == nil, Self.valid(name),
            !credential.first || (account.device == nil && target == nil)
        else { throw CosetError("Check the account and computer name.") }
        var copy = account
        copy.pendingDevice = self
        return copy
    }
    func candidate(_ staged: Account) throws -> Account {
        guard staged.activated, staged.pendingDevice == self else {
            throw CosetError("The setup request on this Mac changed.")
        }
        var copy = staged
        copy.device = credential
        copy.pendingDevice = nil
        return copy
    }
    func confirmed(_ staged: Account) async throws -> Account {
        let account = try candidate(staged)
        let client = DirectoryClient(account)
        guard try await client.confirmed(operation: operation, device: credential.id, target: target) else {
            throw CosetError("Setup unconfirmed. Verify the recovery file again to finish.")
        }
        try await client.confirmRecovery()
        return account
    }
}

/// Exists only while a user has explicitly unlocked a v2 recovery file.
/// This object is deliberately not Codable and is never placed in the vault.
struct DeviceKit: CustomDebugStringConvertible {
    #if os(Windows)
    static let platform = "Windows"
    #elseif os(Linux)
    static let platform = "Linux"
    #else
    static let platform = "macOS"
    #endif
    let account: Account
    private let authority: String
    var debugDescription: String { "<private recovery file>" }
    fileprivate var id: String { deviceID("Coset/kit/v1/" + authority) }

    static func make(for account: Account) throws -> AccountRecovery {
        guard account.device == nil, account.pendingDevice == nil else {
            throw CosetError("Use the existing recovery file for this account.")
        }
        return try AccountRecovery(sealing: account.recoveryPayload() + randomKey())
    }
    init(file: Data, code: String) throws {
        guard file.count == AccountRecovery.deviceSize else {
            throw CosetError("Choose the recovery file created when you set up devices.")
        }
        let bytes = try AccountRecovery.unlock(file, code: code)
        guard bytes.count == 88 else { throw AccountRecovery.mismatch }
        account = try Account(recoveryPayload: Data(bytes.prefix(56)))
        authority = deviceKey(Data(bytes.suffix(32)), "manage/" + account.username)
    }
    func check(_ current: Account, credential: DeviceCredential) throws {
        guard account.matches(current), credential.kitID == id else {
            throw CosetError("This isn’t the active recovery file for this account.")
        }
    }
    func setupCode(for enrollment: DeviceEnrollment) -> String {
        deviceID("Coset/setup/v1/\(account.username)/\(enrollment.credential.login)/\(authority)")
    }
    private func request(_ op: String, fields: JSON = [:]) async throws -> JSON {
        var request = fields
        request["type"] = "directory"
        request["version"] = 2
        request["username"] = account.username
        request["public"] = try account.publicKey
        request["authority"] = authority
        request["op"] = op
        let result = try await DirectoryConnection.shared.call(request)
        try DirectoryClient(account).checkRecoveryIdentity(result)
        return result
    }
    func devices() async throws -> [AccountDevice] {
        let result = try await request("recoveryDevices")
        guard result.flag("protected") else { throw CosetError("This recovery file isn’t active.") }
        return try result.array("devices").map(AccountDevice.init)
    }
    func checkSetup(_ enrollment: DeviceEnrollment) async throws {
        guard enrollment.credential.first else { throw AccountRecovery.invalid }
        try check(account, credential: enrollment.credential)
        _ = try await request("checkSetup", fields: ["login": enrollment.credential.login, "token": account.token])
    }
    /// The caller has already stored and read back the proposed credential.
    func send(_ staged: Account) async throws {
        guard let setup = staged.pendingDevice else { throw AccountRecovery.invalid }
        try check(staged, credential: setup.credential)
        var fields: JSON = [
            "operation": setup.operation, "name": setup.name.trimmingCharacters(in: .whitespacesAndNewlines),
            "platform": Self.platform, "login": setup.credential.login,
        ]
        if setup.credential.first { fields["token"] = account.token }
        if let target = setup.target { fields["target"] = target }
        let result = try await request(setup.credential.first ? "enableDevices" : "enrollDevice", fields: fields)
        let computers = try result.array("devices").map(AccountDevice.init)
        guard result.str("operation") == setup.operation,
            computers.contains(where: { $0.id == setup.credential.id }),
            !computers.contains(where: { $0.id == setup.target })
        else { throw CosetError("Couldn’t confirm the new computer. Check Devices before trying again.") }
    }
    func remove(_ target: AccountDevice, from current: Account, operation: String) async throws {
        guard let device = current.device, target.id != device.id else {
            throw CosetError("Choose another computer to remove.")
        }
        try check(current, credential: device)
        let response = try await request("removeDevice", fields: [
            "operation": operation, "target": target.id, "token": device.login, "device": device.id,
        ])
        guard response.str("operation") == operation, response.flag("protected"),
            let records = response["devices"] as? [JSON],
            records.contains(where: { $0.str("id") == device.id }),
            !records.contains(where: { $0.str("id") == target.id })
        else { throw CosetError("Removal unconfirmed. Check Devices for the result.") }
    }
}

extension DirectoryClient {
    func devices() async throws -> [AccountDevice] {
        let response = try await request("devices")
        try checkRecoveryIdentity(response)
        let list = try response.array("devices").map(AccountDevice.init)
        guard response.flag("protected") == (account.device != nil),
            account.device == nil || list.contains(where: { $0.id == account.device?.id })
        else { throw CosetError("Couldn’t verify this computer. Reopen Projects and try again.") }
        return list
    }
    func confirmed(operation: String, device: String?, target: String?) async throws -> Bool {
        let response = try await request("deviceOperation", ["operation": operation])
        guard response.str("operation") == operation, response.flag("confirmed") else { return false }
        guard response["device"] as? String == device, response["target"] as? String == target else {
            throw CosetError("The server returned a different device change.")
        }
        return true
    }
}
