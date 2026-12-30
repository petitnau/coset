import Foundation
#if os(Linux) || os(Windows)
import CosetPlatform
import Crypto
#else
import CryptoKit
#endif

/// Shared by the native Mac sheet and the Linux/Windows account worker.
/// Only protocol messages go to DirectoryConnection. Never serialize this form.
struct PasswordForm: CustomDebugStringConvertible {
    static let minimumLength = 12

    enum Action: String {
        case login, create, reset, change

        var title: String {
            switch self {
            case .login: return "Sign In"
            case .create: return "Create Account"
            case .reset: return "Reset Password"
            case .change: return "Change Password"
            }
        }
        var replacesPassword: Bool { self == .reset || self == .change }
        var passwordPrompt: String {
            self == .login ? "" : "At least \(PasswordForm.minimumLength) characters"
        }
    }

    var action: Action
    var name: String
    var password: String
    var confirm = ""
    var activation = ""
    var recovery = ""
    var computer = DeviceKit.platform
    var remember = true
    var debugDescription: String { "<private sign-in form>" }
    var username: String { Account.canonical(name) }
    var label: String { computer.trimmingCharacters(in: .whitespacesAndNewlines) }
    var invite: String { activation.trimmingCharacters(in: .whitespacesAndNewlines) }
    var normalized: String { password.precomposedStringWithCanonicalMapping }

    func validate() throws {
        guard Account.valid(username) else {
            throw CosetError("Use 3–24 letters, numbers or underscores, starting with a letter.")
        }
        if action == .create, !(1...128).contains(invite.utf8.count) {
            throw CosetError("Enter your one-time activation key.")
        }
        if action == .reset, RecoveryCode(recovery) == nil {
            throw CosetError("Enter your 32-character recovery code.")
        }
        if action != .change, !DeviceEnrollment.valid(label) {
            throw CosetError("Choose a computer name of up to 48 characters.")
        }
        guard !password.isEmpty, normalized.utf8.count <= 1024 else {
            throw CosetError(password.isEmpty ? "Enter your password." : "Choose a shorter password.")
        }
        if action != .login {
            guard normalized.unicodeScalars.count >= Self.minimumLength else {
                throw CosetError("Use at least \(Self.minimumLength) characters. Spaces count.")
            }
            guard Set(normalized).count > 1, normalized.lowercased() != username,
                !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                normalized != invite, RecoveryCode(normalized) == nil
            else { throw CosetError("Choose a different password.") }
            guard password == confirm else { throw CosetError("The passwords don’t match.") }
        }
    }
}

/// A password and a recovery code open separate, authenticated envelopes of
/// exactly the same identity. Neither envelope includes a device credential.
enum PasswordAccount {
    private static let invalid = CosetError("Check your username and password.")
    private static let mismatch = CosetError("Coset couldn’t verify the account. No local account was replaced.")
    private static let interrupted = CosetError("Sign-in was interrupted. Try again.")
    private static let recoveryError = CosetError("Check your username and recovery code.")

    private static func context(_ username: String, _ purpose: String) -> Data {
        Data("coset.petitnau.com/password/v1/\(username)/\(purpose)".utf8)
    }

    private static func seal(_ user: Account, key: SymmetricKey, purpose: String) throws -> String {
        try ChaChaPoly.seal(user.recoveryPayload(), using: key,
                            authenticating: context(user.username, purpose)).combined.web64
    }

    private static func open(_ reply: JSON, username: String, key: SymmetricKey, purpose: String) throws -> Account {
        guard reply.str("username") == username,
            let bytes = try? Data(web64: reply.str(purpose), size: 84),
            let box = try? ChaChaPoly.SealedBox(combined: bytes),
            let payload = try? ChaChaPoly.open(box, using: key, authenticating: context(username, purpose)),
            let account = try? Account(recoveryPayload: payload), account.username == username,
            try account.publicKey == reply.str("public")
        else { throw mismatch }
        return account
    }

    private static func request(_ op: String, _ who: String, _ fields: JSON) async throws -> JSON {
        var v = fields
        v["type"] = "directory"
        v["version"] = 2
        v["passwordVersion"] = 1
        v["op"] = op
        v["username"] = who
        return try await DirectoryConnection.shared.call(v)
    }

    /// The nonce, blinded request and password live only for this exchange.
    /// Finish runs Argon2id on the generic executor, never on a UI thread.
    private static func exchange(_ form: PasswordForm, _ device: DeviceCredential, authority: JSON)
        async throws -> (finish: JSON, key: SymmetricKey, receipt: String)
    {
        let login = form.action == .login
        var utf8 = Data(form.normalized.utf8)
        defer { utf8.resetBytes(in: 0..<utf8.count) }
        let handle = utf8.withUnsafeBytes { bytes in
            coset_password_start(login ? 0 : 1, form.username, bytes.bindMemory(to: UInt8.self).baseAddress!, bytes.count)
        }
        guard let handle else { throw interrupted }
        defer { coset_password_destroy(handle) }
        var start = authority
        if login { start["login"] = device.login }
        start["request"] = String(cString: coset_password_request(handle))
        let reply = try await request(login ? "loginStart" : "passwordStart", form.username, start)
        let response = reply.str("response")
        guard reply.int("passwordVersion") == 1, response.utf8.count <= 1024,
            !response.contains("\0"), (try? Data(web64: reply.str("attempt"), size: 32)) != nil,
            login || (try? Data(web64: reply.str("credential"), size: 32)) != nil
        else { throw interrupted }
        try Task.checkCancellation()
        var bytes = Data(count: 32)
        defer { bytes.resetBytes(in: 0..<bytes.count) }
        let proof = bytes.withUnsafeMutableBytes { raw in
            coset_password_finish(handle, response, device.login, raw.bindMemory(to: UInt8.self).baseAddress!)
        }
        guard let proof else { throw login ? invalid : interrupted }
        defer { coset_release(proof) }
        var finish = authority
        finish["attempt"] = reply.str("attempt")
        finish["proof"] = String(cString: proof)
        if form.action != .change {
            finish["login"] = device.login
            finish["platform"] = DeviceKit.platform
            finish["name"] = form.label
        }
        return (finish, SymmetricKey(data: bytes), reply.str("credential"))
    }

