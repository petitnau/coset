import Foundation

/// Swift retains the seed and recovery authority. Qt receives display data,
/// operation handles and, only when opening a folder, a scoped attach packet.
enum Accounts {
    private struct Enrollment {
        let nonce: String
        let date = Date()
        let kit: DeviceKit
        let operation: DeviceEnrollment
        let prior: Account?
    }
    private final class ResultBox: @unchecked Sendable {
        var reply: Result<JSON, Error>?
        let ready = DispatchSemaphore(value: 0)
    }
    private static let serial = NSLock()
    private static var prepared: Enrollment?
    private struct PasswordPlan {
        let nonce = UUID().uuidString
        let date = Date()
        let request: PasswordAccount.Pending
    }
    private static var passwordPlan: PasswordPlan?

    // Called from the account worker thread. Qt does not run DispatchQueue.main.
    static func call(_ v: JSON) throws -> JSON {
        serial.lock()
        defer { serial.unlock() }
        let box = ResultBox()
        Task.detached {
            do { box.reply = .success(try await perform(v)) } catch { box.reply = .failure(error) }
            box.ready.signal()
        }
        box.ready.wait()
        guard let reply = box.reply else { throw CosetError("Account operation interrupted.") }
        return try reply.get()
    }

    private static func summary(_ a: Account?) -> JSON {
        PrivateReviews.use(a)
        guard let a else { return ["active": false] }
        var value: JSON = [
            "active": a.activated, "name": a.username, "pendingName": a.pendingName,
            "passwordAccount": a.passwordAccount, "remembered": a.passwordAccount && PasswordSession.remembered,
            "registering": !a.pendingKey.isEmpty, "device": a.device?.id ?? "",
            "pendingDevice": a.pendingDevice != nil, "first": a.device?.first == true,
            "pendingFirst": a.pendingDevice?.credential.first == true,
        ]
        if a.activated, let key = try? a.publicKey {
            let version = a.passwordAccount ? "password1" : a.device == nil ? "v1" : "v2"
            value["checkID"] = version + "." + Data(key.utf8).cosetHash
            value["publicID"] = try? a.publicID
        }
        return value
    }

    private static func people(_ rows: [Collaborator]) -> JSON {
        ["members": rows.map { ["username": $0.username, "pending": $0.pending, "reviewer": $0.reviewer] as JSON }]
    }
    private static func devices(_ rows: [AccountDevice]) -> [JSON] {
        rows.map {
            [
                "id": $0.id, "name": $0.name, "platform": $0.platform,
                "joined": Int($0.joined.timeIntervalSince1970), "seen": Int($0.seen.timeIntervalSince1970),
            ]
        }
    }

    private static func removalKey(_ account: Account) throws -> String {
        guard let id = account.device?.id else { throw CosetError("Set up computer access first.") }
        return "device.removal." + id
    }

    private static func removal(_ key: String) throws -> RemovalRequest? {
        guard let data = DesktopStorage.defaults.data(forKey: key) else { return nil }
        return try JSONDecoder().decode(RemovalRequest.self, from: data)
    }

    private static func deviceList(_ api: DirectoryClient) async throws -> JSON {
        let key = try removalKey(api.account)
        let pending = try removal(key)
        let list = try await AccountUI.devices(api, checking: pending)
        if pending != nil && list.outstanding == nil { DesktopStorage.defaults.removeObject(forKey: key) }
        var result: JSON = ["devices": devices(list.computers)]
        if let attempt = list.outstanding { result["pendingRemoval"] = devices([attempt.target]).first }
        return result
    }

