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
///     plain = kind (1: data, 2: ack, 3: ping, 4: close, 5: close ack) ‖ ackNext (u32: the next segment this side still needs)
///             ‖ sack (u64: bit i = segment ackNext + 1 + i is here) ‖ window (u16: segments it can still take)
///             [data only: ‖ segment (u32) ‖ payload (≤ 1,150 bytes)]
///
/// Keys: HKDF(punch secret, "ferry-direct-data-m2p" / "ferry-direct-data-p2m"), one per direction. One stream per
/// punch secret, ever (packet numbers start at 0): a new attempt brings new nonces, so a new secret.
public enum DirectDatagram {
    public static let magic: UInt8 = 0xFE
    public static let maxPayload = 1150, maxSize = 1200, headerSize = 9, plainHeader = 15, tagSize = 16
    public enum Kind: UInt8 { case data = 1, ack = 2, ping = 3, close = 4, closeAck = 5 }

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
/// Reliable and ordered: segments of ≤ 1,150 bytes, selective acks, retransmission (3 later segments acked, a later
/// one acked and this one late, a tail probe, or the retransmit timeout), an AIMD window (slow start, × 0.7 once per
/// loss round, at least 4), the receiver's window, a ping after
/// 15 s without sending, and a clean close. Every datagram is authenticated, so the peer's address simply follows
/// the newest authenticated datagram (each side may have won on a different address). Owns the DirectPath and closes
/// it when the stream ends.
public final class DirectTransport: LinkTransport {
    public let kind = "direct"
    /// Nil: a direct peer's address is never saved as the phone's nearby address.
    public var host: String? { nil }

