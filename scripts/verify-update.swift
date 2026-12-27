// Verify with the public key pinned in the app. No Keychain access is needed.
import CryptoKit
import Foundation

enum VerificationError: Error {
    case usage, malformedFeed, invalidFeedSignature, invalidArchiveSignature
}

if CommandLine.arguments.count == 5, ["--linux", "--windows"].contains(CommandLine.arguments[1]) {
    let args = CommandLine.arguments
    let platform = args[1] == "--windows" ? "Windows" : "Linux"
    let plist = try Data(contentsOf: URL(fileURLWithPath: args[2]))
    let message = try Data(contentsOf: URL(fileURLWithPath: args[3]))
    guard let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
        let encoded = info["SUPublicEDKey"] as? String, let raw = Data(base64Encoded: encoded),
        let signature = Data(base64Encoded: args[4]),
        message.starts(with: Data("Coset \(platform) updates v1\n".utf8)),
        try Curve25519.Signing.PublicKey(rawRepresentation: raw).isValidSignature(signature, for: message)
    else { throw VerificationError.invalidFeedSignature }
    print("Verified the \(platform) manifest with the pinned public key.")
    exit(0)
}
guard CommandLine.arguments.count == 4 else { throw VerificationError.usage }
let arguments = CommandLine.arguments
let info = try Data(contentsOf: URL(fileURLWithPath: arguments[1]))
let plist = try PropertyListSerialization.propertyList(from: info, format: nil)
let stage = URL(fileURLWithPath: arguments[2], isDirectory: true)
let feed = try Data(contentsOf: stage.appendingPathComponent("appcast.xml"))
let archive = try Data(contentsOf: stage.appendingPathComponent("Coset-macOS.zip"), options: .mappedIfSafe)
let marker = Data("<!-- sparkle-signatures:\n".utf8)
guard let properties = plist as? [String: Any],
    let encoded = properties["SUPublicEDKey"] as? String,
    let rawKey = Data(base64Encoded: encoded),
    let range = feed.range(of: marker, options: .backwards),
    let tail = String(data: feed[range.upperBound...], encoding: .utf8),
    let archiveSignature = Data(base64Encoded: arguments[3])
else { throw VerificationError.malformedFeed }

let signaturePrefix = "edSignature: "
let lines = tail.components(separatedBy: "\n")
guard lines.count == 4, lines[0].hasPrefix(signaturePrefix),
    lines[1] == "length: \(range.lowerBound)", lines[2] == "-->", lines[3] == "",
    let feedSignature = Data(base64Encoded: String(lines[0].dropFirst(signaturePrefix.count)))
else { throw VerificationError.malformedFeed }
let key = try Curve25519.Signing.PublicKey(rawRepresentation: rawKey)
guard key.isValidSignature(feedSignature, for: feed[..<range.lowerBound]) else {
    throw VerificationError.invalidFeedSignature
}
guard key.isValidSignature(archiveSignature, for: archive) else {
    throw VerificationError.invalidArchiveSignature
}
print("Verified both signatures with Coset’s pinned public key.")
