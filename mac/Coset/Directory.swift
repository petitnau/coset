import Foundation

#if os(macOS)
/// A one-operation connection keeps credentials out of URLs, HTTP logs, and cookies.
final class DirectoryConnection: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let shared = DirectoryConnection()
    private static let endpoint: URL = {
        #if COSET_QA
            let port = UInt16(ProcessInfo.processInfo.environment["COSET_TEST_PORT"] ?? "") ?? 0
            return URL(string: "ws://127.0.0.1:\(port)/sync")!
        #else
            return URL(string: "wss://coset.petitnau.com/sync")!
        #endif
    }()
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.urlCredentialStorage = nil
        c.urlCache = nil
        c.timeoutIntervalForRequest = 12
        c.timeoutIntervalForResource = 16
        return URLSession(configuration: c, delegate: DirectoryConnection.shared, delegateQueue: nil)
    }()
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
    func call(_ request: JSON) async throws -> JSON {
        let body = try JSONSerialization.data(withJSONObject: request)
        let task = Self.session.webSocketTask(with: Self.endpoint)
        task.maximumMessageSize = 4 * 1024 * 1024
        let timeout = DispatchWorkItem { task.cancel(with: .goingAway, reason: nil) }
        DispatchQueue.global().asyncAfter(deadline: .now() + 16, execute: timeout)
        defer {
            timeout.cancel()
            task.cancel(with: .normalClosure, reason: nil)
        }
        task.resume()
        let reply: JSON
        do {
            try await task.send(.string(String(decoding: body, as: UTF8.self)))
            switch try await task.receive() {
            case .string(let text): reply = try parseJSON(Data(text.utf8))
            case .data(let data): reply = try parseJSON(data)
            @unknown default: throw CosetError("Unexpected server response.")
            }
        } catch {
            throw CosetError("Can’t reach Coset. You can still open projects saved on this Mac.")
        }
        guard reply.flag("ok") else {
            let error = reply.str("error")
            throw CosetError(error.isEmpty ? "The service could not complete this request." : error,
                             accessRemoved: reply.flag("accessRemoved"))
        }
        return reply.obj("result")
    }
}

#endif

struct WorkspaceProject: Identifiable, Codable, Equatable {
    let id: String
    let name: String
    let owner: String
    let pending: Bool
    let updated: Int
    let invited: Int
    var archived: Bool?
    var reviewer: Bool?
    var successor: String?
    var offer: String?
    var leaving: Bool?
    var uploading: Bool?
    init(_ v: JSON) {
        id = v.str("id")
        name = v.str("name")
        owner = v.str("owner")
        pending = v.flag("pending")
        updated = v.int("updated")
        invited = v.int("invited")
        archived = v.flag("archived")
        reviewer = v.flag("reviewer")
        successor = v["successor"] as? String
        offer = v["offer"] as? String
        leaving = v.flag("leaving")
        uploading = v.flag("uploading")
    }
}
struct Collaborator: Identifiable, Equatable {
    var id: String { username }
    let username: String
    let pending: Bool
    let reviewer: Bool
    init(_ v: JSON) {
        username = v.str("username")
        pending = v.flag("pending")
        reviewer = v.flag("reviewer")
    }
}
/// Only the per-project credential crosses the local editor/agent boundary.
/// A project can be fetched on a new Mac without passing credentials in a link.
struct FolderAccess {
    let room: String
    let username: String
    fileprivate let key: Data
    fileprivate let ticket: String
    fileprivate let device: String?
    fileprivate var previous: String?
    var reviewer = false
    var passwordSession = false
    var request: JSON {
        var fields: JSON = ["op": "attach", "username": username, "room": room, "key": key.web64, "ticket": ticket]
        fields["reviewer"] = reviewer
        if let device { fields["device"] = device }
        if passwordSession { fields["passwordSession"] = true }
        if let previous { fields["previousTicket"] = previous }
        return fields
    }
}

