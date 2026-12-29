import Foundation
import CryptoKit
import LinkCore

/// P3.5 part 2: relay class-1 notes, the STUN server pick, the DirectStream datagram and transport (loss, reorder,
/// multi-MB transfers checked by SHA-256, close), and a real LinkServer session over two DirectTransports.
/// Key derivations were computed with Python (hmac); the AES-GCM bytes come from CryptoKit here and are checked
/// independently by the phone's JCE in android/test/.../DirectStreamTest.java (Python here has no AES). Loopback only.
func directStreamTests() {
    func h(_ s: String) -> Data { Data(stride(from: 0, to: s.count, by: 2).map { UInt8(s.dropFirst($0).prefix(2), radix: 16)! }) }
    func hx(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
    func sha(_ d: Data) -> String { hx(Data(SHA256.hash(data: d))) }
    let ikm = Data((0x40...0x7f).map { UInt8($0) })
    let nonce12 = Data((0xc0...0xcb).map { UInt8($0) })
    let offerJSON = Data(#"{"c":["h 192.0.2.7 50000"],"n":"a0a1a2a3a4a5a6a7a8a9aaabacadaeaf","v":1}"#.utf8)
    let ps = DirectProbe.punchSecret(pairSecret: Data((1...32).map { UInt8($0) }), macNonce: Data((0xa0...0xaf).map { UInt8($0) }),
                                     phoneNonce: Data((0xb0...0xbf).map { UInt8($0) }))

    test("direct note: keys and sealed bytes match the phone's vectors; wrong key, kind or session refused") {
        let k = DirectNote.keys(ikm: ikm)
        check(hx(k.m2p) == "ee00adc587816f32126e7f4c65f42228de666d64c8d4b41515215bf7303c5d83", "m2p key (Python)")
        check(hx(k.p2m) == "ea104a50f77b265ea38ac739e4b0181faeac8d32399f59070bd02caca3e6ec7f", "p2m key (Python)")
        let offer = DirectNote.seal(offerJSON, kind: DirectNote.offer, key: k.m2p, nonce: nonce12)!
        check(hx(offer) == "0101c0c1c2c3c4c5c6c7c8c9cacb85bf06cb20ce56b55f8e03fe9defada2dc69fa6858e0be9cb06e389f23e25d5d902591becd8d155d4bf4b73522b780ce8bc230744fafc00595b44814bb11e3340bec3f4261adbdf3805a5e5be6ca07f0e57079d6425f53ef", "offer bytes")
        let answer = DirectNote.seal(Data("{}".utf8), kind: DirectNote.answer, key: k.p2m, nonce: nonce12)!
        check(hx(answer) == "0102c0c1c2c3c4c5c6c7c8c9cacbf1ca81a68c1ea3b58f82f8bb23c7a54c5feb", "answer bytes")
        check(DirectNote.open(offer, kind: DirectNote.offer, key: k.m2p) == offerJSON, "offer opens")
        check(DirectNote.open(offer, kind: DirectNote.answer, key: k.m2p) == nil, "wrong kind refused")
        check(DirectNote.open(offer, kind: DirectNote.offer, key: k.p2m) == nil, "other direction's key refused")
        let other = DirectNote.keys(ikm: Data(repeating: 1, count: 64))
        check(DirectNote.open(offer, kind: DirectNote.offer, key: other.m2p) == nil, "another session's key refused (a replayed old offer)")
        var t = offer; t[1] = DirectNote.answer
        check(DirectNote.open(t, kind: DirectNote.answer, key: k.m2p) == nil, "kind byte is authenticated")
        check(DirectNote.seal(Data(count: 3000), kind: DirectNote.offer, key: k.m2p) == nil, "over 2 KB refused")
        let c = DirectCandidates(nonce: Data((0xa0...0xaf).map { UInt8($0) }), list: [DirectCandidate(.host, DirectAddress(ip: "192.0.2.7", port: 50000)!)])
        check(DirectNote.json(c) == offerJSON, "offer JSON form")
        let back = DirectNote.parse(DirectNote.json(c, re: Data(repeating: 0xee, count: 16)))
        check(back?.0 == c && back?.re == Data(repeating: 0xee, count: 16), "answer JSON round trip with re")
    }

    test("relay transport: class-1 notes travel beside the link's bytes, never in them; busy:address keeps the link") {
        let relay = try StubRelay()
        let q = DispatchQueue(label: "relay-note-test")
        let secret = Data((1...32).map { UInt8($0) })
        let mac = RelayTransport(base: relay.base, secret: secret, side: "mac")
        let phone = RelayTransport(base: relay.base, secret: secret, side: "phone")
        let macNotes = Box<[Data]>([]), phoneNotes = Box<[Data]>([]), first = Box(false), refused = Box(false)
        mac.onNote = { macNotes.value.append($0) }
        phone.onNote = { phoneNotes.value.append($0) }
        mac.onNoteRefused = { refused.value = true }
        mac.open { first.value = true }
        mac.start(queue: q) { _ in }
        check(wait(3) { relay.conns["mac"] != nil }, "mac connected")
        phone.start(queue: q) { _ in }
        check(wait(3) { relay.conns["phone"] != nil }, "phone connected")
        let sent = Box<String??>(nil)
        phone.sendNote(Data("answer".utf8)) { sent.value = .some($0) }
        check(wait(3) { macNotes.value == [Data("answer".utf8)] } && sent.value == .some(nil), "phone → Mac note")
        Thread.sleep(forTimeInterval: 0.1)
        check(!first.value, "a note is not the link's first data")
        mac.sendNote(Data("offer".utf8)) { _ in }
        mac.send(Data("link-bytes".utf8)) { _ in }
        let got = Box<Data?>(nil)
        phone.receive(exactly: 10) { d, _ in got.value = d }
        check(wait(3) { got.value != nil && phoneNotes.value.count == 1 }, "both arrive")
        check(got.value == Data("link-bytes".utf8) && phoneNotes.value == [Data("offer".utf8)], "the note stays out of the byte stream")
        phone.send(Data("x".utf8)) { _ in }
        check(wait(3) { first.value }, "link bytes still count as first data")
        check(relay.classes.value == [1, 2], "classes on the wire: 1 for notes, 2 for link bytes")
        relay.queue.async { if let c = relay.conns["mac"] { relay.sendText(c, "busy:address") } }
        check(wait(3) { refused.value }, "busy:address reported")
        Thread.sleep(forTimeInterval: 0.2)
        check(!mac.isDead, "and the transport lives on")
        let after = Box<Data?>(nil)
        mac.receive(exactly: 1) { d, _ in after.value = d }
        check(wait(3) { after.value == Data("x".utf8) }, "link bytes still flow after busy:address")
        mac.cancel(); phone.cancel(); relay.stop()
    }

    test("direct: STUN server pick prefers the first IPv4 (same list as the phone)") {
        let list = ["2001:db8::1", "192.0.2.10", "192.0.2.11"].map { DirectAddress(ip: $0, port: 3478)! }
        check(DirectPath.pickStun(list) == DirectAddress(ip: "192.0.2.10", port: 3478), "first IPv4")
        check(DirectPath.pickStun([list[0]]) == list[0], "IPv6 only: the first")
        check(DirectPath.pickStun([]) == nil, "none")
    }

    test("direct stream: datagram vectors (keys from Python, bytes match the phone), refusals, size bound") {
        let k = DirectDatagram.keys(punchSecret: ps)
        check(hx(k.m2p) == "1a678d560284648330a762109228af522164ab3942a6f93de1f11b515ab4681f", "data m2p key (Python)")
        check(hx(k.p2m) == "ae16ac4691a3fb7f350436bcf7cd1c04c91389b526a992ba4eb96c67bfbd953f", "data p2m key (Python)")
        let km = SymmetricKey(data: k.m2p), kp = SymmetricKey(data: k.p2m)
        let data = DirectDatagram.seal(.data, pn: 5, ackNext: 3, sack: 5, window: 2048, segment: 7, payload: Data("hello".utf8), key: km)
        check(hx(data) == "fe00000000000000051f479d4a15160802a9d1c1f01a758f69d3749dbd1652ead6ccc4d12143426a38583412deb1926e73", "data datagram bytes")
        let ack = DirectDatagram.seal(.ack, pn: 0x0102030405060708, ackNext: 0xffff_fffe, sack: 0x8000_0000_0000_0001, window: 0, key: kp)
        check(hx(ack) == "fe010203040506070813c49f3f4b4d85f32c150b96b079fe098025029ef9be042535cdd8bbd58295", "ack datagram bytes")
        check(DirectDatagram.open(data, key: km) == DirectDatagram.Parsed(kind: .data, pn: 5, ackNext: 3, sack: 5, window: 2048, segment: 7, payload: Data("hello".utf8)), "data opens")
        let a = DirectDatagram.open(ack, key: kp)
        check(a?.kind == .ack && a?.pn == 0x0102030405060708 && a?.ackNext == 0xffff_fffe && a?.sack == 0x8000_0000_0000_0001 && a?.window == 0, "ack opens")
        check(DirectDatagram.open(data, key: kp) == nil, "other direction's key refused")
        var t = data; t[8] ^= 1
        check(DirectDatagram.open(t, key: km) == nil, "packet number is authenticated (it is the nonce)")
        t = data; t[t.count - 1] ^= 1
        check(DirectDatagram.open(t, key: km) == nil, "tampered tag refused")
        let full = DirectDatagram.seal(.data, pn: .max, ackNext: 0, sack: .max, window: .max, segment: 0, payload: Data(count: DirectDatagram.maxPayload), key: km)
        check(full.count <= DirectDatagram.maxSize, "a full datagram is \(full.count) ≤ 1,200 bytes")
        check(full.first == 0xFE && !Stun.isStun(full) && DirectProbe.open(full, key: Data(count: 32)) == nil, "never mistaken for STUN or a probe")
    }

    /// Two transports on loopback (no punch needed: each knows the other's port).
    func pair(_ shim: DirectTransport.Shim?) throws -> (DirectTransport, DirectTransport) {
        let pm = try DirectPath(role: .mac), pp = try DirectPath(role: .phone)
        let m = DirectTransport(path: pm, punchSecret: ps, role: .mac, peer: DirectAddress(ip: "127.0.0.1", port: pp.localPort)!, rtt: 0.001)
        let p = DirectTransport(path: pp, punchSecret: ps, role: .phone, peer: DirectAddress(ip: "127.0.0.1", port: pm.localPort)!, rtt: 0.001)
        if var s = shim { m.shim = s; s.seed &+= 99; p.shim = s }
        return (m, p)
    }
    /// Sends `d` in 256 KB pieces (each waits for the last one's done) and reads it back on the other side.
    func transfer(_ from: DirectTransport, _ to: DirectTransport, _ d: Data, got: Box<Data>) {
        func next(_ off: Int) {
            guard off < d.count else { return }
            let end = min(off + 256 * 1024, d.count)
            from.send(d.subdata(in: off..<end)) { e in if e == nil { next(end) } }
        }
        next(0)
        func read() {
            let n = min(64 * 1024, d.count - got.value.count)
            guard n > 0 else { return }
            to.receive(exactly: n) { b, _ in if let b { got.value.append(b); read() } }
        }
        read()
    }

    test("direct stream: 3 MB each way at once over loopback with 15 % loss and 20 % reordering, SHA-256 equal") {
        let (m, p) = try pair(DirectTransport.Shim(drop: 0.15, delay: 0.2, maxDelay: 0.02, seed: 12345))
        let q = DispatchQueue(label: "direct-stream-test")
        let failM = Box<String?>(nil), failP = Box<String?>(nil)
        m.start(queue: q) { failM.value = $0 }; p.start(queue: q) { failP.value = $0 }
        let a = random(3 << 20, 7), b = random(3 << 20, 8)
        let gotP = Box(Data()), gotM = Box(Data())
        let t0 = Date()
        transfer(m, p, a, got: gotP); transfer(p, m, b, got: gotM)
        check(wait(60) { gotP.value.count == a.count && gotM.value.count == b.count }, "both arrived (\(gotP.value.count), \(gotM.value.count))")
        let secs = Date().timeIntervalSince(t0)
        check(sha(gotP.value) == sha(a), "Mac → phone SHA-256 equal")
        check(sha(gotM.value) == sha(b), "phone → Mac SHA-256 equal")
        let sm = m.stats, sp = p.stats
        check(sm.dropped > 0 && sm.retransmits > 0 && sp.retransmits > 0, "losses happened and were repaired (dropped \(sm.dropped), resent \(sm.retransmits)/\(sp.retransmits))")
        check(sm.maxDatagram <= 1200 && sp.maxDatagram <= 1200, "no datagram over 1,200 bytes (\(sm.maxDatagram))")
        check(sm.rejected == 0 && sp.rejected == 0, "nothing failed to open")
        check(failM.value == nil && failP.value == nil, "no failure")
        print(String(format: "     6 MB with 15 %% loss in %.1f s", secs))
        // The close goes out three times, never repeated: with the loss shim on, all three can be lost and the other
        // side would only notice after 45 s. Loss was exercised above; the close is checked on a clean path.
        m.shim = nil
        m.cancel()
        check(wait(5) { failP.value != nil }, "clean close reaches the other side")
        check(failP.value == "direct: closed by the other side", "the reason: \(failP.value ?? "-")")
        check(wait(2) { failM.value != nil } && failM.value == "cancelled", "the closing side ends too")
        check(wait(2) { m.path.localPort > 0 && m.isDead && p.isDead }, "both dead")
    }

    test("direct stream: speed at heavy loss: 2 MB each way at 15 % loss with 20 % reordering within 5 s") {
        // Guards the loss recovery (decision 5): with the timeout doubling on every tick, a window cut on every late
        // reordered segment and a floor of 2 this took 6–10 s on loopback; now about 1.5–2 s. The bound is loose.
        let (m, p) = try pair(DirectTransport.Shim(drop: 0.15, delay: 0.2, maxDelay: 0.02, seed: 1515))
        let q = DispatchQueue(label: "direct-heavy-loss")
        m.start(queue: q) { _ in }; p.start(queue: q) { _ in }
        let a = random(2 << 20, 15), b = random(2 << 20, 16)
        let gotP = Box(Data()), gotM = Box(Data())
        let t0 = Date()
        transfer(m, p, a, got: gotP); transfer(p, m, b, got: gotM)
        let arrived = wait(20) { q.sync { gotP.value.count == a.count && gotM.value.count == b.count } }
        let secs = Date().timeIntervalSince(t0)
        check(arrived && q.sync { sha(gotP.value) == sha(a) && sha(gotM.value) == sha(b) }, "both arrived, SHA-256 equal")
        check(secs < 5, String(format: "2 MB each way at 15 %% loss in %.1f s (< 5 s)", secs))
        m.shim = nil; p.shim = nil
        m.cancel(); p.cancel()
    }

    test("direct stream: Phone Screen-like video (42 fps, about 5 Mbit/s, 20 ms each way): frame age stays low clean, at 1 % loss and with late Wi-Fi datagrams") {
        // 2026-12-12 live, a clean direct path: 166 ms median, 888 ms p95 frame age (Wi-Fi 50–60 ms). With the punch's
        // short round trip as the first estimate, datagrams now and then 0–150 ms late (Wi-Fi) set off resend storms that
        // never measured a round trip again: 4.2 s median in the scratch model. The phone sends; the Mac reads.
        func clock() -> Double { Double(DispatchTime.now().uptimeNanoseconds) / 1e9 }
        // Bounds are loose (median, p95): the late case gets more, as the Mac side has no frame gate (the phone's VideoGate).
        for (name, shim, bound) in [("clean", DirectTransport.Shim(drop: 0, delay: 0, maxDelay: 0, seed: 4300, latency: 0.02), (0.12, 0.3)),
                                    ("1 % loss", DirectTransport.Shim(drop: 0.01, delay: 0, maxDelay: 0, seed: 4301, latency: 0.02), (0.12, 0.3)),
                                    ("2 % of datagrams 0–150 ms late", DirectTransport.Shim(drop: 0, delay: 0.02, maxDelay: 0.15, seed: 4302, latency: 0.02), (0.4, 0.8))] {
            let (m, p) = try pair(shim)
            let q = DispatchQueue(label: "direct-video")
            m.start(queue: q) { _ in }; p.start(queue: q) { _ in }
            let ages = Box<[Double]>([])
            func read() {
                m.receive(exactly: 12) { h, _ in
                    guard let h else { return }
                    let n = Int(h.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }), t = h.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Double.self) }
                    m.receive(exactly: n) { b, _ in if b != nil { ages.value.append(clock() - t); read() } }
                }
            }
            read()
            var x: UInt64 = 77, frames = 0
            let t0 = clock()
            while clock() - t0 < 2 {          // 84 frames at 42 fps (4 s until 12-15): the same median and p95 bars
                x ^= x << 13; x ^= x >> 7; x ^= x << 17
                let size = frames == 0 ? 120_000 : 2_000 + Int(x % 25_000)
                var h = Data(count: 12)
                h.withUnsafeMutableBytes { $0.storeBytes(of: UInt32(size), as: UInt32.self); $0.storeBytes(of: clock(), toByteOffset: 4, as: Double.self) }
                p.send(h + Data(count: size)) { _ in }
                frames += 1
                let next = t0 + Double(frames) / 42
                if next > clock() { Thread.sleep(forTimeInterval: next - clock()) }
            }
            _ = wait(5) { q.sync { ages.value.count == frames } }
            let v = q.sync { ages.value.sorted() }
            let med = v.isEmpty ? 9 : v[v.count / 2], p95 = v.isEmpty ? 9 : v[v.count * 95 / 100]
            let what = String(format: "%@: %d/%d frames, age %.0f ms median, %.0f ms p95 (%d resent)", name, v.count, frames, med * 1000, p95 * 1000, p.stats.retransmits)
            print("     video " + what)
            // Wall-clock bars hold on real hardware (kit/localci.sh, strict). GitHub's shared runners are slower and busier
            // (12-14: 513 ms median; 12-29 release-build: 1792 ms median vs ~204 ms locally), so there every frame must still
            // arrive, with 6× the time (still well under the old 4.2 s resend-storm bug).
            let slack = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" ? 6.0 : 1.0
            check(v.count == frames && med < bound.0 * slack && p95 < bound.1 * slack, what)
            m.shim = nil; p.shim = nil; m.cancel(); p.cancel()
        }
    }

    test("direct stream: queueDelay is how long the oldest unsent byte has waited, 0 once all has gone") {
        let (m, p) = try pair(DirectTransport.Shim(drop: 0, delay: 0, maxDelay: 0, seed: 5, latency: 0.02))
        let q = DispatchQueue(label: "direct-queue")
        m.start(queue: q) { _ in }; p.start(queue: q) { _ in }
        check(p.queueDelay == 0, "0 before any send")
        p.send(Data(count: 1 << 20)) { _ in }
        Thread.sleep(forTimeInterval: 0.1)
        let d = p.queueDelay
        check(d > 0.05 && d < 1, String(format: "1 MB at a 40 ms round trip: still queued after 0.1 s (%.0f ms)", d * 1000))
        func drain() { m.receive(exactly: 1 << 16) { b, _ in if b != nil { drain() } } }
        drain()
        check(wait(10) { p.queueDelay == 0 }, "0 once every byte has gone")
        m.shim = nil; p.shim = nil; m.cancel(); p.cancel()
    }

    test("direct stream: 8 MB one way with 1 % loss (speed check)") {
        let (m, p) = try pair(DirectTransport.Shim(drop: 0.01, delay: 0, maxDelay: 0, seed: 4242))
        let q = DispatchQueue(label: "direct-stream-speed")
        m.start(queue: q) { _ in }; p.start(queue: q) { _ in }
        let a = random(8 << 20, 9), got = Box(Data())
        let t0 = Date()
        transfer(m, p, a, got: got)
        check(wait(30) { got.value.count == a.count }, "arrived (\(got.value.count))")
        check(sha(got.value) == sha(a), "SHA-256 equal")
        print(String(format: "     8 MB with 1 %% loss in %.1f s", Date().timeIntervalSince(t0)))
        m.cancel()
    }

    test("direct stream: back-pressure, reads across datagrams, a read after the end gets the reason") {
        let (m, p) = try pair(nil)
        let q = DispatchQueue(label: "direct-stream-test2")
        let failP = Box<String?>(nil)
        m.start(queue: q) { _ in }; p.start(queue: q) { failP.value = $0 }
        let done = Box(0)
        // 1 MB send buffer + the reader's 2,048-segment window (≈ 2.3 MB) < 5 MB: the last sends must wait.
        for _ in 0..<10 { m.send(Data(count: 512 * 1024)) { _ in done.value += 1 } }
        check(wait(3) { done.value >= 2 }, "first sends accepted at once")
        Thread.sleep(forTimeInterval: 0.5)
        check(done.value < 10, "the send buffer holds the rest while nobody reads (\(done.value) of 10 accepted)")
        let got = Box(Data())
        func read() { p.receive(exactly: 100_000) { b, _ in if let b { got.value.append(b); if got.value.count < 5_000_000 { read() } } } }
        read()
        check(wait(15) { got.value.count >= 5_000_000 && done.value == 10 }, "reading drains it and every send is accepted (\(done.value))")
        m.cancel()
        check(wait(3) { failP.value != nil }, "closed")
        let late = Box<String?>(nil)
        p.receive(exactly: 1 << 20) { _, e in late.value = e }
        check(wait(2) { late.value != nil }, "a read past the end fails with the reason (\(late.value ?? "-"))")
    }

    test("direct stream: a close right after the last send still delivers it (bounded linger), then ends") {
        let (m, p) = try pair(DirectTransport.Shim(drop: 0.1, delay: 0.1, maxDelay: 0.01, seed: 777))
        let q = DispatchQueue(label: "direct-linger")
        let endP = Box<String?>(nil)
        m.start(queue: q) { _ in }; p.start(queue: q) { endP.value = $0 }
        var x: UInt64 = 0x51; let d = Data((0..<(600 << 10)).map { _ -> UInt8 in x ^= x << 13; x ^= x >> 7; x ^= x << 17; return UInt8(truncatingIfNeeded: x) })
        let accepted = Box<String??>(nil), late = Box<String??>(nil)
        m.send(d) { accepted.value = .some($0) }
        m.cancel()                                                    // straight after: the bytes are still in flight
        m.send(Data([1])) { late.value = .some($0) }
        let got = Box(Data())
        func read() { p.receive(exactly: min(65536, d.count - got.value.count)) { b, _ in if let b { got.value.append(b); if got.value.count < d.count { read() } } } }
        read()
        check(wait(5) { got.value.count == d.count } && sha(got.value) == sha(d), "600 KB sent just before the close arrive whole at 10 % loss")
        check(wait(3) { endP.value != nil }, "then the other side hears the close: \(endP.value ?? "-")")
        check(accepted.value == .some(nil) && late.value == .some("cancelled"), "the send before the close is accepted, one after it refused")
    }

    test("direct stream: a close mid-transfer whose owner lets go at once is still heard within 3 s (10 % loss)") {
        // 12-13 13:10:31 live: Session.close cancels its DirectTransport and drops it; with bytes in flight the linger
        // ran on a weak timer, the stream was freed, and the phone never heard the close (ended 31 s later).
        // The 5 runs go at once (each pair on its own queue and seed): the same 5 independent closes, a fifth of the time.
        var runs: [(DirectTransport, Box<String?>)] = []
        for i in 0..<5 {
            let endP = Box<String?>(nil)
            let (m, p) = try pair(DirectTransport.Shim(drop: 0.1, delay: 0, maxDelay: 0, seed: UInt64(4400 + i), latency: 0.02))
            let q = DispatchQueue(label: "direct-drop-\(i)")
            m.start(queue: q) { _ in }; p.start(queue: q) { endP.value = $0 }
            func read() { p.receive(exactly: 65536) { b, _ in if b != nil { read() } } }
            read()
            m.send(Data(count: 4 << 20)) { _ in }
            runs.append((p, endP))
            q.asyncAfter(deadline: .now() + 0.3) { m.cancel() }          // a full window in flight; then m is let go
        }
        _ = wait(0.3) { false }
        _ = wait(3) { runs.allSatisfy { $0.1.value != nil } }
        let heard = runs.filter { $0.1.value != nil }.count
        runs.forEach { $0.0.cancel() }
        check(heard == 5, "the close is heard within 3 s every time (\(heard) of 5)")
    }

    test("direct stream: the close is acknowledged: 300 closes at 10 % loss, every one heard, no hang") {
        // 25 at a time, each pair on its own queue and seed: the same 300 independent closes, a passing batch takes ms.
        // (50 at a time missed one close in 3 test runs at once: the close is resent for ~1.5 s, a starved receiver
        // can miss every copy. That is CPU starvation, not loss, which is what this test is about.)
        // A hang is a close never heard (15 s); slower than 3 s is counted and printed, as in the phone's twin test (a
        // starved queue under load is not a hang).
        var hangs = 0, acked = 0, slow = 0
        for batch in 0..<12 {
            var runs: [(DirectTransport, DirectTransport, Box<String?>)] = []
            for j in 0..<25 {
                let i = batch * 25 + j
                let (m, p) = try pair(DirectTransport.Shim(drop: 0.1, delay: 0, maxDelay: 0, seed: UInt64(1000 + i)))
                let q = DispatchQueue(label: "direct-close-\(i)")
                let endP = Box<String?>(nil)
                m.start(queue: q) { _ in }; p.start(queue: q) { endP.value = $0 }
                runs.append((m, p, endP))
            }
            runs.forEach { $0.0.cancel() }
            if !wait(3, { runs.allSatisfy { $0.2.value != nil } }) {
                slow += runs.filter { $0.2.value == nil }.count
                _ = wait(15) { runs.allSatisfy { $0.2.value != nil } }
            }
            hangs += runs.filter { $0.2.value == nil }.count
            _ = wait(2) { runs.allSatisfy { $0.0.closeState != "waiting" } }
            acked += runs.filter { $0.0.closeState == "acked" }.count
            runs.forEach { $0.1.cancel() }
        }
        check(hangs == 0, "every close heard by the other side (\(hangs) hangs of 300; \(slow) over 3 s)")
        check(acked >= 297, "the closer saw the ack \(acked) times of 300 (its 15 resends can all drop only very rarely)")
    }

    test("direct stream: a close to an older peer that never acks gives up quietly within 2 s") {
        let (m, p) = try pair(nil)
        let q = DispatchQueue(label: "direct-close-old")
        let endM = Box<String?>(nil), endP = Box<String?>(nil)
        m.start(queue: q) { endM.value = $0 }; p.start(queue: q) { endP.value = $0 }
        p.shim = DirectTransport.Shim(drop: 1, delay: 0, maxDelay: 0, seed: 5)     // nothing comes back, as from a peer without close acks
        let t0 = Date()
        m.cancel()
        check(wait(3) { endP.value != nil }, "the peer still hears the close")
        check(wait(3) { m.closeState == "gave up" } && Date().timeIntervalSince(t0) < 2.5, "the closer stops resending after about 1.5 s: \(m.closeState)")
        check(endM.value == "cancelled", "and its own end is the plain cancel: \(endM.value ?? "-")")
        check(p.closeState == "done" || p.closeState == "waiting", "the other side keeps its socket a moment to ack resent closes")
    }

    test("direct stream: a peer that vanishes mid-transfer is reported dead within the stuck limit, not up to 3 s later") {
        let (m, p) = try pair(nil)
        m.setLimits(silent: 10, stuck: 2)
        let q = DispatchQueue(label: "direct-vanish")
        let failM = Box<String?>(nil)
        m.start(queue: q) { failM.value = $0 }; p.start(queue: q) { _ in }
        let got = Box(Data())
        transfer(m, p, random(64 << 10, 21), got: got)
        check(wait(3) { got.value.count == 64 << 10 }, "flowing before the cut")
        p.path.close()                                                // the phone is gone: nothing more is acked
        let t0 = Date()
        m.send(random(256 << 10, 22)) { _ in }
        check(wait(6) { failM.value != nil }, "reported dead: \(failM.value ?? "-")")
        let secs = Date().timeIntervalSince(t0)
        print(String(format: "     dead %.2f s after the cut (limit 2 s)", secs))
        check(failM.value == "direct: data not acknowledged for 2 s", "the reason: \(failM.value ?? "-")")
        check(secs < 2.4, String(format: "within the limit plus a tick (%.2f s)", secs))
        p.cancel()
    }

    test("direct stream: replayed old datagrams are dropped without effect and don't hold a dead path open") {
        let (m, p) = try pair(nil)
        m.setLimits(silent: 1.5, stuck: 10)
        let q = DispatchQueue(label: "direct-replay")
        let failM = Box<String?>(nil)
        m.start(queue: q) { failM.value = $0 }; p.start(queue: q) { _ in }
        let got = Box(Data())
        transfer(p, m, random(32 << 10, 23), got: got)
        check(wait(3) { got.value.count == 32 << 10 }, "some traffic first")
        p.path.close()
        // An on-path replayer: copies of the phone's earliest datagrams (packet numbers 0–3), valid seals, every 50 ms.
        let key = SymmetricKey(data: DirectDatagram.keys(punchSecret: ps).p2m)
        let old = (0..<4).map { DirectDatagram.seal(.ack, pn: UInt64($0), ackNext: 0, sack: 0, window: 0, key: key) }
        let attacker = try DirectPath(role: .phone)
        let to = DirectAddress(ip: "127.0.0.1", port: m.path.localPort)!
        let t0 = Date()
        while failM.value == nil, Date().timeIntervalSince(t0) < 4 {
            for d in old { attacker.send(d, to: to) }
            Thread.sleep(forTimeInterval: 0.05)
        }
        attacker.close()
        let secs = Date().timeIntervalSince(t0)
        check(failM.value == "direct: no answer for 1 s", "dead despite the replays: \(failM.value ?? "-")")
        check(secs < 2.2, String(format: "within the silent limit plus a tick (%.2f s)", secs))
        check(m.stats.rejected == 0, "replays open (they are genuine) and are simply ignored")
        p.cancel()
    }

    test("direct stream: 1,000 small messages interleaved both ways with 5 % loss, in order") {
        let (m, p) = try pair(DirectTransport.Shim(drop: 0.05, delay: 0.1, maxDelay: 0.01, seed: 31))
        let q = DispatchQueue(label: "direct-small")
        let endP = Box<String?>(nil)
        m.start(queue: q) { _ in }; p.start(queue: q) { endP.value = $0 }
        var a = Data(), b = Data()
        for i in 0..<1000 {
            let x = random(1 + (i * 37) % 200, UInt64(1000 + i)), y = random(1 + (i * 53) % 200, UInt64(5000 + i))
            a.append(x); b.append(y)
            m.send(x) { _ in }; p.send(y) { _ in }
        }
        let gotP = Box(Data()), gotM = Box(Data())
        let t0 = Date()
        func read(_ s: DirectTransport, _ total: Int, _ got: Box<Data>) {
            s.receive(exactly: min(4096, total - got.value.count)) { d, _ in
                if let d { got.value.append(d); if got.value.count < total { read(s, total, got) } } }
        }
        read(p, a.count, gotP); read(m, b.count, gotM)
        check(wait(15) { gotP.value.count == a.count && gotM.value.count == b.count }, "all arrived (\(gotP.value.count)/\(a.count), \(gotM.value.count)/\(b.count))")
        check(sha(gotP.value) == sha(a) && sha(gotM.value) == sha(b), "both ways in order, SHA-256 equal")
        print(String(format: "     2 × 1,000 messages in %.2f s", Date().timeIntervalSince(t0)))
        m.shim = nil
        m.cancel()
        check(wait(3) { endP.value == "direct: closed by the other side" }, "clean close: \(endP.value ?? "-")")
    }

    // 11 s on every run: past the stream's 10 s timers (min-RTT refresh, reorder decay) under steady loss. The nightly
    // run sets FERRY_HARNESS_SOAK=30, past the 20 s stuck check too (30 s on every run until 12-15).
    let soak = TimeInterval(ProcessInfo.processInfo.environment["FERRY_HARNESS_SOAK"].flatMap { Int($0) } ?? 11)
    test("direct stream: \(Int(soak)) s both ways at 30 % loss with reordering, then a clean close, SHA-256 equal") {
        let (m, p) = try pair(DirectTransport.Shim(drop: 0.3, delay: 0.2, maxDelay: 0.02, seed: 303))
        let q = DispatchQueue(label: "direct-soak")
        let failM = Box<String?>(nil), failP = Box<String?>(nil)
        m.start(queue: q) { failM.value = $0 }; p.start(queue: q) { failP.value = $0 }
        let piece = 16 << 10
        let end = Date().addingTimeInterval(soak)
        let sentM = Box(Data()), sentP = Box(Data()), gotM = Box(Data()), gotP = Box(Data())
        let doneM = Box(false), doneP = Box(false)
        // Paced by what arrived (at most 4 pieces outstanding), as the link's own senders are: at 30 % loss the stream
        // moves tens of KB/s, so an unpaced 1 MB backlog would take longer to drain than the test runs.
        func pump(_ s: DirectTransport, _ sent: Box<Data>, _ got: Box<Data>, _ done: Box<Bool>, _ seed: UInt64) {
            guard Date() < end else { return done.value = true }
            guard sent.value.count - got.value.count < 4 * piece else {
                return q.asyncAfter(deadline: .now() + 0.05) { pump(s, sent, got, done, seed) }
            }
            let d = random(piece, seed); sent.value.append(d)
            s.send(d) { e in if e == nil { pump(s, sent, got, done, seed &+ 2) } else { done.value = true } }
        }
        func drain(_ s: DirectTransport, _ got: Box<Data>) {
            s.receive(exactly: piece) { d, _ in if let d { got.value.append(d); drain(s, got) } }
        }
        q.async { pump(m, sentM, gotP, doneM, 1); pump(p, sentP, gotM, doneP, 2) }
        drain(p, gotP); drain(m, gotM)
        check(wait(soak + 10) { doneM.value && doneP.value }, "\(Int(soak)) s of sending")
        check(wait(25) { q.sync { gotP.value.count == sentM.value.count && gotM.value.count == sentP.value.count } },
              "everything arrived (\(gotP.value.count >> 10)/\(sentM.value.count >> 10) KB, \(gotM.value.count >> 10)/\(sentP.value.count >> 10) KB)")
        q.sync {
            check(sha(gotP.value) == sha(sentM.value) && sha(gotM.value) == sha(sentP.value), "SHA-256 equal both ways")
        }
        let sm = m.stats
        print(String(format: "     %d s at 30 %% loss: %d KB + %d KB, %d resent by the Mac", Int(soak), sentM.value.count >> 10, sentP.value.count >> 10, sm.retransmits))
        check(failM.value == nil && failP.value == nil, "no failure during the soak")
        m.shim = nil
        m.cancel()
        check(wait(3) { failP.value == "direct: closed by the other side" }, "clean close: \(failP.value ?? "-")")
        check(wait(2) { failM.value == "cancelled" }, "the closing side ends too")
    }

    test("direct attempt: offer and answer through the relay (class 1), punch, then a real session over the path") {
        let relay = try StubRelay()
        let lt = Data(repeating: 5, count: 32)
        let legacy = MemPairs(); legacy.save(phoneId: "p-att", name: "Phone", secret: lt)
        let (server, _, phones, _) = keyringMac("mac-T", legacy: legacy)
        let q = DispatchQueue(label: "attempt-relay")
        let macRT = RelayTransport(base: relay.base, secret: lt, side: "mac"), phoneRT = RelayTransport(base: relay.base, secret: lt, side: "phone")
        macRT.start(queue: q) { _ in }; phoneRT.start(queue: q) { _ in }
        check(wait(3) { relay.conns.count == 2 }, "both sides in the room")
        let nk = DirectNote.keys(ikm: Data(repeating: 3, count: 64))
        let mac = DirectAttempt(role: .mac, pairSecret: lt, noteKeys: (nk.m2p, nk.p2m), sendNote: { macRT.sendNote($0) { _ in } },
                                stun: nil, candidates: ["127.0.0.1"])
        let phone = DirectAttempt(role: .phone, pairSecret: lt, noteKeys: (nk.p2m, nk.m2p), sendNote: { phoneRT.sendNote($0) { _ in } },
                                  stun: nil, candidates: ["::1", "127.0.0.1"])     // both loopback: never a real network
        macRT.onNote = { mac.noteArrived($0) }; phoneRT.onNote = { phone.noteArrived($0) }
        let macT = Box<DirectTransport?>(nil), phoneT = Box<DirectTransport?>(nil), ends = Box<[String]>([])
        mac.onTransport = { t in macT.value = t; server.accept(t) }
        phone.onTransport = { phoneT.value = $0 }
        mac.onEnd = { ends.value.append("mac: " + $0) }; phone.onEnd = { ends.value.append("phone: " + $0) }
        let t0 = Date()
        mac.start()
        check(wait(4) { phoneT.value != nil }, "the phone won within the budget")
        guard let pt = phoneT.value else { return }
        let phoneLegacy = MemPairs(); phoneLegacy.save(phoneId: "mac-T", name: "Mac", secret: lt)
        let c = KeyringClient(transport: pt, queue: DispatchQueue(label: "attempt-client"),
                              keyring: Keyring(selfId: "p-att", selfName: "Phone", kind: "phone", url: nil, legacy: phoneLegacy))
        check(outcome { c.resume(kind: "phone", $0) } == .ok(peerId: "mac-T"), "handshake over the direct path")
        check(wait(3) { macT.value != nil && phones.value.count == 1 }, "the Mac took the transport when the phone dialled")
        print(String(format: "     relay offer → direct session in %.2f s", Date().timeIntervalSince(t0)))
        check(Date().timeIntervalSince(t0) < 3, "within the 3 s pass bar on loopback")
        check(phones.value.first?.transportKind == "direct", "session kind direct")
        check(ends.value.isEmpty, "no end reported: \(ends.value)")
        check(relay.classes.value == [1], "only class-1 notes crossed the relay (no link bytes in this test)")
        c.close()

        // A loss changes nothing: the wrong pair secret on the phone side means no probe authenticates.
        let mac2 = DirectAttempt(role: .mac, pairSecret: lt, noteKeys: (nk.m2p, nk.p2m), sendNote: { macRT.sendNote($0) { _ in } },
                                 stun: nil, candidates: ["127.0.0.1"], budget: 0.4)
        let phone2 = DirectAttempt(role: .phone, pairSecret: Data(count: 32), noteKeys: (nk.p2m, nk.m2p), sendNote: { phoneRT.sendNote($0) { _ in } },
                                   stun: nil, candidates: ["127.0.0.1"], budget: 0.4)
        mac2.dataGrace = 0.5
        macRT.onNote = { mac2.noteArrived($0) }; phoneRT.onNote = { phone2.noteArrived($0) }
        let got2 = Box(false), ends2 = Box<[String]>([])
        mac2.onTransport = { _ in got2.value = true }; phone2.onTransport = { _ in got2.value = true }
        mac2.onEnd = { ends2.value.append("mac: " + $0) }; phone2.onEnd = { ends2.value.append("phone: " + $0) }
        mac2.start()
        check(wait(4) { ends2.value.count == 2 }, "both ends report the loss: \(ends2.value)")
        check(!got2.value && Set(ends2.value) == ["mac: no direct path", "phone: no direct path"], "no transport, reason only (no addresses)")
        check(!macRT.isDead && !phoneRT.isDead, "the relay transports live on")

        // A note from another session (other keys) is ignored: no answer, the Mac gives up after its wait.
        let mac3 = DirectAttempt(role: .mac, pairSecret: lt, noteKeys: (nk.m2p, nk.p2m), sendNote: { macRT.sendNote($0) { _ in } },
                                 stun: nil, candidates: ["127.0.0.1"])
        mac3.answerWait = 0.5
        let other = DirectNote.keys(ikm: Data(repeating: 4, count: 64))
        let phone3 = DirectAttempt(role: .phone, pairSecret: lt, noteKeys: (other.p2m, other.m2p), sendNote: { phoneRT.sendNote($0) { _ in } },
                                   stun: nil, candidates: ["127.0.0.1"])
        macRT.onNote = { mac3.noteArrived($0) }; phoneRT.onNote = { phone3.noteArrived($0) }
        let end3 = Box<String?>(nil)
        mac3.onEnd = { end3.value = $0 }
        mac3.start()
        check(wait(3) { end3.value != nil } && end3.value == "no answer from the phone", "another session's offer doesn't open: \(end3.value ?? "-")")
        macRT.cancel(); phoneRT.cancel(); relay.stop()
    }

    test("direct: a real LinkServer session over two DirectTransports (handshake, messages, 3 MB each way)") {
        let lt = Data(repeating: 9, count: 32)
        let legacy = MemPairs(); legacy.save(phoneId: "p-direct", name: "Phone", secret: lt)
        let (server, _, phones, _) = keyringMac("mac-D", legacy: legacy)
        let (m, p) = try pair(DirectTransport.Shim(drop: 0.1, delay: 0.1, maxDelay: 0.01, seed: 777))
        m.onFirstData = { server.accept(m) }                    // as the Mac does: hand over when the phone speaks
        let phoneLegacy = MemPairs(); phoneLegacy.save(phoneId: "mac-D", name: "Mac", secret: lt)
        let phoneKr = Keyring(selfId: "p-direct", selfName: "Phone", kind: "phone", url: nil, legacy: phoneLegacy)
        let c = KeyringClient(transport: p, queue: DispatchQueue(label: "direct-client"), keyring: phoneKr)
        check(outcome { c.resume(kind: "phone", $0) } == .ok(peerId: "mac-D"), "handshake over the direct stream")
        check(wait(3) { phones.value.count == 1 }, "the Mac has a phone session")
        guard let s = phones.value.first else { return }
        check(s.transportKind == "direct" && s.peerHost == nil, "kind direct, no address to save")
        check(s.directNoteKeys != nil, "the session exports its note keys")
        let big = random(3 << 20, 21), big2 = random(3 << 20, 22)
        let toPhone = Box(Data()), toMac = Box(Data())
        c.onMessage = { msg in if msg["t"] as? String == "blob", let b = (msg["b"] as? String).flatMap({ Data(base64Encoded: $0) }) { toPhone.value.append(b) } }
        c.readLoop { }
        s.onMessage = { msg in if msg["t"] as? String == "blob", let b = (msg["b"] as? String).flatMap({ Data(base64Encoded: $0) }) { toMac.value.append(b) } }
        for off in stride(from: 0, to: big.count, by: 256 * 1024) {
            s.send(["t": "blob", "b": big.subdata(in: off..<min(off + 256 * 1024, big.count)).base64EncodedString()])
            c.send(["t": "blob", "b": big2.subdata(in: off..<min(off + 256 * 1024, big2.count)).base64EncodedString()])
        }
        check(wait(60) { toPhone.value.count == big.count && toMac.value.count == big2.count }, "3 MB each way through the session (\(toPhone.value.count), \(toMac.value.count))")
        check(sha(toPhone.value) == sha(big) && sha(toMac.value) == sha(big2), "SHA-256 equal both ways")
        c.close()
        check(wait(3) { s.isClosed }, "the phone closing ends the Mac's session")
    }
}
