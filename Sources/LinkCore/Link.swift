import Foundation
import Network
import CryptoKit

public func linkLog(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) \(s)\n"
    FileHandle.standardError.write(Data(line.utf8))
    LogRing.add(line)
    OwnLog.write(line)
}

/// Started at login (no test kit to catch stderr), Ferry keeps its own log: ~/Library/Logs/Ferry/ferry.log,
/// moved to ferry.old.log once it passes 5 MB (P1.17 12-12: a login start left nothing to read).
enum OwnLog {
    private static let q = DispatchQueue(label: "ferry.ownlog")
    private static let handle: FileHandle? = {
        // Only the app itself: test runs (swift test, CI) wrote into the user's log and cut it off (12-12).
        guard ProcessInfo.processInfo.environment["FERRY_QUIET"] == nil, Bundle.main.bundlePath.hasSuffix(".app") else { return nil }
        let fm = FileManager.default
        let dir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Ferry")
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("ferry.log"), old = dir.appendingPathComponent("ferry.old.log")
        if let size = (try? fm.attributesOfItem(atPath: f.path))?[.size] as? Int, size > 5_000_000 {
            try? fm.removeItem(at: old); try? fm.moveItem(at: f, to: old)
        }
        if !fm.fileExists(atPath: f.path) { fm.createFile(atPath: f.path, contents: nil) }
        let h = try? FileHandle(forWritingTo: f); h?.seekToEndOfFile(); return h
    }()
    static func write(_ line: String) { q.async { handle?.write(Data(line.utf8)) } }
}

/// Where long-term pairing secrets live. Kept behind a protocol so it can move to the Keychain.
public protocol PairStore: AnyObject {
    func secret(for phoneId: String) -> Data?
    func save(phoneId: String, name: String, secret: Data)
    /// The name saved with the pairing (nil: this store doesn't keep names).
    func name(for phoneId: String) -> String?
}
public extension PairStore { func name(for phoneId: String) -> String? { nil } }

/// Accepts phone connections (Mac listens, phone connects; see PROTOCOL.md).
/// A byte pipe a session runs over: the Wi-Fi TCP connection or the USB cable. Callbacks arrive on the server queue.
public protocol LinkTransport: AnyObject {
    var kind: String { get }                  // "wifi" or "usb"
    var host: String? { get }
    func start(queue: DispatchQueue, onFail: @escaping (String) -> Void)
    func receive(exactly n: Int, _ cb: @escaping (Data?, String?) -> Void)
    func send(_ d: Data, done: @escaping (String?) -> Void)
    /// Control/handshake bytes (relay class 0: shed last, after mailbox and address frames).
    func sendControl(_ d: Data, done: @escaping (String?) -> Void)
    func cancel()
    /// The peer still runs a session from before this transport opened (it may be stuck mid-frame): make it end.
    func endStalePeer()
    /// When true, skip the blind 1.5 s `endStalePeer()` zero-burst (garbled/leftover bytes still trigger clearing).
    var skipBlindStaleClear: Bool { get }
}
public extension LinkTransport {
    func sendControl(_ d: Data, done: @escaping (String?) -> Void) { send(d, done: done) }
    func endStalePeer() {}
    var skipBlindStaleClear: Bool { false }
}

final class NWTransport: LinkTransport {
    let conn: NWConnection
    init(_ c: NWConnection) { conn = c }
    var kind: String { "wifi" }
    var host: String? {
        if case .hostPort(let h, _) = conn.endpoint { return "\(h)".components(separatedBy: "%").first }
        return nil
    }
    func start(queue: DispatchQueue, onFail: @escaping (String) -> Void) {
        conn.stateUpdateHandler = { st in
            if case .failed(let e) = st { onFail("failed: \(e)") }
            if case .cancelled = st { onFail("cancelled") }
        }
        conn.start(queue: queue)
    }
    func receive(exactly n: Int, _ cb: @escaping (Data?, String?) -> Void) {
        conn.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, eof, err in
            if let d, d.count == n { cb(d, nil) } else { cb(nil, err.map { "\($0)" } ?? (eof ? "eof" : "short read")) }
        }
    }
    func send(_ d: Data, done: @escaping (String?) -> Void) {
        conn.send(content: d, completion: .contentProcessed { e in done(e.map { "\($0)" }) })
    }
    func cancel() { conn.cancel() }
}