struct DirectoryClient {
    let account: Account
    init(_ account: Account) { self.account = account }

    func request(_ op: String, _ payload: JSON = [:]) async throws -> JSON {
        guard account.pendingDevice == nil else {
            throw CosetError("Finish setting up this computer in Account before connecting.")
        }
        var request = payload
        request["type"] = "directory"
        request["version"] = 2
        request["reviewClient"] = true
        request["op"] = op
        request["username"] = account.username.isEmpty ? account.pendingName : account.username
        request["token"] = account.token
        request["device"] = account.device?.id
        let reply = try await DirectoryConnection.shared.call(request)
        if op == "list", account.passwordAccount, reply.flag("temporary") {
            await PasswordSession.retryRemembering(account)
        }
        return reply
    }
    func register() async throws -> Account {
        guard account.username.isEmpty, !account.pendingKey.isEmpty, Account.valid(account.pendingName) else {
            throw CosetError("Enter an activation key and a username.")
        }
        let publicKey = try account.publicKey
        do {
            let response = try await request("activate", ["key": account.pendingKey, "public": publicKey])
            guard response.str("username") == account.pendingName else {
                throw CosetError("Check your registration.")
            }
        } catch {
            // Recover a lost reply using this Mac's separate account credential.
            // There is no redeemed key record to recheck.
            guard let identity = try? await request("identity"),
                identity.str("username") == account.pendingName, identity.str("public") == publicKey
            else { throw error }
        }
        var result = account
        result.username = account.pendingName
        result.pendingName = ""
        result.pendingKey = ""
        return result
    }
    static func starter(name: String) -> String {
        let replacements: [Character: String] = [
            "#": "\\#", "$": "\\$", "%": "\\%", "&": "\\&", "{": "\\{", "}": "\\}", "_": "\\_",
            "\\": "\\textbackslash{}", "~": "\\textasciitilde{}", "^": "\\textasciicircum{}",
        ]
        let title = name.map { replacements[$0] ?? String($0) }.joined()
        return #"""
            \documentclass[11pt]{article}
            \usepackage{amsmath,amssymb,amsthm,graphicx}
            \newtheorem{proposition}{Proposition}

            \title{\#(title)}
            \author{}
            \date{}

            \begin{document}
            \maketitle

            \section{Cosets of a subgroup}

            Let $H$ be a subgroup of a group $G$. For each $a\in G$,
            the \emph{left coset} of $H$ represented by $a$ is the set
            \[
                aH=\{ah\mid h\in H\}.
            \]
            For example, the cosets of $3\mathbb Z$ in the additive
            group $\mathbb Z$ are the three residue classes modulo $3$.

            \begin{proposition}
            The distinct left cosets of $H$ form a partition of $G$.
            \end{proposition}

            \begin{proof}
            Since $e\in H$, every $a\in G$ lies in $aH$. Suppose
            $x\in aH\cap bH$. Write $x=ah$ with $h\in H$. Then
            $xH=a(hH)=aH$, since multiplication by $h$ permutes $H$.
            Similarly $xH=bH$, and hence $aH=bH$.
            \end{proof}

            \end{document}

            """#
    }
    func create(_ name: String, text: String? = nil) async throws -> (String, JSON) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let seed = try Replica().call([
            "op": "prepareProject", "text": text ?? Self.starter(name: name), "username": account.username,
        ])
        let room = seed.str("room")
        let key = try Data(web64: seed.str("key"), size: 32)
        let envelope = try account.seal(key, room: room, for: account.username, publicKey: account.publicKey)
        // The raw key is deliberately excluded from this explicit allowlist.
        let result = try await request(
            "create",
            [
                "room": room, "name": name, "first": seed.str("first"),
                "ticket": account.ticket(room), "sealed": envelope,
            ])
        return (room, result)
    }
    func access(_ room: String, rebind: Bool = false) async throws -> FolderAccess {
        var fields: JSON = ["room": room]
        if account.device != nil { fields["ticket"] = account.ticket(room) }
        let reply = try await request("open", fields)
        let key = try account.unseal(reply, room: room)
        let reviewer = reply.array("members").first { $0.str("username") == account.username }?.flag("reviewer") == true
        return FolderAccess(room: room, username: account.username, key: key, ticket: account.ticket(room),
                            device: account.device?.id,
                            previous: rebind && account.device?.first == true ? account.legacyTicket(room) : nil,
                            reviewer: reviewer, passwordSession: account.passwordAccount)
    }
    func people(_ room: String) async throws -> [Collaborator] {
        try await request("open", ["room": room]).array("members").map(Collaborator.init)
    }
    func invite(_ target: String, to room: String, reviewer: Bool = false) async throws -> [Collaborator] {
        guard let recipient = InvitationTarget(target) else {
            throw CosetError("Enter a Coset username or paste the complete public ID.")
        }
        let target = recipient.username
        let person = try await request("lookup", ["room": room, "target": target])
        guard person.str("username") == target else { throw CosetError("Check that username.") }
        try recipient.check(person.str("public"))
        let access = try await access(room)
        let sealed = try account.seal(access.key, room: room, for: target, publicKey: person.str("public"))
        // A pre-1.0 service ignores unknown fields on an editor invite.
        // Use a distinct operation so a reviewer never gets editor rights.
        return try await request(
            reviewer ? "inviteReviewer" : "invite", ["room": room, "target": target, "public": person.str("public"), "sealed": sealed,
                "role": reviewer ? "reviewer" : "editor"]
        )
        .array("members").map(Collaborator.init)
    }
    func remove(_ target: String, from room: String) async throws -> [Collaborator] {
        try await request("remove", ["room": room, "target": target]).array("members").map(Collaborator.init)
    }
    func respond(_ room: String, accept: Bool) async throws -> JSON {
        var payload: JSON = ["room": room]
        if accept { payload["ticket"] = account.ticket(room) }
        return try await request(accept ? "accept" : "decline", payload)
    }
}

extension DirectoryClient {
    func publish(_ seed: JSON) async throws -> (JSON, JSON) {
        let room = seed.str("room")
        let key = try Data(web64: seed.str("key"), size: 32)
        let envelope = try account.seal(key, room: room, for: account.username, publicKey: account.publicKey)
        let grant = account.ticket(room)
        let result = try await request("publish", [
            "room": room, "name": seed.str("name"), "ticket": grant,
            "sealed": envelope, "events": seed.int("events")
        ])
        var connect = FolderAccess(room: room, username: account.username, key: key, ticket: grant,
                                   device: account.device?.id, passwordSession: account.passwordAccount).request
        connect["op"] = "publish"
        connect["through"] = seed.int("through")
        // The review belongs to the folder service. Only the original
        // directory fields above cross the network.
        connect["gitReview"] = seed["gitReview"]
        return (result, connect)
    }

    /// The new owner authenticates every remaining member's envelope,
    /// including pending invitations. The server verifies the roster and
    /// installs all envelopes and the new ownership in one transaction.
    func takeOwnership(_ project: WorkspaceProject) async throws -> JSON {
        guard let offer = project.offer, project.successor == account.username else {
            throw CosetError("Refresh the ownership request.")
        }
        let room = project.id
        let latest = try await request("open", ["room": room])
        let key = try account.unseal(latest, room: room)
        let members: [JSON] = try latest.array("members").map { row in
            let name = row.str("username")
            let recipient = row.str("public")
            let sealed = try account.seal(key, room: room, for: name, publicKey: recipient)
            return ["username": name, "public": recipient, "sealed": sealed]
        }
        return try await request("acceptOwnership", [
            "room": room, "owner": project.owner, "offer": offer, "members": members
        ])
    }
}
