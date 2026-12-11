// SECURITY fix 4: device names travel only sealed (LinkNames). A small phone client speaks the handshake the way the
// phone does from 0.4.146 ("new") or before ("old"), against the real LinkServer, which can also answer as a Mac before
// 0.4.146 (sealsNames = false). Every byte on the wire is kept, to check that no real name is in it.
import CryptoKit
import Foundation
import LinkCore

/// The phone side of the handshake over a pipe, blocking (run off the main queue is not needed: the server has its own).
private final class NamesPhone {
    let t: PipeTransport
    let q = DispatchQueue(label: "names-phone")
    var wire = Data()                     // everything sent and received
    init(_ t: PipeTransport) { self.t = t; t.start(queue: q) { _ in } }

    func write(_ body: Data) {
        var len = UInt32(body.count).bigEndian
        let d = Data(bytes: &len, count: 4) + body
        wire += d
        t.send(d) { _ in }
    }
    func read() -> Data? {
        let sem = DispatchSemaphore(value: 0)
        var out: Data?
        t.receive(exactly: 4) { h, _ in
            guard let h else { sem.signal(); return }
            let n = h.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            self.t.receive(exactly: n) { b, _ in out = b.map { h + $0 }; sem.signal() }
        }
        guard sem.wait(timeout: .now() + 5) == .success, let f = out else { return nil }
        wire += f
        return f.dropFirst(4)
    }
    static func json(_ d: Data?) -> [String: Any]? { d.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } }

    /// Runs pair (code) or resume (lt). new: the 0.4.146 phone (placeholder + "nm", sealed name); else the old one.
    /// Returns the Mac's name as this phone would store it, the LT made at pairing, and the Mac's clear answer.
    func handshake(id: String, name: String, new: Bool, code: String? = nil, lt: Data? = nil,
                   badSeal: Bool = false) -> (macName: String, lt: Data?, answer: [String: Any])? {
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let ek = eph.publicKey.rawRepresentation
        var hello: [String: Any] = ["v": 1, "mode": code != nil ? "pair" : "resume", "id": id,
                                    "name": new ? LinkNames.phonePlaceholder : name,
                                    "ek": (code.map { LinkCrypto.mask(ek, code: $0, "pw-p2m") } ?? ek).base64EncodedString()]
        if new { hello["nm"] = 1 }
        write(try! JSONSerialization.data(withJSONObject: hello))
        guard let r = Self.json(read()), var ekMac = (r["ek"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let auth = (r["auth"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return nil }
        if let code { ekMac = LinkCrypto.unmask(ekMac, code: code, "pw-m2p") }
        guard let dh = try? eph.sharedSecretFromKeyAgreement(with: .init(rawRepresentation: ekMac)).withUnsafeBytes({ Data($0) }) else { return nil }
        let ikm = code.map { dh + Data($0.utf8) } ?? (lt! + dh)
        let tt = ek + ekMac
        let kAuth = LinkCrypto.hkdf(ikm, "auth")
        guard LinkCrypto.equal(auth, LinkCrypto.hmac(kAuth, "mac", tt)) else { return nil }
        var m3: [String: Any] = ["auth": LinkCrypto.hmac(kAuth, "phone", tt).base64EncodedString()]
        let sealedMac = (r["nms"] as? String).flatMap { Data(base64Encoded: $0) }
        if new, sealedMac != nil {
            m3["nms"] = badSeal ? Data(repeating: 9, count: 40).base64EncodedString()
                                : LinkNames.seal(name, ikm: ikm, t: tt, "name-p2m").base64EncodedString()
        }
        write(try! JSONSerialization.data(withJSONObject: m3))
        var macName = r["name"] as? String ?? "Mac"
        if new, let s = sealedMac, let n = LinkNames.open(s, ikm: ikm, t: tt, "name-m2p") { macName = n }
        return (macName, code != nil ? LinkCrypto.bytes(LinkCrypto.hkdf(ikm, "lt")) : nil, r)
    }
}

func namesTests() {
    test("names: sealing vector, round trip, refusals (same vector as NamesTest.java)") {
        let ikm = Data((1...38).map { UInt8($0) }), tt = Data(repeating: 2, count: 64)
        let sealed = LinkNames.seal("Pixel 8 test", ikm: ikm, t: tt, "name-p2m")
        check(hex(sealed) == "b108f08a7a442a8e79b1e69963e103d021e98ff3fc295299c01b5883", "vector: \(hex(sealed))")
        check(LinkNames.open(sealed, ikm: ikm, t: tt, "name-p2m") == "Pixel 8 test", "opens")
        check(LinkNames.open(sealed, ikm: ikm, t: tt, "name-m2p") == nil, "the other direction's key can't open it")
        check(LinkNames.open(sealed, ikm: ikm, t: Data(repeating: 3, count: 64), "name-p2m") == nil, "another transcript can't open it")
        var bad = sealed; bad[bad.startIndex] ^= 1
        check(LinkNames.open(bad, ikm: ikm, t: tt, "name-p2m") == nil, "altered: refused")
        let long = String(repeating: "é", count: 100)      // 200 bytes
        let back = LinkNames.open(LinkNames.seal(long, ikm: ikm, t: tt, "x"), ikm: ikm, t: tt, "x") ?? ""
        check(back.utf8.count == 128 && back == String(repeating: "é", count: 64), "cut at 128 bytes, between characters")
    }

    test("names: Bonjour name is generic, kept, and replaced if not Ferry's shape") {
        let d = UserDefaults(suiteName: "ferry-harness-names-\(getpid())")!
        let a = LinkNames.genericServiceName(d), b = LinkNames.genericServiceName(d)
        check(a == b && a.hasPrefix("Ferry-") && a.count == 10 && a.dropFirst(6).allSatisfy(\.isHexDigit), "generic and stable: \(a)")
        d.set("Someone's MacBook", forKey: "linkServiceName")
        check(LinkNames.genericServiceName(d).hasPrefix("Ferry-"), "a computer name stored there is replaced")
        d.removePersistentDomain(forName: "ferry-harness-names-\(getpid())")
    }

    let macReal = "Office Mac Test", phoneReal = "Pixel 8 test"
    let suiteName = "ferry-harness-names-mac-\(getpid())"
    let suite = UserDefaults(suiteName: suiteName)!
    defer { suite.removePersistentDomain(forName: suiteName) }
    func mac(sealing: Bool = true) -> (LinkServer, MemPairs, Box<[Session]>) {
        let store = MemPairs()
        let s = LinkServer(macId: "mac-names", macName: macReal, store: store)
        s.sealsNames = sealing
        s.namesDefaults = suite
        keepServers.append(s)
        let sessions = Box<[Session]>([])
        s.onSession = { sessions.value.append($0) }
        return (s, store, sessions)
    }
    func connect(_ s: LinkServer) -> NamesPhone {
        let (a, b) = PipeTransport.pair()
        s.accept(a)
        return NamesPhone(b)
    }
    func has(_ wire: Data, _ s: String) -> Bool { wire.range(of: Data(s.utf8)) != nil }

    test("names: new phone + new Mac, pairing then resume: no name on the wire, both see the real names") {
        let (s, store, sessions) = mac()
        let p = connect(s)
        let r = p.handshake(id: "phone-n1", name: phoneReal, new: true, code: s.newPairingCode())
        check(r?.macName == macReal, "phone shows the Mac's real name: \(r?.macName ?? "nil")")
        check(r?.answer["name"] as? String == LinkNames.macPlaceholder, "clear name is the placeholder")
        check(wait { sessions.value.count == 1 }, "session opened")
        check(sessions.value.first?.peerName == phoneReal, "Mac shows the phone's real name: \(sessions.value.first?.peerName ?? "")")
        check(store.pairs["phone-n1"]?["name"] == phoneReal, "the pairing is stored under the real name")
        check(!has(p.wire, macReal) && !has(p.wire, phoneReal), "neither name is on the wire")
        let p2 = connect(s)
        let r2 = p2.handshake(id: "phone-n1", name: phoneReal, new: true, lt: r?.lt)
        check(r2?.macName == macReal, "resume: phone gets the real name")
        check(wait { sessions.value.count == 2 } && sessions.value.last?.peerName == phoneReal, "resume: Mac gets the real name")
        check(!has(p2.wire, macReal) && !has(p2.wire, phoneReal), "resume: neither name on the wire")
        sessions.value.forEach { $0.close("test") }
    }

    test("names: old phone (before 0.4.146) + new Mac: still pairs, both names in the clear as before") {
        let (s, _, sessions) = mac()
        let p = connect(s)
        let r = p.handshake(id: "phone-o1", name: phoneReal, new: false, code: s.newPairingCode())
        check(r?.macName == macReal && r?.answer["nms"] == nil, "old phone gets the real name in the clear, no sealed field")
        check(wait { sessions.value.count == 1 } && sessions.value.first?.peerName == phoneReal, "Mac shows the old phone's name")
        let r2 = connect(s).handshake(id: "phone-o1", name: phoneReal, new: false, lt: r?.lt)
        check(r2?.macName == macReal && wait { sessions.value.count == 2 }, "old phone resumes")
        sessions.value.forEach { $0.close("test") }
    }

    test("names: new phone + old Mac (before 0.4.146): still pairs and resumes; the Mac shows the placeholder") {
        let (s, store, sessions) = mac(sealing: false)
        let p = connect(s)
        let r = p.handshake(id: "phone-n2", name: phoneReal, new: true, code: s.newPairingCode())
        check(r?.macName == macReal && r?.answer["nms"] == nil, "phone takes the old Mac's clear name")
        check(wait { sessions.value.count == 1 } && sessions.value.first?.peerName == LinkNames.phonePlaceholder, "old Mac shows the placeholder")
        check(store.pairs["phone-n2"] != nil, "paired")
        check(!has(p.wire, phoneReal), "the phone's name never left it")
        let r2 = connect(s).handshake(id: "phone-n2", name: phoneReal, new: true, lt: r?.lt)
        check(r2 != nil && wait { sessions.value.count == 2 }, "resumes")
        sessions.value.forEach { $0.close("test") }
    }

    test("names: a sealed name that doesn't open leaves the placeholder; the session still opens") {
        let (s, _, sessions) = mac()
        let r = connect(s).handshake(id: "phone-n3", name: phoneReal, new: true, code: s.newPairingCode(), badSeal: true)
        check(r != nil && wait { sessions.value.count == 1 }, "session opened")
        check(sessions.value.first?.peerName == LinkNames.phonePlaceholder, "placeholder kept: \(sessions.value.first?.peerName ?? "")")
        sessions.value.forEach { $0.close("test") }
    }

    test("names: Bonjour keeps the computer's name until every paired phone asks for sealed names") {
        suite.removePersistentDomain(forName: suiteName)
        let (s, store, sessions) = mac()
        let generic = LinkNames.genericServiceName(suite)
        check(s.serviceName == generic, "no phone paired: generic (\(s.serviceName))")
        let old = connect(s).handshake(id: "phone-m1", name: phoneReal, new: false, code: s.newPairingCode())
        check(old != nil && wait { sessions.value.count == 1 }, "an old phone pairs")
        check(s.serviceName == macReal, "an old phone is paired: the computer's name stays")
        let new = connect(s).handshake(id: "phone-m2", name: "Tablet test", new: true, code: s.newPairingCode())
        check(new != nil && wait { sessions.value.count == 2 }, "a new phone pairs too")
        check(s.serviceName == macReal, "one old phone left: still the computer's name")
        check(connect(s).handshake(id: "phone-m1", name: phoneReal, new: true, lt: old?.lt) != nil && wait { sessions.value.count == 3 },
              "the old phone, updated, resumes with nm")
        check(wait { s.serviceName == generic }, "every paired phone asked for sealed names: generic")
        check(connect(s).handshake(id: "phone-m2", name: "Tablet test", new: false, lt: new?.lt) != nil && wait { sessions.value.count == 4 },
              "a phone resumes without nm (an older copy installed)")
        check(wait { s.serviceName == macReal }, "back to the computer's name")
        store.remove(phoneId: "phone-m2")
        check(s.serviceName == generic, "that phone forgotten, the rest ask for sealed names: generic")
        store.remove(phoneId: "phone-m1")
        check(s.serviceName == generic, "no phone left: generic")
        check(LinkNames.advertisedName(macName: "M", generic: "Ferry-0001", paired: ["a", "b"], sealedSeen: ["a", "c"]) == "M"
              && LinkNames.advertisedName(macName: "M", generic: "Ferry-0001", paired: ["a"], sealedSeen: ["a", "c"]) == "Ferry-0001",
              "advertisedName: subset rule")
        sessions.value.forEach { $0.close("test") }
    }

    test("names: a wrong pairing code gets no Mac name") {
        let (s, _, _) = mac()
        let real = s.newPairingCode()
        let wrong = String(format: "%06d", (Int(real)! + 1) % 1_000_000)
        let p = connect(s)
        check(p.handshake(id: "phone-n4", name: phoneReal, new: true, code: wrong) == nil, "auth fails")
        check(!has(p.wire, macReal), "the Mac's name is not on the wire")
    }
}
