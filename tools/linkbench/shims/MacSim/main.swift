// The bench's Mac: Ferry's real LinkServer, Keyring, Session, RelayTransport and UsbTransport (LinkCore and FerryLink
// code, built for Linux), answering a phone driven by the phone's real Java link code. What the Mac app's window and
// menus would do with each message is replaced by small scripted answers (bench_*), so both ends can check the bytes.
import Foundation
import LinkCore
import CryptoKit
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
setvbuf(stdout, nil, _IOLBF, 0)
let env = ProcessInfo.processInfo.environment
let dir = URL(fileURLWithPath: env["BENCH_DIR"] ?? "run")
let relayBase = env["BENCH_RELAY"].flatMap { $0.isEmpty ? nil : URL(string: $0) }     // ws://10.78.0.1:8787/
func say(_ s: String) { print("MAC \(s)") }
func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }
func write(_ name: String, _ s: String) { try? s.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }

let kr = Keyring(selfId: "mac-bench", selfName: "Bench Mac", url: dir.appendingPathComponent("mac-keyring.json"), legacy: BenchPairStore(url: dir.appendingPathComponent("mac-pairs.json")))
let server = LinkServer(macId: "mac-bench", macName: "Bench Mac", store: kr)
server.keyring = kr
server.namesDefaults = UserDefaults(suiteName: "bench-mac") ?? .standard
server.onJoin = { r in say("join asked by \(r.kind) \(r.name), number \(r.sas)"); write("mac-number", r.sas); r.decide(true) }
server.onPaired = { id in say("paired by code with \(id)") }

final class Box<T> { let l = NSLock(); var v: T; init(_ v: T) { self.v = v } }
var current = Box<Session?>(nil)
var incoming: [UInt32: Data] = [:]
let inLock = NSLock()