    /// `latency`: added to every datagram that isn't dropped (a path's one-way delay), before any reordering delay.
    public struct Shim { public var drop: Double; public var delay: Double; public var maxDelay: TimeInterval; public var seed: UInt64; public var latency: TimeInterval
        public init(drop: Double, delay: Double, maxDelay: TimeInterval, seed: UInt64, latency: TimeInterval = 0) {
            self.drop = drop; self.delay = delay; self.maxDelay = maxDelay; self.seed = seed; self.latency = latency } }
    /// `sendErrors`: datagrams the socket refused (e.g. its buffer full): lost before the path.
    public struct Stats: Equatable { public var sent = 0, retransmits = 0, dropped = 0, received = 0, rejected = 0, maxDatagram = 0, sendErrors = 0 }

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
    private final class Seg { let data: Data; var lastTx: TimeInterval; var order: UInt64; var sends = 1; let firstTx: TimeInterval; let firstOrder: UInt64
        var deliveredAtSend: UInt64 = 0                    // segments delivered when this one was sent (delivery rate)
        var appLimited = false                             // sent with nothing else waiting and room left (app-limited)
        init(_ d: Data, _ t: TimeInterval, _ o: UInt64) { data = d; lastTx = t; order = o; firstTx = t; firstOrder = o } }
    private var pendingSends: [(Data, (String?) -> Void)] = []
    private var unsent = Bytes()
    private var nextSeg: UInt32 = 0
    private var inflight: [UInt32: Seg] = [:]
    private var hsRoundEnd: UInt64 = 0, hsLastMin = Double.infinity, hsCurMin = Double.infinity, hsSamples = 0
    private var lost = Set<UInt32>()                    // in flight, marked lost, waiting for the window to go again
    private var order: UInt64 = 0, maxAckedOrder: UInt64 = 0, recoveryOrder: UInt64 = 0
    private var pn: UInt64 = 0
    private var peerAckNext: UInt32 = 0, peerWindow: UInt32 = 64
    private var cwnd: Double = 16, ssthresh: Double = Double(DirectTransport.maxInflight)
    private var srtt: Double?, rttvar: Double = 0, rto: Double = 0.5
    private var lastSent: TimeInterval = 0, lastHeard: TimeInterval = 0
    // Loss recovery (RFC 6298 backoff, RFC 8985 RACK-TLP style): the timeout doubles at most once per timeout period
    // and resets when an ack newly acknowledges data; a tail probe resends the oldest unacked segment when nothing has
    // been acknowledged or sent for a probe timeout, so a lost last segment (or its lost ack) needn't wait for the RTO.
    private var backoff = 0, lastBackoffAt: TimeInterval = 0
    private var probes = 0, lastProgressAt: TimeInterval = 0, lastDataTx: TimeInterval = 0
    static let maxProbes = 2
    /// The window after a loss round (CUBIC's 0.7, RFC 9438, not half) and its floor: on a lossy mobile path most
    /// losses aren't congestion, and a floor of 2 held the stream to two segments a round trip at 15 % loss.
    static let lossBeta = 0.7, minWindow: Double = 4
    /// The cut for a loss without a queue (the smoothed round trip within max(min RTT / 2, 10 ms) of the minimum).
    static let radioLossBeta = 0.9, queueSignal: Double = 0.01
    /// The last window cut: the segment that set it off, and the window before, to take back if that resend was spurious.
    private var undo: (seg: UInt32, cwnd: Double, ssthresh: Double)?
    // Reordering (RFC 8985 6.2): once a segment sent once is acknowledged after a later send, the path reorders. The
    // time rule then waits the lateness seen (used up to srtt, kept up to 0.25 s, halved every 10 s) and the
    // three-later-acks rule stops counting (on a reordering path it resent segments that were only late, and each one
    // halved the window).
    private var minRtt: Double?, reoWnd: Double = 0, reorderSeen = false, reoDecayAt: TimeInterval = 0
    // The delay cap (12-13 live: Phone Screen over mobile data had a ~0.4 Mbit/s uplink with a deep buffer, and the
    // loss-based window kept that buffer ~1 s full: the screen ran 1–5 s behind). Once srtt passes twice the minimum,
    // in flight is held to about twice what the path delivers in a minimum round trip (BBR's inflight cap), until srtt
    // is back under 1.5 times. The queue then waits here, where the screen's gate drops frames, not in the network.
    // The minimum expires: with no sample within 1.25 times it for 10 s, a probe holds in flight at 4 for an srtt and
    // a minimum (at most 2 s) and takes the least sample (BBR's PROBE_RTT), so a longer path isn't capped by an old one.
    private var delivered: UInt64 = 0, rateMax: Double = 0, rateMaxAt: TimeInterval = 0, delayCapped = false
    private var minRttAt: TimeInterval = 0, probeUntil: TimeInterval?, probeMin = Double.infinity
    static let rateLife: TimeInterval = 3, minRttLife: TimeInterval = 10, probeWindow = 4, capQueue: TimeInterval = 0.03, capMinRtt: TimeInterval = 0.02
    private func delayCap() -> Int? {
        if probeUntil != nil { return Self.probeWindow }
        guard let s = srtt, let m = minRtt, rateMax > 0 else { return nil }
        // A queue: twice the minimum and at least 30 ms over it. Jitter alone (reordering, a late Wi-Fi datagram) on a
        // sub-millisecond path read as a queue and held a loopback stream to 4 segments.
        if s > 2 * m, s - m > Self.capQueue { delayCapped = true } else if s < 1.5 * m || s - m < Self.capQueue / 2 { delayCapped = false }
        // Never under 1.25 x the path's rate over the current round trip (the phone's comment has the 12-13 mobile case).
        return delayCapped ? max(Int(Self.minWindow), Int(max(2 * rateMax * max(m, Self.capMinRtt), 1.25 * rateMax * s).rounded(.up))) : nil
    }
    static let maxReorder: Double = 0.25, reorderHalfLife: TimeInterval = 10

    // Receiver
    private var rcvNext: UInt32 = 0
    private var ooo: [UInt32: Data] = [:]
    private var readBuf = Bytes()
    private var waiting: (n: Int, cb: (Data?, String?) -> Void)?
    private var ackPending = 0
    private var maxPn: UInt64?
    private var lastAdvertised = DirectTransport.rcvCap