    private static func perform(_ v: JSON) async throws -> JSON {
        let op = v.str("op")
        if op == "cancel" {
            prepared = nil
            passwordPlan = nil
            return [:]
        }
        if let plan = prepared, Date().timeIntervalSince(plan.date) > 300 { prepared = nil }
        #if COSET_QA
            if op == "stageLegacy" {
                let pending = try Account().preparingRegistration(name: v.str("name"), key: v.str("key"))
                try AccountStore.save(pending)
                return summary(pending)
            }
            if op == "deny" {
                if v.flag("deny") { PrivateReviews.use(nil) }
                AccountStore.denyAccessForTest(v.flag("deny"))
                return [:]
            }
            if op == "reset" {
                PrivateReviews.use(nil)
                AccountStore.resetForTest()
                prepared = nil
                passwordPlan = nil
                return [:]
            }
        #endif
        // Password sign-in works even when read() would prompt or fail.
        if op == "password" || op == "confirmPassword" { return try await password(v) }
        let prior: Account?
        do { prior = try AccountStore.read() } catch {
            if op == "local" { PrivateReviews.use(nil) }
            throw error
        }
        let path = URL(fileURLWithPath: v.str("path"))
        let code = v.str("code")
        if op == "local" { return summary(prior) }
        if op == "activate" {
            let draft = try (prior ?? Account())
                .preparingRegistration(
                    name: v.str("name"), key: v.str("key").isEmpty ? (prior?.pendingKey ?? "") : v.str("key"))
            try AccountStore.save(draft)
            let result = try await DirectoryClient(draft).register()
            try AccountStore.save(result)
            return summary(result)
        }
        if op == "restoreCheck" || op == "restore" {
            let packet = try RecoveryFile.read(path)
            if packet.count == AccountRecovery.size {
                guard prior == nil else { throw CosetError("An account already exists here.") }
                let recovered = try Account(recovering: packet, code: code)
                try await DirectoryClient(recovered).confirmRecovery()
                if op == "restore" {
                    guard v.str("confirm") == recovered.username else { throw AccountRecovery.mismatch }
                    try AccountStore.addRestored(recovered)
                }
                return summary(recovered)
            }
            guard op == "restoreCheck" else { throw AccountRecovery.invalid }
            let kit = try DeviceKit(file: packet, code: code)
            if let prior {
                guard prior.matches(kit.account), let old = prior.device else { throw AccountRecovery.mismatch }
                let current = try await kit.devices()
                guard !current.contains(where: { $0.id == old.id }) else {
                    throw CosetError("This computer is already active. Open Devices to manage it.")
                }
            }
            return try await prepare(kit, prior, v, first: false)
        }
        if op == "installDevice" {
            guard let plan = prepared, v.str("nonce") == plan.nonce, plan.prior == prior else {
                throw CosetError("Check your recovery file again to confirm this computer.")
            }
            var operation = plan.operation
            if prior?.pendingDevice == nil, !operation.credential.first, !v.str("target").isEmpty {
                operation.target = v.str("target")
            }
            let staged = try await operation.prepare(
                kit: plan.kit, prior: prior, firstSupported: true, replacing: prior?.device != nil)
            if prior?.pendingDevice == nil { try AccountStore.transition(from: prior, to: staged) }
            prepared = nil
            let result = try await operation.complete(staged, kit: plan.kit)
            try AccountStore.transition(from: staged, to: result)
            return summary(result)
        }
        guard let account = prior, account.activated else {
            throw CosetError("Sign in to Coset first.")
        }
        if !v.str("user").isEmpty && account.username != v.str("user") {
            throw CosetError("Your account changed. Refresh Projects.")
        }
        let api = DirectoryClient(account)
        let room = v.str("room")
        let target = v.str("target")
        switch op {
        case "signOut":
            let message = try await PasswordSession.end(account)
            var reply = summary(nil)
            reply["notice"] = message
            return reply
        case "signOutComputer":
            guard account.device?.id != target else { throw CosetError("Choose another computer.") }
            try await PasswordAccount.signOut(account, target: target)
            return try await deviceList(api)
        case "checkEnrollment":
            if let pending = account.pendingDevice {
                let ready = try await pending.confirmed(account)
                try AccountStore.transition(from: account, to: ready)
                return summary(ready)
            }
            return summary(account)
        case "createRecovery":
            let kit = try v.flag("protect") ? DeviceKit.make(for: account) : account.recovery()
            let roots = Catalog.recoveryExclusions(v["folders"] as? [String] ?? [])
            try RecoveryFile.write(kit.file, to: path, excluding: roots)
            return ["code": kit.code.formatted, "hash": kit.file.cosetHash]
        case "verify", "prepareDevice", "resumeDevice":
            let packet = try RecoveryFile.read(path)
            if !v.str("hash").isEmpty && v.str("hash") != packet.cosetHash { throw AccountRecovery.mismatch }
            if op == "verify" {
                try AccountRecovery.verify(packet, code: code, for: account)
                return summary(account)
            }
            let kit = try DeviceKit(file: packet, code: code)
            guard account.matches(kit.account) else { throw AccountRecovery.mismatch }
            if op == "resumeDevice", account.pendingDevice == nil { throw AccountRecovery.invalid }
            return try await prepare(kit, account, v, first: account.pendingDevice?.credential.first ?? true)
        case "devices":
            return try await deviceList(api)
        case "removeDevice":
            let kit = try DeviceKit(file: RecoveryFile.read(path), code: code)
            guard let device = try await api.devices().first(where: { $0.id == target }) else {
                throw CosetError("Refresh the computer list.")
            }
            let key = try removalKey(account)
            let request = try RemovalRequest.prepare(device, account: account, pending: removal(key), kit: kit)
            // Preserve the request across a transport failure or process exit.
            // Neither the user's recovery code nor the kit is persisted.
            DesktopStorage.defaults.set(try JSONEncoder().encode(request), forKey: key)
            guard DesktopStorage.defaults.synchronize() else {
                throw CosetError("Couldn’t save the pending request on this computer.")
            }
            #if COSET_QA
                if v.flag("interruptBeforeSend") { throw CosetError("Stopped before sending") }
            #endif
            try await request.submit(account, kit: kit)
            #if COSET_QA
                if v.flag("interruptAfterSend") { throw CosetError("Stopped before clearing the receipt") }
            #endif
            DesktopStorage.defaults.removeObject(forKey: key)
            return try await deviceList(api)
        case "list":
            let list = try await api.request("list")
            guard list.str("username") == account.username, list["projects"] is [JSON] else {
                throw CosetError("Unexpected project list.")
            }
            return list
        case "create":
            let template: ProjectPicker.Template = v.flag("blank") ? .blank : .cosets
            let (id, _) = try await api.create(v.str("name"), text: template.source(name: v.str("name")))
            return ["room": id]
        case "access":
            let access = try await api.access(room, rebind: v.flag("rebind"))
            return ["packet": access.request]
        case "publish":
            let (_, packet) = try await api.publish(v.obj("seed"))
            return ["packet": packet]
        case "people": return people(try await api.people(room))
        case "invite": return people(try await api.invite(target, to: room, reviewer: v.flag("reviewer")))
        case "remove": return people(try await api.remove(target, from: room))
        case "accept", "decline": return try await api.respond(room, accept: op == "accept")
        case "acceptOwnership": return try await api.takeOwnership(WorkspaceProject(v.obj("project")))
        case "archive", "renameProject", "offerOwnership", "cancelOwnership", "leave", "deleteProject":
            var fields: JSON = ["room": room]
            for key in ["name", "archived", "target", "leave", "offer", "confirmRoom"] { fields[key] = v[key] }
            return try await api.request(op, fields)
        default: throw CosetError("Unknown account action.")
        }
    }

