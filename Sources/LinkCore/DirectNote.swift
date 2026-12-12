import Foundation
import CryptoKit

/// P3.5: the candidate offer and answer (docs/P3.5-DIRECT.md, "Candidate exchange"). Each is ONE relay message of
/// class 1 (address), sealed on its own, outside the session's frame counter: if the relay sheds it (`busy:address`),
/// drops or reorders it, only this direct attempt is lost, never the session.
///
///     0  version 1
///     1  kind: 1 offer (Mac → phone), 2 answer (phone → Mac)
///     2  nonce (12, random)
///    14  AES-256-GCM(key, nonce, aad = bytes 0..<14, UTF-8 JSON) ‖ tag (16)
///
/// The keys come from the session's handshake ikm (`DirectNote.keys`), one per direction, so a note from another
/// session (a relay replaying an old offer) never opens. JSON: offer {"v":1,"n":<32 hex>,"c":[…]} (DirectCandidates),
/// answer the same plus "re": the offer's "n". The phone's DirectNote.java is byte-compatible.
public enum DirectNote {
    public static let version: UInt8 = 1
    public static let offer: UInt8 = 1, answer: UInt8 = 2
    public static let maxSize = 2048

    /// (Mac → phone, phone → Mac) keys: HKDF(ikm, "direct-note-m2p" / "direct-note-p2m"), the link's HKDF.
    public static func keys(ikm: Data) -> (m2p: Data, p2m: Data) {
        (LinkCrypto.bytes(LinkCrypto.hkdf(ikm, "direct-note-m2p")), LinkCrypto.bytes(LinkCrypto.hkdf(ikm, "direct-note-p2m")))
    }

    public static func seal(_ plain: Data, kind: UInt8, key: Data, nonce: Data? = nil) -> Data? {
        let n = nonce ?? Data((0..<12).map { _ in UInt8.random(in: 0...255) })
        let head = Data([version, kind]) + n
        guard n.count == 12, head.count + plain.count + 16 <= maxSize,
              let box = try? AES.GCM.seal(plain, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: n), authenticating: head)
        else { return nil }
        return head + box.ciphertext + box.tag
    }

    /// The JSON bytes, or nil: wrong version or kind, too short or long, or it doesn't open with this key.
    public static func open(_ raw: Data, kind: UInt8, key: Data) -> Data? {
        let d = Data(raw)
        guard d.count >= 30, d.count <= maxSize, d[0] == version, d[1] == kind,
              let n = try? AES.GCM.Nonce(data: d.subdata(in: 2..<14)),
              let box = try? AES.GCM.SealedBox(nonce: n, ciphertext: d.subdata(in: 14..<(d.count - 16)), tag: d.suffix(16))
        else { return nil }
        return try? AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: d.prefix(14))
    }

    /// An offer or answer as JSON: the candidates, plus "re" (the offer's nonce, hex) in an answer.
    public static func json(_ c: DirectCandidates, re: Data? = nil) -> Data {
        var d = c.dictionary
        if let re { d["re"] = RelayToken.hex(re) }
        return (try? JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])) ?? Data()
    }

    /// Parses an offer or answer; `re` is the answer's echo of the offer nonce (nil in an offer).
    public static func parse(_ json: Data) -> (DirectCandidates, re: Data?)? {
        guard let o = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any], let c = DirectCandidates(dictionary: o) else { return nil }
        let re = (o["re"] as? String).flatMap { $0.count == 32 ? DirectCandidates.unhex($0) : nil }
        return (c, re)
    }
}
