import Foundation
import LinkCore

/// P3.5: STUN codec (RFC 5769 vectors), probe vectors, candidates, and loopback punching (DirectPath.swift).
/// The probe and STUN vectors were computed independently with Python (hmac, zlib); the phone's
/// android/test/.../DirectPathTest.java checks the same ones. Only 127.0.0.1 and ::1 are used: no network.
func directPathTests() {
    func dunhex(_ s: String) -> Data {
        let s = s.replacingOccurrences(of: " ", with: "")
        return Data(stride(from: 0, to: s.count, by: 2).map { UInt8(s.dropFirst($0).prefix(2), radix: 16)! })
    }
    func dhex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    final class Box<T> { private let l = NSLock(); private var v: T; init(_ v: T) { self.v = v }
        var value: T { get { l.withLock { v } } set { l.withLock { v = newValue } } } }

    // RFC 5769 2.2 and 2.3 (sample IPv4 and IPv6 responses; their MESSAGE-INTEGRITY and FINGERPRINT were checked
    // with Python against the RFC's password, so these bytes are the RFC's).
    let rfc4 = dunhex("0101003c2112a442b7e7a701bc34d686fa87dfae8022000b7465737420766563746f7220002000080001a147e112a643000800142b91f599fd9e90c38c7489f92af9ba53f06be7d780280004c07d4c96")
    let rfc6 = dunhex("010100482112a442b7e7a701bc34d686fa87dfae8022000b7465737420766563746f7220002000140002a1470113a9faa5d3f179bc25f4b5bed2b9d900080014a382954e4be67bf11784c97c8292c275bfe3ed4180280004c8fb0b4c")
    let rfcTx = dunhex("b7e7a701bc34d686fa87dfae")
    let tx = Data((1...12).map { UInt8($0) })

    test("direct: STUN request and response codec (RFC 5769 vectors, same as the phone)") {
        check(dhex(Stun.bindingRequest(transactionId: tx)) == "000100002112a4420102030405060708090a0b0c", "binding request bytes")
        check(Stun.isStun(Stun.bindingRequest(transactionId: tx)), "request looks like STUN")
        check(Stun.parseBindingResponse(rfc4) == DirectAddress(ip: "192.0.2.1", port: 32853), "RFC 5769 IPv4 response")
        check(Stun.parseBindingResponse(rfc4, transactionId: rfcTx) != nil, "matching transaction id accepted")
        check(Stun.parseBindingResponse(rfc4, transactionId: tx) == nil, "other transaction id refused")
        let v6 = Stun.parseBindingResponse(rfc6)
        check(v6 == DirectAddress(ip: "2001:db8:1234:5678:11:2233:4455:6677", port: 32853), "RFC 5769 IPv6 response")
        check(v6?.ip == "2001:db8:1234:5678:11:2233:4455:6677", "IPv6 text form")
        var bad = rfc4; bad[bad.count - 1] ^= 1
        check(Stun.parseBindingResponse(bad) == nil, "wrong FINGERPRINT refused")
        var addr = rfc4; addr[44] ^= 1                 // a bit of the xor'd address: FINGERPRINT no longer matches
        check(Stun.parseBindingResponse(addr) == nil, "tampered address refused (FINGERPRINT)")
        check(Stun.parseBindingResponse(rfc4.prefix(40)) == nil, "truncated refused")
        check(Stun.parseBindingResponse(Data()) == nil && Stun.parseBindingResponse(Data(repeating: 0, count: 20)) == nil, "empty and zeros refused")
        check(Stun.parseBindingResponse(Stun.bindingRequest(transactionId: tx)) == nil, "a request is not a response")
        var longer = rfc4; longer[3] = 0x40               // length beyond the data
        check(Stun.parseBindingResponse(longer) == nil, "length past the end refused")
        var odd = Stun.bindingResponse(transactionId: tx, mapped: DirectAddress(ip: "192.0.2.1", port: 32853)!, fingerprint: false)
        odd[23] = 0x09                                     // attribute length 9 > its 8 bytes
        check(Stun.parseBindingResponse(odd) == nil, "attribute past the end refused")
        // Our stand-in server's responses (Python vectors, with FINGERPRINT).
        let r4 = Stun.bindingResponse(transactionId: tx, mapped: DirectAddress(ip: "192.0.2.1", port: 32853)!)
        check(dhex(r4) == "010100142112a4420102030405060708090a0b0c002000080001a147e112a643802800045089d898", "stand-in IPv4 response bytes")
        let r6 = Stun.bindingResponse(transactionId: tx, mapped: DirectAddress(ip: "2001:db8::1", port: 50000)!)
        check(dhex(r6) == "010100202112a4420102030405060708090a0b0c002000140002e2420113a9fa0102030405060708090a0b0d80280004027c60b0", "stand-in IPv6 response bytes")
        check(Stun.parseBindingResponse(r6, transactionId: tx) == DirectAddress(ip: "2001:db8::1", port: 50000), "IPv6 round trip")
        // MAPPED-ADDRESS only (old servers): accepted when no XOR-MAPPED-ADDRESS.
        let plain = dunhex("010100 0c 2112a442") + tx + dunhex("0001 0008 0001 1f90 c0000207")
        check(Stun.parseBindingResponse(plain) == DirectAddress(ip: "192.0.2.7", port: 8080), "MAPPED-ADDRESS fallback")
    }

    let lt = Data((1...32).map { UInt8($0) })
    let nMac = Data((0xa0...0xaf).map { UInt8($0) }), nPhone = Data((0xb0...0xbf).map { UInt8($0) })
    let ps = DirectProbe.punchSecret(pairSecret: lt, macNonce: nMac, phoneNonce: nPhone)
    let pk = DirectProbe.probeKey(punchSecret: ps)
    test("direct: probe vectors match the phone's") {
        check(dhex(ps) == "22e1ec0d95ed6554943b97260ccd56749ffebc8c3d7e7e68f49d31fbde1c2fde", "punch secret")
        check(dhex(pk) == "9e36385c4c6e65b3367f632ea97f80567e78d6188e80e30a075b96c45097d4b8", "probe key")
        let n1 = Data((0xc0...0xcf).map { UInt8($0) }), n2 = Data((0xd0...0xdf).map { UInt8($0) })
        let probe = DirectProbe.encode(.probe, from: .mac, nonce: n1, key: pk)
        check(dhex(probe) == "fd010100c0c1c2c3c4c5c6c7c8c9cacbcccdcecf00000000000000000000000000000000042ab3d876f28cea8f739262604cb0bc", "probe bytes")
        let reply = DirectProbe.encode(.reply, from: .phone, nonce: n2, echo: n1, key: pk)
        check(dhex(reply) == "fd010201d0d1d2d3d4d5d6d7d8d9dadbdcdddedfc0c1c2c3c4c5c6c7c8c9cacbcccdcecf626bad802ed9ba2bc1d25b9ef9008c41", "reply bytes")
        check(DirectProbe.open(reply, key: pk) == DirectProbe.Parsed(kind: .reply, from: .phone, nonce: n2, echo: n1), "reply opens")
        check(DirectProbe.open(probe, key: DirectProbe.probeKey(punchSecret: Data(count: 32))) == nil, "wrong key refused")
        var t = probe; t[5] ^= 1
        check(DirectProbe.open(t, key: pk) == nil, "tampered nonce refused")
        var r = probe; r[3] = 1
        check(DirectProbe.open(r, key: pk) == nil, "changed sender refused (the role is inside the tag)")
        check(DirectProbe.open(probe.prefix(51), key: pk) == nil && DirectProbe.open(probe + Data([0]), key: pk) == nil, "wrong size refused")
        check(!Stun.isStun(probe), "a probe never looks like STUN")
        let other = DirectProbe.punchSecret(pairSecret: lt, macNonce: nPhone, phoneNonce: nMac)
        check(other != ps, "nonce order matters (fresh secret per attempt)")
    }

    test("direct: candidate message (same fixed list as the phone)") {
        let wire: [String: Any] = ["v": 1, "n": "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf",
            "c": ["s 192.0.2.7 50000", "h 198.51.100.20 50001", "h 2001:DB8:0:0:0:0:0:1 50002", "h 2001:db8::1 50002",
                  "x 192.0.2.1 1", "h 192.0.2.1 0", "h 192.0.2.1 65536", "h example.com 80", "h fe80::1%en0 9",
                  "h 192.0.2.1  1", "h 192.0.2.1 080"]]
        guard let c = DirectCandidates(dictionary: wire) else { return check(false, "parses") }
        check(c.nonce == nMac, "nonce")
        check(c.list.map(\.wire) == ["s 192.0.2.7 50000", "h 198.51.100.20 50001", "h 2001:db8::1 50002"],
              "valid entries kept, duplicate (same address, other spelling) dropped, bad ones skipped")
        check(c.list[0].kind == .mapped && c.list[1].kind == .host, "kinds")
        let back = DirectCandidates(dictionary: c.dictionary)
        check(back == c, "round trip through the dictionary")
        let json = try JSONSerialization.data(withJSONObject: c.dictionary)
        let again = (try JSONSerialization.jsonObject(with: json) as? [String: Any]).flatMap { DirectCandidates(dictionary: $0) }
        check(again == c && json.count < 200, "round trip through JSON, small")
        check(DirectCandidates(dictionary: ["v": 2, "n": "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf", "c": []]) == nil, "other version refused")
        check(DirectCandidates(dictionary: ["v": 1, "n": "a0a1", "c": []]) == nil, "short nonce refused")
        let many = (1...20).map { "h 192.0.2.\($0) 4000" }
        check(DirectCandidates(dictionary: ["v": 1, "n": "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf", "c": many])?.list.count == DirectCandidates.maxCount, "capped at 8")
        check(DirectAddress(ip: "::ffff:192.0.2.1", port: 9)?.ip == "192.0.2.1", "IPv4-mapped shown as IPv4")
        let loc = DirectPath.localAddresses()
        check(!loc.contains("127.0.0.1") && !loc.contains("::1") && !loc.contains { $0.lowercased().hasPrefix("fe80") }, "no loopback or link-local offered")
    }

    test("direct: STUN client and gathering against a loopback stand-in server") {
        let server = try DirectPath(role: .mac)
        server.onOther = { [weak server] d, from in
            guard d.count >= 20, d[d.startIndex] == 0, d[d.startIndex + 1] == 1, Stun.isStun(d) else { return }
            server?.send(Stun.bindingResponse(transactionId: d.subdata(in: (d.startIndex + 8)..<(d.startIndex + 20)), mapped: from), to: from)
        }
        let client = try DirectPath(role: .phone)
        defer { server.close(); client.close() }
        check(client.dualStack, "one dual-stack socket (IPv4 and IPv6 on the same port)")
        let got = Box<DirectAddress??>(nil)
        client.stun(server: DirectAddress(ip: "127.0.0.1", port: server.localPort)!, timeout: 1) { got.value = .some($0) }
        wait(2) { got.value != nil }
        check(got.value! == DirectAddress(ip: "127.0.0.1", port: client.localPort), "mapped = the client's own loopback address and port")
        if client.dualStack {
            let got6 = Box<DirectAddress??>(nil)
            client.stun(server: DirectAddress(ip: "::1", port: server.localPort)!, timeout: 1) { got6.value = .some($0) }
            wait(2) { got6.value != nil }
            check(got6.value! == DirectAddress(ip: "::1", port: client.localPort), "over IPv6 loopback too (one socket)")
        }
        let cands = Box<DirectCandidates?>(nil)
        client.gather(stunServer: DirectAddress(ip: "127.0.0.1", port: server.localPort)!, timeout: 1) { cands.value = $0 }
        wait(2) { cands.value != nil }
        let c = cands.value
        check(c?.list.first == DirectCandidate(.mapped, DirectAddress(ip: "127.0.0.1", port: client.localPort)!), "gathered: mapped first")
        check(c?.list.allSatisfy { $0.address.port == client.localPort } == true, "every candidate on the one socket's port")
        check((c?.list.count ?? 0) <= DirectCandidates.maxCount, "at most 8")
        let none = Box<DirectAddress??>(nil)
        let dead = try DirectPath(role: .mac); let deadPort = dead.localPort; dead.close()
        let t0 = Date()
        client.stun(server: DirectAddress(ip: "127.0.0.1", port: deadPort)!, timeout: 0.3) { none.value = .some($0) }
        wait(2) { none.value != nil }
        check(none.value! == nil && Date().timeIntervalSince(t0) < 1, "no server: nil after the timeout")
    }

    test("direct: loopback punch, both sides at once; wrong secret and reflection refused") {
        let mac = try DirectPath(role: .mac), phone = try DirectPath(role: .phone)
        defer { mac.close(); phone.close() }
        let closed = try DirectPath(role: .mac); let closedPort = closed.localPort; closed.close()
        let wm = Box<DirectPath.Win??>(nil), wp = Box<DirectPath.Win??>(nil)
        let t0 = Date()
        // The Mac is told a dead candidate first and the phone's IPv6 loopback; the phone only the Mac's IPv4.
        var toPhone = [DirectAddress(ip: "127.0.0.1", port: closedPort)!, DirectAddress(ip: "127.0.0.1", port: phone.localPort)!]
        if mac.dualStack { toPhone[1] = DirectAddress(ip: "::1", port: phone.localPort)! }
        mac.punch(peer: toPhone, punchSecret: ps) { wm.value = .some($0) }
        phone.punch(peer: [DirectAddress(ip: "127.0.0.1", port: mac.localPort)!], punchSecret: ps) { wp.value = .some($0) }
        wait(3) { wm.value != nil && wp.value != nil }
        let took = Date().timeIntervalSince(t0)
        check(wm.value??.address == toPhone[1], "Mac wins on the phone's live address (not the dead one)")
        check(wp.value??.address == DirectAddress(ip: "127.0.0.1", port: mac.localPort), "phone wins on the Mac's address")
        check((wm.value??.rtt ?? 9) < 0.5 && (wp.value??.rtt ?? 9) < 0.5, "round trips measured")
        check(took < 1.5, "both done well inside the 2 s budget (\(String(format: "%.2f", took)) s)")
        // (No "nothing refused" check: a probe that lands before the other side has registered its key is refused, by design.)

        // Wrong secret: nobody wins, probes are counted as refused, and it ends at the budget.
        let a = try DirectPath(role: .mac), b = try DirectPath(role: .phone)
        defer { a.close(); b.close() }
        let wa = Box<DirectPath.Win??>(nil), wb = Box<DirectPath.Win??>(nil)
        let t1 = Date()
        a.punch(peer: [DirectAddress(ip: "127.0.0.1", port: b.localPort)!], punchSecret: ps, budget: 0.3) { wa.value = .some($0) }
        b.punch(peer: [DirectAddress(ip: "127.0.0.1", port: a.localPort)!], punchSecret: Data(count: 32), budget: 0.3) { wb.value = .some($0) }
        wait(2) { wa.value != nil && wb.value != nil }
        check(wa.value! == nil && wb.value! == nil, "wrong secret: no path")
        check(a.rejected > 0 && b.rejected > 0, "wrong-secret probes refused (\(a.rejected), \(b.rejected))")
        check(Date().timeIntervalSince(t1) < 1, "gave up at the budget")

        // Reflection: a second "Mac" with the right secret is never answered by the Mac (same role in the tag).
        let m1 = try DirectPath(role: .mac), m2 = try DirectPath(role: .mac)
        defer { m1.close(); m2.close() }
        let w1 = Box<DirectPath.Win??>(nil), w2 = Box<DirectPath.Win??>(nil)
        m1.punch(peer: [DirectAddress(ip: "127.0.0.1", port: m2.localPort)!], punchSecret: ps, budget: 0.3) { w1.value = .some($0) }
        m2.punch(peer: [DirectAddress(ip: "127.0.0.1", port: m1.localPort)!], punchSecret: ps, budget: 0.3) { w2.value = .some($0) }
        wait(2) { w1.value != nil && w2.value != nil }
        check(w1.value! == nil && w2.value! == nil && m1.rejected + m2.rejected > 0, "own-role probes refused (either side; one side's may land after its budget under load)")

        // close() during a punch reports nil at once.
        let c1 = try DirectPath(role: .mac), wc = Box<DirectPath.Win??>(nil)
        c1.punch(peer: [DirectAddress(ip: "127.0.0.1", port: closedPort)!], punchSecret: ps) { wc.value = .some($0) }
        Thread.sleep(forTimeInterval: 0.15)
        c1.close()
        check(wait(0.5) { wc.value != nil } && wc.value! == nil, "close ends a punch with nil")
    }
}
