// Real Swift recovery and folder protocol. The private output pipe connects
// only to the disposable test harness, never to the build log.
import Foundation

@main
struct DeviceSmoke {
    static func check(_ ok: Bool, _ why: String) throws {
        if !ok { throw CosetError(why) }
    }
    static func denied<T>(_ attempt: () async throws -> T) async throws {
        do { _ = try await attempt() }
        catch let e as CosetError {
            if e.message.hasPrefix("Can’t reach") { throw e }
            return
        }
        throw CosetError("A forbidden operation succeeded.")
    }
    static func step(_ name: String, _ details: JSON = [:]) throws {
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: details) + Data([10]))
        guard readLine() == name else { throw CosetError("Missing test step " + name) }
    }
    static func register(_ name: String) async throws -> Account {
        var user = Account()
        user.pendingKey = readLine() ?? ""
        user.pendingName = name
        return try await DirectoryClient(user).register()
    }

    static func main() async {
        do { try await exercise() }
        catch {
            FileHandle.standardError.write(Data(("Device check failed — " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }

    static func exercise() async throws {
        let user = try await register("ada")
        let writer = DirectoryClient(user)
        let guest = DirectoryClient(try await register("bruno"))
        let oldRecovery = try user.recovery()
        let oldAccount = try Account(recovering: oldRecovery.file, code: oldRecovery.code.formatted)
        let (room, list) = try await writer.create("Notes", text: "Our proof.")
        try check(list.int("deviceAccess") == 1, "Missing server capability")
        _ = try await writer.invite("bruno", to: room)
        _ = try await guest.respond(room, accept: true)
        let (other, _) = try await guest.create("Invited", text: "A lemma.")
        _ = try await guest.invite("ada", to: other)
        let (accepted, _) = try await guest.create("Accepted", text: "A corollary.")
        _ = try await guest.invite("ada", to: accepted)
        _ = try await writer.respond(accepted, accept: true)
        let original = try await writer.access(room)
        let coauthor = try await guest.access(room)
        let initial = try await writer.access(accepted)
        let file = try DeviceKit.make(for: user)
        let wrongFile = try DeviceKit.make(for: user)
        let kit = try DeviceKit(file: file.file, code: file.code.formatted)
        let wrong = try DeviceKit(file: wrongFile.file, code: wrongFile.code.formatted)
        try await denied { try DeviceKit(file: file.file, code: wrongFile.code.formatted) }
        try await denied { try Account(recovering: file.file, code: file.code.formatted) }
        try await denied { try DeviceKit(file: oldRecovery.file, code: oldRecovery.code.formatted) }
        try check(file.file.count == AccountRecovery.deviceSize && kit.account.matches(user), "Wrong identity")
        for index in file.file.indices {
            var damaged = file.file
            damaged[index] ^= 0x80
            try await denied { try DeviceKit(file: damaged, code: file.code.formatted) }
        }
        try AccountStore.save(user)
        let setup = DeviceEnrollment(kit: kit, first: true, name: "Study Mac")
        let staged = try setup.staged(over: user)
        try await denied { try await kit.checkSetup(setup) }
        try await denied { try await kit.send(staged) }
        try await denied { try await kit.devices() }
        try check(try await writer.devices().isEmpty, "Unconfirmed device in directory")
        try step("enable", ["code": kit.setupCode(for: setup), "old": original.request, "guest": coauthor.request])

        // No other holder of the legacy seed can claim an approved setup.
        let imposter = DeviceEnrollment(kit: kit, first: true, name: setup.name)
        try await denied { try await kit.checkSetup(imposter) }
        try await denied { try await kit.send(imposter.staged(over: user)) }
        try await denied { try await wrong.checkSetup(setup) }
        try await kit.checkSetup(setup)
        AccountStore.denyAccessForTest(true)
        try await denied { try AccountStore.transition(from: user, to: staged) }
        AccountStore.denyAccessForTest(false)
        try check(try AccountStore.read() == user, "Failed staging changed the account")
        try await DirectoryClient(oldAccount).confirmRecovery()
        try AccountStore.transition(from: user, to: staged)
        try await denied { try AccountStore.transition(from: user, to: staged) }
        try await denied { try await DirectoryClient(staged).request("list") }
        try await kit.send(staged)
        // Simulate process death before writing the receipt to Keychain.
        let resumed = try JSONDecoder().decode(Account.self, from: JSONEncoder().encode(AccountStore.read()))
        let active = try await setup.confirmed(resumed)
        try AccountStore.transition(from: resumed, to: active)
        try await kit.send(staged)
        try check(try await kit.devices().count == 1, "Repeated setup duplicated a computer")
        try AccountRecovery.verify(file.file, code: file.code.formatted, for: active)
        try await denied { try AccountRecovery.verify(oldRecovery.file, code: oldRecovery.code.formatted, for: active) }
        try await denied { try AccountRecovery.verify(wrongFile.file, code: wrongFile.code.formatted, for: active) }
        try await denied { try active.recovery() }
        try await denied { try DeviceKit.make(for: active) }
        try await denied { try await DirectoryClient(oldAccount).confirmRecovery() }
        try await denied { try await writer.request("list") }
        try await denied { try await writer.invite("bruno", to: room) }
        try await denied { try await wrong.devices() }
        let current = DirectoryClient(active)
        let newAccess = try await current.access(room, rebind: true)
        let invited = try await current.access(accepted)
        try check(original.request.str("key") == newAccess.request.str("key") &&
                  initial.request.str("key") == invited.request.str("key") &&
                  original.request.str("ticket") != newAccess.request.str("ticket"), "Project identity or ticket mismatch")
        try check(try await current.request("list").array("projects").contains {
            $0.str("id") == other && $0.flag("pending")
        }, "Pending invitation missing")
        _ = try await current.respond(other, accept: true)
        _ = try await current.access(other)
        _ = try await current.create("After setup")
        _ = try await guest.remove("ada", from: accepted)
        try await denied { try await current.access(accepted) }
        let second = DeviceEnrollment(kit: kit, first: false, name: "Travel Mac")
        let secondStaged = try second.staged(over: kit.account)
        try await kit.send(secondStaged)
        let lost = try await second.confirmed(secondStaged)
        let travel = DirectoryClient(lost)
        let travelAccess = try await travel.access(room, rebind: true)
        try check(travelAccess.request["previousTicket"] == nil && active.token != lost.token &&
                  lost.ticket(room) != active.ticket(room), "Installation credentials were reused")
        try check(try await travel.devices().count == 2, "Unregistered second device")
        try await denied { try await travel.access(accepted) }
        try await denied { try await travel.request("removeDevice", [
            "target": setup.credential.id, "operation": DeviceEnrollment.operationID(),
            "public": try lost.publicKey, "authority": lost.token,
        ]) }
        try step("replace", ["first": newAccess.request, "lost": travelAccess.request])

        let bad = DeviceEnrollment(kit: kit, first: false, name: "Spare", target: String(repeating: "a", count: 64))
        try await denied { try await kit.send(bad.staged(over: kit.account)) }
        try check(try await kit.devices().count == 2, "Failed replacement made a partial change")
        let replacement = DeviceEnrollment(kit: kit, first: false, name: "Replacement", target: second.credential.id)
        let replacing = try replacement.staged(over: kit.account)
        try await kit.send(replacing)
        try await kit.send(replacing)
        let restored = try await replacement.confirmed(replacing)
        let fresh = DirectoryClient(restored)
        let access = try await fresh.access(room)
        try await denied { try await travel.request("list") }
        try await denied { try await travel.request("lookup", ["room": room, "target":"bruno"]) }
        try await denied { try await travel.access(room) }
        try await denied { try await kit.send(secondStaged) }
        try await denied { try await travel.confirmRecovery() }
        try check(try await current.devices().count == 2, "Wrong number of active computers")
        try step("remove", ["fresh": access.request])

        guard let study = try await fresh.devices().first(where: { $0.id == active.device?.id }) else {
            throw CosetError("Couldn’t locate the first computer")
        }
        let operation = DeviceEnrollment.operationID()
        try await denied { try await wrong.remove(study, from: restored, operation: operation) }
        try await denied { try await kit.remove(study, from: active, operation: operation) }
        try check(try await fresh.confirmed(operation: operation, device: nil, target: study.id) == false,
                  "Operation confirmed before removal")
        try await kit.remove(study, from: restored, operation: operation)
        try await kit.remove(study, from: restored, operation: operation)
        try check(try await fresh.confirmed(operation: operation, device: nil, target: study.id),
                  "Missing removal receipt")
        try await denied { try await current.request("list") }
        try step("check")
        try check(try await fresh.devices().map(\.id) == [replacement.credential.id], "Older access returned")
        try await denied { try await current.confirmRecovery() }
        try await denied { try await travel.confirmRecovery() }
        try await denied { try await writer.confirmRecovery() }
        _ = try await fresh.access(room)
        _ = try await guest.access(room)
        // Another trusted Mac finished the removal while this one was offline.
        // A fresh operation may acknowledge the same tombstone, and a pending
        // enrollment must not become permanently unusable in the Keychain.
        let concurrent = DeviceEnrollment.operationID()
        try await kit.remove(study, from: restored, operation: concurrent)
        try check(try await fresh.confirmed(operation: concurrent, device: nil, target: study.id),
                  "Concurrent removal lost its receipt")
        let pending = DeviceEnrollment(kit: kit, first: false, name: "Spare", target: study.id)
        let saved = try pending.staged(over: kit.account)
        try await kit.send(saved)
        let spare = try await pending.confirmed(saved)
        try check(try await DirectoryClient(spare).devices().count == 2, "Concurrent replacement stuck")
        try await denied { try await current.request("list") }
        try await denied { try await travel.access(room) }
        try step("suspend")
        try await denied { try await fresh.request("list") }
        try await denied { try await kit.devices() }
        _ = try await guest.access(room)
    }
}
