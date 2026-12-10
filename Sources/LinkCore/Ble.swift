import Foundation
import CryptoKit

/// The Bluetooth LE side channel (ecosystem plan step 2; docs/LINK-PROTOCOL.md, "Bluetooth side channel").
///
/// Everything here is pure and shared by the Mac app and ferry-harness. BleChannel.java/BleWire.java on the phone must
/// stay byte-identical: the harness and android/test/BleWireTest.java check the same vector.
///
/// - Key: `K = HKDF(LT, "ferry-ble-v1")` (the link's HKDF, salt "ferrylink-v1"), LT = the pairing secret.
/// - Hello: each side sends a fresh 16-byte salt once per connection (phone first). Session keys are
///   `HKDF(K ‖ phoneSalt ‖ macSalt, "ferry-ble-p2m" / "ferry-ble-m2p")`, so a frame recorded on one connection opens
///   on no other (both salts are fresh), and within a connection the strict counter nonce (FrameCipher) rejects
///   replays, drops and reordering.
/// - Messages: the link's own JSON messages, sealed whole (`nonce(12) ‖ ciphertext ‖ tag(16)`), at most
///   `maxMessage` bytes of JSON, then cut into GATT-sized packets.
public enum BleWire {
    public static let version: UInt8 = 1
    public static let maxMessage = 4096
    /// Largest sealed message: 12-byte nonce + JSON + 16-byte tag.
    public static let maxSealed = maxMessage + 28
    public static let saltBytes = 16

    // Packet kinds (first byte of every GATT value).
    public static let kHello: UInt8 = 0x01, kFirst: UInt8 = 0x02, kMore: UInt8 = 0x03

    /// The long-lived channel key.
    public static func key(lt: Data) -> Data { LinkCrypto.bytes(LinkCrypto.hkdf(lt, "ferry-ble-v1")) }

    /// Per-connection keys (phone → Mac, Mac → phone).
    public static func sessionKeys(lt: Data, phoneSalt: Data, macSalt: Data) -> (p2m: SymmetricKey, m2p: SymmetricKey) {
        let ikm = key(lt: lt) + phoneSalt + macSalt
        return (LinkCrypto.hkdf(ikm, "ferry-ble-p2m"), LinkCrypto.hkdf(ikm, "ferry-ble-m2p"))
    }

    public static func hello(salt: Data) -> Data { Data([kHello, version]) + salt }

    /// The peer's salt from a hello packet, or nil.
    public static func parseHello(_ p: Data) -> Data? {
        let b = [UInt8](p)
        guard b.count == 2 + saltBytes, b[0] == kHello, b[1] == version else { return nil }
        return Data(b[2...])
    }

    /// Cuts a sealed message into packets of at most `size` bytes (the ATT payload: MTU − 3).
    public static func packets(_ sealed: Data, size: Int) -> [Data] {
        let s = [UInt8](sealed), size = max(size, 20)
        var out: [Data] = []
        var first = [kFirst, UInt8(s.count >> 8), UInt8(s.count & 0xFF)]
        var i = min(s.count, size - 3)
        first += s[0..<i]; out.append(Data(first))
        while i < s.count {
            let n = min(s.count - i, size - 1)
            out.append(Data([kMore] + s[i..<(i + n)])); i += n
        }
        return out
    }

    /// The service and its two characteristics for one slot. The service UUID is the Mac beacon's token; the
    /// characteristics share its 12 secret bytes with prefixes 7A1F0003 (write, phone → Mac) and 7A1F0004 (notify,
    /// Mac → phone), so a stranger who connects sees no fixed Ferry UUID.
    public static func uuids(secret: Data, slot: Int64) -> (service: Data, write: Data, notify: Data) {
        let t = MacBeaconToken.bytes(secret: secret, slot: slot)
        return (t, Data([0x7A, 0x1F, 0x00, 0x03]) + t.dropFirst(4), Data([0x7A, 0x1F, 0x00, 0x04]) + t.dropFirst(4))
    }

    /// "The Mac has something for the phone": advertised instead of the beacon token while a message waits.
    /// 7A1F0005 ‖ HMAC-SHA256(LT, "ferry-mac-want" ‖ u64be(slot))[0..12].
    public static func wantToken(secret: Data, slot: Int64) -> Data {
        var msg = Data("ferry-mac-want".utf8)
        withUnsafeBytes(of: slot.bigEndian) { msg.append(contentsOf: $0) }
        let mac = HMAC<SHA256>.authenticationCode(for: msg, using: SymmetricKey(data: secret))
        return Data([0x7A, 0x1F, 0x00, 0x05]) + Data(mac).prefix(12)
    }
}

/// Puts packets back together into one sealed message.
public struct BleReassembler {
    private var buf = [UInt8](), want = -1
    public init() {}

    public enum Out: Equatable { case none, message(Data), refused(String) }

    /// One packet in; a whole sealed message out when complete. A refusal resets the buffer.
    public mutating func feed(_ p: Data) -> Out {
        let b = [UInt8](p)
        guard let k = b.first else { return .none }
        if k == BleWire.kFirst {
            guard b.count >= 3 else { want = -1; return .refused("short first packet") }
            let total = Int(b[1]) << 8 | Int(b[2])
            if total > BleWire.maxSealed { want = -1; buf = []; return .refused("\(total)-byte message (max \(BleWire.maxSealed))") }
            if total < 28 { want = -1; buf = []; return .refused("\(total)-byte message (too short)") }
            want = total; buf = Array(b[3...])
        } else if k == BleWire.kMore {
            guard want >= 0 else { return .refused("continuation without a start") }
            buf += b[1...]
        } else {
            return .refused("unknown packet \(k)")
        }
        if buf.count > want { want = -1; buf = []; return .refused("longer than announced") }
        guard buf.count == want else { return .none }
        let m = Data(buf); want = -1; buf = []
        return .message(m)
    }
}

/// One connection's two directions. The Mac is `isMac`; the phone is not.
public struct BleSession {
    private var tx: FrameCipher, rx: FrameCipher

    public init(lt: Data, phoneSalt: Data, macSalt: Data, isMac: Bool) {
        let k = BleWire.sessionKeys(lt: lt, phoneSalt: phoneSalt, macSalt: macSalt)
        tx = FrameCipher(key: isMac ? k.m2p : k.p2m)
        rx = FrameCipher(key: isMac ? k.p2m : k.m2p)
    }

    /// Seals one JSON message; nil (refused) when it is over `BleWire.maxMessage`.
    public mutating func seal(_ json: Data) -> Data? {
        guard json.count <= BleWire.maxMessage else { return nil }
        return try? tx.seal(json)
    }

    /// Opens one sealed message. Throws on a replay, a gap, reordering, a wrong key or tampering.
    public mutating func open(_ sealed: Data) throws -> Data {
        let d = try rx.open(sealed)
        guard d.count <= BleWire.maxMessage else { throw LinkError.bad("message over \(BleWire.maxMessage) bytes") }
        return d
    }
}
