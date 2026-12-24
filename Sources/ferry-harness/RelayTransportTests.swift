import Foundation
import Network
import LinkCore

/// A stand-in for the relay Worker on 127.0.0.1 (WebSocket via Network.framework): one room, a "mac" and a "phone"
/// socket, binary messages forwarded unchanged to the other side, text "ping" answered "pong". It records the
/// request headers and every message size, and can send the Worker's busy answers.
final class StubRelay {
    let queue = DispatchQueue(label: "stub-relay")
    private var listener: NWListener!
    private var pendingSides: [String] = []          // Ferry-Side of each upgrade, in arrival order
    private(set) var conns: [String: NWConnection] = [:]
    let headers = Box<[[String: String]]>([])
    let sizes = Box<[Int]>([])
    let classes = Box<Set<UInt8>>([])
    var port: UInt16 = 0

    /// lan: listen on every interface at `port` (the device test, FERRY_STUBRELAY), not only 127.0.0.1.
    init(lan: Bool = false, port fixed: UInt16 = 0) throws {
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.setClientRequestHandler(queue) { [weak self] _, hs in
            var h: [String: String] = [:]
            for x in hs { h[x.name.lowercased()] = x.value }
            self?.headers.value.append(h)
            self?.pendingSides.append(h["ferry-side"] ?? "?")
            return NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        }
        let p = NWParameters.tcp
        p.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        if !lan { p.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any) }
        listener = lan ? try NWListener(using: p, on: NWEndpoint.Port(rawValue: fixed)!) : try NWListener(using: p)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] c in self?.adopt(c) }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 3)
        port = listener.port?.rawValue ?? 0
    }

    var base: URL { URL(string: "ws://127.0.0.1:\(port)/")! }

    private func adopt(_ c: NWConnection) {
        c.stateUpdateHandler = { [weak self] st in
            guard let self, case .ready = st else { return }
            let side = self.pendingSides.isEmpty ? "?" : self.pendingSides.removeFirst()
            self.conns[side] = c
            self.read(c, side)
        }
        c.start(queue: queue)
    }

    private func read(_ c: NWConnection, _ side: String) {
        c.receiveMessage { [weak self] data, ctx, _, err in
            guard let self, err == nil else { return }
            let meta = ctx?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata
            switch meta?.opcode {
            case .binary?:
                if let d = data {
                    self.sizes.value.append(d.count)
                    if let f = d.first { self.classes.value.insert(f) }
                    if let peer = self.conns[side == "mac" ? "phone" : "mac"] { self.sendBinary(peer, d) }
                }
            case .text?:
                if data.flatMap({ String(data: $0, encoding: .utf8) }) == "ping" { self.sendText(c, "pong") }
            case .close?:
                c.cancel(); return
            default: break
            }
            self.read(c, side)
        }
    }

    func sendBinary(_ c: NWConnection, _ d: Data) {
        let m = NWProtocolWebSocket.Metadata(opcode: .binary)
        c.send(content: d, contentContext: .init(identifier: "bin", metadata: [m]), isComplete: true, completion: .idempotent)
    }
    func sendText(_ c: NWConnection, _ s: String) {
        let m = NWProtocolWebSocket.Metadata(opcode: .text)
        c.send(content: Data(s.utf8), contentContext: .init(identifier: "txt", metadata: [m]), isComplete: true, completion: .idempotent)
    }
    /// The Worker's answers when the free tier is used up.
    func busyClose(_ side: String) {
        queue.async { [self] in
            guard let c = conns[side] else { return }
            let m = NWProtocolWebSocket.Metadata(opcode: .close)
            m.closeCode = .privateCode(UInt16(RelayTransport.busyCode))
            c.send(content: Data(RelayTransport.busy.utf8), contentContext: .init(identifier: "close", metadata: [m]),
                   isComplete: true, completion: .contentProcessed { _ in })
        }
    }
    func busyText(_ side: String) { queue.async { [self] in if let c = conns[side] { sendText(c, "busy:mailbox") } } }
    func stop() { queue.async { [self] in conns.values.forEach { $0.cancel() }; listener.cancel() } }
}

