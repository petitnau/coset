import Foundation
#if os(Linux) || os(Windows)
import Crypto
#else
import CryptoKit
import LocalAuthentication
import Security
#endif

extension Data {
    var web64: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    init(web64 value: String, size: Int) throws {
        var encoded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while encoded.count % 4 != 0 { encoded += "=" }
        guard let data = Data(base64Encoded: encoded), data.count == size, data.web64 == value else {
            throw CosetError("Coset couldn’t verify the key for this project.")
        }
        self = data
    }
}

/// A bare username retains the normal directory lookup. If a fingerprint
/// was pasted, keep it all the way to the key used to seal the invitation.
struct InvitationTarget {
    let username: String
    let fingerprint: String?
    var address: String { username + (fingerprint.map { "#" + $0 } ?? "") }

    init?(_ input: String) {
        let pieces = Account.canonical(input).split(separator: "#", omittingEmptySubsequences: false)
        guard (1...2).contains(pieces.count), Account.valid(String(pieces[0])) else { return nil }
        username = String(pieces[0])
        if pieces.count == 2 {
            let code = String(pieces[1])
            guard code.range(of: #"^[a-f0-9]{64}\z"#, options: .regularExpression) != nil else { return nil }
            fingerprint = code
        } else {
            fingerprint = nil
        }
    }

    static func identifier(username: String, key: String) throws -> String {
        guard Account.valid(username) else { throw CosetError("Activate your account first.") }
        let raw = try Data(web64: key, size: 32)
        let digest = SHA256.hash(data: raw).map { String(format: "%02x", $0) }.joined()
        return "@\(username)#\(digest)"
    }

    func check(_ key: String) throws {
        if fingerprint != nil, try Self.identifier(username: username, key: key) != "@" + address {
            throw CosetError("The public ID for @\(username) doesn’t match. Check it with them before inviting.")
        }
    }
}

/// A shared account identity. An earlier activation reply can be retried
/// with the same seed. The seed never crosses the network or enters preferences.
struct Account: Codable, Equatable {
    private let seed: Data
    // Both are local Keychain data. The independent recovery credential
    // is never a property of Account, including while setup is pending.
    var device: DeviceCredential?
    var pendingDevice: DeviceEnrollment?
    var username = ""
    var pendingKey = ""
    var pendingName = ""

    init() {
        seed = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }
    var activated: Bool {
        seed.count == 32 && Self.valid(username) && pendingName.isEmpty && pendingKey.isEmpty
            && (device?.valid ?? true) && (pendingDevice?.credential.valid ?? true)
    }
    func matches(_ other: Account) -> Bool {
        activated && other.activated && username == other.username && seed == other.seed
    }

    /// The recovery format is independent of the Keychain's Codable
    /// representation. Never export activation details or local state.
    func recovery() throws -> AccountRecovery {
        guard device == nil, pendingDevice == nil else {
            throw CosetError("Use the recovery file you verified when you set up devices.")
        }
        return try AccountRecovery(sealing: recoveryPayload())
    }
    func recoveryPayload() throws -> Data {
        guard activated else { throw CosetError("Finish activating your account before creating a recovery file.") }
        var payload = seed + Data(username.utf8)
        payload.append(Data(repeating: 0, count: 56 - payload.count))
        return payload
    }
    init(recovering file: Data, code: String) throws {
        try self.init(recoveryPayload: AccountRecovery.unlock(file, code: code))
    }
    init(recoveryPayload bytes: Data) throws {
        guard bytes.count == 56 else { throw AccountRecovery.mismatch }
        let field = bytes.suffix(24)
        let name = field.prefix { $0 != 0 }
        guard field.dropFirst(name.count).allSatisfy({ $0 == 0 }),
            let user = String(data: name, encoding: .ascii), Self.valid(user)
        else { throw AccountRecovery.mismatch }
        seed = Data(bytes.prefix(32))
        username = user
    }