    private static func password(_ v: JSON) async throws -> JSON {
        let request: PasswordAccount.Pending
        if v.str("op") == "password" {
            passwordPlan = nil
            guard let action = PasswordForm.Action(rawValue: v.str("action")) else {
                throw CosetError("Choose how to sign in.")
            }
            let form = PasswordForm(action: action, name: v.str("name"), password: v.str("password"),
                confirm: v.str("confirm"), activation: v.str("key"), recovery: v.str("code"),
                computer: v.str("computer"), remember: v.flag("remember"))
            request = try await PasswordAccount.prepare(form, current: action == .change ? AccountStore.read() : nil)
            if let code = request.code {
                let plan = PasswordPlan(request: request)
                passwordPlan = plan
                let nonce = plan.nonce
                DispatchQueue.global().asyncAfter(deadline: .now() + 300) {
                    serial.withLock { if passwordPlan?.nonce == nonce { passwordPlan = nil } }
                }
                return ["nonce": nonce, "code": code.formatted, "title": action.title]
            }
        } else {
            guard let plan = passwordPlan, plan.nonce == v.str("nonce"), v.flag("saved"),
                  Date().timeIntervalSince(plan.date) < 300 else {
                throw CosetError("Start again to get a new recovery code.")
            }
            request = plan.request
        }
        let prior = request.action == .change ? try AccountStore.read() : nil
        let result = try await PasswordAccount.confirm(request, current: prior)
        passwordPlan = nil
        var notice = ""
        if request.action != .change {
            notice = try await PasswordSession.begin(result, remember: request.remember)
        }
        var response = summary(result)
        response["notice"] = notice
        return response
    }

    private static func prepare(_ kit: DeviceKit, _ prior: Account?, _ v: JSON, first: Bool) async throws -> JSON {
        let list = first ? [] : try await kit.devices()
        let name = v.str("computer").trimmingCharacters(in: .whitespacesAndNewlines)
        let operation = prior?.pendingDevice ?? DeviceEnrollment(kit: kit, first: first, name: name)
        guard DeviceEnrollment.valid(operation.name), !first || (prior != nil && prior?.device == nil) else {
            throw CosetError("Choose a computer name of up to 48 characters.")
        }
        try kit.check(prior ?? kit.account, credential: operation.credential)
        let plan = Enrollment(nonce: UUID().uuidString, kit: kit, operation: operation, prior: prior)
        prepared = plan
        return [
            "nonce": plan.nonce, "name": kit.account.username, "computer": operation.name,
            "setup": first ? kit.setupCode(for: operation) : "",
            "devices": devices(list), "target": operation.target ?? "", "resuming": prior?.pendingDevice != nil,
        ]
    }
}
