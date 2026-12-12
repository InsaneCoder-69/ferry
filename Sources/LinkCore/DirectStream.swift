import Foundation
import CryptoKit

// P3.5 part 2: a reliable, ordered, sealed byte stream over the punched DirectPath socket, so the link's own frames
// (already sealed by FrameCipher) run over UDP unchanged (docs/P3.5-DIRECT.md, "DirectStream"). The phone's
// DirectStream.java is byte-compatible; ferry-harness (DirectStreamTests.swift) and DirectStreamTest.java check the
// same vectors. Not used by the link unless the "directPath" switch is on (off by default).

/// One datagram (big-endian), at most 1,200 bytes (an IPv6 path's 1,280 minus headers, with room to spare):
///
///     0  0xFE
///     1  packet number (u64): new for every datagram sent, never reused (the nonce)
///     9  AES-256-GCM(key, nonce = 4 zero bytes ‖ packet number, aad = bytes 0..<9, plain) ‖ tag (16)
///
///     plain = kind (1: data, 2: ack, 3: ping, 4: close) ‖ ackNext (u32: the next segment this side still needs)
///             ‖ sack (u64: bit i = segment ackNext + 1 + i is here) ‖ window (u16: segments it can still take)
///             [data only: ‖ segment (u32) ‖ payload (≤ 1,150 bytes)]
///
/// Keys: HKDF(punch secret, "ferry-direct-data-m2p" / "ferry-direct-data-p2m"), one per direction. One stream per
/// punch secret, ever (packet numbers start at 0): a new attempt brings new nonces, so a new secret.
public enum DirectDatagram {
    public static let magic: UInt8 = 0xFE
    public static let maxPayload = 1150, maxSize = 1200, headerSize = 9, plainHeader = 15, tagSize = 16
    public enum Kind: UInt8 { case data = 1, ack = 2, ping = 3, close = 4 }

    public struct Parsed: Equatable {
        public let kind: Kind, pn: UInt64, ackNext: UInt32, sack: UInt64, window: UInt16, segment: UInt32, payload: Data
        public init(kind: Kind, pn: UInt64, ackNext: UInt32, sack: UInt64, window: UInt16, segment: UInt32, payload: Data) {
            self.kind = kind; self.pn = pn; self.ackNext = ackNext; self.sack = sack; self.window = window; self.segment = segment; self.payload = payload
        }
    }

    /// (Mac → phone, phone → Mac) data keys.
    public static func keys(punchSecret: Data) -> (m2p: Data, p2m: Data) {
        (LinkCrypto.bytes(LinkCrypto.hkdf(punchSecret, "ferry-direct-data-m2p")),
         LinkCrypto.bytes(LinkCrypto.hkdf(punchSecret, "ferry-direct-data-p2m")))
    }

    public static func seal(_ kind: Kind, pn: UInt64, ackNext: UInt32, sack: UInt64, window: UInt16,
                            segment: UInt32 = 0, payload: Data = Data(), key: SymmetricKey) -> Data {
        var head = Data([magic]); head.be(pn)
        var plain = Data([kind.rawValue]); plain.be(ackNext); plain.be(sack); plain.be(window)
        if kind == .data { plain.be(segment); plain.append(payload) }
        var n = Data(count: 4); n.be(pn)
        let box = try! AES.GCM.seal(plain, using: key, nonce: AES.GCM.Nonce(data: n), authenticating: head)
        return head + box.ciphertext + box.tag
    }

    public static func open(_ raw: Data, key: SymmetricKey) -> Parsed? {
        let d = Data(raw)
        guard d.count >= headerSize + plainHeader + tagSize, d.count <= maxSize, d[0] == magic else { return nil }
        let pn = d.u64(1)
        var n = Data(count: 4); n.be(pn)
        guard let box = try? AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: n), ciphertext: d.subdata(in: headerSize..<(d.count - tagSize)), tag: d.suffix(tagSize)),
              let p = try? AES.GCM.open(box, using: key, authenticating: d.prefix(headerSize)),
              let kind = Kind(rawValue: p[0]) else { return nil }
        if kind == .data { guard p.count >= plainHeader + 4 else { return nil } } else { guard p.count == plainHeader else { return nil } }
        return Parsed(kind: kind, pn: pn, ackNext: p.u32(1), sack: p.u64(5), window: p.u16(13),
                      segment: kind == .data ? p.u32(15) : 0, payload: kind == .data ? p.subdata(in: 19..<p.count) : Data())
    }
}