    private func derive(_ purpose: String) -> Data {
        HKDF<SHA256>
            .deriveKey(
                inputKeyMaterial: SymmetricKey(data: seed),
                salt: Data("Coset account v2".utf8), info: Data(purpose.utf8),
                outputByteCount: 32
            )
            .withUnsafeBytes { Data($0) }
    }
    /// Local review notes use a separate key from network authentication
    /// and project sharing. No additional Keychain lookup is needed.
    func reviewDraftKey(_ scope: String) -> SymmetricKey {
        SymmetricKey(data: derive("private-review/v1/" + scope))
    }
    var passwordAccount: Bool { device?.passwordAccount == true }
    var passwordManagement: String { derive("password/v1/manage/" + username).web64 }
    var token: String { device?.login ?? derive("authenticate").web64 }
    func legacyTicket(_ room: String) -> String { derive("folder/" + room).web64 }
    func ticket(_ room: String) -> String { device?.ticket(room) ?? legacyTicket(room) }
    private var agreement: Curve25519.KeyAgreement.PrivateKey {
        get throws { try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: derive("box")) }
    }
    var publicKey: String { get throws { try agreement.publicKey.rawRepresentation.web64 } }

    // A public ID can travel over a separate, trusted conversation. It is
    // stable across computers and contains no login or recovery credential.
    var publicID: String {
        get throws { try InvitationTarget.identifier(username: username, key: publicKey) }
    }

    func preparingRegistration(name: String, key: String) throws -> Account {
        guard username.isEmpty else { throw CosetError("Check your account in Coset.") }
        var pending = self
        pending.pendingName = Account.canonical(name)
        pending.pendingKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Account.valid(pending.pendingName), !pending.pendingKey.isEmpty else {
            throw CosetError("Use 3–24 letters, numbers or underscores, starting with a letter.")
        }
        return pending
    }

    static func canonical(_ input: String) -> String {
        let s = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return s.hasPrefix("@") ? String(s.dropFirst()) : s
    }
    static func valid(_ name: String) -> Bool {
        name.range(of: #"^[a-z][a-z0-9_]{2,23}\z"#, options: .regularExpression) != nil
    }
    private func context(_ room: String, owner: String, recipient: String) -> Data {
        Data("Coset/project/v2/\(room)/\(owner)/\(recipient)".utf8)
    }
    // HPKE authenticated mode binds each envelope to the owner, recipient and room.
    func seal(_ key: Data, room: String, for target: String, publicKey: String) throws -> String {
        let recipient = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: Data(web64: publicKey, size: 32))
        var sender = try HPKE.Sender(
            recipientKey: recipient, ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: context(room, owner: username, recipient: target), authenticatedBy: agreement)
        let data = try sender.seal(key)
        return (sender.encapsulatedKey + data).web64
    }
    func unseal(_ reply: JSON, room: String) throws -> Data {
        guard reply.str("id") == room, !reply.str("owner").isEmpty else {
            throw CosetError("Unexpected project identity.")
        }
        let data = try Data(web64: reply.str("sealed"), size: 80)
        let owner = try Curve25519.KeyAgreement.PublicKey(
            rawRepresentation: Data(web64: reply.str("public"), size: 32))
        var recipient = try HPKE.Recipient(
            privateKey: agreement, ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: context(room, owner: reply.str("owner"), recipient: username),
            encapsulatedKey: Data(data.prefix(32)), authenticatedBy: owner)
        let key = try recipient.open(Data(data.dropFirst(32)))
        let check = try Replica().call(["op": "roomID", "key": key.web64])
        guard check.str("room") == room else { throw CosetError("Project key mismatch.") }
        return key
    }
}

