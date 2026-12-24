import Foundation

/// The link over the relay (P3.4; LINK-PROTOCOL.md, "Relay auth" and "Relay frames and the free tier").
/// A WebSocket to `<base>/v1/room/<room id>` carrying the link's own bytes, so `LinkServer.accept` runs the usual
/// server handshake over it (resume mode only). Each `send` goes out as binary messages of at most 64 KB: class byte 2
/// (mailbox) and then the bytes; incoming messages lose their class byte and fill a buffer that `receive(exactly:)`
/// reads across message boundaries. A text "ping" every 25 s keeps the connection alive (the relay answers it
/// without waking the room). The relay's busy answers (text `busy:<class>`, close 4429) end the transport with
/// `RelayTransport.busy`, which the Mac shows as it is.
///
/// The Mac's room has to be open before the phone arrives, and a session that has not finished its handshake within
/// 10 s is dropped. So: `open(onFirstData:)` first, then `server.accept(transport)` when the phone's first bytes come.
public final class RelayTransport: LinkTransport {
    public static let busy = "far apart is busy today; nearby works"
    public static let maxMessage = 64 * 1024
    public static let busyCode = 4429
    static let classWake: UInt8 = 0
    static let classMailbox: UInt8 = 2
    public static let classAddress: UInt8 = 1
    /// P3.5: a class-1 message (a sealed DirectNote) from the other side, on an internal queue. Never part of the link's
    /// byte stream and never counted as its first data. Thread-safe.
    public var onNote: ((Data) -> Void)? {
        get { lock.withLock { noteHandler } } set { lock.withLock { noteHandler = newValue } }
    }
    private var noteHandler: ((Data) -> Void)?
    /// P3.5: the relay refused a class-1 message (`busy:address`): only the direct attempt is lost; the link stays.
    public var onNoteRefused: (() -> Void)? {
        get { lock.withLock { refusedHandler } } set { lock.withLock { refusedHandler = newValue } }
    }
    private var refusedHandler: (() -> Void)?

    public let kind = "relay"
    /// The socket failed or was closed (a waiting room that died before the phone came).
    public var isDead: Bool { lock.withLock { deadWhy != nil } }
    /// A relay address Ferry may use: wss:// anywhere; ws:// only to this machine or a private IPv4 network (tests).
    public static func allowed(_ u: URL) -> Bool {
        if u.scheme == "wss" { return u.host != nil }
        guard u.scheme == "ws", let h = u.host else { return false }
        if h == "localhost" || h == "127.0.0.1" { return true }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [Int] = []
        octets.reserveCapacity(4)
        for s in parts {
            guard !s.isEmpty, s.allSatisfy({ $0.isASCII && $0.isNumber }), !(s.count > 1 && s.first == "0"),
                  let v = Int(s), (0...255).contains(v) else { return false }
            octets.append(v)
        }
        return octets[0] == 10 || (octets[0] == 192 && octets[1] == 168) || (octets[0] == 172 && (16...31).contains(octets[1]))
    }
    public var host: String? { nil }
    public let url: URL
    let token: String
    let side: String
    let session: URLSession
    var pingEvery: TimeInterval = 25

    private let lock = NSLock()
    private var task: URLSessionWebSocketTask?
    private var buf = Data()
    private var bufOffset = 0
    private var waiting: (n: Int, cb: (Data?, String?) -> Void)?
    private var queue: DispatchQueue?
    private var onFail: ((String) -> Void)?
    private var firstData: (() -> Void)?
    private var deadWhy: String?
    private var pinger: DispatchSourceTimer?

    /// base: the relay's address (wss://…; ws:// only for tests). side: "mac" (the app) or "phone" (tests).
    /// The pair secret the room was opened with (P3.5: the direct attempt's punch secret starts from the same one).
    public let pairSecret: Data
    public init(base: URL, secret: Data, side: String = "mac", session: URLSession = .shared) {
        pairSecret = secret
        url = base.appendingPathComponent("v1/room/\(RelayToken.roomId(secret: secret))")
        token = RelayToken.authHeader(secret: secret)
        self.side = side
        self.session = session
    }