/// The link over a direct path: a LinkTransport (kind "direct") the server handshake and session run over unchanged.
/// Reliable and ordered: segments of ≤ 1,150 bytes, selective acks, retransmission (3 later segments acked, or the
/// retransmit timeout), an AIMD window (slow start, halve once per loss round), the receiver's window, a ping after
/// 15 s without sending, and a clean close. Every datagram is authenticated, so the peer's address simply follows
/// the newest authenticated datagram (each side may have won on a different address). Owns the DirectPath and closes
/// it when the stream ends.
public final class DirectTransport: LinkTransport {
    public let kind = "direct"
    /// Nil: a direct peer's address is never saved as the phone's nearby address.
    public var host: String? { nil }

    public struct Shim { public var drop: Double; public var delay: Double; public var maxDelay: TimeInterval; public var seed: UInt64
        public init(drop: Double, delay: Double, maxDelay: TimeInterval, seed: UInt64) { self.drop = drop; self.delay = delay; self.maxDelay = maxDelay; self.seed = seed } }
    public struct Stats: Equatable { public var sent = 0, retransmits = 0, dropped = 0, received = 0, rejected = 0, maxDatagram = 0 }

    static let sendCap = 1 << 20                  // accepted, not yet segmented bytes before send's done waits
    static let rcvCap = 2048                      // segments this side buffers (≈ 2.3 MB)
    static let maxInflight = 1024
    public static let keepalive: TimeInterval = 15, silentLimit: TimeInterval = 45, stuckLimit: TimeInterval = 20
    private var silentAfter = DirectTransport.silentLimit, stuckAfter = DirectTransport.stuckLimit
    /// Test only: shorter dead limits than the defaults above.
    public func setLimits(silent: TimeInterval, stuck: TimeInterval) { q.sync { silentAfter = silent; stuckAfter = stuck } }

    public let path: DirectPath
    private let tx: SymmetricKey, rx: SymmetricKey
    private let q = DispatchQueue(label: "ferry.direct.stream")
    private var peer: DirectAddress?
    /// Test only: drop and delay (reorder) datagrams this side sends, data, acks and close alike. Set before traffic.
    /// (Set and read on the stream's queue, so a test may change it mid-transfer.)
    public var shim: Shim? {
        get { q.sync { shimV } }
        set { q.sync { shimV = newValue; rng = newValue?.seed ?? 1 } }
    }
    private var shimV: Shim?
    private var rng: UInt64 = 1
    private var statsV = Stats()
    public var stats: Stats { q.sync { statsV } }

    // Delivery
    private var deliverQ: DispatchQueue?
    private var onFail: ((String) -> Void)?
    private var deadWhy: String?
    private var started = false
    /// Runs once (on an internal queue) when the first data arrives: the Mac hands the transport to the server then.
    public var onFirstData: (() -> Void)?

    // Sender
    private final class Seg { let data: Data; var lastTx: TimeInterval; var order: UInt64; var sends = 1; let firstTx: TimeInterval
        init(_ d: Data, _ t: TimeInterval, _ o: UInt64) { data = d; lastTx = t; order = o; firstTx = t } }
    private var pendingSends: [(Data, (String?) -> Void)] = []
    private var unsent = Bytes()
    private var nextSeg: UInt32 = 0
    private var inflight: [UInt32: Seg] = [:]
    private var order: UInt64 = 0, maxAckedOrder: UInt64 = 0, recoveryOrder: UInt64 = 0
    private var pn: UInt64 = 0
    private var peerAckNext: UInt32 = 0, peerWindow: UInt32 = 64
    private var cwnd: Double = 16, ssthresh: Double = Double(DirectTransport.maxInflight)
    private var srtt: Double?, rttvar: Double = 0, rto: Double = 0.5
    private var lastSent: TimeInterval = 0, lastHeard: TimeInterval = 0

    // Receiver
    private var rcvNext: UInt32 = 0
    private var ooo: [UInt32: Data] = [:]
    private var readBuf = Bytes()
    private var waiting: (n: Int, cb: (Data?, String?) -> Void)?
    private var ackPending = 0
    private var maxPn: UInt64?
    private var lastAdvertised = DirectTransport.rcvCap

    private var timer: DispatchSourceTimer?
    private var busyTick = false

    /// `peer`: the address this side won on (nil on the Mac until its own win or the phone's first datagram).
    /// `rtt`: the punch's round trip, the first estimate.
    public init(path: DirectPath, punchSecret: Data, role: DirectProbe.Role, peer: DirectAddress?, rtt: TimeInterval? = nil) {
        self.path = path
        let k = DirectDatagram.keys(punchSecret: punchSecret)
        tx = SymmetricKey(data: role == .mac ? k.m2p : k.p2m)
        rx = SymmetricKey(data: role == .mac ? k.p2m : k.m2p)
        self.peer = peer
        if let rtt { srtt = rtt; rttvar = rtt / 2; rto = max(0.2, rtt * 3) }
        lastHeard = Self.now(); lastSent = lastHeard
        path.onOther = { [weak self] d, from in
            guard let self, d.first == DirectDatagram.magic else { return }
            self.q.async { self.handle(d, from: from) }
        }
        q.async { self.arm(busy: false) }
    }

