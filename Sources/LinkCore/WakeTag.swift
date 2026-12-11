import Foundation
import CryptoKit

/// SECURITY.md fix 7 (v2, after review 3): the UDP wake carries a one-time nonce and a tag only the pair can make,
/// so a stranger on the Wi-Fi can neither make one nor replay a seen one as another kind.
///   datagram: "ferry-wake <nonce> <tag>" or "ferry-wake privnet <nonce> <tag>" (nonce = 8 random bytes, both 16 hex)
///   tag = first 8 bytes of HMAC-SHA256(LT, "ferry-wake2" ‖ kind (0 plain, 1 privnet) ‖ slot (8 bytes BE) ‖ nonce)
///   slot = Unix time / 30 s; the phone takes slots within ±10 (clocks 5 min apart) and refuses a nonce seen before.
public enum WakeTag {
    public static let slotSeconds: Double = 30
    public static func slot(_ d: Date = Date()) -> Int64 { Int64((d.timeIntervalSince1970 / slotSeconds).rounded(.down)) }
    public static func tag(secret: Data, privnet: Bool, slot: Int64, nonce: Data) -> String {
        var m = Data("ferry-wake2".utf8)
        m.append(privnet ? 1 : 0)
        withUnsafeBytes(of: slot.bigEndian) { m.append(contentsOf: $0) }
        m.append(nonce)
        let mac = HMAC<SHA256>.authenticationCode(for: m, using: SymmetricKey(data: secret))
        return hex(Data(mac).prefix(8))
    }
    static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    public static func message(secret: Data, privnet: Bool = false, at d: Date = Date(),
                               nonce: Data = Data((0..<8).map { _ in UInt8.random(in: 0...255) })) -> String {
        "ferry-wake " + (privnet ? "privnet " : "") + hex(nonce) + " " + tag(secret: secret, privnet: privnet, slot: slot(d), nonce: nonce)
    }
}
