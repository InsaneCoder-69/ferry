import Foundation
import CryptoKit

/// SECURITY.md fix 4: device names travel only sealed with the handshake's keys, never in the clear (LINK-PROTOCOL.md,
/// "Names"). Must stay byte-identical to LinkNames.java on the phone.
///
/// - A phone that knows this sets `"nm": 1` in its hello and puts a placeholder in the clear `"name"`.
/// - A Mac that knows this, answering such a hello, puts a placeholder in its clear `"name"` and its real name sealed
///   in `"nms"`; the phone puts its real name sealed in `"nms"` of its auth frame.
/// - Old phones (no `"nm"`) still get the Mac's real name in the clear, for one release, so their screens keep
///   naming the Mac; old Macs ignore both new fields and show the phone's placeholder.
public enum LinkNames {
    /// What a new phone sends in the clear "name" (the default old Macs already used for a phone without a name).
    public static let phonePlaceholder = "Android"
    /// What a new Mac sends in the clear "name" to a new phone.
    public static let macPlaceholder = "Mac"
    /// Longest name accepted from a peer, in UTF-8 bytes (longer is cut, at a character boundary).
    public static let maxBytes = 128

    /// `AES-256-GCM(HKDF(ikm, label), nonce = 12 zero bytes, aad = T)`, returned as ciphertext ‖ tag. Each key seals
    /// exactly one message (ikm is fresh every session: new ephemeral keys), so the fixed nonce is never reused.
    /// label: "name-m2p" (the Mac's name) or "name-p2m" (the phone's).
    public static func seal(_ name: String, ikm: Data, t: Data, _ label: String) -> Data {
        let box = try! AES.GCM.seal(Data(clip(name).utf8), using: LinkCrypto.hkdf(ikm, label),
                                    nonce: try! AES.GCM.Nonce(data: Data(count: 12)), authenticating: t)
        return box.ciphertext + box.tag
    }

    /// The name, or nil when it doesn't open (wrong keys, altered, or not UTF-8).
    public static func open(_ sealed: Data, ikm: Data, t: Data, _ label: String) -> String? {
        guard sealed.count >= 16, sealed.count <= maxBytes * 4 + 16,
              let box = try? AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Data(count: 12)),
                                               ciphertext: sealed.dropLast(16), tag: sealed.suffix(16)),
              let plain = try? AES.GCM.open(box, using: LinkCrypto.hkdf(ikm, label), authenticating: t),
              let s = String(data: plain, encoding: .utf8) else { return nil }
        let c = clip(s.trimmingCharacters(in: .whitespacesAndNewlines))
        return c.isEmpty ? nil : c
    }

    /// Which Bonjour name to advertise (migration, 12-12): phones before 0.4.146 find their Mac only by its name, so
    /// the computer's name stays until every paired phone has been seen asking for sealed names ("nm": 1). With no
    /// phone paired, the generic name (a fresh phone app matches by TXT id).
    public static func advertisedName(macName: String, generic: String, paired: Set<String>, sealedSeen: Set<String>) -> String {
        paired.isSubset(of: sealedSeen) ? generic : macName
    }

    /// UserDefaults key: ids of phones last seen with "nm": 1 (one that later connects without it is taken off again).
    public static let seenKey = "linkNamesPhones"

    static func clip(_ s: String) -> String {
        var out = ""
        for ch in s { if (out + String(ch)).utf8.count > maxBytes { break }; out.append(ch) }
        return out
    }

    /// The generic Bonjour name: "Ferry-" and 4 hex digits, made once and kept, so the computer's name doesn't go out
    /// in the clear. Phones from 0.4.146 and other Macs find Ferry by the TXT "id", never by this name.
    public static func genericServiceName(_ defaults: UserDefaults = .standard) -> String {
        let key = "linkServiceName"
        if let s = defaults.string(forKey: key), s.hasPrefix("Ferry-"), s.count == 10 { return s }
        let s = "Ferry-" + String(format: "%04x", Int.random(in: 0...0xffff))
        defaults.set(s, forKey: key)
        return s
    }
}