    /// Ask about the exact device after an ambiguous reply. A previous valid
    /// password on a trusted device is not proof that a password change succeeded.
    private static func finish(_ op: String, username: String, fields: JSON,
                               device: DeviceCredential, receipt: String) async throws -> JSON {
        try Task.checkCancellation()
        let result: JSON
        do {
            result = try await request(op, username, fields)
        } catch {
            guard let status = try? await request("passwordStatus", username, [
                "token": device.login, "device": device.id,
            ]), receipt.isEmpty || status.str("credential") == receipt
            else { throw error }
            result = status
        }
        guard result.str("device") == device.id, result.str("username") == username,
            receipt.isEmpty || result.str("credential") == receipt
        else { throw mismatch }
        return result
    }

    /// Verify the invite or recovery code and complete the expensive part of
    /// the exchange before presenting a new code. Confirmation needs neither
    /// the password nor a second copy of the old recovery code.
    struct Pending: CustomDebugStringConvertible {
        let action: PasswordForm.Action
        let remember: Bool
        let code: RecoveryCode?
        fileprivate let user: Account
        fileprivate let upload: JSON
        fileprivate let receipt: String
        fileprivate let loginKey: SymmetricKey?
        var debugDescription: String { "<private sign-in request>" }
    }

    static func prepare(_ form: PasswordForm, current: Account? = nil) async throws -> Pending {
        try form.validate()
        let who = form.username
        var user = Account()
        user.username = who
        var authority: JSON = [:]
        switch form.action {
        case .login:
            let device = DeviceCredential.forPassword()
            let step = try await exchange(form, device, authority: [:])
            user.device = device
            return Pending(action: .login, remember: form.remember, code: nil, user: user,
                           upload: step.finish, receipt: "", loginKey: step.key)
        case .create:
            authority["key"] = form.invite
        case .reset:
            guard let old = RecoveryCode(form.recovery) else { throw recoveryError }
            authority["recovery"] = old.accountProof(who)
            let reply = try await request("recoverAccount", who, authority)
            user = try open(reply, username: who, key: old.accountKey(who, purpose: "open"), purpose: "backup")
        case .change:
            guard let current, current.username == who, current.passwordAccount,
                  let device = current.device else { throw mismatch }
            user = current
            authority["token"] = device.login
            authority["device"] = device.id
            authority["management"] = user.passwordManagement
        }
        authority["intent"] = form.action.rawValue
        let device = user.device ?? DeviceCredential.forPassword()
        user.device = device
        let step = try await exchange(form, device, authority: authority)
        let newCode = RecoveryCode()
        var v = step.finish
        v["public"] = try user.publicKey
        v["wrapped"] = try seal(user, key: step.key, purpose: "wrapped")
        v["backup"] = try seal(user, key: newCode.accountKey(who, purpose: "open"), purpose: "backup")
        v["newRecovery"] = newCode.accountProof(who)
        v["management"] = user.passwordManagement
        return Pending(action: form.action, remember: form.remember, code: newCode, user: user,
                       upload: v, receipt: step.receipt, loginKey: nil)
    }

    static func confirm(_ pending: Pending, current: Account? = nil) async throws -> Account {
        var user = pending.user
        let who = user.username
        guard let device = user.device, pending.action != .change || user == current else { throw mismatch }
        if let key = pending.loginKey {
            let reply = try await finish("loginFinish", username: who, fields: pending.upload,
                                         device: device, receipt: "")
            do {
                user = try open(reply, username: who, key: key, purpose: "wrapped")
            } catch {
                _ = try? await request("signOut", who, [
                    "device": device.id, "token": device.login, "target": device.id,
                ])
                throw error
            }
            user.device = device
            return user
        }
        let result = try await finish("passwordFinish", username: who, fields: pending.upload,
                                      device: device, receipt: pending.receipt)
        guard try user.publicKey == result.str("public") else { throw mismatch }
        return user
    }

    static func remember(_ account: Account) async throws {
        guard account.passwordAccount else { throw mismatch }
        let reply = try await DirectoryClient(account).request("rememberDevice", [
            "passwordVersion": 1, "management": account.passwordManagement,
        ])
        guard reply.str("device") == account.device?.id, try account.publicKey == reply.str("public")
        else { throw mismatch }
    }

    static func signOut(_ account: Account, target: String) async throws {
        guard account.passwordAccount, let device = account.device, !target.isEmpty else { throw mismatch }
        var fields: JSON = ["passwordVersion": 1, "target": target]
        if target != device.id { fields["management"] = account.passwordManagement }
        let result = try await DirectoryClient(account).request("signOut", fields)
        guard result.str("target") == target, result.str("device") == device.id,
            try account.publicKey == result.str("public") else { throw mismatch }
    }
}