    // Pacing: each window's sends spread over the smoothed round trip (as TCP's pacing: twice the window a round trip
    // in slow start, 1.25 times after), from a bucket that holds at most 16 segments or 10 ms of sends. Unpaced, each
    // round's sends left in bursts: at a 140 ms round trip a burst overflowed a 64 KB bottleneck queue while the
    // window was still far below the path's, and slow start's delay signal (HyStart) saw no queue until it overflowed.
    // Short round trips are not slowed: 10 ms of sends is the whole window under about 12 ms. Only a backlog of more
    // than a window is paced (a file, not a screen frame).
    private var paceTokens: Double = 0, paceAt: TimeInterval = 0, paceWake = false
    static let paceSlowStartGain = 2.0, paceGain = 1.25, paceBurst: Double = 16, paceSpan: TimeInterval = 0.01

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
        lastBackoffAt = lastHeard; lastProgressAt = lastHeard; lastDataTx = lastHeard; paceAt = lastHeard
        path.onOther = { [weak self] d, from in
            guard let self, d.first == DirectDatagram.magic else { return }
            let at = Self.now()
            self.q.async { self.diagWait = max(self.diagWait, Self.now() - at); self.handle(d, from: from) }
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
            handedIn += d.count; marks.append((handedIn, Self.now()))
            pendingSends.append((d, done)); fill()
        }
    }

    /// Clean close: bytes already handed to `send` are still delivered (for at most `linger`, as TCP does on close),
    /// then the peer hears a close (sent three times) and the socket closes.
    public func cancel() {
        q.async { [self] in
            guard deadWhy == nil, closingUntil == nil else { return }
            if peer != nil, !inflight.isEmpty || unsent.count > 0 || !pendingSends.isEmpty {
                // The owner (a Session) lets go of this transport right after cancel(), and the timer holds it weakly:
                // without this hold the stream was freed mid-linger, its close never went out and its socket shut
                // (12-13 13:10:31 live: a close during a file send; the phone noticed only 31 s later). Released in endPath.
                lingerHold = self
                closingUntil = Self.now() + Self.linger
                busyTick = true; timer?.schedule(deadline: .now() + 0.01, repeating: 0.01)
            } else { fail("cancelled", tellPeer: true) }
        }
    }
    /// How long a close waits for unacknowledged bytes.
    public static let linger: TimeInterval = 1.5
    private var closingUntil: TimeInterval?
    /// Keeps this stream alive from a lingering cancel() until its path ends.
    private var lingerHold: DirectTransport?

    public var isDead: Bool { q.sync { deadWhy != nil } }

