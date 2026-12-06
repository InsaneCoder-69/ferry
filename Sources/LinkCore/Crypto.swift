import Foundation
import CryptoKit

/// Key schedule and frame sealing for Ferry Link v1 (see PROTOCOL.md).
public enum LinkCrypto {
    static let salt = Data("ferrylink-v1".utf8)

    public static func hkdf(_ ikm: Data, _ info: String) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt,
                               info: Data(info.utf8), outputByteCount: 32)
    }

    public static func hmac(_ key: SymmetricKey, _ label: String, _ t: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(label.utf8) + t, using: key))
    }

    public static func equal(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var d: UInt8 = 0
        for i in 0..<a.count { d |= a[a.startIndex + i] ^ b[b.startIndex + i] }
        return d == 0
    }

    public static func bytes(_ k: SymmetricKey) -> Data { k.withUnsafeBytes { Data($0) } }

    /// Pair mode: XOR an X25519 public key with a pad derived from the pairing code.
    /// The top bit (ignored by X25519) is randomized first so it reveals nothing about the code.
    public static func mask(_ key: Data, code: String, _ label: String) -> Data {
        var k = Data(key); k[k.startIndex + 31] |= UInt8.random(in: 0...1) << 7
        return Data(zip(k, bytes(hkdf(Data(code.utf8), label))).map { $0 ^ $1 })
    }

    public static func unmask(_ wire: Data, code: String, _ label: String) -> Data {
        var k = Data(zip(wire, bytes(hkdf(Data(code.utf8), label))).map { $0 ^ $1 })
        k[31] &= 0x7f
        return k
    }
}

/// One direction of AES-256-GCM with a strict counter nonce.
public struct FrameCipher {
    let key: SymmetricKey
    var counter: UInt64 = 0
    public init(key: SymmetricKey) { self.key = key }

    static func nonce(_ c: UInt64) -> Data {
        var n = Data(count: 4)
        withUnsafeBytes(of: c.bigEndian) { n.append(contentsOf: $0) }
        return n
    }

    public mutating func seal(_ plain: Data) throws -> Data {
        let n = Self.nonce(counter)
        counter += 1
        let box = try AES.GCM.seal(plain, using: key, nonce: AES.GCM.Nonce(data: n))
        return n + box.ciphertext + box.tag
    }

    public mutating func open(_ body: Data) throws -> Data {
        guard body.count >= 28 else { throw LinkError.bad("short frame") }
        let n = body.prefix(12)
        guard n == Self.nonce(counter) else { throw LinkError.bad("nonce out of order") }
        counter += 1
        let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: n),
                                        ciphertext: body.dropFirst(12).dropLast(16), tag: body.suffix(16))
        return try AES.GCM.open(box, using: key)
    }
}

public enum LinkError: Error, CustomStringConvertible {
    case bad(String)
    public var description: String { if case .bad(let s) = self { return s }; return "error" }
}
