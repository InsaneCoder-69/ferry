import Foundation
import CryptoKit
import LinkCore

/// Signed adds (SECURITY.md section 7): a device trusts itself, then each device signed by one it trusts. Same rules
/// and the same vector list as the "Signed adds" block in KeyringTest.java.
func keyringSignedTests() {
    func seed(_ n: UInt8) -> Data { Data(repeating: n, count: 32) }
    func key(_ n: UInt8) -> Data { var d = Data(count: 32); d[0] = n; d[31] = 0x40; return d }
    func spub(_ s: Data) -> Data { try! Curve25519.Signing.PrivateKey(rawRepresentation: s).publicKey.rawRepresentation }
    func sig(_ s: Data, _ m: KeyringMember) -> String {
        try! Curve25519.Signing.PrivateKey(rawRepresentation: s).signature(for: m.payload).base64EncodedString()
    }
    func sign(_ l: inout KeyringList, _ signer: KeyringMember, _ s: Data, _ m: KeyringMember) {
        l.addSig(member: m.fingerprint, signer: signer.fingerprint, sig: sig(s, m))
    }
    func listOf(_ ms: KeyringMember...) -> KeyringList { var l = KeyringList(); for m in ms { l.add(m) }; return l }
    func reparse(_ l: KeyringList) -> KeyringList { KeyringList(text: l.text)! }

    test("keyring: signed adds (shared with KeyringTest.java)") {
        let sa = seed(1), sb = seed(2), se = seed(3)
        let ma = KeyringMember(key: key(11), id: "mac-a", name: "Mac A", kind: "mac", skey: spub(sa))
        let b = KeyringMember(key: key(12), id: "mac-b", name: "Mac B", kind: "mac", skey: spub(sb))
        let e = KeyringMember(key: key(13), id: "mac-e", name: "Stranger", kind: "mac", skey: spub(se))

        // The vector list, exactly as the phone's Ed25519 code wrote it (CryptoKit on a Mac signs with randomness, so the
        // Mac checks the phone's text rather than making its own).
        let vecText = "ferry-keyring 2\nm CwAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA= bWFjLWE= TWFjIEE= mac iojj3XQJ8ZX9UtstPLpdcspnCb8dlBIb83SIAbQPb1w=\nm DAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAEA= bWFjLWI= TWFjIEI= mac gTl3Dqh9F19Wo1Rmw0x+zMuNipG07jeiXfYPW4/Js5Q=\ns 023a2f4ea1db1881e000823167b0b8b5 a31f8a9432676aa805e468504b70eefc RZsZ3xdIY2yqfRQuQiNukdLJZFevyFCT2//8Ddl+2zq2UoQLF1DnOf+H068PZvNi2mvKiNfGcJmXfp9JQ8wPCQ==\ns a31f8a9432676aa805e468504b70eefc 023a2f4ea1db1881e000823167b0b8b5 Xf0Ic1doM3JaRQLtq4qU48xTTNvUbsXySeLd/AUELyhXwhKOItYTbcrliCRw2spPNwaO7OOE4CDsTAWGpgr6CA=="
        let vec = KeyringList(text: vecText)
        check(vec != nil && vec!.text == vecText && vec!.digest == "e55a03f4f1ebde34", "signed list vector: \(vec?.digest ?? "unreadable")")
        check(vec?.vouched(b.fingerprint, by: ma.fingerprint) == true && vec?.vouched(ma.fingerprint, by: b.fingerprint) == true,
              "the phone's signatures check here")
        check(vec?.members[ma.fingerprint] == ma && vec?.members[b.fingerprint] == b, "same members as the phone's")
        var mine = listOf(ma, b); sign(&mine, ma, sa, b); sign(&mine, b, sb, ma)
        check(mine.vouched(b.fingerprint, by: ma.fingerprint) && mine.vouched(ma.fingerprint, by: b.fingerprint), "this Mac's signatures check")
        check(KeyringList(text: mine.text)?.sigs.count == 2, "and survive the text")

        let alice = Keyring(selfId: "mac-1", selfName: "MacBook Air", kind: "mac", url: nil, legacy: nil, identity: alicePriv)
        check(Keyring.hex(alice.signPublicKey) == "124a01ed556afc791383074eec6422defe1e213dec6741663a34a2b3d4344e51",
              "signing key vector: \(Keyring.hex(alice.signPublicKey))")

        // A Mac (S) that has a phone P join it, then hears Mac A's list.
        let pairs = MemPairs()
        let s = Keyring(selfId: "mac-s", selfName: "Mac S", kind: "mac", url: nil, legacy: pairs)
        let me = s.list.member(id: "mac-s")
        check(me?.skey.count == 32 && me?.skey == s.signPublicKey, "the Mac lists its signing key")
        let sp = seed(7), p = KeyringMember(key: key(14), id: "phone-p", name: "Pixel", kind: "phone", skey: spub(sp))
        check(s.add(p) && s.list.member(id: "phone-p") != nil && s.list.vouched(p.fingerprint, by: s.fingerprint),
              "a device the person confirmed here is signed by this Mac")
        check(!s.vouch(id: "phone-p"), "signing twice adds nothing")

        // Mac A's list (A signed B). A list from P vouching for A (P is trusted here): A counts, and B through A.
        var la = listOf(ma, b); sign(&la, ma, sa, b)
        s.merge(reparse(la))
        check(s.list.member(id: "mac-a") == nil && s.secrets(for: "mac-a").isEmpty, "a Mac nobody trusted here signed isn't trusted")
        var fromP = la; fromP.add(p); sign(&fromP, p, sp, ma)
        var bad = fromP; bad.add(e)
        s.merge(reparse(bad), from: "phone-p")
        check(s.list.member(id: "mac-a") != nil && s.list.member(id: "mac-b") != nil && s.secrets(for: "mac-b").count == 1,
              "signed by a trusted device, and by a device it trusts, is trusted")
        check(s.list.member(id: "mac-e") == nil && s.secrets(for: "mac-e").isEmpty && s.list.isRemoved(id: "mac-e") && !s.list.isTombstoned(id: "mac-e"),
              "an unsigned add is ignored (not removed: a later signature can still count)")
        var forged = reparse(bad)
        forged.addSig(member: e.fingerprint, signer: b.fingerprint, sig: sig(se, e))
        check(!forged.text.contains(e.fingerprint + " " + b.fingerprint), "a signature made with another key is dropped")
        let eOther = KeyringMember(key: e.key, id: e.id, name: e.name, kind: e.kind, skey: spub(seed(4)))
        var swapped = reparse(bad)
        swapped.addSig(member: e.fingerprint, signer: ma.fingerprint, sig: sig(sa, eOther))
        check(!swapped.vouched(e.fingerprint, by: ma.fingerprint), "a signature over another signing key doesn't count")
        var clash = reparse(la); clash.merge(listOf(KeyringMember(key: b.key, id: b.id, name: b.name, kind: b.kind, skey: spub(seed(5)))))
        check(clash.removed.contains(b.fingerprint), "a known key given another signing key is removed")
        var renamed = reparse(la); renamed.merge(listOf(KeyringMember(key: b.key, id: b.id, name: "Mac B renamed", kind: b.kind, skey: b.skey)))
        var rn = renamed; rn.anchor = ma.fingerprint
        check(rn.member(id: "mac-b") != nil, "a rename keeps its signature")

        // A is removed: what only A signed stops counting (B); a code pairing with B stays, and B's own next list over
        // it gets B signed here.
        pairs.save(phoneId: "mac-b", name: "Mac B", secret: Data(count: 32))
        var rmA = reparse(fromP); rmA.remove(id: "mac-a")
        s.merge(reparse(rmA))
        check(s.list.member(id: "mac-a") == nil && s.list.member(id: "mac-b") == nil && s.list.isTombstoned(id: "mac-a")
              && !s.list.isTombstoned(id: "mac-b"), "removing Mac A takes away what only it signed")
        check(pairs.secret(for: "mac-b") != nil && s.secrets(for: "mac-b").count == 1, "the code pairing with Mac B is its own trust and stays")
        s.merge(reparse(rmA), from: "mac-b")
        check(s.list.member(id: "mac-b") != nil && s.secrets(for: "mac-b").count == 2, "a code-paired Mac's own entry is signed here")

        // Lists with signatures still converge.
        var v = reparse(bad); v.merge(reparse(la)); v.merge(reparse(rmA))
        var w = reparse(rmA); w.merge(reparse(bad))
        var u = reparse(la); u.merge(reparse(rmA)); u.merge(reparse(bad))
        check(v.text == w.text && w.text == u.text, "same list with signatures in any order")
        check(reparse(la).text == la.text, "signed list text round trip")
        check(KeyringList(text: la.text + "\ns zz") == nil && KeyringList(text: "ferry-keyring 1\n" + ma.base + "\ns " + ma.fingerprint + " " + ma.fingerprint + " " + String(repeating: "A", count: 86) + "==") == nil,
              "bad signature lines refused")
    }

    test("keyring: a list from before signed adds keeps what it had") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kr-mig-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("keyring.json")
        let id = Curve25519.KeyAgreement.PrivateKey()
        let old = KeyringMember(key: key(21), id: "mac-o", name: "Old Mac", kind: "mac")
        let meOld = KeyringMember(key: id.publicKey.rawRepresentation, id: "mac-m", name: "Mac M", kind: "mac")
        let v1 = "ferry-keyring 1\n" + [old.base, meOld.base].sorted().joined(separator: "\n")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["identity": id.rawRepresentation.base64EncodedString(), "list": v1]).write(to: url)
        let k = Keyring(selfId: "mac-m", selfName: "Mac M", kind: "mac", url: url, legacy: nil)
        check(k.publicKey == id.publicKey.rawRepresentation, "same identity")
        check(k.list.member(id: "mac-o") != nil && k.secrets(for: "mac-o").count == 1 && k.list.text.hasPrefix("ferry-keyring 2")
              && k.list.text.contains("\ns " + old.fingerprint + " "), "an old list: what this Mac had stays trusted, signed once")
        let again = Keyring(selfId: "mac-m", selfName: "Mac M", kind: "mac", url: url, legacy: nil)
        check(again.list.member(id: "mac-o") != nil && again.list.text == k.list.text, "and it survives a reload unchanged")
        // That Mac updates and now gives its signing key: signed again only when it sends that itself.
        let now = KeyringMember(key: old.key, id: old.id, name: old.name, kind: old.kind, skey: spub(seed(6)))
        let url2 = dir.appendingPathComponent("keyring-copy.json")
        try FileManager.default.copyItem(at: url, to: url2)
        let k2 = Keyring(selfId: "mac-m", selfName: "Mac M", kind: "mac", url: url2, legacy: nil)
        k2.merge(listOf(now), from: "mac-x")
        check(k2.list.member(id: "mac-o") == nil, "another device giving it a signing key doesn't make this Mac sign it")
        let k3 = Keyring(selfId: "mac-m", selfName: "Mac M", kind: "mac", url: url, legacy: nil)
        k3.merge(listOf(now), from: "mac-o")
        check(k3.list.member(id: "mac-o")?.skey == now.skey, "the Mac giving its own signing key: this Mac signs the new line")
    }
}