public final class LinkServer {
    public static let port: UInt16 = 47130
    public let queue = DispatchQueue(label: "ferrylink.net")
    public let macId: String
    public let macName: String
    let store: PairStore
    var listener: NWListener?
    var code: (value: String, expires: Date)?
    public var onSession: ((Session) -> Void)?
    public var onPaired: ((String) -> Void)?
    /// Device keyring (step 3): set to accept join requests and Mac ↔ Mac list exchanges (KeyringLink.swift).
    public var keyring: Keyring?
    /// A device asks to join; the person answers with req.decide (KeyringLink.swift).
    public var onJoin: ((JoinRequest) -> Void)?
    /// Another Mac of the keyring dialed in and compared lists (its id), on the server queue.
    public var onPeerSynced: ((String) -> Void)?
    var joinGate = JoinGate()
    /// When set, a new session does not read until its owner calls `startReading()`, so the phone's first messages
    /// (info, battery, notifications) can't arrive before the handlers are in place.
    public var holdNewSessions = false
    /// Test only (the Mac's `door:<s>` hook): until then, new link connections are dropped at once, as if the Mac
    /// were not on this network, so the phone's link stays down (unlike solo's "bye", which it answers by reconnecting).
    public var refuseUntil: Date?
    /// Where the generic name and the phones seen with sealed names are kept (tests use their own suite).
    public var namesDefaults: UserDefaults = .standard
    /// The Bonjour name this Mac advertises now (LinkNames.advertisedName): the computer's name while any paired phone
    /// is older than 0.4.146 (those find their Mac only by name), else "Ferry-xxxx". The person sees it in a phone's
    /// list of Macs when pairing, so Ferry's window shows it too. Recomputed on every read.
    public var serviceName: String {
        LinkNames.advertisedName(macName: macName, generic: LinkNames.genericServiceName(namesDefaults),
                                 paired: Set(pairedPhoneIds), sealedSeen: Set(namesDefaults.stringArray(forKey: LinkNames.seenKey) ?? []))
    }
    /// Phones paired with this Mac: code pairings plus the keyring's phones (as DeviceFamily.phoneIds).
    public var pairedPhoneIds: [String] {
        if let k = store as? Keyring {
            return Array(Set(k.legacy?.pairs.keys.map { $0 } ?? []).union(k.list.live.filter { $0.kind == "phone" }.map(\.id)))
        }
        if let l = store as? LegacyPairStore { return Array(l.pairs.keys) }
        return []
    }
    /// The name the listener advertises right now (on queue).
    private var advertised: String?