    /// How long the oldest byte handed to `send` has waited to go out (0 when all of it has gone): the queue signal a
    /// real-time sender acts on (the phone's Phone Screen drops frames on its twin), since `send` returns at once.
    // Diagnostics for the 10 s log (12-13 live: Phone Screen over mobile data read srtt ~1 s while a file just after
    // read 90 ms). "most in 20 ms": the most segments one 20 ms stretch of acks covered. A slow bottleneck before the
    // peer spaces the acks out at its rate (1–2 per 20 ms at 0.5 Mbit/s) however bursty the sends; acks held late
    // (the path back, or a busy end) still come a frame's burst at a time. "wait": a datagram's longest wait for this
    // stream's queue; "send": the longest socket send.
    private var diagAll: [Double] = [], diagWait: Double = 0, diagSend: Double = 0
    private var diagAcked = 0, diagSince = DirectTransport.now(), diagBurstAt: TimeInterval = 0, diagBurst = 0, diagBurstMax = 0
    /// One line for the 10 s log, then the diagnostics start over.
    public var summary: String {
        q.sync {
            func med(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "%.0f ms", v.sorted()[v.count / 2] * 1000) }
            let now = Self.now(), span = max(now - diagSince, 0.001)
            let line = String(format: "rtt %.0f ms (min %.0f), window %.0f, resent %d of %d, send errors %d, queue %.0f ms; ",
                              (srtt ?? 0) * 1000, (minRtt ?? 0) * 1000, cwnd, statsV.retransmits, statsV.sent, statsV.sendErrors,
                              (markHead < marks.count ? now - marks[markHead].at : 0) * 1000)
                + "rtt samples \(med(diagAll)) median (\(diagAll.count)), "
                + String(format: "acked %.0f/s, most in 20 ms %d, wait max %.0f ms, send max %.0f ms", Double(diagAcked) / span, diagBurstMax,
                         diagWait * 1000, diagSend * 1000)
            diagAll.removeAll(); diagWait = 0; diagSend = 0; diagAcked = 0; diagBurstMax = 0; diagSince = now
            return line
        }
    }
    public var queueDelay: TimeInterval { q.sync { pruneMarks(); return markHead < marks.count ? Self.now() - marks[markHead].at : 0 } }
    private var handedIn = 0, takenOut = 0                      // bytes handed to send; bytes cut into segments
    private var marks: [(end: Int, at: TimeInterval)] = [], markHead = 0
    private func pruneMarks() {
        while markHead < marks.count, marks[markHead].end <= takenOut { markHead += 1 }
        if markHead > 256 { marks.removeFirst(markHead); markHead = 0 }
    }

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
            var later = shim.latency
            if rand() < shim.delay { later += rand() * shim.maxDelay }
            if later > 0 {
                q.asyncAfter(deadline: .now() + later) { [self] in if !path.send(d, to: to) { statsV.sendErrors += 1 } }
                return
            }
        }
        let t0 = Self.now()
        if !path.send(d, to: to) { statsV.sendErrors += 1 }
        diagSend = max(diagSend, Self.now() - t0)
    }

    private func fill() {
        // Accept waiting sends while the buffer has room; each done runs as its bytes are taken.
        while !pendingSends.isEmpty, unsent.count < Self.sendCap {
            let (d, done) = pendingSends.removeFirst()
            unsent.append(d); deliver { done(nil) }
        }
        var limit = min(Int(cwnd), Self.maxInflight)
        let cap = delayCap()
        if let cap { limit = min(limit, cap) }
        // Paced only with more waiting than a window: a bulk transfer's bursts overflow a queue; a screen frame (a
        // window validated to what the screen uses) waited for the bucket, 20 ms more at the p95 at 1 % loss.
        let rate = unsent.count > Int(cwnd) * DirectDatagram.maxPayload ? paceRate : nil, now = Self.now()
        if let rate {
            paceTokens = min(paceTokens + rate * (now - paceAt), max(Self.paceBurst, rate * Self.paceSpan))
        }
        paceAt = now
        var paced = false
        // Segments marked lost go again first, oldest first, as the window has room (RFC 6675's pipe: in flight less
        // those marked lost). Resent all at once, outside the window, each loss round burst into a deep queue and
        // overflowed it again: 92 % of a 10 Mbit/s transfer's sends were resends.
        if !lost.isEmpty {
            // The hole at the cumulative ack goes at once, whatever the window (fast retransmit, RFC 5681 3.2): segments
            // past the 64 SACK bits are counted in flight though the peer has them, and with the window cut below that
            // count the hole waited for the 200 ms timeout.
            for s in lost.sorted(by: { ($0 &- peerAckNext) < ($1 &- peerAckNext) }) {
                guard s == peerAckNext || inflight.count - lost.count < limit else { break }
                guard s == peerAckNext || rate == nil || paceTokens >= 1 else { paced = true; break }
                lost.remove(s)
                if let seg = inflight[s] { retransmit(s, seg); if rate != nil { paceTokens -= 1 } }
            }
        }
        while inflight.count - lost.count < limit, unsent.count > 0, nextSeg &- peerAckNext < peerWindow {
            if rate != nil { if paceTokens < 1 { paced = true; break }; paceTokens -= 1 }
            let payload = unsent.take(DirectDatagram.maxPayload)
            takenOut += payload.count
            order += 1
            let seg = Seg(payload, Self.now(), order)
            seg.deliveredAtSend = delivered
            seg.appLimited = (unsent.count == 0 && inflight.count + 1 - lost.count < limit)
                || (cap.map { inflight.count + 1 - lost.count >= $0 } ?? false)     // held by the delay cap, not the path
            inflight[nextSeg] = seg
            lastDataTx = Self.now()
            transmit(.data, segment: nextSeg, payload: payload)
            nextSeg &+= 1
        }
        if !pendingSends.isEmpty, unsent.count < Self.sendCap { fill() }
        // Held by the pacing: come back when the bucket has a segment again (at least 1 ms on).
        if paced, let rate, !paceWake {
            paceWake = true
            q.asyncAfter(deadline: .now() + max((1 - paceTokens) / rate, 0.001)) { [weak self] in
                guard let self else { return }
                self.paceWake = false
                if self.deadWhy == nil { self.fill() }
            }
        }
        pruneMarks()
        arm(busy: true)
    }

    /// Segments a second the pacing allows, nil (unpaced) before any round trip is known.
    private var paceRate: Double? {
        guard let srtt, srtt > 0 else { return nil }
        // Paced by at most twice the path's minimum round trip (the Java twin says why: an inflated srtt capped Phone
        // Screen at 0.6 Mbit/s on a 90 ms path). The window still bounds what is in flight.
        let rtt = minRtt.map { $0 > 0 ? min(srtt, max(2 * $0, 0.02)) : srtt } ?? srtt
        return (cwnd < ssthresh ? Self.paceSlowStartGain : Self.paceGain) * cwnd / rtt
    }

    private func retransmit(_ s: UInt32, _ seg: Seg) {
        order += 1
        seg.order = order; seg.lastTx = Self.now(); seg.sends += 1; lastDataTx = seg.lastTx
        statsV.retransmits += 1
        transmit(.data, segment: s, payload: seg.data)
    }

    private func lossEvent(_ seg: UInt32, _ segOrder: UInt64) {
        guard segOrder > recoveryOrder else { return }        // once per round of loss
        undo = (seg, cwnd, ssthresh)
        // With the round trip near its minimum no queue is building: the loss is more likely radio (Wi-Fi, mobile)
        // than congestion, and a full cut starved a 5 Mbit/s Phone Screen at 1 % loss. A gentle cut then; the full
        // one once the round trip shows a queue.
        let rtt = srtt ?? rto, base = minRtt ?? rtt
        let beta = rtt - base > max(base / 2, Self.queueSignal) ? Self.lossBeta : Self.radioLossBeta
        cwnd = max(cwnd * beta, Self.minWindow); ssthresh = cwnd; recoveryOrder = order
    }

    // MARK: receiving

    private func handle(_ d: Data, from: DirectAddress) {
        if deadWhy != nil { return afterEnd(d, from: from) }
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
        case .close:
            transmit(.closeAck)
            return fail("direct: closed by the other side", tellPeer: false)
        case .ack, .closeAck: break
        }
        fill()
    }

    private func onAck(_ p: DirectDatagram.Parsed, fresh: Bool) {
        guard p.ackNext &- peerAckNext < 0x8000_0000 else { return }          // older than what we know: stale or replayed
        if p.ackNext != peerAckNext || fresh { peerWindow = UInt32(p.window) }
        let prevAckNext = peerAckNext
        peerAckNext = p.ackNext
        let now = Self.now()
        var acked: [UInt32] = []
        var sampled = false, acked1 = false
        let ackedBefore = maxAckedOrder
        // The window grows only while at least half of it is in use (RFC 7661): a screen stream using a little of it
        // grew it to 1,024 segments, ready to burst 1.2 MB at once when a file started.
        let windowUsed = Double(inflight.count) >= cwnd / 2
        for s in inflight.keys {
            let rel = s &- p.ackNext
            if rel >= 0x8000_0000 { acked.append(s) }                        // before ackNext
            else if rel >= 1, rel <= 64, p.sack & (1 << UInt64(rel - 1)) != 0 { acked.append(s) }
        }
        for s in acked {
            guard let seg = inflight.removeValue(forKey: s) else { continue }
            lost.remove(s)
            delivered += 1
            // Only a segment the last ack could have reported (within its 64 SACK bits) gives a round trip: one further
            // on may have arrived long ago and only now be released by a filled hole, and its "round trip" carried the
            // repair time (srtt 850 ms on a 140 ms path, and the stretched timeouts then left holes waiting).
            let inReach = s &- prevAckNext <= 64
            if seg.sends == 1 {
                acked1 = true
                let r = now - seg.lastTx
                if inReach {
                    sample(r); sampled = true
                    // Delivery rate (BBR's): segments delivered while this one was out, over its round trip.
                    let rs = Double(delivered - seg.deliveredAtSend) / max(r, 0.001)
                    // App-limited samples may raise the maximum, never lower it (BBR; the phone's comment has the 12-13 case).
                    if rs >= rateMax || (!seg.appLimited && now - rateMaxAt > Self.rateLife) { rateMax = rs; rateMaxAt = now }
                    if diagAll.count < 5000 { diagAll.append(r) }   // kept small when no one logs
                    if cwnd < ssthresh { hsCurMin = min(hsCurMin, r); hsSamples += 1 }
                }
                // Acked after a later send: reordered. Only if the last ack could have reported it: one further on was
                // only waiting behind a hole, and counting it fed loss time into the window.
                if seg.order < ackedBefore, inReach {
                    if !reorderSeen { reorderSeen = true; reoDecayAt = now }
                    reoWnd = min(max(reoWnd, r - (minRtt ?? 0)), Self.maxReorder)
                }
            }
            // A resent segment acked sooner than the minimum round trip after the resend (or before any round trip is
            // known) was acked for its first send (RFC 8985 6.2): crediting the resend's newer order made every segment
            // sent in between look late, and resending those left no round trip to measure (srtt stuck at the punch's).
            let spurious = seg.sends > 1 && minRtt.map { now - seg.lastTx < $0 } ?? false
            if spurious {
                // The first send arrived after all: the path was only late (Wi-Fi, or a queue). Widen the reordering
                // window a step (RFC 8985 6.2 on a DSACK: a quarter of the min RTT; the lateness itself would count a
                // queue's delay), and take back the window cut this segment set off (Eifel, F-RTO: RFC 3522, 5682).
                reoWnd = min(reoWnd + (minRtt ?? 0) / 4, Self.maxReorder)
                // Sent twice and acked for the first send: that send's round trip is known. Without it a queue's
                // longer round trip was never measured (every segment resent, none sampled), and the stale timeout
                // fired again and again, each time resending everything.
                if seg.sends == 2, inReach { sample(now - seg.firstTx); sampled = true }
                if let u = undo, u.seg == s { cwnd = max(cwnd, u.cwnd); ssthresh = max(ssthresh, u.ssthresh); undo = nil }
            }
            let forResend = seg.sends == 1 || (minRtt != nil && !spurious)
            maxAckedOrder = max(maxAckedOrder, forResend ? seg.order : seg.firstOrder)
            // Slow start grows by at most 50 segments a round trip past 100 (RFC 3742's limited slow start): doubling
            // in bursts at a long round trip overshot the path and its queue by hundreds of segments.
            if windowUsed { cwnd += cwnd >= ssthresh ? 1 / cwnd : cwnd <= 100 ? 1 : 1 / Double(Int(cwnd / 50)) }
            cwnd = min(cwnd, Double(Self.maxInflight))
        }
        diagAcked += acked.count
        if now - diagBurstAt > 0.02 { diagBurstAt = now; diagBurst = 0 }
        diagBurst += acked.count; diagBurstMax = max(diagBurstMax, diagBurst)
        if !acked.isEmpty {
            if sampled || acked1 { backoff = 0 }    // only for a segment sent once or a valid round trip (RFC 6298 5.7: Karn), not on any ack
            probes = 0; lastProgressAt = now
            // HyStart++ (RFC 9406, without its conservative phase): leave slow start once a round's minimum round trip
            // rose by an eighth (4–16 ms), a queue filling, rather than doubling on until it overflows: at a 140 ms round
            // trip that overshoot made a third of a transfer's sends resends.
            if cwnd < ssthresh, maxAckedOrder >= hsRoundEnd {
                if hsSamples >= 8, hsLastMin.isFinite, hsCurMin >= hsLastMin + min(max(hsLastMin / 8, 0.004), 0.016) { ssthresh = cwnd }
                hsLastMin = hsCurMin; hsCurMin = .infinity; hsSamples = 0; hsRoundEnd = order
            }
            detectLosses(now)
        }
    }

    /// Lost: three later sends were acknowledged (until the path is seen to reorder), or a later send was and this one
    /// is a round trip and a quarter late, or past the reordering seen (fewer than three later sends to tell, e.g. at
    /// the end of a burst). Run on every ack and every tick.
    private func detectLosses(_ now: TimeInterval) {
        let rtt = srtt ?? rto
        let late = max(rtt * 1.25, (minRtt ?? 0) + min(reoWnd, rtt)) + 0.002      // the window at most srtt (RFC 8985)
        // Only segments the acks can describe (the hole and the 64 SACK bits after it): one further on may be at the
        // peer already, unreported until the hole fills, and judging it by a resend's newer ack called it lost.
        for (s, seg) in inflight where seg.order < maxAckedOrder && !lost.contains(s) && s &- peerAckNext <= 64
            && ((!reorderSeen && seg.order + 3 <= maxAckedOrder) || now - seg.lastTx > late) {
            lossEvent(s, seg.order); lost.insert(s)
        }
    }

    /// The retransmit timeout with its backoff (RFC 6298 5.5), at most 3 s.
    private var rtoNow: Double { min(rto * pow(2, Double(backoff)), 3) }
    /// The tail probe's timeout: two round trips (RFC 8985 7.2; at least one 10 ms tick), never past the RTO.
    private var probeTimeout: Double { min(max(2 * (srtt ?? rto), 0.01), rtoNow) }

    private func sample(_ r: Double) {
        let now = Self.now()
        if probeUntil != nil { probeMin = min(probeMin, r) }
        if minRtt == nil || r <= minRtt! { minRtt = r; minRttAt = now }
        else if r <= minRtt! * 1.25 { minRttAt = now }           // the minimum still holds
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
        if reorderSeen, now - reoDecayAt > Self.reorderHalfLife {
            reoDecayAt = now; reoWnd /= 2
            if reoWnd < 0.001 { reoWnd = 0; reorderSeen = false }
        }
        if let until = probeUntil {
            if now >= until { if probeMin.isFinite { minRtt = probeMin }; minRttAt = now; probeUntil = nil; probeMin = .infinity }
        } else if let m = minRtt, now - minRttAt > Self.minRttLife, !inflight.isEmpty {
            probeUntil = now + min(max(0.2, (srtt ?? m) + m), 2); probeMin = .infinity
        }
        detectLosses(now)
        // The retransmit timeout: a segment past it marks everything outstanding lost (resent as the window allows, in
        // fill), and the timeout doubles once per period, not once
        // per tick that finds an expired segment (that took it to the 3 s cap within a few ticks).
        let limit = rtoNow
        var timedOut = false
        // The timer restarts with every ack that acknowledges data (RFC 6298 5.3): while acks come, the loss rules
        // repair. Timed per segment it fired on segments past the SACK bits, at the peer but unreported while a hole
        // was repaired, and each time marked the whole window lost and restarted it at 4.
        if now - lastProgressAt > limit {
            for (s, seg) in inflight where !lost.contains(s) && now - seg.lastTx > limit { lossEvent(s, seg.order); timedOut = true; break }
        }
        if timedOut {
            // After a timeout everything outstanding counts as lost (RFC 8985 6.3) and the window starts over (RFC 5681
            // 3.1): resends go in slow start, oldest first. Marking only the segments past their own timeout left the
            // rest of an overflow "in the network", the window full, and nothing sent until the next, backed-off timeout.
            for s in inflight.keys { lost.insert(s) }
            cwnd = Self.minWindow
            if now - lastBackoffAt >= limit { backoff += 1; lastBackoffAt = now }
        }
        // Tail probe: nothing acknowledged or sent for a probe timeout: resend the oldest unacknowledged segment. Not
        // a loss (no window cut, no backoff); its ack (with the SACK bits) lets the rules above find the rest.
        if !timedOut, lost.isEmpty, peer != nil, probes < Self.maxProbes, !inflight.isEmpty,
           now - max(lastProgressAt, lastDataTx) > probeTimeout,
           let (s, seg) = inflight.min(by: { ($0.key &- peerAckNext) < ($1.key &- peerAckNext) }) {
            probes += 1; retransmit(s, seg)
        }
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
        closeWait = tellPeer && peer != nil ? .closer : .acker
        timer?.cancel(); timer = nil
        let f = onFail; onFail = nil
        for (_, done) in pendingSends { deliver { done(why) } }
        pendingSends = []
        pump()
        if let q2 = deliverQ, let f { q2.async { f(why) } }
        if closeWait == .closer { resendClose(left: Int(Self.closeAckWait / Self.closeResend)) }
        else { q.asyncAfter(deadline: .now() + Self.closeAckWait) { [self] in endPath() } }   // answer resent closes meanwhile
    }

    // Close acknowledgement: the closer resends its close every `closeResend` until the peer's close ack, for at most
    // `closeAckWait` (an older peer never acks: then it just stops). The other side keeps its socket that long and acks
    // every close it hears, so a close lost three times over still arrives.
    public static let closeAckWait: TimeInterval = 1.5, closeResend: TimeInterval = 0.1
    private enum CloseWait { case closer, acker }
    private var closeWait: CloseWait?
    private var pathClosed = false, closeAckedV = false
    /// Test only: how this side's close ended: "open", "waiting", "acked" or "gave up" (the closer), "done" (the other side).
    public var closeState: String {
        q.sync {
            guard let w = closeWait else { return "open" }
            if w == .acker { return pathClosed ? "done" : "waiting" }
            return closeAckedV ? "acked" : pathClosed ? "gave up" : "waiting"
        }
    }
    /// After the end: only close and close-ack datagrams matter.
    private func afterEnd(_ d: Data, from: DirectAddress) {
        guard !pathClosed, let w = closeWait, let p = DirectDatagram.open(d, key: rx) else { return }
        if w == .closer, p.kind == .closeAck { statsV.received += 1; closeAckedV = true; endPath() }
        else if w == .acker, p.kind == .close { peer = from; transmit(.closeAck) }
    }
    private func resendClose(left: Int) {
        guard !pathClosed else { return }
        guard left > 0 else { return endPath() }                 // no ack (an older peer, or gone): give up quietly
        q.asyncAfter(deadline: .now() + Self.closeResend) { [self] in
            guard !pathClosed else { return }
            transmit(.close); resendClose(left: left - 1)
        }
    }
    private func endPath() {
        guard !pathClosed else { return }
        pathClosed = true
        let p = path
        let hold = lingerHold; lingerHold = nil
        q.asyncAfter(deadline: .now() + 0.1) { _ = hold }       // freed after the socket closes below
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