/// Existing activation and recovery files keep their original slot. Password
/// accounts use a separate optional session. Tests use an in-memory wallet.
enum AccountStore {
    static func read(interactive: Bool = true) throws -> Account? {
        try PasswordSession.read(interactive: interactive) {
            #if os(macOS) && !COSET_QA
                return try readLegacy(interactive: interactive)
            #else
                return try readLegacy()
            #endif
        }
    }
    #if os(macOS)
        // Authorization can fail even while the login keychain reports that
        // it is unlocked. Only errSecItemNotFound means there is no account.
        static func keychainReadError(_ status: OSStatus) -> CosetError {
            switch status {
            case errSecUserCanceled:
                return CosetError("Keychain access was canceled.")
            case errSecInteractionNotAllowed, errSecInteractionRequired:
                return CosetError("macOS couldn’t ask for Keychain access. Unlock your Mac and retry.")
            case errSecAuthFailed, OSStatus(CSSMERR_CSP_OPERATION_AUTH_DENIED):
                return CosetError("macOS denied access to your Coset account in Keychain.")
            case errSecNotAvailable, errSecNoSuchKeychain, errSecInvalidKeychain:
                return CosetError("Your login keychain is unavailable. Check it in Keychain Access.")
            default:
                return CosetError("Coset couldn’t read your account from Keychain (error \(status)).")
            }
        }
    #endif
    #if COSET_QA
        private static let testLock = NSLock()
        private static var testAccount: Account?
        private static var testDenied = false
        static func denyAccessForTest(_ denied: Bool) { testLock.withLock { testDenied = denied } }
        static func readLegacy() throws -> Account? {
            try testLock.withLock {
                if testDenied {
                    #if os(macOS)
                        throw keychainReadError(errSecAuthFailed)
                    #else
                        throw CosetError("Account access denied.")
                    #endif
                }
                return testAccount
            }
        }
        static func save(_ account: Account) throws { testLock.withLock { testAccount = account } }
        static func resetForTest() {
            testLock.withLock { testAccount = nil }
            PasswordSession.resetForTest()
        }
        static func checkForTest() throws {
            if testLock.withLock({ testDenied }) { throw CosetError("Secure storage unavailable.") }
        }
    #elseif os(Linux) || os(Windows)
        static func readLegacy() throws -> Account? { try SecretVault.read() }
        static func save(_ account: Account) throws {
            try SecretVault.write(account) { existing in
                guard let existing else { return true }
                return existing.token == account.token &&
                    (existing.username.isEmpty || existing.username == account.username) &&
                    existing.pendingDevice == account.pendingDevice &&
                    (!existing.activated || existing == account)
            }
        }
    #else
        static var query: [String: Any] {
            // The nightly is a separate app but connects to the same Coset
            // account. Keychain still controls access for this executable.
            #if COSET_NIGHTLY
                let bundle = "studio.coset.editor"
            #else
                let bundle = Bundle.main.bundleIdentifier ?? "studio.coset.local"
            #endif
            return [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: bundle + ".account.v2",
                kSecAttrAccount as String: "coset.petitnau.com",
                kSecAttrSynchronizable as String: false,
            ]
        }
        static func savedAccount(_ attributes: [String: Any], interactive: Bool) throws -> Account? {
            var item: CFTypeRef?
            var q = attributes
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            if !interactive {
                // A background account check should never request authorization
                // for the whole application. The Retry button can prompt.
                let context = LAContext()
                context.interactionNotAllowed = true
                q[kSecUseAuthenticationContext as String] = context
            }
            let status = SecItemCopyMatching(q as CFDictionary, &item)
            if status == errSecItemNotFound { return nil }
            if !interactive && (status == errSecInteractionNotAllowed || status == errSecInteractionRequired) {
                throw CosetError("Sign in to sync, or retry Keychain to use your saved account.")
            }
            guard status == errSecSuccess else { throw keychainReadError(status) }
            guard let data = item as? Data, let account = try? JSONDecoder().decode(Account.self, from: data) else {
                throw CosetError("Coset couldn’t open the account saved in Keychain. The saved item is unchanged.")
            }
            return account
        }
        static func readLegacy(interactive: Bool) throws -> Account? {
            try savedAccount(query, interactive: interactive)
        }
        static func save(_ account: Account) throws {
            let data = try JSONEncoder().encode(account)
            var attrs = query
            attrs[kSecAttrLabel as String] = "Coset · Account"
            attrs[kSecValueData as String] = data
            var result = SecItemAdd(attrs as CFDictionary, nil)
            if result == errSecDuplicateItem {
                guard let prior = try read(), prior.token == account.token,
                    prior.username.isEmpty || prior.username == account.username
                else {
                    throw CosetError("This Mac already has a different Coset account.")
                }
                result = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            }
            guard result == errSecSuccess, let check = try read(),
                check.token == account.token, check.username == account.username,
                check.pendingKey == account.pendingKey
            else {
                throw CosetError("Your account couldn’t be saved to your login Keychain.")
            }
        }
    #endif

