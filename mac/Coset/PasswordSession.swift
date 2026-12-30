import Foundation
#if os(macOS)
import Security
#endif

/// Separate from the original account slot. A session works without any
/// secure-store access. Only the user's explicit "Remember me" saves it.
enum PasswordSession {
    private static let lock = NSLock()
    private static var current: Account?
    private static var persistent = false
    private static let changed = CosetError("The saved sign-in changed. Reopen Projects and try again.")
    private static let failed = CosetError("Coset couldn’t save this sign-in in secure storage.")

    static var remembered: Bool { lock.withLock { persistent } }

    #if COSET_QA
        private static var saved: Account?
        private static var preferred = false
        static func resetForTest() {
            lock.withLock {
                saved = nil
                preferred = false
                current = nil
                persistent = false
            }
        }
        static func quitForTest() { lock.withLock { current = nil; persistent = false } }
    #else
        private static var prefs: DesktopDefaults {
            #if os(macOS)
                #if COSET_NIGHTLY
                    return UserDefaults(suiteName: "studio.coset.editor") ?? .standard
                #else
                    return .standard
                #endif
            #else
                return DesktopStorage.defaults
            #endif
        }
        // This preference is just a routing hint. It contains no identity
        // or key, and avoids accessing two vault entries on every launch.
        private static var preferred: Bool {
            get { prefs.bool(forKey: "account.useSavedSignIn") }
            set { prefs.set(newValue, forKey: "account.useSavedSignIn") }
        }
    #endif

    static func read(interactive: Bool, or legacy: () throws -> Account?) throws -> Account? {
        try lock.withLock {
            if let current { return current }
            guard preferred else { return try legacy() }
            guard let value = try load(interactive: interactive) else { return nil }
            guard value.passwordAccount, value.activated, value.pendingDevice == nil else { throw changed }
            current = value
            persistent = true
            return value
        }
    }

    /// The OS store is optional. A denied read or save must never turn a
    /// valid network sign-in into an unusable account or touch the old slot.
    static func begin(_ user: Account, remember: Bool) async throws -> String {
        guard user.activated, user.passwordAccount, user.pendingDevice == nil else { throw changed }
        let saved = try lock.withLock { () throws -> Bool in
            guard current == nil || current?.matches(user) == true else { throw changed }
            current = user
            persistent = false
            guard remember else { return false }
            do {
                try update(user) { old in old == nil || old?.matches(user) == true }
                preferred = true
                persistent = true
                return true
            } catch { return false }
        }
        guard saved else {
            return remember ? "You’re signed in for this session. Coset couldn’t remember this computer." : ""
        }
        do {
            try await PasswordAccount.remember(user)
            return ""
        } catch {
            // The local write was verified. Be explicit if the relay has
            // not yet confirmed that this device can change the password.
            return "Your sign-in was saved. Reconnect to confirm this computer."
        }
    }

    /// The relay may have been offline just after a successful local save.
    /// Retry on a subsequent directory refresh, only for this saved session.
    static func retryRemembering(_ user: Account) async {
        guard lock.withLock({ persistent && current == user }) else { return }
        try? await PasswordAccount.remember(user)
    }

    /// Sign out at the relay first. Even if the local vault locks in the
    /// meantime, no saved login or room grant can resume the session.
    static func end(_ user: Account, removed: Bool = false) async throws -> String {
        guard let id = user.device?.id, user.passwordAccount, lock.withLock({ current == user }) else {
            throw changed
        }
        if !removed {
            do { try await PasswordAccount.signOut(user, target: id) }
            catch let error as CosetError where error.accessRemoved {}
        }
        return try lock.withLock {
            guard current == user else { throw changed }
            defer { current = nil; persistent = false }
            if persistent {
                do {
                    try update(nil) { $0 == user || $0 == nil }
                    preferred = false
                } catch {
                    return "Signed out on the server. Coset couldn’t clear the saved sign-in on this computer."
                }
            }
            return ""
        }
    }

    #if os(macOS) && !COSET_QA
        private static var query: [String: Any] {
            var result = AccountStore.query
            result[kSecAttrService as String] = (Bundle.main.bundleIdentifier == "studio.coset.nightly"
                ? "studio.coset.editor" : Bundle.main.bundleIdentifier ?? "studio.coset.local") + ".session.v1"
            return result
        }
    #endif

    private static func load(interactive: Bool = true) throws -> Account? {
        #if COSET_QA
            try AccountStore.checkForTest()
            return saved
        #elseif os(macOS)
            return try AccountStore.savedAccount(query, interactive: interactive)
        #else
            return try SecretVault.read(session: true)
        #endif
    }

    private static func update(_ next: Account?, if allowed: (Account?) -> Bool) throws {
        #if COSET_QA
            guard try allowed(load()) else { throw changed }
            saved = next
        #elseif os(macOS)
            try AccountStore.locked {
                let prior = try load()
                guard allowed(prior) else { throw changed }
                let status: OSStatus
                if let next {
                    let bytes = try JSONEncoder().encode(next)
                    let data = [kSecValueData as String: bytes]
                    if prior == nil {
                        var q = query
                        q[kSecValueData as String] = bytes
                        q[kSecAttrLabel as String] = "Coset · Sign In"
                        status = SecItemAdd(q as CFDictionary, nil)
                    } else {
                        status = SecItemUpdate(query as CFDictionary, data as CFDictionary)
                    }
                } else {
                    if prior == nil { return }
                    status = SecItemDelete(query as CFDictionary)
                }
                guard status == errSecSuccess, try load() == next else { throw failed }
            }
        #else
            try SecretVault.update(next, session: true, if: allowed)
        #endif
    }
}
