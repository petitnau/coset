import Foundation

/// Retain only the account's private-review key in process. The keyring is
/// consulted by the account worker, never from a keystroke or from Qt.
enum PrivateReviews {
    private static let lock = NSLock()
    private static var owner = ""
    private static var identity = ""
    private static var cipher: ReviewDraftCipher?

    static func use(_ account: Account?) {
        lock.withLock {
            owner = ""
            identity = ""
            cipher = nil
            guard let account, account.activated, !account.username.isEmpty,
                let publicKey = try? account.publicKey
            else { return }
            identity = Data(publicKey.utf8).cosetHash
            owner = account.username
            cipher = ReviewDraftCipher(account: account, scope: owner + "/linux/desktop-v1")
        }
    }

    static func call(_ v: JSON) throws -> JSON {
        let user = v.str("user")
        guard !user.isEmpty, !v.str("room").isEmpty, !v.str("folder").isEmpty,
            let key = lock.withLock({ user == owner && v.str("identity") == identity ? cipher : nil })
        else {
            return ["available": false]
        }
        let context = try JSONSerialization.data(withJSONObject: [
            user, v.str("room"), v.str("folder"), v.str("branch"),
        ])
        switch v.str("op") {
        case "open":
            if v["blob"] == nil { return ["available": true] }
            do {
                guard let blob = Data(base64Encoded: v.str("blob")) else { throw CosetError("Invalid draft") }
                let data = try key.open(blob, context: context)
                let saved = try parseJSON(data)
                return ["available": true, "content": saved]
            } catch {
                throw CosetError("Couldn’t open the previous drafts. They were left untouched.")
            }
        case "seal":
            let data = try JSONSerialization.data(withJSONObject: v.obj("content"))
            return ["available": true, "blob": try key.seal(data, context: context).base64EncodedString()]
        default:
            throw CosetError("Unknown draft operation.")
        }
    }

    static func inbox(_ v: JSON) -> JSON {
        var unread: [String] = []
        let receipts = v.obj("seen")
        var read: JSON = [:]
        let user = v.str("name")
        let viewing = Set(v["read"] as? [String] ?? [])
        for value in v.array("rows") {
            let item = Suggestion(value)
            let previous = receipts.obj(item.id)
            let receipt = ReviewReceipt(
                version: previous.str("version"), replies: Set(previous["replies"] as? [String] ?? []),
                decisions: Set(previous["decisions"] as? [String] ?? []))
            if viewing.contains(item.id) {
                let latest = receipt.reading(item, viewer: user)
                read[item.id] =
                    [
                        "version": latest.version, "replies": latest.replies.sorted(),
                        "decisions": (latest.decisions ?? []).sorted(),
                    ] as JSON
            } else if receipt.unread(item, viewer: user) {
                unread.append(item.id)
            }
        }
        return ["unread": unread, "read": read]
    }
}