    #if os(macOS) && !COSET_QA
        static func locked<T>(_ work: () throws -> T) throws -> T {
            let changed = CosetError("Another copy of Coset is saving the account. Try again.")
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)
            let root = support.appendingPathComponent("Coset", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let lock = Darwin.open(root.appendingPathComponent("Account.lock").path,
                                   O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lock >= 0 else { throw changed }
            defer { Darwin.close(lock) }
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw changed }
            return try work()
        }
    #endif

    /// Two explicit transitions, before the network change and after its
    /// receipt. Do not overwrite another account or a concurrent setup.
    static func transition(from expected: Account?, to next: Account) throws {
        let changed = CosetError("The account on this Mac changed. Reopen Projects before continuing.")
        guard next.activated, expected?.matches(next) ?? true else { throw changed }
        if let setup = next.pendingDevice {
            guard expected?.pendingDevice == nil, !setup.credential.first || expected != nil,
                next.device == expected?.device else { throw changed }
        } else {
            guard let expected, let pending = expected.pendingDevice,
                try pending.candidate(expected) == next else { throw changed }
        }
        #if COSET_QA
            try testLock.withLock {
                guard !testDenied, testAccount == expected else { throw changed }
                testAccount = next
            }
        #elseif os(Linux) || os(Windows)
            try SecretVault.write(next) { $0 == expected }
        #else
            // Stable and Nightly share this account. Serialize device changes
            // between the two executables, including Keychain readback.
            try locked {
                guard try read() == expected else { throw changed }
                if expected == nil {
                    try addRestored(next)
                } else {
                    let value = try JSONEncoder().encode(next)
                    guard SecItemUpdate(query as CFDictionary, [kSecValueData as String: value] as CFDictionary) == errSecSuccess else {
                        throw CosetError("Couldn’t update your login Keychain. Unlock it and try again.")
                    }
                }
                guard try read() == next else { throw changed }
            }
        #endif
    }

    /// Adding is atomic. Another copy of Coset can start an activation or
    /// finish an import after the restore sheet was opened. Never take the
    /// update path, even if a duplicate looks like the same username.
    static func addRestored(_ account: Account) throws {
        guard account.activated else { throw AccountRecovery.invalid }
        let occupied = CosetError(
            "This Mac already has an account or a pending activation. Nothing was replaced. Reopen Coset to check it."
        )
        #if COSET_QA
            try testLock.withLock {
                guard testAccount == nil else { throw occupied }
                testAccount = account
            }
        #elseif os(Linux) || os(Windows)
            try SecretVault.write(account) { $0 == nil }
        #else
            var attributes = query
            attributes[kSecAttrLabel as String] = "Coset · Account"
            attributes[kSecValueData as String] = try JSONEncoder().encode(account)
            let result = SecItemAdd(attributes as CFDictionary, nil)
            if result == errSecDuplicateItem { throw occupied }
            guard result == errSecSuccess else {
                throw CosetError("Couldn’t add the account to your login Keychain. Unlock it and try again.")
            }
        #endif
    }

    /// A one-time activation may be preloaded from a secure pipe on this Mac.
    static func provision() throws {
        #if os(Windows)
        let terminal = _isatty(STDIN_FILENO)
        #else
        let terminal = isatty(STDIN_FILENO)
        #endif
        guard terminal == 0, let value = readLine(),
            value.range(of: "^COSET(-[A-HJ-NP-Z2-9]{5}){6}$", options: .regularExpression) != nil
        else {
            throw CosetError("Expected a single activation key on standard input.")
        }
        var a = try read() ?? Account()
        guard a.username.isEmpty && (a.pendingKey.isEmpty || a.pendingKey == value) else {
            throw CosetError("Coset already has an account or a different activation key on this Mac.")
        }
        a.pendingKey = value
        try save(a)
    }
}
