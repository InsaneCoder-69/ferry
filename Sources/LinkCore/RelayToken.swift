import Foundation
import CryptoKit

/// Relay room id and auth token (P3.2; see LINK-PROTOCOL.md, "Relay auth").
/// Both come from the pair's long-term pairing secret LT with the link's HKDF (salt "ferrylink-v1"), each under its
/// own label, so neither reveals LT, the link's keys or the other value. The phone's `RelayToken.java` derives the
/// same values; `ferry-harness` and `RelayTokenTest.java` check the same vectors.
public enum RelayToken {
    /// The Durable Object's name: the first 16 bytes of HKDF(LT, "ferry-relay-room"), lowercase hex (32 characters).
    /// Never derived from the pair's id or any name, so it cannot be guessed from public data.
    public static func roomId(secret: Data) -> String {
        hex(LinkCrypto.bytes(LinkCrypto.hkdf(secret, "ferry-relay-room")).prefix(16))
    }

    /// The bearer token both sides send to the room: HKDF(LT, "ferry-relay-auth"), 32 bytes.
    /// One token per pair (not per side): either side can derive both, so two tokens would add nothing.
    public static func authToken(secret: Data) -> Data {
        LinkCrypto.bytes(LinkCrypto.hkdf(secret, "ferry-relay-auth"))
    }

    /// The token as sent in the `Authorization: Bearer` header, lowercase hex (64 characters).
    public static func authHeader(secret: Data) -> String { hex(authToken(secret: secret)) }

    static func hex<D: Sequence>(_ d: D) -> String where D.Element == UInt8 {
        d.map { String(format: "%02x", $0) }.joined()
    }

    /// Shared test vectors: secret (hex), room id, auth token (hex), SHA-256 of the token (what the room stores).
    /// Secrets are fake (0x01…0x20, and 32 × 0xab). The phone's test has the same list.
    public static let vectors: [(String, String, String, String)] = [
        ("0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
         "5169cd916fcd63e48ab30629b087f79e",
         "7b7eb3ff348eed81b75ffeb60b125c8d6063125cb53202d8e9a0ed10ebebea07",
         "7ec193339ad4fe3626557190b4f16f553de6e954dcc8ee73e7b85897374cd472"),
        ("abababababababababababababababababababababababababababababababab",
         "5948e20cad7d3709cfb8d05018630296",
         "a531b32803ca89ee394a6c50717978fb7d2b27b7a738543bb630c1db269985e7",
         "4fb71718709513f72b303f94cb3c87646dd9b79949e3939f932640a3aa376838"),
    ]
}
