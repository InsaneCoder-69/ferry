import Foundation
import LinkCore
import Network

/// Unit tests for UsbHealth (stability-gated fail counter, backoff, re-plug suppression, and stale-clear skip).
func usbHealthTests() {
    test("usb keepalive: rejects bad auth, accepts valid HMAC, survives past 10 s handshake deadline") {
        final class MemStore: PairStore {
            let id: String; let sec: Data
            init(id: String, sec: Data) { self.id = id; self.sec = sec }
            func secret(for phoneId: String) -> Data? { phoneId == id ? sec : nil }
            func save(phoneId: String, name: String, secret: Data) {}
        }
        final class TCP: LinkTransport {
            let c: NWConnection; init(_ c: NWConnection) { self.c = c }
            var kind: String { "wifi" }; var host: String? { nil }
            func start(queue: DispatchQueue, onFail: @escaping (String) -> Void) {
                c.stateUpdateHandler = { if case .failed(let e) = $0 { onFail("\(e)") }; if case .cancelled = $0 { onFail("cancelled") } }
                c.start(queue: queue)
            }
            func receive(exactly n: Int, _ cb: @escaping (Data?, String?) -> Void) {
                c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, eof, err in
                    if let d, d.count == n { cb(d, nil) } else { cb(nil, err.map { "\($0)" } ?? (eof ? "eof" : "short")) }
                }
            }
            func send(_ d: Data, done: @escaping (String?) -> Void) { c.send(content: d, completion: .contentProcessed { done($0.map { "\($0)" }) }) }
            func cancel() { c.cancel() }
        }
        let secret = Data(repeating: 0x42, count: 32)
        let store = MemStore(id: "phone-1", sec: secret)
        let server = LinkServer(macId: "mac-1", macName: "Test Mac", store: store)
        var openedSession = false
        server.onSession = { _ in openedSession = true }

        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 0)
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { server.accept(TCP($0)) }
        var ready = false
        listener.stateUpdateHandler = { if case .ready = $0 { ready = true } }
        listener.start(queue: .main)
        check(wait(3) { ready }, "keepalive listener ready")
        defer { listener.cancel() }
        guard let port = listener.port else { check(false, "listener port"); return }

        func frame(_ o: [String: Any]) -> Data {
            let b = try! JSONSerialization.data(withJSONObject: o)
            var len = UInt32(b.count).bigEndian
            return Data(bytes: &len, count: 4) + b
        }
        func readFrame(_ c: NWConnection, _ cb: @escaping ([String: Any]?) -> Void) {
            c.receive(minimumIncompleteLength: 4, maximumLength: 4) { d, _, _, err in
                guard err == nil, let d, d.count == 4 else { return cb(nil) }
                let n = Int(UInt32(bigEndian: d.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
                c.receive(minimumIncompleteLength: n, maximumLength: n) { b, _, _, err2 in
                    guard err2 == nil, let b, b.count == n else { return cb(nil) }
                    cb((try? JSONSerialization.jsonObject(with: b)) as? [String: Any])
                }
            }
        }

        // 1. Bad auth must be rejected.
        let bad = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        bad.start(queue: .main)
        var badReply: [String: Any]?
        let ts = Int64(Date().timeIntervalSince1970)
        bad.send(content: frame(["v": 1, "mode": "keepalive", "id": "phone-1", "ts": ts, "auth": Data(repeating: 0, count: 32).base64EncodedString()]), completion: .contentProcessed { _ in
            readFrame(bad) { badReply = $0 }
        })
        check(wait(3) { badReply != nil }, "bad keepalive got reply")
        check(badReply?["err"] != nil, "bad keepalive rejected")
        bad.cancel()

        // 2. Valid HMAC gets {"ok":1} and keeps receiving {"p":1} past the 10 s handshake deadline.
        let ok = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        ok.start(queue: .main)
        let tag = LinkCrypto.hmac(LinkCrypto.hkdf(secret, "keep"), "keepalive", Data("phone-1:\(ts)".utf8))
        var firstReply: [String: Any]?
        var pings = 0
        func nextPing() {
            readFrame(ok) { m in
                if m?["p"] as? Int == 1 { pings += 1; if pings < 2 { nextPing() } }
            }
        }
        ok.send(content: frame(["v": 1, "mode": "keepalive", "id": "phone-1", "ts": ts, "auth": tag.base64EncodedString()]), completion: .contentProcessed { _ in
            readFrame(ok) { firstReply = $0; nextPing() }
        })
        check(wait(3) { firstReply != nil }, "valid keepalive got reply")
        check(firstReply?["ok"] as? Int == 1, "valid keepalive accepted with ok=1")
        // Second ping arrives at ~12 s — proves handshakeDeadline(10) did NOT kill the keepalive socket.
        check(wait(15) { pings >= 2 }, "received 2 keepalive pings past 10 s deadline")
        check(!openedSession, "keepalive never triggers onSession or replaces USB")
        ok.cancel()
    }
    test("usb health: write timeout loop backs off instead of resetting on open") {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var h = UsbHealth()

        // Cycle 1: opens, dies 20 s later with write timeout.
        h.opened(at: t0)
        let r1 = h.closed(at: t0.addingTimeInterval(20), reason: "send: usb write: Unable to send IO.")
        check(r1?.fails == 1, "first early write timeout -> fail 1")
        check(r1?.backoff == 5, "fail 1 backoff is 5 s")
        check(r1?.shouldReplug == false, "fail 1 does not replug")
        check(h.shouldSkipStaleClear == true, "skips blind 2 MB zero burst after write timeout")

        // Next handshake times out while phone is still frozen: fail 2 backs off 10 s and replugs once (no endless loop!).
        let r2 = h.handshakeFailed(at: t0.addingTimeInterval(37))
        check(r2.fails == 2 && r2.backoff == 10, "fail 2 backs off to 10 s")
        check(r2.shouldReplug == true, "fail 2 replugs once while preserving 10 s backoff")
        check(h.shouldSkipStaleClear == true, "still skips blind zero burst at fail 2")

        // Cycle 3: reopens briefly (20 s) — fails must NOT reset to 0!
        h.opened(at: t0.addingTimeInterval(47))
        check(h.fails == 2, "opening USB does not clear prior fails")
        let r3 = h.closed(at: t0.addingTimeInterval(67), reason: "send: usb write: Unable to send IO.")
        check(r3?.fails == 3 && r3?.backoff == 20, "fail 3 keeps climbing to 20 s backoff")
        check(r3?.shouldReplug == false, "fail 3 does not replug")
        check(h.shouldSkipStaleClear == false, "after 3 fails, allows stale clear again as fallback")

        // Cycle 4: backoff keeps climbing without replugging.
        let r4 = h.handshakeFailed(at: t0.addingTimeInterval(99))
        check(r4.fails == 4 && r4.backoff == 40 && r4.shouldReplug == false, "fail 4 backs off 40 s without replug")

        // Cycle 5: one more gentle replug with 80 s backoff.
        let r5 = h.handshakeFailed(at: t0.addingTimeInterval(151))
        check(r5.fails == 5 && r5.backoff == 80 && r5.shouldReplug == true, "fail 5 replugs once with 80 s backoff")

        // Stable session (>= 60 s) clears failure state cleanly.
        h.opened(at: t0.addingTimeInterval(250))
        h.checkStable(at: t0.addingTimeInterval(309))
        check(h.fails == 5, "59 s is not yet stable")
        h.checkStable(at: t0.addingTimeInterval(310))
        check(h.fails == 0 && !h.shouldSkipStaleClear, "60 s stable clears fails and stale-clear flag")
    }

    test("usb health: benign closes, stable close, non-write errors, and physical unplug") {
        let t0 = Date(timeIntervalSince1970: 2_000)
        var h = UsbHealth()

        // Non-write handshake failures keep the original fail 2 / fail 5 replug schedule.
        let f1 = h.handshakeFailed(at: t0)
        let f2 = h.handshakeFailed(at: t0.addingTimeInterval(10))
        check(f1.shouldReplug == false && f2.shouldReplug == true, "non-write fail 2 replugs")
        check(!h.shouldSkipStaleClear, "non-write failure keeps blind stale clear enabled")

        // Replaced / test / busy closes are ignored.
        h.opened(at: t0.addingTimeInterval(20))
        check(h.closed(at: t0.addingTimeInterval(25), reason: "replaced by wifi") == nil, "replaced ignored")
        h.opened(at: t0.addingTimeInterval(30))
        check(h.closed(at: t0.addingTimeInterval(31), reason: "test") == nil, "test ignored")
        h.opened(at: t0.addingTimeInterval(35))
        check(h.closed(at: t0.addingTimeInterval(36), reason: "busy with another phone") == nil, "busy ignored")
        check(h.fails == 2, "ignored closes leave fail count untouched")

        // Physical unplug resets everything.
        h.physicalUnplug()
        check(h.fails == 0 && !h.shouldSkipStaleClear, "physical unplug resets fails")

        // A session that ran >= 60 s and then hits a write timeout resets fails, skips blind clear once.
        h.opened(at: t0.addingTimeInterval(40))
        check(h.closed(at: t0.addingTimeInterval(105), reason: "send: usb write: Unable to send IO.") == nil, "stable session close is nil")
        check(h.fails == 0 && h.shouldSkipStaleClear, "stable close resets fails and skips blind clear next try")
    }
}