server.onSession = { s in
    say("session open over \(s.transportKind) with \(s.peerName) (\(s.peerId))")
    write("mac-session", "\(s.transportKind) \(s.peerId)")
    let old = current.l.withLock { () -> Session? in let o = current.v; current.v = s; return o }
    if let old, old !== s, !old.isClosed { say("closing the older \(old.transportKind) session"); old.close("replaced by a \(s.transportKind) session") }
    s.onClose = { why in say("session over \(s.transportKind) ended: \(why)"); write("mac-session", "none") }
    s.onChunk = { id, d in inLock.withLock { incoming[id, default: Data()].append(d) } }
    s.onMessage = { m in
        let t = m["t"] as? String ?? ""
        switch t {
        case "keyring":
            if let text = m["list"] as? String, let l = KeyringList(text: text) { say("keyring from phone: merged=\(kr.merge(l, from: s.peerId)) devices=\(kr.list.live.count)") }
        case "clip":
            let text = m["text"] as? String ?? ""
            say("clip from phone: \(text.count) chars")
            s.send(["t": "bench_ack", "of": "clip", "sha": sha(Data(text.utf8))])
            s.send(["t": "clip", "text": "from the Mac: \(text.count) chars ✓"])
        case "now_playing":
            if let i = NowPlaying.parse(m) {
                say("now playing: \(i.state) \(i.title) by \(i.artist), line \"\(i.line)\" can=\(i.can)")
                s.send(["t": "bench_ack", "of": "now_playing", "line": i.line, "state": i.state, "pos": i.position(at: Int64(Date().timeIntervalSince1970 * 1000))])
                for c in ["toggle", "next", "seek"] { if let cmd = NowPlaying.command(c, pos: 61_000, for: i) { s.send(cmd) } }
            } else { s.send(["t": "bench_ack", "of": "now_playing", "line": "REFUSED"]) }
        // The phone rings, controls and reads the Mac (MacSideBridge on a real Mac; here the same LinkCore rules).
        case "mac_ring": say("ring asked by the phone"); s.send(["t": "mac_ring_state", "on": true])
        case "mac_ring_stop": say("ring stopped by the phone"); s.send(["t": "mac_ring_state", "on": false])
        case "mac_media":
            let cmd = m["cmd"] as? String ?? ""
            if let key = MacSide.mediaKey(cmd) { say("media key \(key) for \(cmd)"); s.send(["t": "mac_media_result", "cmd": cmd, "ok": true]) }
            else { say("media command \(cmd) refused"); s.send(["t": "mac_media_result", "cmd": cmd, "ok": false, "why": "unknown"]) }
        case "bench_battery":    // two readings from the power source: one sent, one held back by the 30 s rule, then charging stops
            var th = MacSide.BatteryThrottle()
            for (pct, ch, at) in [(54, true, 0.0), (53, true, 5.0), (15, false, 6.0)] {
                if let b = MacSide.battery(current: pct, max: 100, charging: ch, isInternal: true), th.shouldSend(b, at: at) { s.send(b.message) }
            }
            if MacSide.battery(current: 50, max: 100, charging: false, isInternal: false) == nil { s.send(["t": "bench_ack", "of": "battery", "ups": "skipped"]) }
        case "bench_file":       // the phone sent chunks with this id; check them
            let id = UInt32((m["id"] as? NSNumber)?.intValue ?? 0)
            let d = inLock.withLock { incoming.removeValue(forKey: id) ?? Data() }
            say("file \(id) from phone: \(d.count) bytes, \(sha(d) == (m["sha"] as? String) ? "intact" : "DAMAGED")")
            s.send(["t": "bench_ack", "of": "file", "id": Int(id), "sha": sha(d), "size": d.count])
        case "bench_pull":       // send a file to the phone in chunks, then its checksum
            let size = (m["size"] as? NSNumber)?.intValue ?? 0, chunk = (m["chunk"] as? NSNumber)?.intValue ?? 65536
            let id = UInt32((m["id"] as? NSNumber)?.intValue ?? 1)
            // Bench data: a 1 MiB pseudo-random block repeated (making 40 MB byte by byte in a debug build held the
            // session queue for seconds, which is the bench's cost, not Ferry's).
            var x: UInt64 = 0x9E3779B97F4A7C15 &* UInt64(size | 1)
            var block = [UInt8](repeating: 0, count: 1 << 20)
            block.withUnsafeMutableBufferPointer { b in for i in 0..<b.count { x ^= x << 13; x ^= x >> 7; x ^= x << 17; b[i] = UInt8(truncatingIfNeeded: x) } }
            var d = Data(capacity: size)
            while d.count < size { d.append(contentsOf: block.prefix(size - d.count)) }
            var off = 0
            func next() {
                guard off < d.count else { s.send(["t": "bench_file", "id": Int(id), "sha": sha(d), "size": d.count]); return }
                let part = d.subdata(in: off..<min(off + chunk, d.count)); off += part.count
                s.sendChunk(id, part) { next() }
            }
            next()
        case "push_token":       // LinkController.relayRegisterPush (minus its "already sent" memo)
            relayRegisterPush(m, phoneId: s.peerId)
        case "bench_echo": s.send(["t": "bench_echo", "n": m["n"] ?? 0, "pad": m["pad"] ?? ""])
        case "bench_bye": say("phone said bye"); s.close("bench done")
        default: say("message \(t)")
        }
    }
}

do { try server.start(); say("listening on port \(LinkServer.port)") } catch { say("listen failed: \(error)"); exit(1) }

// The person clicks "Pair with a code" on the Mac: the bench asks by creating run/code-request.
Thread.detachNewThread {
    let req = dir.appendingPathComponent("code-request")
    while true {
        if FileManager.default.fileExists(atPath: req.path) {
            try? FileManager.default.removeItem(at: req)
            let c = server.newPairingCode(); write("code", c); say("pairing code shown")
        }
        usleep(100_000)
    }
}