    /// Advertises serviceName if it changed: after a phone's handshake, and after a phone is paired, forgotten or
    /// removed (LinkController calls it then). Thread-safe.
    public func refreshServiceName() {
        queue.async { [self] in
            guard let l = listener else { return }
            let name = serviceName
            guard name != advertised else { return }
            // NWListener takes a new service while running and re-registers it with Bonjour.
            l.service = NWListener.Service(name: name, type: "_ferrylink._tcp", txtRecord: NWTXTRecord(["id": macId]).data)
            linkLog("bonjour: advertising \(name == macName ? "this Mac's name (a paired phone is older than 0.4.146)" : name)")
            advertised = name
        }
    }

    /// A phone finished its handshake: note whether it asked for sealed names, and re-advertise if that changes things.
    func sawPhone(id: String, sealed: Bool) {
        var seen = Set(namesDefaults.stringArray(forKey: LinkNames.seenKey) ?? [])
        let before = seen
        if sealed { seen.insert(id) } else { seen.remove(id) }
        if seen != before { namesDefaults.set(seen.sorted(), forKey: LinkNames.seenKey) }
        refreshServiceName()
    }
    /// Test only: false answers as a Mac before 0.4.146 did (names in the clear, the new fields ignored).
    public var sealsNames = true

    public init(macId: String, macName: String, store: PairStore) {
        self.macId = macId; self.macName = macName; self.store = store
    }

    public func start() throws {
        // No Nagle: clicks and swipes are tiny messages and must leave at once, not wait to be batched.
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let l = try NWListener(using: NWParameters(tls: nil, tcp: tcp), on: NWEndpoint.Port(rawValue: Self.port)!)
        // SECURITY fix 4: a generic "Ferry-xxxx" name, never the computer's. TXT "id": phones (from 0.4.146) and the
        // other Ferry Macs of the keyring (KeyringSync) find this one by its id, not by the name.
        let name = serviceName
        l.service = NWListener.Service(name: name, type: "_ferrylink._tcp", txtRecord: NWTXTRecord(["id": macId]).data)
        advertised = name
        l.stateUpdateHandler = { linkLog("listener: \($0)") }
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            if let u = self.refuseUntil, u > Date() { c.cancel(); return }
            let s = Session(transport: NWTransport(c), server: self)
            s.start()
        }
        l.start(queue: queue)
        listener = l
    }

    /// A session over another transport (the USB cable). Same handshake, resume mode only.
    public func accept(_ t: LinkTransport) {
        queue.async { Session(transport: t, server: self).start() }
    }

    /// A fresh single-use 6-digit code, valid for 2 minutes.
    public func newPairingCode() -> String {
        let v = String(format: "%06d", Int.random(in: 0...999_999))
        queue.sync { code = (v, Date().addingTimeInterval(120)) }
        return v
    }

    func takeCode() -> String? {
        defer { code = nil }   // single use: any attempt, good or bad, burns it
        guard let c = code, c.expires > Date() else { return nil }
        return c.value
    }
}

public final class Session {
    let conn: LinkTransport
    public var transportKind: String { conn.kind }
    /// The transport the session runs over (P3.5: the relay one carries the direct-path notes).
    public var transport: LinkTransport { conn }
    /// P3.5: this session's DirectNote keys (send, receive), from the handshake's ikm; nil before the handshake ends.
    public private(set) var directNoteKeys: (send: Data, receive: Data)?
    unowned let server: LinkServer
    var tx: FrameCipher?
    var rx: FrameCipher?
    private var isKeepalive = false
    var lastRx = Date()
    /// When this session object was made (PhoneAppRestart: never drop a session newer than the update).
    public let openedAt = Date()
    /// When the phone was last heard on this session.
    public var lastHeard: Date { lastRx }
    var timer: DispatchSourceTimer?
    private let stateLock = NSLock()
    var closed = false
    private var heardAny = false
    /// Keeps the session alive from accept until close (nothing else owns it during the handshake).
    private var retainSelf: Session?
    public private(set) var peerId = ""
    public private(set) var peerName = ""
    /// "phone" (also tablets), or "mac" for another Mac of the keyring (from the hello's "kind"; old phones send none).
    public internal(set) var peerKind = "phone"
    /// The phone's address on the network, for waking it later.
    public var peerHost: String? { conn.host }
    public var onMessage: (([String: Any]) -> Void)?
    public var onChunk: ((UInt32, Data) -> Void)?
    /// Screen-mirror frames (type 0x03): flags (1 = stream header, 2 = keyframe) and H.264 Annex B data.
    /// The third value: how old the frame is on arrival, in ms (phone capture → here), once the clocks are matched.
    public var onVideo: ((UInt8, Data, Double?) -> Void)?
    /// The phone's monotonic clock minus this Mac's, in µs, from the ping with the shortest round trip lately
    /// (phones from 0.4.109 put their clock in each pong).
    private var phoneClockOffsetUs: Int64?
    private var pingSentUs: UInt64 = 0
    /// Each ping carries a number the phone (0.4.114+) echoes in its pong: a clock sample is taken only from the pong
    /// that answers the newest ping, never from a late answer to an older one (on the cable pings go every second).
    /// Older phones echo nothing: their pongs keep the link alive but give no clock samples. All on server.queue.
    private var pingSeq = 0
    private var clockSamples: [(rtt: UInt64, offset: Int64)] = []      // the last few pongs; the quickest one wins
    /// Match clocks afresh now (Phone Screen opening): a few quick pings, as the phone's clock pauses while it sleeps.
    public func matchClocks() {
        server.queue.async {
            self.clockSamples.removeAll()
            for k in 0..<4 { self.server.queue.asyncAfter(deadline: .now() + 0.6 * Double(k)) { self.ping() } }
        }
    }
    private static func nowUs() -> UInt64 { DispatchTime.now().uptimeNanoseconds / 1000 }
    /// On server.queue.
    private func ping() {
        pingSeq += 1
        pingSentUs = Self.nowUs()
        sealAndWrite(Data([1]) + encode(["t": "ping", "seq": pingSeq]), control: true)
    }
    public var onClose: ((String) -> Void)?