    /// Opens the room now. onFirstData runs once, on an internal queue, when the first link bytes arrive.
    public func open(onFirstData: (() -> Void)? = nil) {
        let t: URLSessionWebSocketTask? = lock.withLock {
            if let f = onFirstData { firstData = f }
            guard task == nil, deadWhy == nil else { return nil }
            var req = URLRequest(url: url)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue(side, forHTTPHeaderField: "Ferry-Side")
            let t = session.webSocketTask(with: req)
            task = t
            return t
        }
        guard let t else { return }
        t.resume()
        receiveLoop(t)
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + pingEvery, repeating: pingEvery)
        timer.setEventHandler { [weak self] in
            guard let self, let t = self.lock.withLock({ self.deadWhy == nil ? self.task : nil }) else { return }
            t.send(.string("ping")) { _ in }
        }
        lock.withLock { pinger = timer }
        timer.resume()
    }

    public func start(queue: DispatchQueue, onFail: @escaping (String) -> Void) {
        let dead: String? = lock.withLock { self.queue = queue; self.onFail = onFail; return deadWhy }
        if let dead { queue.async { onFail(dead) }; return }
        open()
        pump()
    }

    public func receive(exactly n: Int, _ cb: @escaping (Data?, String?) -> Void) {
        let dead: String? = lock.withLock {
            if let d = deadWhy, (buf.count - bufOffset) < n { return d }
            waiting = (n, cb); return nil
        }
        if let dead { return deliver { cb(nil, dead) } }
        pump()
    }

    public func send(_ d: Data, done: @escaping (String?) -> Void) { send(d, class: Self.classMailbox, done: done) }
    public func sendControl(_ d: Data, done: @escaping (String?) -> Void) { send(d, class: Self.classWake, done: done) }

    /// A frame the Mac sends when a frame of the phone's old session comes before its hello (12-12 live: the phone's
    /// old session was still open and never sent a new hello; both sides waited). A phone's open session can't open it
    /// (too short to be sealed: "short frame"; 0.4.183 names it), so it ends and the phone sends a fresh hello; a phone
    /// in a fresh handshake skips it (not a reply). Plain JSON, no secret in it.
    public static let staleFrame = Data(#"{"stale":1}"#.utf8)
    /// At a room open: send the stale frame only when the phone may still hold a relay session the Mac has ended: the
    /// last session was a relay one, it ended under 10 minutes ago, and nothing came after it. Otherwise say nothing:
    /// a phone app older than 0.4.180 takes the frame as the Mac's reply and fails that relay try.
    public static func staleAtRoomOpen(lastEndedKind: String?, endedAt: Date?, now: Date) -> Bool {
        guard lastEndedKind == "relay", let t = endedAt else { return false }
        return now.timeIntervalSince(t) < 600
    }

    public func endStalePeer() {
        var len = UInt32(Self.staleFrame.count).bigEndian
        send(Data(bytes: &len, count: 4) + Self.staleFrame, class: Self.classWake) { _ in }
    }

    /// P3.5: one class-1 message (a sealed DirectNote; at most 64 KB − 1), outside the link's byte stream.
    public func sendNote(_ note: Data, done: @escaping (String?) -> Void) {
        guard note.count < Self.maxMessage else { return done("note too big") }
        send(note, class: Self.classAddress, done: done)
    }

    /// The link's bytes go as class 2 (mailbox) in messages of at most 64 KB; a note as one class-1 message.
    public func send(_ d: Data, class cls: UInt8, done: @escaping (String?) -> Void) {
        guard let t = lock.withLock({ deadWhy == nil ? task : nil }) else { return done(lock.withLock { deadWhy } ?? "not open") }
        var parts: [Data] = []
        var off = d.startIndex
        repeat {
            let end = min(off + Self.maxMessage - 1, d.endIndex)
            parts.append(Data([cls]) + d[off..<end])
            off = end
        } while off < d.endIndex
        // All parts are queued at once, under one lock, in call order: URLSession sends messages in the order they
        // were queued, so a second send can't land between the parts of a big one (review 12-11 #4).
        let left = Counter(parts.count)
        sendLock.withLock {
            for p in parts {
                t.send(.data(p)) { [weak self] e in
                    if let e { self?.fail("send: \(e.localizedDescription)"); if left.finish(failed: true) { done("\(e)") }; return }
                    if left.finish(failed: false) { done(nil) }
                }
            }
        }
    }
    private let sendLock = NSLock()
    /** Calls done once: on the first failure or after the last part. */
    private final class Counter {
        private let l = NSLock(); private var n: Int; private var over = false
        init(_ n: Int) { self.n = n }
        func finish(failed: Bool) -> Bool {
            l.withLock { if over { return false }; n -= 1; if failed || n == 0 { over = true; return true }; return false }
        }
    }

    public func cancel() {
        let t: URLSessionWebSocketTask? = lock.withLock { task }
        t?.cancel(with: .normalClosure, reason: nil)
        fail("cancelled")
    }

    // MARK: incoming

    private func receiveLoop(_ t: URLSessionWebSocketTask) {
        t.receive { [weak self] r in
            guard let self else { return }
            switch r {
            case .failure(let e):
                self.fail(self.closeWhy(t) ?? "relay: \(e.localizedDescription)")
            case .success(.string(let s)):
                if s == "busy:address" {                           // P3.5: a note was shed; the link goes on
                    self.onNoteRefused?()
                    return self.receiveLoop(t)
                }
                if s.hasPrefix("busy:") {
                    t.cancel(with: .normalClosure, reason: nil)
                    return self.fail(Self.busy)
                }
                self.receiveLoop(t)            // "pong"
            case .success(.data(let d)):
                guard !d.isEmpty else { return self.fail("relay: message without a class byte") }
                if d[d.startIndex] == Self.classAddress {          // P3.5: a note, not link bytes
                    self.onNote?(Data(d.dropFirst()))
                    return self.receiveLoop(t)
                }
                let first: (() -> Void)? = self.lock.withLock {
                    self.buf.append(d.dropFirst())
                    defer { self.firstData = nil }
                    return self.firstData
                }
                first?()
                self.pump()
                self.receiveLoop(t)
            @unknown default:
                self.receiveLoop(t)
            }
        }
    }

    /// The relay's close code and reason, read after the socket ended (4429 = busy).
    private func closeWhy(_ t: URLSessionWebSocketTask) -> String? {
        let reason = t.closeReason.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        if t.closeCode.rawValue == Self.busyCode || reason == Self.busy { return Self.busy }
        if t.closeCode != .invalid { return "relay closed (\(t.closeCode.rawValue)\(reason.isEmpty ? "" : ": \(reason)"))" }
        if let h = t.response as? HTTPURLResponse {
            if h.statusCode == 401 { return "relay refused this pair's token" }
            if h.statusCode == 429 { return Self.busy }
            if (500...599).contains(h.statusCode) { return "relay temporarily unavailable (HTTP \(h.statusCode))" }
        }
        return nil
    }

    private func deliver(_ f: @escaping () -> Void) {
        if let q = lock.withLock({ queue }) { q.async(execute: f) } else { f() }
    }

    private func pump() {
        let out: (DispatchQueue, (Data?, String?) -> Void, Data)? = lock.withLock {
            guard let q = queue, let w = waiting, (buf.count - bufOffset) >= w.n else { return nil }
            let start = buf.startIndex + bufOffset
            let d = Data(buf[start..<(start + w.n)])
            bufOffset += w.n
            if bufOffset == buf.count {
                buf.removeAll(keepingCapacity: buf.count <= 65536)
                bufOffset = 0
            } else if bufOffset >= 65536 && bufOffset * 2 >= buf.count {
                buf.removeSubrange(buf.startIndex..<(buf.startIndex + bufOffset))
                bufOffset = 0
            }
            waiting = nil
            return (q, w.cb, d)
        }
        if let (q, cb, d) = out { q.async { cb(d, nil) } }
    }

    private func fail(_ why: String) {
        let (q, w, f, p): (DispatchQueue?, ((Data?, String?) -> Void)?, ((String) -> Void)?, DispatchSourceTimer?) = lock.withLock {
            guard deadWhy == nil else { return (nil, nil, nil, nil) }
            deadWhy = why
            // A reader waiting for more than is buffered gets the failure; buffered bytes stay readable (pump).
            var w: ((Data?, String?) -> Void)? = nil
            if let ww = waiting, (buf.count - bufOffset) < ww.n { w = ww.cb; waiting = nil }
            let f = onFail, p = pinger
            onFail = nil; pinger = nil
            return (queue, w, f, p)
        }
        p?.cancel()
        if let q { q.async { w?(nil, why); f?(why) } } else { w?(nil, why) }
        pump()
    }
}