    /// The Mac's own punch win: where to send until the phone's datagrams say otherwise.
    public func setPeer(_ a: DirectAddress) { q.async { if self.peer == nil { self.peer = a } } }

    // MARK: LinkTransport

    public func start(queue: DispatchQueue, onFail: @escaping (String) -> Void) {
        q.async { [self] in
            deliverQ = queue; self.onFail = onFail; started = true
            if let d = deadWhy { queue.async { onFail(d) } }
            pump()
        }
    }

    public func receive(exactly n: Int, _ cb: @escaping (Data?, String?) -> Void) {
        q.async { [self] in
            if let d = deadWhy, readBuf.count < n { return deliver { cb(nil, d) } }
            waiting = (n, cb); pump()
        }
    }

    /// `done` runs once the bytes are accepted into the bounded send buffer (1 MB), which is the back-pressure the
    /// file sender waits on.
    public func send(_ d: Data, done: @escaping (String?) -> Void) {
        q.async { [self] in
            if let w = deadWhy ?? (closingUntil != nil ? "cancelled" : nil) { return deliver { done(w) } }
            pendingSends.append((d, done)); fill()
        }
    }

    /// Clean close: bytes already handed to `send` are still delivered (for at most `linger`, as TCP does on close),
    /// then the peer hears a close (sent three times) and the socket closes.
    public func cancel() {
        q.async { [self] in
            guard deadWhy == nil, closingUntil == nil else { return }
            if peer != nil, !inflight.isEmpty || unsent.count > 0 || !pendingSends.isEmpty {
                closingUntil = Self.now() + Self.linger
                busyTick = true; timer?.schedule(deadline: .now() + 0.01, repeating: 0.01)
            } else { fail("cancelled", tellPeer: true) }
        }
    }
    /// How long a close waits for unacknowledged bytes.
    public static let linger: TimeInterval = 1.5
    private var closingUntil: TimeInterval?

    public var isDead: Bool { q.sync { deadWhy != nil } }

    // MARK: sending

    private func transmit(_ kind: DirectDatagram.Kind, segment: UInt32 = 0, payload: Data = Data()) {
        let d = DirectDatagram.seal(kind, pn: pn, ackNext: rcvNext, sack: sackBits(), window: UInt16(clamping: window()),
                                    segment: segment, payload: payload, key: tx)
        pn += 1
        ackPending = 0
        lastAdvertised = window()
        lastSent = Self.now()
        statsV.sent += 1; statsV.maxDatagram = max(statsV.maxDatagram, d.count)
        guard let to = peer else { statsV.dropped += 1; return }
        if let shim = shimV {
            if rand() < shim.drop { statsV.dropped += 1; return }
            if rand() < shim.delay {
                let later = rand() * shim.maxDelay
                q.asyncAfter(deadline: .now() + later) { [path] in path.send(d, to: to) }
                return
            }
        }
        path.send(d, to: to)
    }

    private func fill() {
        // Accept waiting sends while the buffer has room; each done runs as its bytes are taken.
        while !pendingSends.isEmpty, unsent.count < Self.sendCap {
            let (d, done) = pendingSends.removeFirst()
            unsent.append(d); deliver { done(nil) }
        }
        let limit = min(Int(cwnd), Self.maxInflight)
        while inflight.count < limit, unsent.count > 0, nextSeg &- peerAckNext < peerWindow {
            let payload = unsent.take(DirectDatagram.maxPayload)
            order += 1
            inflight[nextSeg] = Seg(payload, Self.now(), order)
            transmit(.data, segment: nextSeg, payload: payload)
            nextSeg &+= 1
        }
        if !pendingSends.isEmpty, unsent.count < Self.sendCap { fill() }
        arm(busy: true)
    }

    private func retransmit(_ s: UInt32, _ seg: Seg) {
        order += 1
        seg.order = order; seg.lastTx = Self.now(); seg.sends += 1
        statsV.retransmits += 1
        transmit(.data, segment: s, payload: seg.data)
    }

    private func lossEvent(_ segOrder: UInt64) {
        guard segOrder > recoveryOrder else { return }        // once per round of loss
        cwnd = max(cwnd / 2, 2); ssthresh = cwnd; recoveryOrder = order
    }

