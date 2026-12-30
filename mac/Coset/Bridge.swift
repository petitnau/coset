import Foundation
#if os(Linux) || os(Windows)
import CosetPlatform
#endif

#if !os(Windows)
typealias DesktopDefaults = UserDefaults
#endif

typealias JSON = [String: Any]
struct CosetError: LocalizedError {
    let message: String
    var accessRemoved = false
    init(_ message: String, accessRemoved: Bool = false) {
        self.message = message
        self.accessRemoved = accessRemoved
    }
    var errorDescription: String? { message }
}

extension Dictionary where Key == String, Value == Any {
    func str(_ key: String) -> String { self[key] as? String ?? "" }
    func flag(_ key: String) -> Bool { self[key] as? Bool ?? false }
    func int(_ key: String) -> Int { self[key] as? Int ?? 0 }
    func obj(_ key: String) -> JSON { self[key] as? JSON ?? [:] }
    func array(_ key: String) -> [JSON] { self[key] as? [JSON] ?? [] }
}
func parseJSON(_ bytes: Data) throws -> JSON {
    guard let v = try JSONSerialization.jsonObject(with: bytes) as? JSON else {
        throw CosetError("Unexpected response from the project service.")
    }
    return v
}

struct ProjectFile: Identifiable, Hashable {
    let id: String
    let path: String
    let revision: String
    let asset: String
    let conflicted: Bool
    var name: String { (path as NSString).lastPathComponent }
    var ext: String { (path as NSString).pathExtension.lowercased() }
    var isSource: Bool { asset.isEmpty }
    var isTeX: Bool { ["tex", "ltx"].contains(ext) }
    var icon: String {
        switch ext {
        case "tex", "ltx": return "doc.text"
        case "bib", "bst": return "books.vertical"
        case "png", "jpg", "jpeg", "gif", "svg", "webp", "tiff", "eps": return "photo"
        case "pdf": return "doc.richtext"
        case "sty", "cls", "cfg": return "gearshape"
        default: return "doc"
        }
    }
    init(_ v: JSON) {
        id = v.str("id")
        path = v.str("path")
        revision = v.str("revision")
        asset = v.str("blob")
        conflicted = v.flag("conflicted")
    }
}

protocol SourcePositions {
    func anchor(_ id: String, _ range: NSRange) -> AnchorPair?
    func resolve(_ id: String, _ mark: AnchorPair?) -> NSRange?
}

struct ReviewPin: Equatable, Codable {
    let thread: String
    let offset: Int
}

struct AnchorPair: Equatable, Codable {
    let a: String
    let b: String
    var first: ReviewPin?
    var last: ReviewPin?

    init(_ v: JSON) {
        func pin(_ key: String) -> ReviewPin? {
            let item = v.obj(key)
            guard !item.str("thread").isEmpty, let offset = item["offset"] as? Int,
                (0...65536).contains(offset)
            else { return nil }
            return ReviewPin(thread: item.str("thread"), offset: offset)
        }
        first = pin("first")
        last = pin("last")
        a = v.str("a")
        b = v.str("b")
    }
}

extension Data {
    var cosetHash: String {
        withUnsafeBytes { bytes in
            let digest = coset_digest(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            defer { coset_release(digest) }
            return String(cString: digest)
        }
    }
}

/// UI-thread replica. No I/O, locks or networking on the edit path.
final class Replica: SourcePositions {
    private let core = coset_create()
    private var writer = ""
    deinit { coset_destroy(core) }
    func setWriter(_ name: String) throws {
        guard name != writer else { return }
        _ = try call(["op": "setWriter", "username": name])
        writer = name
    }
    func call(_ request: JSON) throws -> JSON {
        let data = try JSONSerialization.data(withJSONObject: request)
        let response = String(decoding: data, as: UTF8.self).withCString { coset_call(core, $0) }
        defer { coset_release(response) }
        let value = try parseJSON(Data(bytes: response, count: strlen(response)))
        if let message = value["error"] as? String { throw CosetError(message) }
        return value
    }
    func entries(rules: String = "") throws -> [ProjectFile] {
        try call(["op": "entries", "rules": rules]).array("files").map(ProjectFile.init)
    }
    func text(_ id: String) throws -> String { try call(["op": "text", "id": id]).str("text") }
    func receive(_ data: String) throws -> Bool { try call(["op": "receive", "data": data]).flag("changed") }
    func anchor(_ id: String, _ range: NSRange) -> AnchorPair? {
        guard range.location != NSNotFound else { return nil }
        return try? AnchorPair(call(["op": "mark", "id": id, "start": range.location, "end": NSMaxRange(range)]))
    }
    func resolve(_ id: String, _ mark: AnchorPair?) -> NSRange? {
        guard let mark, let v = try? call(["op": "resolve", "id": id, "a": mark.a, "b": mark.b]) else { return nil }
        let a = v.int("start")
        let b = v.int("end")
        return NSRange(location: min(a, b), length: abs(b - a))
    }
}

#if os(macOS)
/// Long-lived stdin/stdout bridge to the per-folder Unix socket. Line parsing
/// and blocking writes are off the UI thread, each in strict stream order.
final class ServiceClient {
    // Older helpers cannot bind the Share Project disclosure to the Git upload.
    static let minimumDiskVersion = 15
    let root: URL
    private let queue = DispatchQueue(label: "studio.coset.send", qos: .userInitiated)
    private var process: Process?
    private var input: FileHandle?
    private var generation = 0
    private var retiringGeneration: Int?
    private var retry = 0
    private var active = true
    private var next = 0
    // Capture the branch when a request is made, before it joins the write
    // queue. Only a snapshot can move this connection to a different draft.
    private var branchID = ""
    private var callbacks: [Int: (Result<JSON, Error>) -> Void] = [:]
    var received: ((JSON) -> Void)?
    var disconnected: ((String) -> Void)?
    var connected = false