    init(transport: LinkTransport, server: LinkServer) { self.conn = transport; self.server = server }

    /// 12-12 live: on the relay the 10 s ran from the phone's leftover frame, not its hello. When a leftover was skipped
    /// (its old session was still open; the stale frame ends it and the phone comes back), wait 15 s more, once.
    private func handshakeDeadline(_ after: Double, extended: Bool) {
        server.queue.asyncAfter(deadline: .now() + after) { [weak self] in
            guard let self, self.tx == nil, !self.isKeepalive, !self.closed else { return }
            if self.conn.kind == "relay", self.staleSkipped > 0, !extended {
                linkLog("relay: waiting longer for the phone's new hello (its old session was still open)")
                return self.handshakeDeadline(15, extended: true)
            }
            self.close("handshake timeout")
        }
    }

    func start() {
        retainSelf = self
        conn.start(queue: server.queue) { [weak self] why in self?.close(why) }
        // A peer that has not finished the handshake within 10 s is dropped.
        handshakeDeadline(10, extended: false)
        // On the cable the phone sends its hello the moment it opens. Silence means its old session is still stuck
        // reading half a frame (the cable was cut mid-transfer): clear it now instead of waiting out the timeouts.
        if conn.kind == "usb", !conn.skipBlindStaleClear {
            server.queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !self.closed, self.tx == nil, !self.heardAny, self.staleSkipped == 0, !self.resyncing else { return }
                linkLog("usb: no hello yet; clearing the phone's stuck session"); self.conn.endStalePeer()
            }
        }
        // On the cable the first bytes can be the tail of the phone's cut-off session. Read as a length, they could
        // ask for up to 2 MB and swallow the phone's fresh hello behind them (seen once: a 21 s relink). So on the cable
        // look for the hello's own shape from the first byte; with nothing left over it matches at once.
        if conn.kind == "usb" { return resync(Data(), quiet: true) { [weak self] body in self?.handshake1(body) } }
        readFrame { [weak self] body in self?.handshake1(body) }
    }

    // MARK: framing

    func readFrame(_ done: @escaping (Data) -> Void) {
        conn.receive(exactly: 4) { [weak self] d, err in
            guard let self, !self.closed else { return }
            guard let d else { return self.close(err ?? "short header") }
            self.heardAny = true
            let n = d.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard n > 0, n <= 2 << 20 else {
                // On the cable, before the handshake, this is the tail of the phone's cut-off session (misaligned):
                // look for the phone's fresh hello behind it instead of giving up.
                if self.conn.kind == "usb", self.tx == nil, !self.resyncing { return self.resync(d, done) }
                return self.close("bad length \(n)")
            }
            self.conn.receive(exactly: n) { b, err in
                guard let b else { return self.close(err ?? "short body") }
                self.lastRx = Date()
                done(b)
            }
        }
    }

    private var resyncing = false
    /// Reads byte by byte until a plausible JSON frame starts (4-byte length 16…8192, then `{"`): the encrypted
    /// leftovers before it almost never look like that. Gives up after 8 MB. quiet: the normal start of a cable
    /// session; it only counts as resyncing (and logs) once a byte has to be skipped.
    private func resync(_ start: Data, quiet: Bool = false, _ done: @escaping (Data) -> Void) {
        if !quiet {
            resyncing = true
            linkLog("usb: leftover bytes from the phone's previous session; looking for its hello")
        }
        var win = [UInt8](start), skipped = 0
        func step() {
            if win.count >= 6 {
                let n = Int(win[0]) << 24 | Int(win[1]) << 16 | Int(win[2]) << 8 | Int(win[3])
                if (16...8192).contains(n), win[4] == 0x7B, win[5] == 0x22 {
                    resyncing = false
                    if skipped > 0 { linkLog("usb: found the phone's hello after \(skipped) leftover bytes") }
                    return conn.receive(exactly: n - 2) { [weak self] b, err in
                        guard let self, !self.closed else { return }
                        guard let b else { return self.close(err ?? "short body") }
                        self.lastRx = Date(); self.heardAny = true; done(Data([0x7B, 0x22]) + b)
                    }
                }
                win.removeFirst(); skipped += 1
                if skipped == 1, quiet {
                    resyncing = true; heardAny = true
                    linkLog("usb: leftover bytes from the phone's previous session; looking for its hello")
                }
                if skipped > 8 << 20 { return close("bad length (no hello in 8 MB)") }
            }
            conn.receive(exactly: 1) { [weak self] b, err in
                guard let self, !self.closed else { return }
                guard let b else { return self.close(err ?? "short header") }
                win.append(contentsOf: b)
                self.server.queue.async(execute: step)      // the cable answers from its buffer at once: no deep recursion
            }
        }
        step()
    }

    func writeFrame(_ body: Data, control: Bool = false, done: (() -> Void)? = nil) {
        var len = UInt32(body.count).bigEndian
        let payload = Data(bytes: &len, count: 4) + body
        let cb: (String?) -> Void = { [weak self] e in
            if let e { self?.server.queue.async { self?.close("send: \(e)") } }
            done?()
        }
        if control || tx == nil { conn.sendControl(payload, done: cb) }
        else { conn.send(payload, done: cb) }
    }

    func json(_ d: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
    func encode(_ o: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data() }

    // MARK: handshake (Mac side)

    private var staleSkipped = 0
    func handshake1(_ body: Data) {
        // Lightweight parallel Wi-Fi TCP keepalive while USB is up: sends a tiny {"p":1} frame every 6 s so Android/OEM
        // freezers (ColorOS Hans) unfreeze the phone via the kernel TCP wakeup before USB's 15 s write timeout fires.
        if let m = json(body), m["v"] as? Int == 1, m["mode"] as? String == "keepalive",
           let id = m["id"] as? String, !id.isEmpty,
           let ts = (m["ts"] as? NSNumber)?.int64Value,
           let authB64 = m["auth"] as? String, let got = Data(base64Encoded: authB64),
           abs(Int64(Date().timeIntervalSince1970) - ts) <= 300,
           let s = server.store.secret(for: id),
           LinkCrypto.equal(got, LinkCrypto.hmac(LinkCrypto.hkdf(s, "keep"), "keepalive", Data("\(id):\(ts)".utf8))) {
            return serveUsbKeepalive()
        }
        // Device keyring (KeyringLink.swift): a new device asks to join; its hello carries a commitment, not a key.
        if let m = json(body), m["v"] as? Int == 1, m["mode"] as? String == "join", let id = m["id"] as? String, !id.isEmpty {
            peerId = id; peerName = m["name"] as? String ?? "Android"
            return joinHandshake(m, hello: body)
        }
        guard let m = json(body), m["v"] as? Int == 1, let mode = m["mode"] as? String,
              let id = m["id"] as? String, let ekB64 = m["ek"] as? String,
              var ekPhone = Data(base64Encoded: ekB64), ekPhone.count == 32 else {
            // On the cable a frame left over from the phone's previous session can come first (it was in flight when
            // the cable was reopened); the phone sends a fresh hello right behind it, so skip it rather than give up.
            // The relay does the same (12-12, 4 times after a cut): frames the phone sent on its old session were held
            // for the Mac's next socket and arrived ahead of its new hello ("bad hello", then 13–20 s to relink).
            if conn.kind == "usb" || conn.kind == "relay", staleSkipped < 1000 {
                staleSkipped += 1
                if staleSkipped == 1 { linkLog("\(conn.kind): skipping a leftover frame before the phone's hello"); conn.endStalePeer() }
                return readFrame { [weak self] b in self?.handshake1(b) }
            }
            return reject("bad hello")
        }
        peerId = id; peerName = m["name"] as? String ?? "Android"
        peerKind = m["kind"] as? String == "mac" ? "mac" : "phone"
        // SECURITY fix 4: a phone from 0.4.146 asks for names sealed (LinkNames); older ones get the clear name.
        let askedSealed = (m["nm"] as? Int) == 1
        let sealNames = server.sealsNames && askedSealed
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let ekMac = eph.publicKey.rawRepresentation
        var ekMacWire = ekMac
        var code: String?
        if mode == "pair" {
            // Keys travel masked with a pad derived from the code (EKE), so the Mac's tag below
            // cannot be brute-forced offline: a wrong guess gives a key nobody knows the DH for.
            guard let c = server.takeCode() else { return reject("no pairing code active") }
            code = c
            ekPhone = LinkCrypto.unmask(ekPhone, code: c, "pw-p2m")
            ekMacWire = LinkCrypto.mask(ekMac, code: c, "pw-m2p")
        } else if mode != "resume" { return reject("bad mode") }
        guard let peerKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ekPhone),
              let shared = try? eph.sharedSecretFromKeyAgreement(with: peerKey) else { return reject("bad key") }
        let dh = shared.withUnsafeBytes { Data($0) }
        let ikm: Data
        var lt: Data?
        if let code {
            ikm = dh + Data(code.utf8)
            lt = LinkCrypto.bytes(LinkCrypto.hkdf(ikm, "lt"))
        } else {
            guard let s = server.store.secret(for: id) else {
                return reject(server.keyring?.isRemoved(id: id) == true ? "removed from your Ferry devices" : "unknown phone")
            }
            ikm = s + dh
        }
        let kAuth = LinkCrypto.hkdf(ikm, "auth")
        let t = ekPhone + ekMac
        var answer: [String: Any] = ["v": 1, "id": server.macId, "name": sealNames ? LinkNames.macPlaceholder : server.macName,
                                     "ek": ekMacWire.base64EncodedString(),
                                     "auth": LinkCrypto.hmac(kAuth, "mac", t).base64EncodedString()]
        // Only the holder of the code (pair) or LT (resume) can derive ikm, so only the real phone can open it.
        if sealNames { answer["nms"] = LinkNames.seal(server.macName, ikm: ikm, t: t, "name-m2p").base64EncodedString() }
        writeFrame(encode(answer))
        let finish: (Data) -> Void = { [weak self] b in
            guard let self else { return }
            let m3 = self.json(b)
            guard let a = m3?["auth"] as? String, let got = Data(base64Encoded: a),
                  LinkCrypto.equal(got, LinkCrypto.hmac(kAuth, "phone", t)) else { return self.close("phone auth failed") }
            if sealNames {
                if let n = (m3?["nms"] as? String).flatMap({ Data(base64Encoded: $0) }), let name = LinkNames.open(n, ikm: ikm, t: t, "name-p2m") {
                    self.peerName = name
                } else { linkLog("names: the phone's sealed name didn't open; showing \(self.peerName)") }
            }
            self.tx = FrameCipher(key: LinkCrypto.hkdf(ikm, "m2p"))
            self.rx = FrameCipher(key: LinkCrypto.hkdf(ikm, "p2m"))
            let nk = DirectNote.keys(ikm: ikm); self.directNoteKeys = (nk.m2p, nk.p2m)
            if let lt {
                self.server.store.save(phoneId: id, name: self.peerName, secret: lt)
                self.server.onPaired?(self.peerName)
            } else if self.peerKind == "phone", let saved = self.server.store.name(for: id), saved != self.peerName,
                      self.peerName != LinkNames.phonePlaceholder, let s = self.server.store.secret(for: id) {
                // Review 3 #10: paired while the Mac sealed no names, the phone was saved as "Android"; keep the real one.
                self.server.store.save(phoneId: id, name: self.peerName, secret: s)
                linkLog("pairs: the phone's saved name updated")
            }
            if self.peerKind == "phone", self.server.sealsNames { self.server.sawPhone(id: id, sealed: askedSealed) }
            linkLog("session open: \(self.peerName) (\(mode), \(self.conn.kind))")
            if self.peerKind == "mac", let kr = self.server.keyring {
                // Review, "Lock down the device list": "kind" comes from the hello, so a phone with a valid secret could
                // claim to be a Mac and reach Mac-to-Mac sync. Only a live Mac of the keyring gets it.
                guard Keyring.mayPeerSync(list: kr.list, peerId: id) else { return self.close("not a Mac of this keyring") }
                return self.servePeerSync(kr)                                                   // not a phone session
            }
            self.send(["t": "welcome", "paired": lt != nil])
            if self.conn.kind == "usb" { self.send(["t": "usb_keep"]) }
            self.startKeepalive()
            self.server.onSession?(self)
            if !self.server.holdNewSessions { self.readLoop() }
        }
        helloBody = body
        readFrame { [weak self] b in self?.handshake2(b, 0, finish) }
    }

    private var helloBody = Data()
    private func handshake2(_ b: Data, _ repeats: Int, _ finish: @escaping (Data) -> Void) {
        // The phone re-sends the same hello when the cable was reopened under it; skip the copy.
        if b == helloBody, repeats < 5 { return readFrame { [weak self] b2 in self?.handshake2(b2, repeats + 1, finish) } }
        finish(b)
    }

    func reject(_ why: String) {
        linkLog("reject: \(why)")
        writeFrame(encode(["err": why]))
        server.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.close(why) }
    }

    private func serveUsbKeepalive() {
        // Authenticated zero-data TCP heartbeat for phones running over USB (never calls onSession or replaces USB).
        isKeepalive = true
        linkLog("usb: keepalive socket open")
        writeFrame(encode(["ok": 1]))
        let t = DispatchSource.makeTimerSource(queue: server.queue)
        t.schedule(deadline: .now() + 6, repeating: 6)
        t.setEventHandler { [weak self] in
            guard let self, !self.closed else { return }
            self.writeFrame(self.encode(["p": 1]))
        }
        t.resume(); timer = t
        func drain() {
            conn.receive(exactly: 1) { [weak self] d, err in
                guard let self, !self.closed else { return }
                if d == nil || err != nil { return self.close(err ?? "keepalive ended") }
                drain()
            }
        }
        drain()
    }

    // MARK: open session

    /// Starts reading a session that was held (see `LinkServer.holdNewSessions`).
    public func startReading() { server.queue.async { [weak self] in self?.readLoop() } }

    func readLoop() {
        readFrame { [weak self] body in
            guard let self else { return }
            do {
                guard var r = self.rx else { return }
                let p = try r.open(body); self.rx = r
                switch p.first {
                case 1: if let m = self.json(p.dropFirst()) {
                    let t = m["t"] as? String
                    if t == "pong", let phone = (m["now"] as? NSNumber)?.int64Value, self.pingSentUs != 0,
                       (m["seq"] as? NSNumber)?.intValue == self.pingSeq {
                        let back = Self.nowUs(), rtt = back - self.pingSentUs
                        self.pingSentUs = 0
                        self.clockSamples.append((rtt, phone - Int64(back - rtt / 2)))
                        if self.clockSamples.count > 5 { self.clockSamples.removeFirst() }
                        self.phoneClockOffsetUs = self.clockSamples.min { $0.rtt < $1.rtt }?.offset
                    }
                    if t != "ping" && t != "pong" { self.onMessage?(m) } }
                case 2: if p.count >= 5 {
                    let id = p.dropFirst().prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                    self.onChunk?(id, Data(p.dropFirst(5))) }
                case 3: if p.count >= 10 {
                    let pts = p.dropFirst(2).prefix(8).reduce(Int64(0)) { $0 << 8 | Int64($1) }
                    let age = self.phoneClockOffsetUs.map { Double(Int64(Self.nowUs()) + $0 - pts) / 1000 }
                    self.onVideo?(p[p.startIndex + 1], Data(p.dropFirst(10)), age) }
                default: break
                }
                self.readLoop()
            } catch { self.close(PhoneAppRestart.decryptReason("\(error)", updateAt: PhoneAppRestart.updateAt, now: Date())) }
        }
    }

    func startKeepalive() {
        let t = DispatchSource.makeTimerSource(queue: server.queue)
        // Ping every 10 s; the phone answers each one, so 30 s of silence means it is gone
        // (this is what "Lock Mac When Phone Leaves" waits on). On the cable every second: a phone that has seen these
        // ends a cable session that goes quiet for 3 s (the Mac's port dropped its data with the cable still in) and
        // moves to Wi-Fi, instead of waiting for a Wi-Fi wake that power save can lose.
        // Through the relay every ping and its answer are billed frames (2,000 a room a day, review 12-11 #1): one every
        // 5 min. The relay socket keeps itself alive with its own text pings, which the relay answers for free.
        let every: Double = conn.kind == "usb" ? 1 : conn.kind == "relay" ? 300 : 10
        let deadAfter: Double = conn.kind == "relay" ? 3 * every : 30
        t.schedule(deadline: .now() + every, repeating: every)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            if Date().timeIntervalSince(self.lastRx) > deadAfter { return self.close("timeout") }
            self.ping()
        }
        t.resume(); timer = t
    }

    func sealAndWrite(_ plain: Data, control: Bool = false, done: (() -> Void)? = nil) {
        guard var c = tx, !closed, let body = try? c.seal(plain) else { done?(); return }
        tx = c
        writeFrame(body, control: control, done: done)
    }

    /// Thread-safe: hops onto the network queue.
    public func send(_ m: [String: Any]) {
        server.queue.async { self.sealAndWrite(Data([1]) + self.encode(m)) }
    }

    /// `done` fires once the chunk has been handed to the network: the file sender waits for it (back-pressure).
    public func sendChunk(_ id: UInt32, _ data: Data, done: @escaping () -> Void) {
        server.queue.async {
            var be = id.bigEndian
            self.sealAndWrite(Data([2]) + Data(bytes: &be, count: 4) + data, done: done)
        }
    }

    public var isClosed: Bool { stateLock.withLock { closed } }

    public func close(_ why: String) {
        let shouldClose: Bool = stateLock.withLock {
            if closed { return false }
            closed = true
            return true
        }
        guard shouldClose else { return }
        server.queue.async { [self] in
            timer?.cancel()
            conn.cancel()
            linkLog("session closed: \(peerName) — \(why)")
            onClose?(why)
            retainSelf = nil
        }
    }
}
