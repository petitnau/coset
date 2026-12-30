#if os(Linux) || os(Windows)
import Crypto
#else
import CryptoKit
import Darwin
#endif
import Foundation

/// A random secret, never a user-chosen password. Each byte supplies five
/// independent bits. The alphabet avoids I, O, 0 and 1 when copying by hand.
struct RecoveryCode: CustomStringConvertible, CustomDebugStringConvertible {
    private static let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789".utf8)
    private let digits: Data
    static let count = 32
    var description: String { "<private recovery code>" }
    var debugDescription: String { description }

    init() {
        let random = SymmetricKey(size: .bits256)
        digits = random.withUnsafeBytes { bytes in Data(bytes.map { Self.alphabet[Int($0 & 31)] }) }
    }
    private static func normalized(_ raw: String) -> Data? {
        guard raw.utf8.count <= 160 else { return nil }
        var parsed = Data()
        for byte in raw.utf8 {
            switch byte {
            case 9, 10, 13, 32, 45: continue
            case 97...122: parsed.append(byte - 32)
            default: parsed.append(byte)
            }
        }
        guard parsed.count <= count, parsed.allSatisfy(alphabet.contains) else { return nil }
        return parsed
    }
    static func validLength(_ input: String) -> Int? { normalized(input)?.count }
    init?(_ raw: String) {
        guard let parsed = Self.normalized(raw), parsed.count == Self.count else { return nil }
        digits = parsed
    }
    var formatted: String {
        stride(from: 0, to: digits.count, by: 4)
            .map {
                String(decoding: digits[$0..<($0 + 4)], as: UTF8.self)
            }
            .joined(separator: "-")
    }
    // Independent domains for retrieving the encrypted copy and opening it.
    // Neither the code nor the key that opens the copy goes to the relay.
    func accountKey(_ username: String, purpose: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: digits),
            salt: Data("Coset/password/v1/\(username)".utf8),
            info: Data(purpose.utf8), outputByteCount: 32)
    }
    func accountProof(_ username: String) -> String {
        accountKey(username, purpose: "authorize").withUnsafeBytes { Data($0).web64 }
    }
    fileprivate func key(salt: Data, version: UInt8) -> SymmetricKey {
        HKDF<SHA256>
            .deriveKey(
                inputKeyMaterial: SymmetricKey(data: digits), salt: salt,
                info: Data("Coset account recovery/v\(version)/coset.petitnau.com".utf8), outputByteCount: 32)
    }
}

/// A fixed-size packet avoids parsing any attacker-controlled lengths,
/// algorithm choices or network endpoints. The only cleartext is a format
/// identifier, random salt and the random nonce of the authenticated box.
struct AccountRecovery {
    static let fileExtension = "corec"
    static let legacyFileExtension = "cosetrecovery"
    private static let magic = Data("Coset account recovery\n".utf8)
    private static let header = magic + Data([1])
    private static let saltSize = 16
    static let size = header.count + saltSize + 12 + 56 + 16
    static let deviceSize = size + 32
    let file: Data
    let code: RecoveryCode

    init(sealing payload: Data) throws {
        let version: UInt8 = payload.count == 88 ? 2 : 1
        guard payload.count == 56 || payload.count == 88 else { throw Self.mismatch }
        code = RecoveryCode()
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let prefix = Self.magic + Data([version]) + salt
        let box = try ChaChaPoly.seal(payload, using: code.key(salt: salt, version: version), authenticating: prefix)
        file = prefix + box.combined
        try Self.validate(file)
    }
    static var invalid: CosetError {
        CosetError("Choose an intact Coset recovery file. This file is incomplete or in a different format.")
    }
    static var mismatch: CosetError {
        CosetError("The recovery code and file don’t match. Check the code or choose another file.")
    }
    static func validate(_ file: Data) throws {
        guard (file.count == size || file.count == deviceSize), file.starts(with: magic) else { throw invalid }
        guard file.starts(with: file.count == size ? header : magic + Data([2])) else {
            throw CosetError("This recovery file uses a different version. Check for a Coset update.")
        }
    }
    static func unlock(_ file: Data, code raw: String) throws -> Data {
        try validate(file)
        guard let code = RecoveryCode(raw) else { throw mismatch }
        let version: UInt8 = file.count == deviceSize ? 2 : 1
        let prefix = file.prefix(header.count + saltSize)
        let salt = Data(prefix.suffix(saltSize))
        let sealed = Data(file.dropFirst(prefix.count))
        guard let box = try? ChaChaPoly.SealedBox(combined: sealed),
            let payload = try? ChaChaPoly.open(box, using: code.key(salt: salt, version: version), authenticating: prefix),
            payload.count == (version == 2 ? 88 : 56)
        else { throw mismatch }
        return payload
    }

    /// Check the exact file selected by the user. This works offline and
    /// does not use a remembered code, path or locally cached account file.
    static func verify(_ file: Data, code: String, for current: Account) throws {
        if let device = current.device {
            let kit = try DeviceKit(file: file, code: code)
            try kit.check(current, credential: device)
            return
        }
        let recovered = try Account(recovering: file, code: code)
        guard current.matches(recovered) else {
            throw CosetError("This recovery file belongs to a different Coset account.")
        }
    }
}

extension DirectoryClient {
    /// Use the same authenticated identity query as registration recovery.
    /// No seed, file, recovery code or replacement keys enter the request.
    func confirmRecovery() async throws {
        guard account.activated else { throw AccountRecovery.invalid }
        let identity = try await request("identity")
        try checkRecoveryIdentity(identity)
    }

    func checkRecoveryIdentity(_ identity: JSON) throws {
        let expected = try account.publicKey
        guard account.activated, identity.str("username") == account.username,
            identity.str("public") == expected
        else {
            throw CosetError("The account on the server doesn’t match this file. Nothing was restored.")
        }
    }
}
