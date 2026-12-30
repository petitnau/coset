import CryptoKit
import Darwin
import Foundation

// Disposable wallets and loopback accounts only. The optional helper
// protocol communicates with account_recovery.py through anonymous pipes.
#if !COSET_QA
    #error("AccountRecoverySmoke requires the in-memory QA wallet")
#endif

@main
struct AccountRecoverySmoke {
    static func check(_ condition: Bool, _ why: String) throws {
        if !condition { throw CosetError(why) }
    }
    static func denied<T>(_ attempt: () throws -> T) throws {
        do { _ = try attempt() } catch is CosetError { return }
        throw CosetError("A forbidden recovery operation succeeded.")
    }
    static func main() async {
        do {
            if CommandLine.arguments.count == 1 {
                try formatCompatibility()
                try packetChecks()
                try diskChecks()
                try await walletChecks()
                return
            }
            guard isatty(STDOUT_FILENO) == 0, isatty(STDIN_FILENO) == 0,
                let port = UInt16(ProcessInfo.processInfo.environment["COSET_TEST_PORT"] ?? ""), port != 0
            else { throw CosetError("Missing test harness") }
            let input = try parseJSON(FileHandle.standardInput.readDataToEndOfFile())
            let output: JSON
            switch CommandLine.arguments[1] {
            case "create": output = try await provision(input)
            case "password": output = try await signIn(input)
            case "restore": output = try await restore(input)
            case "offline":
                let candidate = try recovered(input)
                var failed = false
                do { try await DirectoryClient(candidate).confirmRecovery() } catch { failed = true }
                try check(try failed && AccountStore.read() == nil, "An offline attempt changed the test wallet")
                output = ["ok": true]
            default: throw CosetError("Unknown test command")
            }
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: output))
        } catch {
            // Neither the supplied credential nor a raw server reply should be in the test log.
            let error = error as? CosetError
            FileHandle.standardError.write(
                Data(("Recovery check failed. " + (error?.message ?? "Unexpected error") + "\n").utf8))
            exit(1)
        }
    }

    // Public, synthetic v1 fixture generated independently with OpenSSL
    // using Node's crypto.hkdfSync and createCipheriv. Sequential bytes
    // 0...31 for the seed, 32...47 for salt and 48...59 for the nonce.
    // A round trip alone would miss incompatible changes to both sides.
    static func formatCompatibility() throws {
        let base64 =
            "Q29zZXQgYWNjb3VudCByZWNvdmVyeQoBICEiIyQlJicoKSorLC0uLzAx"
            + "MjM0NTY3ODk6Oxwj9m1etoBnAsD3vgI4rzWFiisKdi5d9ZJrSO7D5caH"
            + "GPgOSe0m8+gSxP+vkoslEeRERnYIDqMKYjT0pC3lRVjCk+IAALg/oA=="
        guard let file = Data(base64Encoded: base64) else { throw CosetError("Malformed fixture") }
        let code = "ABCD-EFGH-JKLM-NPQR-STUV-WXYZ-2345-6789"
        let recovered = try Account(recovering: file, code: code)
        let input: JSON = [
            "seed": Data(0..<32).base64EncodedString(), "username": "example_reader",
            "pendingName": "", "pendingKey": "",
        ]
        let expected = try JSONDecoder().decode(Account.self, from: JSONSerialization.data(withJSONObject: input))
        try check(recovered.matches(expected), "Recovery v1 compatibility changed")
        print("PASS  Recovery v1 opens the independent OpenSSL compatibility fixture")
    }

    static func packetChecks() throws {
        var account = Account()
        try denied { try account.recovery() }
        account.pendingKey = "pending"
        try denied { try account.recovery() }
        account.username = "first_user"
        try denied { try account.recovery() }
        account.pendingKey = ""
        for invalid in ["ab", "bad\n", "Äda", "two people", "a" + String(repeating: "1", count: 24)] {
            account.username = invalid
            try denied { try account.recovery() }
        }
        account.username = "first_user"
        let kit = try account.recovery()
        let other = try account.recovery()
        let code = kit.code.formatted
        try check(
            code.count == 39 && code.split(separator: "-").allSatisfy { $0.count == 4 }
                && kit.file != other.file && code != other.code.formatted
                && String(describing: kit.code) != code && String(reflecting: kit.code) != code,
            "Code size, redaction or freshness")
        let same = try Account(
            recovering: kit.file, code: code.lowercased().replacingOccurrences(of: "-", with: " \n"))
        try check(
            same.matches(account) && same.token == account.token && same.ticket("test") == account.ticket("test"),
            "Recovered credentials changed")
        try check(try same.publicKey == account.publicKey, "Recovered public key changed")
        try check(try same.publicID == account.publicID, "Recovered public ID changed")
        try AccountRecovery.verify(kit.file, code: code, for: account)
        var wrong = Account()
        wrong.username = account.username
        try denied { try AccountRecovery.verify(kit.file, code: code, for: wrong) }
        try denied { try Account(recovering: other.file, code: code) }
        try denied { try Account(recovering: kit.file, code: other.code.formatted) }
        for bad in [
            "", "COSET-ABCDE", String(code.dropLast()), code + "Z", String(repeating: "O", count: 32),
            String(repeating: "\u{202e}", count: 33), String(repeating: "-", count: 10000) + code,
        ] {
            try denied { try Account(recovering: kit.file, code: bad) }
        }
        for field in [
            account.token, account.username, code, code.replacingOccurrences(of: "-", with: ""),
            try account.publicKey,
        ] {
            try check(kit.file.range(of: Data(field.utf8)) == nil, "Recovery packet disclosed a private field")
        }
        var changes = 0
        for offset in kit.file.indices {
            for bit in 0..<8 {
                var bad = kit.file
                bad[offset] ^= 1 << bit
                try denied { try Account(recovering: bad, code: code) }
                changes += 1
            }
        }
        for prefix in 0..<kit.file.count {
            try denied { try Account(recovering: Data(kit.file.prefix(prefix)), code: code) }
        }
        try denied { try Account(recovering: kit.file + Data([0]), code: code) }
        for invalid in [
            Data(repeating: 0, count: 56), Data(repeating: 0x80, count: 56),
            Data(repeating: 2, count: 32) + Data("ada\0x".utf8) + Data(repeating: 0, count: 19),
        ] {
            let packet = try AccountRecovery(sealing: invalid)
            try denied { try Account(recovering: packet.file, code: packet.code.formatted) }
        }
        let api = DirectoryClient(same)
        let identity: JSON = ["username": account.username, "public": try account.publicKey]
        try api.checkRecoveryIdentity(identity)
        try denied { try api.checkRecoveryIdentity(["username": "different", "public": try same.publicKey]) }
        try denied { try api.checkRecoveryIdentity(["username": same.username, "public": try wrong.publicKey]) }
        account.username = "a" + String(repeating: "0", count: 23)
        try check(try account.recovery().file.count == kit.file.count, "The file size revealed a username length")
        print(
            "PASS  Recovery round trip, identity, \(changes) one-bit changes, all truncations, wrong codes and invalid payloads"
        )
    }

    static func diskChecks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("coset-recovery-" + UUID().uuidString)
        let project = root.appendingPathComponent("Paper")
        let sub = project.appendingPathComponent("Chapters")
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let alias = root.appendingPathComponent("Alias")
        try fm.createSymbolicLink(at: alias, withDestinationURL: project)
        var a = Account()
        a.username = "test_owner"
        let kit = try a.recovery()
        let name = "Account.corec"
        let url = root.appendingPathComponent(name)
        let excluded: Set<RecoveryFile.DirectoryID> = [RecoveryFile.DirectoryID(project)!]
        for folder in [project, sub, alias, alias.appendingPathComponent("Chapters")] {
            try denied {
                try RecoveryFile.validateDestination(folder.appendingPathComponent(name), excluding: excluded)
            }
            try denied {
                try RecoveryFile.write(kit.file, to: folder.appendingPathComponent(name), excluding: excluded)
            }
        }
        try check(try fm.contentsOfDirectory(atPath: sub.path).isEmpty, "Recovery file entered a project")
        try denied { try RecoveryFile.write(kit.file, to: root.appendingPathComponent("main.tex"), excluding: []) }
        try RecoveryFile.validateDestination(url, excluding: excluded)
        try RecoveryFile.write(kit.file, to: url, excluding: excluded)
        try denied { try RecoveryFile.validateDestination(url, excluding: excluded) }
        let permissions = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        try check(permissions?.intValue == 0o600, "Recovery file was readable by other users")
        try denied { try RecoveryFile.write(a.recovery().file, to: url, excluding: []) }
        let hard = root.appendingPathComponent("copy.corec")
        try fm.linkItem(at: url, to: hard)
        try denied { try RecoveryFile.write(a.recovery().file, to: hard, excluding: []) }
        let symbolic = root.appendingPathComponent("link.corec")
        try fm.createSymbolicLink(at: symbolic, withDestinationURL: url)
        try denied { try RecoveryFile.write(a.recovery().file, to: symbolic, excluding: []) }
        try denied { try RecoveryFile.read(symbolic) }
        try denied { try RecoveryFile.validateDestination(symbolic, excluding: []) }
        try denied { try RecoveryFile.read(project) }
        let pipe = root.appendingPathComponent("pipe.corec")
        try check(mkfifo(pipe.path, 0o600) == 0, "Test FIFO")
        try denied { try RecoveryFile.read(pipe) }
        let oversized = root.appendingPathComponent("oversized.corec")
        try Data(repeating: 1, count: 1_000_000).write(to: oversized)
        try denied { try RecoveryFile.read(oversized) }
        let disk = try RecoveryFile.read(url)
        try check(disk == kit.file, "Preexisting backup was overwritten")
        try AccountRecovery.verify(disk, code: kit.code.formatted, for: a)
        print("PASS  Exclusive 0600 write, re-read verification, project aliases, special files and no overwrite")
    }

    static func walletChecks() async throws {
        var a = Account()
        a.username = "ada"
        var other = Account()
        other.username = "grace"
        var pending = Account()
        pending.pendingName = "grace"
        pending.pendingKey = "held"
        try denied { try AccountStore.addRestored(pending) }
        for existing in [a, other, pending] {
            try AccountStore.save(existing)
            try denied { try AccountStore.addRestored(a) }
            let kept = try AccountStore.read()
            try check(
                kept?.token == existing.token && kept?.pendingKey == existing.pendingKey, "Replaced a prior wallet")
            AccountStore.resetForTest()
        }
        let first = a
        let second = other
        let successes = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for index in 0..<24 {
                group.addTask { (try? AccountStore.addRestored(index % 2 == 0 ? first : second)) != nil }
            }
            var count = 0
            for await stored in group where stored { count += 1 }
            return count
        }
        try check(successes == 1, "Two concurrent restores wrote to one wallet")
        print(
            "PASS  Add-only test store preserves existing account and pending activation, one winner in 24 concurrent imports"
        )
    }

    static func register(_ name: String, _ key: String) async throws -> DirectoryClient {
        var account = Account()
        account.pendingName = name
        account.pendingKey = key
        return try await DirectoryClient(DirectoryClient(account).register())
    }
    // Only the isolated interop runner uses these synthetic credentials.
    static func signIn(_ input: JSON) async throws -> JSON {
        let create = !input.str("key").isEmpty
        let form = PasswordForm(action: create ? .create : .login, name: input.str("name"),
                                password: input.str("password"), confirm: input.str("password"),
                                activation: input.str("key"), computer: "Mac")
        let pending = try await PasswordAccount.prepare(form)
        let user = try await PasswordAccount.confirm(pending)
        let api = DirectoryClient(user)
        let room: String
        if create { (room, _) = try await api.create("Interoperability", text: "One shared page.") }
        else { room = input.str("room") }
        var result: JSON = ["publicID": try user.publicID, "packet": try await api.access(room).request]
        result["code"] = pending.code?.formatted
        return result
    }

    static func provision(_ input: JSON) async throws -> JSON {
        let owner = try await register("ada", input.str("first"))
        let peer = try await register("noether", input.str("second"))
        let (one, _) = try await owner.create("Owned", text: "First paper.\n")
        let (two, _) = try await peer.create("Invited", text: "Second paper.\n")
        _ = try await owner.invite("noether", to: one)
        _ = try await peer.respond(one, accept: true)
        _ = try await peer.invite("ada", to: two)
        _ = try await owner.respond(two, accept: true)
        let (old, _) = try await peer.create("Former membership")
        _ = try await peer.invite("ada", to: old)
        _ = try await owner.respond(old, accept: true)
        _ = try await owner.access(old)
        let bundle = try owner.account.recovery()
        let url = URL(fileURLWithPath: input.str("file"))
        try RecoveryFile.write(bundle.file, to: url, excluding: [])
        try AccountRecovery.verify(RecoveryFile.read(url), code: bundle.code.formatted, for: owner.account)
        _ = try await peer.remove("ada", from: old)
        let (later, _) = try await peer.create("Invited after backup")
        _ = try await peer.invite("ada", to: later)
        return [
            "former": old, "code": bundle.code.formatted, "a": try await owner.access(one).request,
            "b": try await peer.access(one).request, "c": try await peer.access(two).request,
        ]
    }
    static func recovered(_ input: JSON) throws -> Account {
        try Account(recovering: RecoveryFile.read(URL(fileURLWithPath: input.str("file"))), code: input.str("code"))
    }
    static func restore(_ input: JSON) async throws -> JSON {
        let candidate = try recovered(input)
        let api = DirectoryClient(candidate)
        try await api.confirmRecovery()
        try check(try AccountStore.read() == nil, "Verification wrote an account before approval")
        try AccountStore.addRestored(candidate)
        let ready = DirectoryClient(try AccountStore.read()!)
        let rooms = try await ready.request("list").array("projects")
        let pending = rooms.filter { $0.flag("pending") }
        let former = input.str("former")
        try check(
            !former.isEmpty && rooms.count == 3 && pending.count == 1
                && pending.first?.str("name") == "Invited after backup"
                && !rooms.contains { $0.str("id") == former }, "Recovered stale server membership")
        let oldAccess = try? await ready.access(former)
        let pendingAccess = try? await ready.access(pending[0].str("id"))
        try check(oldAccess == nil && pendingAccess == nil, "Restore bypassed removal or acceptance")
        _ = try await ready.respond(pending[0].str("id"), accept: true)
        _ = try await ready.access(pending[0].str("id"))
        guard let one = rooms.first(where: { $0.str("name") == "Owned" }),
            let two = rooms.first(where: { $0.str("name") == "Invited" })
        else { throw CosetError("Owned or invited project missing") }
        return [
            "a": try await ready.access(one.str("id")).request,
            "c": try await ready.access(two.str("id")).request,
        ]
    }
}
