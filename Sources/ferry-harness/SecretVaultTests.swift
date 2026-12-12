import Foundation
import CryptoKit
import LinkCore

/// An in-memory Keychain: the harness never touches the real one.
final class FakeKeychain: SecretKeychain {
    var items: [String: Data] = [:]
    var denyReads: String?, denyWrites: String?
    var corrupt = false          // reads back different bytes than written
    var reads = 0, writes = 0
    func read(_ a: String) -> KeychainResult {
        reads += 1
        if let e = denyReads { return .failed(e) }
        guard var d = items[a] else { return .missing }
        if corrupt { d.append(0) }
        return .ok(d)
    }
    func write(_ a: String, _ d: Data) -> String? { writes += 1; if let e = denyWrites { return e }; items[a] = d; return nil }
    func delete(_ a: String) { items[a] = nil }
}

/// SECURITY fix 3: moving the Mac's secrets into the Keychain without ever losing a pairing or blocking the link.
func secretVaultTests() {
    let s1 = Data(repeating: 1, count: 32), s2 = Data(repeating: 2, count: 32)
    let q = DispatchQueue(label: "vault-test")

    test("keychain: a first move copies, verifies, then the file may drop the secrets") {
        let kc = FakeKeychain(), v = SecretVault(keychain: kc)
        let out = v.load(["pair:A": .init(file: s1, marked: false), "keyring-identity": .init(file: s2, marked: false)])
        check(out["pair:A"] == .keychain(s1) && out["keyring-identity"] == .keychain(s2), "both moved")
        check(kc.items["pair:A"] == s1 && kc.items["keyring-identity"] == s2, "in the Keychain")
        check(v.value("pair:A") == s1, "served from memory")
        let r0 = kc.reads; _ = v.value("pair:A"); check(kc.reads == r0, "reading a secret never touches the Keychain")
        check(v.summary.place == "keychain" && v.summary.keychainItems == 2, "summary: keychain, 2 items")
    }

    test("keychain: a read-back that differs keeps the file") {
        let kc = FakeKeychain(); kc.corrupt = true
        let v = SecretVault(keychain: kc)
        let out = v.load(["pair:A": .init(file: s1, marked: false)])
        check(out["pair:A"] == .file, "stays in the file")
        check(v.value("pair:A") == s1, "the file's secret still works")
        check(v.summary.place == "file" && v.lastError == "read-back mismatch", "summary file, error noted")
    }

    test("keychain: denied keeps every file, stops trying this run, and the next launch moves them") {
        let kc = FakeKeychain(); kc.denyWrites = "-25308 interaction not allowed"
        let v = SecretVault(keychain: kc)
        let e: [String: SecretVault.Entry] = ["pair:A": .init(file: s1, marked: false), "pair:B": .init(file: s2, marked: false)]
        let out = v.load(e)
        check(out.values.allSatisfy { $0 == .file }, "all stay in the files")
        check(kc.writes == 1, "one denial stops the rest (no prompt storm)")
        check(!v.usable && v.lastError == "-25308 interaction not allowed", "not usable this run; error kept")
        check(v.value("pair:B") == s2, "secrets still served")
        var stored: Bool?
        v.store("pair:C", s1, queue: q) { stored = $0 }
        check(stored == false && v.value("pair:C") == s1, "a new pairing this run stays in the file, in memory at once")
        kc.denyWrites = nil
        let v2 = SecretVault(keychain: kc)
        check(v2.load(e).values.allSatisfy { if case .keychain = $0 { return true }; return false }, "next launch: moved")
        // a read denied for moved items: unavailable (the file keeps its marker for the next launch)
        kc.denyReads = "-25293 auth failed"
        let v3 = SecretVault(keychain: kc)
        let o3 = v3.load(["pair:A": .init(file: nil, marked: true), "pair:B": .init(file: nil, marked: true)])
        check(o3.values.allSatisfy { $0 == .unavailable } && kc.reads <= 4, "denied read: unavailable, asked once")
    }

    test("keychain: the marker set but the item gone means pair again, nothing else lost") {
        let kc = FakeKeychain(); kc.items["pair:B"] = s2
        let v = SecretVault(keychain: kc)
        let out = v.load(["pair:A": .init(file: nil, marked: true), "pair:B": .init(file: nil, marked: true)])
        check(out["pair:A"] == .missing && out["pair:B"] == .keychain(s2), "A missing, B read")
        check(v.value("pair:A") == nil && v.value("pair:B") == s2, "only A is gone")
        check(v.usable, "a missing item isn't a denial")
    }

    test("keychain: a new pairing goes to the Keychain off the caller's thread") {
        let kc = FakeKeychain(), v = SecretVault(keychain: kc)
        _ = v.load([:])
        let got = Box<Bool?>(nil)
        v.store("pair:N", s1, queue: q) { got.value = $0 }
        check(v.value("pair:N") == s1, "in memory at once")
        check(wait(2) { got.value != nil } && got.value == true, "written and verified")
        check(kc.items["pair:N"] == s1 && v.summary.place == "keychain", "in the Keychain")
        v.forget("pair:N", queue: q)
        check(wait(2) { kc.items["pair:N"] == nil } && v.value("pair:N") == nil, "forgotten everywhere")
    }

    test("keychain: the keyring file keeps a marker, not the key, and the key comes back from the Keychain") {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-vault-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let k1 = Keyring(selfId: "mac-A", selfName: "Mac A", url: url, legacy: nil)
        let raw = Keyring.fileIdentity(url).key
        check(raw != nil && !Keyring.fileIdentity(url).inKeychain, "first: in the file")
        k1.markIdentityInKeychain(raw!)
        let f = Keyring.fileIdentity(url)
        check(f.key == nil && f.inKeychain, "after the move: marker only")
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        check(!text.contains(raw!.base64EncodedString()), "the key is not in the file")
        let k2 = Keyring(selfId: "mac-A", selfName: "Mac A", url: url, legacy: nil,
                         identity: try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw!))
        check(k2.publicKey == k1.publicKey && k2.list == k1.list, "same key and list after relaunch")
        check(Keyring.fileIdentity(url).key == nil, "still marker only")
        var newRaw: Data?
        k2.onNewIdentity = { newRaw = $0 }
        k2.renew()
        check(newRaw != nil && Keyring.fileIdentity(url).key == newRaw, "a new key goes to the file first, then to the app")
    }
}
