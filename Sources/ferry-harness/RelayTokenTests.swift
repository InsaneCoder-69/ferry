import Foundation
import CryptoKit
import LinkCore

/// P3.2: relay room id and auth token match the shared vectors (same list as android/test/.../RelayTokenTest.java).
func relayTokenTests() {
    func unhex(_ s: String) -> Data {
        var d = Data(); var i = s.startIndex
        while i < s.endIndex { let j = s.index(i, offsetBy: 2); d.append(UInt8(s[i..<j], radix: 16)!); i = j }
        return d
    }
    func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    test("relay token: room id and auth token match the phone's vectors") {
        for (secretHex, room, token, tokenHash) in RelayToken.vectors {
            let secret = unhex(secretHex)
            check(RelayToken.roomId(secret: secret) == room, "room id for \(secretHex.prefix(8))…")
            check(hex(RelayToken.authToken(secret: secret)) == token, "auth token for \(secretHex.prefix(8))…")
            check(RelayToken.authHeader(secret: secret) == token, "auth header for \(secretHex.prefix(8))…")
            check(hex(Data(SHA256.hash(data: RelayToken.authToken(secret: secret)))) == tokenHash,
                  "stored token hash for \(secretHex.prefix(8))…")
            check(room.count == 32 && token.count == 64, "sizes: 16-byte room id, 32-byte token")
            check(!token.hasPrefix(room), "room id is not a prefix of the token (separate labels)")
        }
        let a = RelayToken.vectors[0], b = RelayToken.vectors[1]
        check(a.1 != b.1 && a.2 != b.2, "different secrets give different rooms and tokens")
    }
}