    // MARK: receiving

    private func handle(_ d: Data, from: DirectAddress) {
        guard deadWhy == nil else { return }
        guard let p = DirectDatagram.open(d, key: rx) else { statsV.rejected += 1; return }
        statsV.received += 1
        // The newest authenticated datagram leads. An older packet number is a late or replayed copy: its acks still
        // count, but it neither proves the peer alive (a replayer could hold a dead path open) nor sets the window.
        let fresh = maxPn.map({ p.pn > $0 }) ?? true
        if fresh { maxPn = p.pn; peer = from; lastHeard = Self.now() }
        onAck(p, fresh: fresh)
        switch p.kind {
        case .data:
            if let f = onFirstData { onFirstData = nil; DispatchQueue.global().async(execute: f) }
            onData(p.segment, p.payload)
        case .ping: sendAck()
        case .close: return fail("direct: closed by the other side", tellPeer: false)
        case .ack: break
        }
        fill()
    }

    private func onAck(_ p: DirectDatagram.Parsed, fresh: Bool) {
        guard p.ackNext &- peerAckNext < 0x8000_0000 else { return }          // older than what we know: stale or replayed
        if p.ackNext != peerAckNext || fresh { peerWindow = UInt32(p.window) }
        peerAckNext = p.ackNext
        let now = Self.now()
        var acked: [UInt32] = []
        for s in inflight.keys {
            let rel = s &- p.ackNext
            if rel >= 0x8000_0000 { acked.append(s) }                        // before ackNext
            else if rel >= 1, rel <= 64, p.sack & (1 << UInt64(rel - 1)) != 0 { acked.append(s) }
        }
        for s in acked {
            guard let seg = inflight.removeValue(forKey: s) else { continue }
            if seg.sends == 1 { sample(now - seg.lastTx) }
            maxAckedOrder = max(maxAckedOrder, seg.order)
            cwnd += cwnd < ssthresh ? 1 : 1 / cwnd
            cwnd = min(cwnd, Double(Self.maxInflight))
        }
        if !acked.isEmpty {                                                 // three later sends acked: this one is lost
            for (s, seg) in inflight where seg.order + 3 <= maxAckedOrder { lossEvent(seg.order); retransmit(s, seg) }
        }
    }

    private func sample(_ r: Double) {
        if let s = srtt { rttvar = 0.75 * rttvar + 0.25 * abs(s - r); srtt = 0.875 * s + 0.125 * r } else { srtt = r; rttvar = r / 2 }
        rto = min(max(srtt! + 4 * rttvar, 0.2), 3)
    }

    private func onData(_ s: UInt32, _ payload: Data) {
        let rel = s &- rcvNext
        if rel >= 0x8000_0000 { return sendAck() }                          // a duplicate: say again what we have
        guard rel < UInt32(Self.rcvCap) else { return }                       // beyond our window
        if ooo[s] == nil { ooo[s] = payload }
        if rel != 0 { return sendAck() }                                       // a gap: tell the sender now
        while let d = ooo.removeValue(forKey: rcvNext) { readBuf.append(d); rcvNext &+= 1 }
        ackPending += 1
        sendAck()                     // at once: a late ack inflates the round trip and slows the sender's window
        pump()
    }

    private func sendAck() { transmit(.ack) }

    private func sackBits() -> UInt64 {
        var b: UInt64 = 0
        if ooo.isEmpty { return 0 }
        for i in 0..<64 where ooo[rcvNext &+ 1 &+ UInt32(i)] != nil { b |= 1 << UInt64(i) }
        return b
    }

    private func window() -> Int {
        max(0, Self.rcvCap - ooo.count - (readBuf.count + DirectDatagram.maxPayload - 1) / DirectDatagram.maxPayload)
    }

    private func pump() {
        guard started, let q2 = deliverQ else { return }
        if let w = waiting, readBuf.count >= w.n {
            waiting = nil
            let d = readBuf.take(w.n)
            q2.async { w.cb(d, nil) }
            // The reader freed room after we told the sender we were nearly full: say so.
            if lastAdvertised < Self.rcvCap / 4, window() >= Self.rcvCap / 2 { sendAck() }
        } else if let w = waiting, let dead = deadWhy {
            waiting = nil; q2.async { w.cb(nil, dead) }
        }
    }

    // MARK: timer

    private func arm(busy: Bool) {
        guard deadWhy == nil else { return }
        if timer == nil {
            let t = DispatchSource.makeTimerSource(queue: q)
            t.setEventHandler { [weak self] in self?.tick() }
            timer = t; t.schedule(deadline: .now() + 0.01, repeating: 0.01); busyTick = true; t.resume()
        }
        if busy && !busyTick { busyTick = true; timer?.schedule(deadline: .now() + 0.01, repeating: 0.01) }
    }

