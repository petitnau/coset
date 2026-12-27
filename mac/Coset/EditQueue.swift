import Foundation

/// AppKit owns the in-memory replica and sends service requests. The same
/// Rust outbox used by the Linux session records and checks each receipt.
final class EditQueue {
    private let queue = coset_queue_create()
    private let branch: String

    init(branch: String) { self.branch = branch }
    deinit { coset_queue_destroy(queue) }

    func open(_ home: URL) throws -> [JSON] {
        try call(["op": "open", "state": home.path, "branchID": branch]).array("pending")
    }

    func remember(_ data: String, token: String, branch: String) throws {
        _ = try call(["op": "remember", "branchID": branch, "token": token, "data": data])
    }

    func acknowledge(_ token: String, branch: String) throws {
        _ = try call(["op": "ack", "branchID": branch, "token": token])
    }

    private func call(_ packet: JSON) throws -> JSON {
        let data = try JSONSerialization.data(withJSONObject: packet)
        let response = String(decoding: data, as: UTF8.self).withCString { coset_queue_call(queue, $0) }
        defer { coset_session_release(response) }
        let result = try parseJSON(Data(bytes: response, count: strlen(response)))
        if let message = result["error"] as? String { throw CosetError(message) }
        return result
    }
}