// The cable: the bench's bridge appears as run/usb-mac.sock when the phone is plugged in (accessory mode).
// As LinkController.usbTick: while the cable stays in and no cable link runs, open the accessory again 2 s after the
// last one ended (UsbTransport then starts with its zero "reopened" frame).
Thread.detachNewThread {
    let path = dir.appendingPathComponent("usb-mac.sock").path
    var lastIno: UInt64 = 0
    var cur: UsbAoa?
    var endedAt = Date.distantPast
    while true {
        var st = stat()
        let present = stat(path, &st) == 0
        if let c = cur, c.isClosed { cur = nil; endedAt = Date(); say("cable: link on the cable ended") }
        if !present { lastIno = 0; cur = nil }
        else if cur == nil, UInt64(st.st_ino) != lastIno || Date().timeIntervalSince(endedAt) > 2 {
            if let u = try? UsbAoa(path: path) {
                say(UInt64(st.st_ino) != lastIno ? "cable: phone found in accessory mode" : "cable: opening the accessory again")
                lastIno = UInt64(st.st_ino); cur = u
                server.accept(UsbTransport(u))
            }
        }
        usleep(200_000)
    }
}

// The Mac app's wake calls (LinkController.relayPost / relayRegisterPush / relayWake), same headers and paths.
func relayPost(_ path: String, lt: Data, body: [String: Any]?, done: @escaping (Int) -> Void) {
    guard let b = relayBase, let v = RelayWake.http(base: b.absoluteString, path: path), let u = URL(string: v) else { return done(-2) }
    var r = URLRequest(url: u); r.httpMethod = "POST"; r.timeoutInterval = 15
    r.setValue("Bearer " + RelayToken.authHeader(secret: lt), forHTTPHeaderField: "Authorization")
    r.setValue("mac", forHTTPHeaderField: "Ferry-Side")
    if let body { r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.httpBody = try? JSONSerialization.data(withJSONObject: body) }
    URLSession.shared.dataTask(with: r) { _, resp, err in done((resp as? HTTPURLResponse)?.statusCode ?? (err == nil ? -1 : 0)) }.resume()
}
func relayRegisterPush(_ m: [String: Any], phoneId: String) {
    guard let lt = kr.secret(for: phoneId) else { return }
    let fcm = m["fcm"] as? String ?? "", up = m["up"] as? String ?? ""
    relayPost("v1/push/\(RelayToken.roomId(secret: lt))", lt: lt, body: ["fcm": fcm, "up": up]) { code in
        say("relay: phone's push target registered: \(code)"); write("mac-push", "\(code)")
    }
}
Thread.detachNewThread {
    let req = dir.appendingPathComponent("wake-request")
    while true {
        if FileManager.default.fileExists(atPath: req.path) {
            try? FileManager.default.removeItem(at: req)
            if let phone = kr.list.live.first(where: { $0.kind == "phone" }), let lt = kr.secret(for: phone.id) {
                relayPost("v1/wake/\(RelayToken.roomId(secret: lt))", lt: lt, body: nil) { code in
                    let why = [202: "sent", 404: "no push target yet", 429: "far apart is busy today", 425: "too soon", 501: "push not set up on the relay", 502: "the push service refused"][code] ?? "answer \(code)"
                    say("relay: wake the phone: \(why)"); write("mac-wake", "\(code)")
                }
            }
        }
        usleep(100_000)
    }
}

// The relay: keep one room open for the phone while it has no session (LinkController.relayTick, simplified).
if let base = relayBase {
    Thread.detachNewThread {
        var waiting: RelayTransport?
        while true {
            let phone = kr.list.live.first { $0.kind == "phone" }
            let have = current.l.withLock { current.v.map { !$0.isClosed } ?? false }
            if let phone, let lt = kr.secret(for: phone.id), !have, waiting == nil || waiting!.isDead {
                let t = RelayTransport(base: base, secret: lt)
                waiting = t
                say("relay: room open, waiting for the phone")
                t.open(onFirstData: { say("relay: phone's first bytes"); server.accept(t); waiting = nil })
            }
            usleep(1_000_000)
        }
    }
}
RunLoop.main.run()
