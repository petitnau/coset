// Drives the production Mac account protocol against an isolated test server.
// The only output is a private pipe to the folder test harness.
import Foundation

@main
struct DirectorySmoke {
    static func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw CosetError(message) }
    }
    static func denied<T>(_ attempt: () async throws -> T) async throws {
        do { _ = try await attempt() } catch let e as CosetError {
            if e.message.hasPrefix("Can’t reach") { throw e }
            return
        }
        throw CosetError("A restricted operation unexpectedly succeeded.")
    }
    static func candidate(_ name: String, _ key: String) -> DirectoryClient {
        var account = Account()
        account.pendingKey = key
        account.pendingName = name
        return DirectoryClient(account)
    }
    static func main() async {
        do {
            if CommandLine.arguments.last == "--settings" {
                guard let line = readLine() else { throw CosetError("Missing test snapshot.") }
                let replica = Replica()
                _ = try replica.receive(line)
                guard let main = try replica.entries().first(where: { $0.isTeX }) else {
                    throw CosetError("Missing main file.")
                }
                let change = try replica.call(["op":"setBuildSettings", "id":main.id, "bibliography":false])
                let settings = try replica.call(["op":"buildSettings"])
                try check(settings.str("master") == main.id && !settings.flag("bibliography"), "Lost branch settings")
                FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: change) + Data([10]))
                return
            }
            try await exercise()
        } catch {
            FileHandle.standardError.write(Data(("Directory error: " + error.localizedDescription + "\n").utf8))
            exit(1)
        }
    }
    static func exercise() async throws {
        guard let activation = readLine(), let key = readLine(), let finalKey = readLine(), !activation.isEmpty
        else { throw CosetError("Missing server registration") }
        let pending = candidate("ada", activation)
        let a = DirectoryClient(try await pending.register())
        try check(a.account.pendingKey.isEmpty, "Registration retained its activation key")
        try check(try await pending.register().username == "ada", "Activation retry failed")
        try await denied { try await candidate("other", activation).register() }
        try await denied { try await candidate("ada", activation).register() }
        try await denied { try await a.request("issue") }
        try await denied { try await candidate("ada", key).register() }
        let b = DirectoryClient(try await candidate("bruno", key).register())
        try await denied { try await b.request("issue") }
        let c = DirectoryClient(try await candidate("celine", finalKey).register())
        let (room, list) = try await a.create("Field notes", text: "The field is quiet.")
        try check(list.array("projects").count == 1, "Missing remote project")
        try check(try await b.request("list").array("projects").isEmpty, "Project leaked before invitation")
        try await denied { try await b.access(room) }
        try await denied { try await b.respond(room, accept: true) }
        try await denied { try await a.invite("absent", to: room) }
        if list.int("projectAccess") < 1 {
            try await denied { try await a.invite("bruno", to: room, reviewer: true) }
            try check(try await b.request("list").array("projects").isEmpty,
                      "An old server upgraded a reviewer to editor")
        }
        let recipient = try b.account.publicID
        try check(recipient.hasPrefix("@bruno#") && recipient.count == 71, "Unexpected public ID")
        try await denied { try await a.invite(String(recipient.dropLast()), to: room) }
        let otherID = try c.account.publicID.replacingOccurrences(of: "@celine#", with: "@bruno#")
        try await denied { try await a.invite(otherID, to: room) }
        try check(try await b.request("list").array("projects").isEmpty, "A mismatched public ID shared a paper")
        _ = try await a.invite("@BRUNO", to: room)
        try check(try await b.request("list").array("projects").first?.flag("pending") == true, "No pending invite")
        try await denied { try await b.access(room) }
        try await denied { try await a.invite("bruno", to: room) }
        _ = try await b.respond(room, accept: false)
        try await denied { try await b.respond(room, accept: true) }
        _ = try await a.invite(recipient, to: room)
        _ = try await b.respond(room, accept: true)
        try await denied { try await b.invite("celine", to: room) }
        try await denied { try await b.remove("ada", from: room) }
        _ = try await a.invite("celine", to: room)
        _ = try await c.respond(room, accept: true)
        let owner = try await a.access(room)
        let guest = try await b.access(room)
        let late = try await c.access(room)
        try check(
            owner.request.str("key") == guest.request.str("key")
                && guest.request.str("key") == late.request.str("key"), "Wrong HPKE key")
        try check(owner.request.str("ticket") != guest.request.str("ticket"), "Ticket reused")
        let data = try await b.request("open", ["room": room])
        guard (try? c.account.unseal(data, room: room)) == nil else {
            throw CosetError("Another account could decrypt the envelope")
        }
        let out: JSON = ["a": owner.request, "b": guest.request, "c": late.request]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: out) + Data([10]))
        let action = readLine()
        if action == "publish", let line = readLine() {
            let seed = try parseJSON(Data(line.utf8))
            let (_, packet) = try await a.publish(seed)
            try check(packet.str("gitReview") == seed.str("gitReview"), "Lost local Git review")
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: packet) + Data([10]))
            guard readLine() == "invite" else { return }
            let shared = seed.str("room")
            _ = try await a.invite("bruno", to: shared)
            _ = try await b.respond(shared, accept: true)
            let access = try await b.access(shared)
            FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: access.request) + Data([10]))
            return
        }
        guard action == "remove" else { return }
        _ = try await a.remove("celine", from: room)
        try await denied { try await c.access(room) }
        try check(try await c.request("list").array("projects").isEmpty, "Removed project still listed")
        FileHandle.standardOutput.write(Data("removed\n".utf8))
    }
}
