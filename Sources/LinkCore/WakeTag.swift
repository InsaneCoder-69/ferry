import Foundation
import CryptoKit

/// SECURITY.md fix 7: the UDP wake ("ferry-wake", "ferry-wake privnet") carries a tag only the pair can make, so a
/// stranger on the Wi-Fi can't make the phone drop its session or dial another address. tag = first 8 bytes of
/// HMAC-SHA256(LT, "ferry-wake" ‖ slot as 8 bytes big-endian), as 16 lowercase hex; slot = Unix time / 30 s. The phone
/// accepts slots within ±2 (clocks a minute apart still work).
public enum WakeTag {
    public static let slotSeconds: Double = 30
    public static func slot(_ d: Date = Date()) -> Int64 { Int64((d.timeIntervalSince1970 / slotSeconds).rounded(.down)) }
    public static func tag(secret: Data, slot: Int64) -> String {
        var m = Data("ferry-wake".utf8)
        withUnsafeBytes(of: slot.bigEndian) { m.append(contentsOf: $0) }
        let mac = HMAC<SHA256>.authenticationCode(for: m, using: SymmetricKey(data: secret))
        return Data(mac).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
    /// The datagram: "ferry-wake <tag>" or "ferry-wake privnet <tag>".
    public static func message(secret: Data, privnet: Bool = false, at d: Date = Date()) -> String {
        "ferry-wake " + (privnet ? "privnet " : "") + tag(secret: secret, slot: slot(d))
    }
}