    private func tick() {
        guard deadWhy == nil else { return }
        let now = Self.now()
        if now - lastHeard > silentAfter { return fail("direct: no answer for \(Int(silentAfter)) s", tellPeer: false) }
        // Checked every tick, not only when a segment's timeout runs out (with the timeout at 3 s that came up to 3 s late).
        if inflight.values.contains(where: { now - $0.firstTx > stuckAfter }) {
            return fail("direct: data not acknowledged for \(Int(stuckAfter)) s", tellPeer: true)
        }
        var timedOut = false
        // Lost: unacked past the timeout, or a later send was acked and this one is a round trip and a quarter late
        // (fewer than three later sends to tell, e.g. at the end of a burst).
        let late = (srtt ?? rto) * 1.25 + 0.002
        for (s, seg) in inflight {
            if now - seg.lastTx > rto {
                lossEvent(seg.order); retransmit(s, seg); timedOut = true
            } else if seg.order < maxAckedOrder, now - seg.lastTx > late {
                lossEvent(seg.order); retransmit(s, seg)
            }
        }
        if timedOut { rto = min(rto * 2, 3) }
        if ackPending > 0 { sendAck() }
        if now - lastSent > Self.keepalive { transmit(.ping) }
        else if peerWindow == 0, unsent.count > 0, now - lastSent > 0.2 { transmit(.ping) }        // window probe
        fill()
        if let c = closingUntil, (inflight.isEmpty && unsent.count == 0 && pendingSends.isEmpty) || now > c {
            return fail("cancelled", tellPeer: true)
        }
        let busy = !inflight.isEmpty || unsent.count > 0 || !pendingSends.isEmpty || ackPending > 0
        if busy != busyTick {
            busyTick = busy
            timer?.schedule(deadline: .now() + (busy ? 0.01 : 1), repeating: busy ? 0.01 : 1)
        }
    }

    // MARK: end

    private func fail(_ why: String, tellPeer: Bool) {
        guard deadWhy == nil else { return }
        if tellPeer, peer != nil { for _ in 0..<3 { transmit(.close) } }
        deadWhy = why
        timer?.cancel(); timer = nil
        let f = onFail; onFail = nil
        for (_, done) in pendingSends { deliver { done(why) } }
        pendingSends = []
        pump()
        if let q2 = deliverQ, let f { q2.async { f(why) } }
        let p = path
        q.asyncAfter(deadline: .now() + 0.05) { p.close() }       // let delayed test datagrams go first
    }

    private func deliver(_ f: @escaping () -> Void) { (deliverQ ?? DispatchQueue.global()).async(execute: f) }

    private func rand() -> Double {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
        return Double(rng >> 11) / Double(1 << 53)
    }

    static func now() -> TimeInterval { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9 }
}

/// A byte queue made of chunks, so taking from the front never copies what stays (multi-MB transfers).
struct Bytes {
    private var chunks: [Data] = []
    private var head = 0                    // offset into chunks[0]
    private var first = 0                   // index of the first live chunk
    private(set) var count = 0
    mutating func append(_ d: Data) { guard !d.isEmpty else { return }; chunks.append(d); count += d.count }
    mutating func take(_ n: Int) -> Data {
        var out = Data(capacity: min(n, count))
        var left = min(n, count)
        while left > 0 {
            let c = chunks[first]
            let avail = c.count - head
            let k = min(avail, left)
            let s = c.startIndex + head
            out.append(c[s..<(s + k)])
            head += k; left -= k; count -= k
            if head == c.count { first += 1; head = 0 }
        }
        if first > 64 && first * 2 > chunks.count { chunks.removeFirst(first); first = 0 }
        return out
    }
}

private extension Data {
    mutating func be(_ v: UInt16) { append(UInt8(v >> 8)); append(UInt8(v & 0xff)) }
    mutating func be(_ v: UInt32) { be(UInt16(v >> 16)); be(UInt16(v & 0xffff)) }
    mutating func be(_ v: UInt64) { be(UInt32(v >> 32)); be(UInt32(v & 0xffff_ffff)) }
    func u16(_ o: Int) -> UInt16 { let i = startIndex + o; return UInt16(self[i]) << 8 | UInt16(self[i + 1]) }
    func u32(_ o: Int) -> UInt32 { UInt32(u16(o)) << 16 | UInt32(u16(o + 2)) }
    func u64(_ o: Int) -> UInt64 { UInt64(u32(o)) << 32 | UInt64(u32(o + 4)) }
}
