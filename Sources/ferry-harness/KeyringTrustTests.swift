import Foundation
import CryptoKit
import LinkCore

/// Trust gap (review, "Lock down the device list"): same vectors as the block in KeyringTest.java.
func keyringTrustTests() {
    test("keyring: a key can't change hands; arrivals are reported") {
        let a = alicePriv.publicKey.rawRepresentation, b = bobPriv.publicKey.rawRepresentation
        func line(_ k: Data, _ id: String, _ name: String, _ kind: String) -> String {
            "m \(k.base64EncodedString()) \(Data(id.utf8).base64EncodedString()) \(Data(name.utf8).base64EncodedString()) \(kind)"
        }
        var mac = KeyringList()
        mac.add(KeyringMember(key: a, id: "mac-1", name: "MacBook Air", kind: "mac"))
        mac.add(KeyringMember(key: b, id: "phone-1", name: "Pixel", kind: "phone"))
        // The phone's key, claimed for a Mac with another id: what a modified phone could send.
        let evil = KeyringList(text: "ferry-keyring 1\n" + line(a, "mac-1", "MacBook Air", "mac") + "\n" + line(b, "mac-2", "Pixel", "mac"))!
        var x = mac; x.merge(evil)
        var y = evil; y.merge(mac)
        check(x == y && x.text == y.text, "conflicting lines: same list in either order")
        check(x.member(id: "phone-1") == nil && x.member(id: "mac-2") == nil && x.removed.contains(Keyring.fingerprint(b)), "the key whose id or kind was changed is removed")
        check(x.digest == "abc59cb0ef82478d", "conflict digest vector: \(x.digest)")
        var renamed = mac; renamed.add(KeyringMember(key: b, id: "phone-1", name: "Pixel 9", kind: "phone"))
        var r = mac; r.merge(renamed)
        check(r.member(id: "phone-1")?.name == "Pixel 9", "renaming still works")

        var k3 = Data(count: 32); k3[0] = 9
        var after = mac
        after.add(KeyringMember(key: k3, id: "mac-9", name: "Stranger Mac", kind: "mac"))
        let arr = KeyringList.arrivals(before: mac, after: after, sender: "phone-1", selfId: "mac-1")
        check(arr.map(\.id) == ["mac-9"], "a device in a phone's list is reported")
        check(KeyringList.arrivals(before: mac, after: after, sender: "mac-9", selfId: "mac-1").isEmpty, "the sender vouching for itself is not")
        var justMe = KeyringList(); justMe.add(KeyringMember(key: a, id: "mac-1", name: "MacBook Air", kind: "mac"))
        check(KeyringList.arrivals(before: justMe, after: after, sender: "x", selfId: "mac-1").isEmpty, "a device that just joined isn't told about each member")
        check(KeyringList.arrivals(before: mac, after: mac, sender: "x", selfId: "mac-1").isEmpty, "nothing new: nothing reported")

        // The Keyring object reports arrivals to the app (the Mac shows each one).
        // (Signed adds: this Mac confirmed the phone, and the phone signed the Mac it brings.)
        let phoneSeed = Data(repeating: 8, count: 32)
        let phoneSigning = try! Curve25519.Signing.PrivateKey(rawRepresentation: phoneSeed)
        let phoneM = KeyringMember(key: b, id: "phone-1", name: "Pixel", kind: "phone", skey: phoneSigning.publicKey.rawRepresentation)
        let kr = Keyring(selfId: "mac-1", selfName: "MacBook Air", kind: "mac", url: nil, legacy: nil, identity: alicePriv)
        kr.add(phoneM)
        var after2 = kr.list
        after2.anchor = nil
        let nine = KeyringMember(key: k3, id: "mac-9", name: "Stranger Mac", kind: "mac")
        after2.add(nine)
        after2.addSig(member: nine.fingerprint, signer: phoneM.fingerprint, sig: try! phoneSigning.signature(for: nine.payload).base64EncodedString())
        var seen: [String] = []
        kr.onArrivals = { added, via in seen = added.map(\.id) + [via ?? "-"] }
        kr.merge(after2, from: "phone-1")
        check(seen == ["mac-9", "phone-1"], "onArrivals names the device and who brought it: \(seen)")
    }
}

func keyringPeerSyncTests() {
    test("keyring: only a live Mac of the list gets Mac-to-Mac sync") {
        var l = KeyringList()
        l.add(KeyringMember(key: alicePriv.publicKey.rawRepresentation, id: "mac-1", name: "MacBook Air", kind: "mac"))
        l.add(KeyringMember(key: bobPriv.publicKey.rawRepresentation, id: "phone-1", name: "Pixel", kind: "phone"))
        check(Keyring.mayPeerSync(list: l, peerId: "mac-1"), "a Mac of the list")
        check(!Keyring.mayPeerSync(list: l, peerId: "phone-1"), "a phone saying it is a Mac")
        check(!Keyring.mayPeerSync(list: l, peerId: "legacy-phone"), "a code pairing not in the list")
        l.remove(id: "mac-1")
        check(!Keyring.mayPeerSync(list: l, peerId: "mac-1"), "a removed Mac")
    }
}