    static var tool: URL {
        #if COSET_QA
            if let path = ProcessInfo.processInfo.environment["COSET_TOOL"] { return URL(fileURLWithPath: path) }
        #endif
        return Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/coset")
    }
    init(root: URL) { self.root = root }

    func start() {
        guard active else { return }
        generation += 1
        let token = generation
        let task = Process()
        let stdout = Pipe()
        let stdin = Pipe()
        let err = Pipe()
        task.executableURL = Self.tool
        task.arguments = ["connect", root.path]
        task.standardInput = stdin
        task.standardOutput = stdout
        task.standardError = err
        do {
            try task.run()
            process = task
            input = stdin.fileHandleForWriting
        } catch {
            lost(error.localizedDescription, token)
            return
        }
        DispatchQueue.global(qos: .userInitiated)
            .async { [weak self] in
                var buffer = Data()
                let out = stdout.fileHandleForReading
                while true {
                    let piece = out.availableData
                    if piece.isEmpty { break }
                    buffer.append(piece)
                    while let index = buffer.firstIndex(of: 10) {
                        let line = Data(buffer[..<index])
                        buffer.removeSubrange(...index)
                        guard let event = try? parseJSON(line) else { continue }
                        DispatchQueue.main.async { [weak self] in self?.deliver(event, token) }
                    }
                }
                let errors = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                DispatchQueue.main.async { [weak self] in self?.lost(errors, token) }
            }
    }
    private func deliver(_ message: JSON, _ token: Int) {
        guard token == generation, active, token != retiringGeneration else { return }
        switch message.str("type") {
        case "hello":
            connected = true
            retry = 0
            branchID = message.obj("status").obj("live").str("id")
            // Sparkle replaces the bundle while an older background agent may
            // still own this socket. Let it checkpoint and exit before the
            // new app replays any unsent edits. Never attach to a second
            // legacy helper if another app wins the race to open the folder.
            if message.obj("status").int("diskVersion") < Self.minimumDiskVersion {
                let repeated = retiringGeneration != nil
                retiringGeneration = token
                send(["op": "stop"])
                connected = false
                if repeated { disconnected?("Close the older version of Coset to resume this folder.") }
                return
            }
            retiringGeneration = nil
        case "reply":
            if let complete = callbacks.removeValue(forKey: message.int("rid")) {
                if message.flag("ok") {
                    let result = message.obj("result")
                    if result.str("type") == "hello" {
                        branchID = result.obj("status").obj("live").str("id")
                    }
                    complete(.success(result))
                } else {
                    complete(.failure(CosetError(message.str("error"))))
                }
                return
            }
        default: break
        }
        received?(message)
    }
    private func lost(_ reason: String, _ token: Int) {
        guard token == generation, active else { return }
        connected = false
        let message = reason.isEmpty ? "The local service stopped. Reconnecting…" : reason
        let pending = callbacks.values
        callbacks.removeAll()
        pending.forEach { $0(.failure(CosetError(message))) }
        if token != retiringGeneration { disconnected?(message) }
        retry = min(retry + 1, 6)
        DispatchQueue.main.asyncAfter(deadline: .now() + Double(retry)) { [weak self] in
            if self?.generation == token { self?.start() }
        }
    }
    func send(_ request: JSON, _ reply: ((Result<JSON, Error>) -> Void)? = nil) {
        guard active, connected, let input else {
            reply?(.failure(CosetError("Waiting for the local service.")))
            return
        }
        var packet = request
        packet["branchID"] = branchID
        if let reply {
            next += 1
            callbacks[next] = reply
            packet["rid"] = next
        }
        let message = packet
        queue.async {
            guard var data = try? JSONSerialization.data(withJSONObject: message) else { return }
            data.append(10)
            try? input.write(contentsOf: data)
        }
    }
    func close() {
        active = false
        generation += 1
        connected = false
        let pending = callbacks.values
        callbacks.removeAll()
        pending.forEach { $0(.failure(CosetError("The project closed."))) }
        let pipe = input
        queue.async { try? pipe?.close() }
        input = nil
    }
    deinit { close() }
}
#endif
