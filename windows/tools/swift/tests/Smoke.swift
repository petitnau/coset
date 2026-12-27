import Foundation
import Crypto

private struct Request: Codable, Equatable {
    let source: String
    let pages: Int
}

@_cdecl("swift_probe")
public func swiftProbe() -> Int32 {
    do {
        let input = Request(source: "Hello from Swift for Windows — π", pages: 2)
        let bytes = try JSONEncoder().encode(input)
        let decoded = try JSONDecoder().decode(Request.self, from: bytes)
        guard decoded == input else { return 11 }
        let map = try JSONSerialization.jsonObject(with: bytes) as? [String: Any]
        guard map?["pages"] as? Int == 2, map?["source"] as? String == input.source else { return 12 }
        print("Foundation JSON round trip OK")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Coset probe \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("paper β.tex")
        try bytes.write(to: path, options: .atomic)
        guard try Data(contentsOf: path) == bytes else { return 13 }
        print("Foundation Unicode file round trip OK")
        let child = Process()
        guard let windows = ProcessInfo.processInfo.environment["SystemRoot"] else { return 14 }
        child.executableURL = URL(fileURLWithPath: windows).appendingPathComponent("System32/cmd.exe")
        child.arguments = ["/d", "/c", "echo Coset-test-output"]
        let pipe = Pipe()
        child.standardOutput = pipe
        try child.run()
        child.waitUntilExit()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard child.terminationStatus == 0, output.trimmingCharacters(in: .whitespacesAndNewlines) == "Coset-test-output" else {
            print("Process returned \(child.terminationStatus), \(output)")
            return 14
        }
        print("Foundation Process and Pipe OK")
        let sha = SHA256.hash(data: Data("abc".utf8))
        let expected = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        guard sha.map({ String(format: "%02x", $0) }).joined() == expected else { return 15 }
        let key = SymmetricKey(size: .bits256)
        let sealed = try AES.GCM.seal(bytes, using: key)
        guard try AES.GCM.open(sealed, using: key) == bytes else { return 16 }
        let signer = Curve25519.Signing.PrivateKey()
        let signature = try signer.signature(for: bytes)
        guard signer.publicKey.isValidSignature(signature, for: bytes) else { return 17 }
        print("Swift Crypto SHA-256, AES-GCM, Ed25519 OK")
        return 0
    } catch {
        print("Swift probe failure: \(error)")
        return 18
    }
}