/// P3.4: the Mac's relay transport, against a stub relay on 127.0.0.1.
func relayTransportTests() {
    let secret = Data((1...32).map { UInt8($0) })

    test("relay transport: headers, 64 KB messages with the class byte, reads across message boundaries") {
        let relay = try StubRelay()
        let q = DispatchQueue(label: "relay-test")
        let mac = RelayTransport(base: relay.base, secret: secret, side: "mac")
        let phone = RelayTransport(base: relay.base, secret: secret, side: "phone")
        mac.start(queue: q) { _ in }
        check(wait(3) { relay.conns["mac"] != nil }, "mac connected")
        phone.start(queue: q) { _ in }
        check(wait(3) { relay.conns["phone"] != nil }, "phone connected")
        let h = relay.headers.value
        check(h.count == 2 && h.allSatisfy { $0["authorization"] == "Bearer \(RelayToken.authHeader(secret: secret))" }, "both send the pair's token")
        check(h.map { $0["ferry-side"] ?? "" } == ["mac", "phone"], "Ferry-Side mac, then phone")
        check(mac.url.path == "/v1/room/\(RelayToken.roomId(secret: secret))", "room path \(mac.url.path)")

        let big = Data((0..<150_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        let sent = Box<String??>(nil)
        mac.send(big) { sent.value = .some($0) }
        let a = Box<Data?>(nil), b = Box<Data?>(nil)
        phone.receive(exactly: 10) { d, _ in a.value = d }
        check(wait(5) { a.value != nil }, "first 10 bytes")
        phone.receive(exactly: big.count - 10) { d, _ in b.value = d }
        check(wait(5) { b.value != nil }, "the rest")
        check((a.value ?? Data()) + (b.value ?? Data()) == big, "150 KB arrives whole, read across messages")
        check(sent.value == .some(nil), "send completed")
        check(relay.sizes.value.count == 3 && relay.sizes.value.allSatisfy { $0 <= RelayTransport.maxMessage },
              "split into 3 messages of ≤ 64 KB: \(relay.sizes.value)")
        check(relay.classes.value == [2], "every message starts with class byte 2")
        mac.cancel(); phone.cancel(); relay.stop()
    }

    test("relay transport: the relay's busy answers end it with the reason the Mac shows") {
        let relay = try StubRelay()
        let q = DispatchQueue(label: "relay-test")
        let why = Box<String?>(nil), readErr = Box<String?>(nil)
        let mac = RelayTransport(base: relay.base, secret: secret, side: "mac")
        mac.start(queue: q) { why.value = $0 }
        check(wait(3) { relay.conns["mac"] != nil }, "connected")
        mac.receive(exactly: 4) { _, e in readErr.value = e }
        relay.busyClose("mac")
        check(wait(5) { why.value != nil }, "ended")
        check(why.value == RelayTransport.busy, "close 4429 → \(why.value ?? "-")")
        check(readErr.value == RelayTransport.busy, "a waiting read gets the same reason")

        let why2 = Box<String?>(nil)
        let mac2 = RelayTransport(base: relay.base, secret: secret, side: "mac")
        mac2.start(queue: q) { why2.value = $0 }
        check(wait(3) { relay.headers.value.count == 2 && relay.conns["mac"] != nil }, "reconnected")
        Thread.sleep(forTimeInterval: 0.2)
        relay.busyText("mac")
        check(wait(5) { why2.value != nil } && why2.value == RelayTransport.busy, "text busy:mailbox → \(why2.value ?? "-")")
        relay.stop()
    }

    test("relay transport: leftover frames of the phone's old session ahead of its hello are skipped, not a bad hello") {
        let relay = try StubRelay()
        let lt = Data(repeating: 9, count: 32)
        let legacy = MemPairs(); legacy.save(phoneId: "p-stale", name: "Phone", secret: lt)
        let (server, _, phones, _) = keyringMac("mac-S", legacy: legacy)
        let mac = RelayTransport(base: relay.base, secret: lt, side: "mac")
        mac.open { server.accept(mac) }
        check(wait(3) { relay.conns["mac"] != nil }, "Mac's room open")
        let phoneLegacy = MemPairs(); phoneLegacy.save(phoneId: "mac-S", name: "Mac", secret: lt)
        let phoneKr = Keyring(selfId: "p-stale", selfName: "Phone", kind: "phone", url: nil, legacy: phoneLegacy)
        let phoneSide = RelayTransport(base: relay.base, secret: lt, side: "phone")
        phoneSide.open()                    // opened first, so the leftovers go out ahead of the hello
        check(wait(3) { relay.conns["phone"] != nil }, "phone side connected")
        // Two sealed-looking frames of an old session (length + random bytes), as the relay would flush them.
        for n in [40, 300] {
            var len = UInt32(n).bigEndian
            let junk = Data(bytes: &len, count: 4) + Data((0..<n).map { _ in UInt8.random(in: 0...255) })
            let sent = Box<Bool>(false)
            phoneSide.send(junk) { e in sent.value = e == nil }
            check(wait(3) { sent.value }, "leftover frame of \(n) bytes sent")
        }
        let c = KeyringClient(transport: phoneSide, queue: DispatchQueue(label: "relay-stale"), keyring: phoneKr)
        check(outcome { c.resume(kind: "phone", $0) } == .ok(peerId: "mac-S"), "handshake after the leftovers")
        check(wait(3) { phones.value.count == 1 }, "the Mac has a phone session")
        c.close(); relay.stop()
    }

    test("relay transport: a real LinkServer session through the stub relay (resume handshake, a message each way)") {
        let relay = try StubRelay()
        let lt = Data(repeating: 7, count: 32)
        let legacy = MemPairs(); legacy.save(phoneId: "p-relay", name: "Phone", secret: lt)
        let (server, _, phones, _) = keyringMac("mac-R", legacy: legacy)
        // The Mac opens its room first and hands the transport to the server when the phone's first bytes arrive.
        let mac = RelayTransport(base: relay.base, secret: lt, side: "mac")
        mac.open { server.accept(mac) }
        check(wait(3) { relay.conns["mac"] != nil }, "Mac's room open")
        let phoneLegacy = MemPairs(); phoneLegacy.save(phoneId: "mac-R", name: "Mac", secret: lt)
        let phoneKr = Keyring(selfId: "p-relay", selfName: "Phone", kind: "phone", url: nil, legacy: phoneLegacy)
        let phoneSide = RelayTransport(base: relay.base, secret: lt, side: "phone")
        let c = KeyringClient(transport: phoneSide, queue: DispatchQueue(label: "relay-client"), keyring: phoneKr)
        check(outcome { c.resume(kind: "phone", $0) } == .ok(peerId: "mac-R"), "handshake over the relay")
        check(wait(3) { phones.value.count == 1 }, "the Mac has a phone session")
        check(phones.value.first?.transportKind == "relay", "its kind is relay")
        let got = Box<String?>(nil), back = Box<String?>(nil)
        c.onMessage = { m in if m["t"] as? String == "clip" { got.value = m["text"] as? String } }
        c.readLoop { }
        phones.value.first?.onMessage = { m in if m["t"] as? String == "clip" { back.value = m["text"] as? String } }
        phones.value.first?.send(["t": "clip", "text": "from the Mac"])
        c.send(["t": "clip", "text": "from the phone"])
        check(wait(3) { got.value == "from the Mac" }, "Mac → phone clip")
        check(wait(3) { back.value == "from the phone" }, "phone → Mac clip")
        check(relay.classes.value == [0, 2], "handshake/control went as class 0 and mailbox data as class 2 (got \(relay.classes.value))")
        c.close(); relay.stop()
    }
}
