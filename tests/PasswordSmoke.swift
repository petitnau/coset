// Drives the same Swift/Rust exchange as all three desktop apps. The private
// pipe to the harness contains only disposable, per-room attach packets.
import Foundation

@main
struct PasswordSmoke {
    static func check(_ ok: Bool, _ why: String) throws {
        if !ok { throw CosetError(why) }
    }
    static func denied<T>(_ work: () async throws -> T) async throws {
        do { _ = try await work() } catch let error as CosetError {
            if error.message.hasPrefix("Can’t reach") { throw error }
            return
        }
        throw CosetError("A restricted account action succeeded.")
    }
    static func reply(_ value: JSON) throws {
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: value) + Data([10]))
    }
    static func main() async {
        do { try await exercise() }
        catch {
            FileHandle.standardError.write(Data(("Account check failed. " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func exercise() async throws {
        guard let activation = readLine(), let otherKey = readLine() else { throw CosetError("Missing test keys") }
        let password = "New café manuscript in winter 27!"
        let first = PasswordForm(action: .create, name: " @Emmy ", password: password, confirm: password,
                                 activation: activation, computer: "Office")
        var wrong = first
        wrong.confirm = "wrong confirmation"
        try await denied { try wrong.validate() }
        // Count normalized Unicode scalars, including spaces, on every path that sets a password.
        let boundary = "café au lait".decomposedStringWithCanonicalMapping
        for action in [PasswordForm.Action.create, .change, .reset] {
            var form = first
            form.action = action
            form.recovery = RecoveryCode().formatted
            try check(action.passwordPrompt == "At least 12 characters", "Incorrect password prompt")
            form.password = String(boundary.dropLast())
            form.confirm = form.password
            try await denied { try form.validate() }
            form.password = boundary
            form.confirm = form.password
            try form.validate()
        }
        try check(PasswordForm.Action.login.passwordPrompt.isEmpty, "Sign-in showed a new-password rule")
        try PasswordForm(action: .login, name: "emmy", password: "a short one").validate()
        let abandoned = try await PasswordAccount.prepare(first)
        let registration = try await PasswordAccount.prepare(first)
        let originalCode = registration.code!
        try check(originalCode.formatted != abandoned.code?.formatted, "Reused a discarded code")
        let office = try await PasswordAccount.confirm(registration)
        try await denied { try await PasswordAccount.confirm(abandoned) }
        try check(try await PasswordAccount.confirm(registration) == office, "Lost reply enrolled twice")
        try check(office.activated && office.passwordAccount && office.username == "emmy", "No activated account")
        try check(office.pendingKey.isEmpty && office.pendingName.isEmpty, "Stored an invite")
        let bytes = try JSONEncoder().encode(office)
        for value in [activation, password, originalCode.formatted] {
            try check(bytes.range(of: Data(value.utf8)) == nil, "Account storage contains a form value")
        }
        try check(try await PasswordSession.begin(office, remember: true).isEmpty, "Remember failed")
        PasswordSession.quitForTest()
        try check(try AccountStore.read() == office && PasswordSession.remembered, "Remembered account lost")
        try await denied { try await PasswordAccount.prepare(first) }
        var taken = first
        taken.activation = otherKey
        try await denied { try await PasswordAccount.prepare(taken) }
        var legacy = Account()
        legacy.pendingName = "sophie"
        legacy.pendingKey = otherKey
        let guest = DirectoryClient(try await DirectoryClient(legacy).register())
        var login = PasswordForm(action: .login, name: "emmy", password: "An incorrect password.")
        try await denied { try await PasswordAccount.confirm(PasswordAccount.prepare(login)) }
        login.name = "unknown"
        try await denied { try await PasswordAccount.confirm(PasswordAccount.prepare(login)) }
        login.name = "emmy"
        login.password = password.decomposedStringWithCanonicalMapping
        login.computer = "Travel"
        let travel = try await PasswordAccount.confirm(PasswordAccount.prepare(login))
        try check(office.matches(travel) && office.device != travel.device, "Device or identity mismatch")
        let api = DirectoryClient(office)
        let other = DirectoryClient(travel)
        let (room, _) = try await api.create("Methods", text: "A private theorem.")
        _ = try await api.invite("sophie", to: room)
        _ = try await guest.respond(room, accept: true)
        let key = try await api.access(room).request
        let temp = try await other.access(room).request
        let collaborator = try await guest.access(room).request
        try check(key.str("key") == temp.str("key") && key.str("key") == collaborator.str("key")
                  && key.str("ticket") != temp.str("ticket"), "Project session mismatch")
        try check(try await api.devices().count == 2, "Wrong device count")
        try reply(["office": key, "travel": temp, "other": collaborator])
        try check(readLine() == "remove", "Interrupted")
        _ = try await other.request("list")
        try await denied { try await PasswordAccount.signOut(travel, target: office.device!.id) }
        try await denied { try await PasswordAccount.signOut(office, target: travel.device!.id) }
        _ = try await api.request("list")
        try await PasswordAccount.signOut(office, target: travel.device!.id)
        try await denied { try await other.request("list") }
        try check(try await api.devices().map(\.id) == [office.device!.id], "Revoked session remained")
        try reply(["removed":true])
        try check(readLine() == "restart", "Interrupted")
        PasswordSession.quitForTest()
        AccountStore.denyAccessForTest(true)
        try await denied { try AccountStore.read() }
        let locked = try await PasswordAccount.confirm(PasswordAccount.prepare(login))
        let warning = try await PasswordSession.begin(locked, remember: true)
        try check(!warning.isEmpty && !PasswordSession.remembered, "Silently persisted while locked")
        try check(try AccountStore.read() == locked, "Locked vault blocked session")
        try check(try await DirectoryClient(locked).access(room).request.str("key") == key.str("key"),
                  "Reopened a different paper")
        try check(try await PasswordSession.end(locked).isEmpty, "Session sign-out failed")
        try await denied { try await DirectoryClient(locked).request("list") }
        AccountStore.denyAccessForTest(false)
        try check(try AccountStore.read() == office, "Locked vault sign-in replaced an existing login")
        let newPassword = "ink fog rain" // Exactly 12 characters.
        let changed = PasswordForm(action: .change, name: "emmy", password: newPassword, confirm: newPassword)
        let change = try await PasswordAccount.prepare(changed, current: office)
        let fresh = change.code!
        let trusted = try await PasswordAccount.confirm(change, current: office)
        try check(trusted == office, "Trusted change replaced this device")
        try await denied { try await PasswordAccount.confirm(PasswordAccount.prepare(login)) }
        var reset = PasswordForm(action: .reset, name: "emmy", password: "The recovered long password 29",
                                 confirm: "The recovered long password 29", recovery: originalCode.formatted)
        try await denied { try await PasswordAccount.prepare(reset) }
        reset.recovery = fresh.formatted.lowercased().replacingOccurrences(of: "-", with: " ")
        try reply(["ready":true])
        try check(readLine() == "recover", "Interrupted")
        let oldLogin = try await PasswordAccount.prepare(PasswordForm(action: .login, name: "emmy", password: newPassword))
        let recovery = try await PasswordAccount.prepare(reset)
        let recovered = try await PasswordAccount.confirm(recovery)
        try await denied { try await PasswordAccount.confirm(oldLogin) }
        try check(recovered.matches(office) && recovered.device != office.device, "Recovery changed identity")
        try await denied { try await api.request("list") }
        try await denied { try await PasswordAccount.prepare(reset) }
        login.password = newPassword
        try await denied { try await PasswordAccount.confirm(PasswordAccount.prepare(login)) }
        login.password = reset.password
        let after = try await PasswordAccount.confirm(PasswordAccount.prepare(login))
        try check(try await DirectoryClient(after).access(room).request.str("key") == key.str("key"),
                  "Recovery lost project access")
        _ = try await PasswordSession.end(office, removed: true)
        _ = try await PasswordSession.begin(after, remember: false)
        PasswordSession.quitForTest()
        try check(try AccountStore.read() == nil, "Session persisted without consent")
        try reply(["new": try await DirectoryClient(recovered).access(room).request])
        try check(readLine() == "restored", "Interrupted")
        try await denied { try await api.request("list") }
        try await denied { try await PasswordAccount.prepare(reset) }
        login.password = newPassword
        try await denied { try await PasswordAccount.confirm(PasswordAccount.prepare(login)) }
        login.password = reset.password
        let restored = try await PasswordAccount.confirm(PasswordAccount.prepare(login))
        try check(try await DirectoryClient(restored).access(room).request.str("key") == key.str("key"),
                  "Restored paper is missing its original project key")
        try await PasswordAccount.signOut(restored, target: restored.device!.id)
        try reply(["restored":true])
        try check(readLine() == "finish", "Interrupted")
        try await PasswordAccount.signOut(recovered, target: recovered.device!.id)
        try await denied { try await DirectoryClient(recovered).request("list") }
        try check(try await guest.access(room).request.str("key") == key.str("key"), "Coauthor lost access")
        try reply(["done":true])
    }
}
