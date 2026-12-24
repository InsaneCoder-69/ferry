import Foundation
import Network
import CryptoKit

// The keyring over the link (ecosystem plan step 3; LINK-PROTOCOL.md, "Device keyring"):
// - mode "join": a new device asks a member to add it; the member's person confirms with a matching 6-digit number.
// - Mac <-> Mac: a Mac dials the other Macs of its keyring (Bonjour, TXT "id") and they swap lists, so a removal
//   reaches every Mac within seconds; phones carry the list too ("keyring" message), for Macs that can't see each other.
// - KeyringClient runs the connecting side of the handshake in Swift (one Mac dialing another; also the harness).

/// A device asking to join, waiting for the person's answer on this Mac. decide() once; later calls do nothing.
public final class JoinRequest {
    public let id: String, name: String, kind: String
    /// The 6-digit number both screens show.
    public let sas: String
    let decideOnQueue: (Bool) -> Void
    /// The asking device went away or the 2 minutes ran out (on the server queue).
    public var onCancel: (() -> Void)?
    init(id: String, name: String, kind: String, sas: String, decide: @escaping (Bool) -> Void) {
        self.id = id; self.name = name; self.kind = kind; self.sas = sas; self.decideOnQueue = decide
    }
    /// Thread-safe.
    public func decide(_ add: Bool) { decideOnQueue(add) }
}

/// Server-side limits on join requests, so a stranger on the Wi-Fi can't fill the screen with asks:
/// one at a time and at most 5 per 10 minutes. On the server queue only.
struct JoinGate {
    var pending = false
    var times: [Date] = []
    mutating func allow() -> Bool {
        times = times.filter { Date().timeIntervalSince($0) < 600 }
        guard !pending, times.count < 5 else { return false }
        times.append(Date()); pending = true
        return true
    }
}

extension Session {
    /// join_no "why" for a device whose key was removed before: it renews its key and asks again.
    public static let newKeyNeeded = "removed before: new key needed"

    // MARK: join, server side (this Mac vouches)

    func joinHandshake(_ m: [String: Any], hello: Data) {
        guard let kr = server.keyring else { return reject("bad mode") }
        guard let commit = (m["commit"] as? String).flatMap({ Data(base64Encoded: $0) }), commit.count == 32 else { return reject("bad hello") }
        let kind = m["kind"] as? String ?? "phone"
        guard kind == "phone" || kind == "mac" else { return reject("bad hello") }
        guard !kr.selfRemoved else { return reject("this Mac was removed from its Ferry devices") }
        guard server.joinGate.allow() else { return reject("busy: try again in a few minutes") }
        peerKind = kind
        let eph = Curve25519.KeyAgreement.PrivateKey()
        let reply = encode(["v": 1, "id": server.macId, "name": server.macName, "kind": "mac",
                            "ek": eph.publicKey.rawRepresentation.base64EncodedString(), "idk": kr.publicKey.base64EncodedString(),
                            "sk": kr.signPublicKey.base64EncodedString()])
        writeFrame(reply)
        onClose = { [weak server] _ in server?.joinGate.pending = false }
        readFrame { [weak self] b in
            guard let self else { return }
            guard let r = self.json(b), let ekC = (r["ek"] as? String).flatMap({ Data(base64Encoded: $0) }), ekC.count == 32,
                  let idk = (r["idk"] as? String).flatMap({ Data(base64Encoded: $0) }), idk.count == 32,
                  LinkCrypto.equal(KeyringJoin.commit(ek: ekC, idk: idk), commit) else { return self.close("join: keys don't match the commitment") }
            guard let pk = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ekC),
                  let shared = try? eph.sharedSecretFromKeyAgreement(with: pk) else { return self.close("join: bad key") }
            let k = KeyringJoin.keys(dh: shared.withUnsafeBytes { Data($0) }, transcript: hello + reply + b)
            self.tx = FrameCipher(key: k.s2c); self.rx = FrameCipher(key: k.c2s)
            // Its signing key for signed adds, bound by the transcript (an app from before signed adds sends none).
            let sk = (r["sk"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
            guard sk.isEmpty || sk.count == 32 else { return self.close("join: bad signing key") }
            let member = KeyringMember(key: idk, id: self.peerId, name: self.peerName, kind: kind, skey: sk)
            if kr.list.removed.contains(member.fingerprint) {
                // Its old key was removed: it makes a new one and asks again by itself (the person sees one ask).
                self.server.joinGate.pending = false
                linkLog("keyring: \(member.name) asked with a removed key; it will ask again with a new one")
                self.send(["t": "join_no", "why": Self.newKeyNeeded])
                return self.server.queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.close("join: removed key") }
            }
            var settled = false
            var req: JoinRequest?
            let settle: (Bool, String) -> Void = { [weak self] add, why in
                guard let self, !settled else { return }
                settled = true
                self.server.joinGate.pending = false
                if add && !self.closed && kr.add(member) {
                    linkLog("keyring: added \(member.kind) \(member.name) (\(member.id)), key \(member.fingerprint.prefix(8))")
                    self.send(["t": "keyring", "list": kr.list.text])
                    self.send(["t": "join_ok"])
                } else {
                    linkLog("keyring: \(member.name) not added (\(why))")
                    self.send(["t": "join_no", "why": why])
                    if !add { req?.onCancel?() }
                }
                self.server.queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.close("join done") }
            }
            let macName = self.server.macName
            req = JoinRequest(id: member.id, name: member.name, kind: kind, sas: k.sas) { [weak self] add in
                self?.server.queue.async { settle(add, add ? "added" : "declined on \(macName)") }
            }
            self.onClose = { [weak self] _ in
                if !settled { settled = true; self?.server.joinGate.pending = false; req?.onCancel?() }
            }
            self.server.queue.asyncAfter(deadline: .now() + 120) { settle(false, "no answer in 2 minutes") }
            linkLog("keyring: \(kind) \(member.name) asks to join (number \(k.sas))")
            guard let ask = self.server.onJoin, let r = req else { return settle(false, "this Mac can't add devices") }
            ask(r)
            self.readLoop()          // only to notice the asking device leaving; it sends nothing more
        }
    }

    // MARK: Mac <-> Mac, server side

    /// Another Mac of the keyring connected (resume, kind "mac"): swap lists, then close. Never a phone session.
    func servePeerSync(_ kr: Keyring) {
        linkLog("keyring: \(peerName) connected to compare device lists")
        onMessage = { [weak self] m in
            guard let self, m["t"] as? String == "keyring", let t = m["list"] as? String, let l = KeyringList(text: t) else { return }
            if kr.merge(l, from: self.peerId) { linkLog("keyring: updated from \(self.peerName) (version \(kr.list.version))") }
            self.send(["t": "keyring", "list": kr.list.text])
            self.server.onPeerSynced?(self.peerId)
            self.server.queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.close("lists compared") }
        }
        server.queue.asyncAfter(deadline: .now() + 20) { [weak self] in self?.close("peer sync timeout") }
        readLoop()
    }
}

// MARK: - client side

/// The connecting side of the handshake, in Swift: one Mac dialing another, and the harness standing in for a phone.
public final class KeyringClient {
    public enum Outcome: Equatable { case ok(peerId: String), failed(String) }
    let conn: LinkTransport
    let queue: DispatchQueue
    let keyring: Keyring
    var tx: FrameCipher?, rx: FrameCipher?
    var closed = false
    public private(set) var peerId = "", peerName = ""
    public var onMessage: (([String: Any]) -> Void)?
    /// Secrets to try instead of the keyring's (telling a removed Mac it was removed).
    public var secretsFor: ((String) -> [Data])?

    public init(transport: LinkTransport, queue: DispatchQueue, keyring: Keyring) {
        conn = transport; self.queue = queue; self.keyring = keyring
    }

    /// The Mac's reply to a hello; its "stale" frames (RelayTransport.staleFrame, for an old relay session) are skipped.
    func readReply(_ done: @escaping (Data?) -> Void, skipped: Int = 0) {
        readFrame { [weak self] b in
            if let b, b == RelayTransport.staleFrame, skipped < 1000, let self { return self.readReply(done, skipped: skipped + 1) }
            done(b)
        }
    }

    func readFrame(_ done: @escaping (Data?) -> Void) {
        conn.receive(exactly: 4) { [weak self] d, _ in
            guard let self, let d, !self.closed else { return done(nil) }
            let n = d.reduce(0) { $0 << 8 | Int($1) }
            guard n > 0, n <= 2 << 20 else { return done(nil) }
            self.conn.receive(exactly: n) { b, _ in done(b) }
        }
    }
    func writeFrame(_ body: Data) {
        var len = UInt32(body.count).bigEndian
        conn.send(Data(bytes: &len, count: 4) + body) { _ in }
    }
    func encode(_ o: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data() }
    func json(_ d: Data?) -> [String: Any]? { d.flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] } }

    public func send(_ m: [String: Any]) {
        queue.async { [self] in
            guard var c = tx, !closed, let body = try? c.seal(Data([1]) + encode(m)) else { return }
            tx = c; writeFrame(body)
        }
    }
    /// Also lets go of onMessage, which holds this client alive while it waits.
    public func close() { queue.async { [self] in if !closed { closed = true; conn.cancel() }; onMessage = nil } }
    public var isClosed: Bool { closed }

    /// Reads messages until the link ends; answers pings.
    public func readLoop(_ ended: @escaping () -> Void) {
        readFrame { [weak self] b in
            guard let self else { return }
            guard let b, var r = self.rx, let p = try? r.open(b) else { self.closed = true; self.conn.cancel(); return ended() }
            self.rx = r
            if p.first == 1, let m = self.json(p.dropFirst()) {
                if m["t"] as? String == "ping" { self.send(["t": "pong", "seq": m["seq"] ?? 0]) } else { self.onMessage?(m) }
            }
            self.readLoop(ended)
        }
    }

    /// Resume mode with whichever of this device's secrets for the server checks out (code-pairing LT or keyring).
    /// kind nil sends a hello without "kind", as phone apps from before the keyring do.
    public func resume(kind: String?, _ doneOnce: @escaping (Outcome) -> Void) {
        var told = false
        let done: (Outcome) -> Void = { o in if !told { told = true; doneOnce(o) } }
        queue.async { [self] in
            conn.start(queue: queue) { [weak self] why in if let self, !self.closed { self.closed = true; done(.failed(why)) } }
            let eph = Curve25519.KeyAgreement.PrivateKey(), ek = eph.publicKey.rawRepresentation
            var hello: [String: Any] = ["v": 1, "mode": "resume", "id": keyring.selfId, "name": keyring.selfName, "ek": ek.base64EncodedString()]
            if let kind { hello["kind"] = kind }
            writeFrame(encode(hello))
            readReply { [self] b in
                guard let r = json(b) else { close(); return done(.failed("no answer")) }
                if let e = r["err"] as? String { close(); return done(.failed(e)) }
                guard let id = r["id"] as? String, let ekS = (r["ek"] as? String).flatMap({ Data(base64Encoded: $0) }),
                      let auth = (r["auth"] as? String).flatMap({ Data(base64Encoded: $0) }),
                      let pk = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ekS),
                      let sh = try? eph.sharedSecretFromKeyAgreement(with: pk) else { close(); return done(.failed("bad answer")) }
                let dh = sh.withUnsafeBytes { Data($0) }, t = ek + ekS
                guard let ikm = (secretsFor ?? keyring.secrets)(id).map({ $0 + dh })
                        .first(where: { LinkCrypto.equal(LinkCrypto.hmac(LinkCrypto.hkdf($0, "auth"), "mac", t), auth) }) else {
                    close(); return done(.failed("server failed authentication"))
                }
                writeFrame(encode(["auth": LinkCrypto.hmac(LinkCrypto.hkdf(ikm, "auth"), "phone", t).base64EncodedString()]))
                tx = FrameCipher(key: LinkCrypto.hkdf(ikm, "p2m")); rx = FrameCipher(key: LinkCrypto.hkdf(ikm, "m2p"))
                peerId = id; peerName = r["name"] as? String ?? ""
                done(.ok(peerId: id))
            }
        }
    }

    /// Mac <-> Mac: resume as a Mac, swap lists, close. done(.ok) once the other side's list is merged here.
    public func sync(_ done: @escaping (Outcome) -> Void) {
        var finished = false
        let finish: (Outcome) -> Void = { o in if !finished { finished = true; done(o) } }
        resume(kind: "mac") { [self] o in
            guard case .ok(let id) = o else { return finish(o) }
            onMessage = { [self] m in
                guard m["t"] as? String == "keyring", let t = m["list"] as? String, let l = KeyringList(text: t) else { return }
                if keyring.merge(l, from: id) { linkLog("keyring: updated from \(peerName) (version \(keyring.list.version))") }
                close(); finish(.ok(peerId: id))
            }
            send(["t": "keyring", "list": keyring.list.text])
            readLoop { finish(.failed("closed before the lists were compared")) }
        }
    }

    /// Joins the keyring of the device at the other end. onNumber shows the number to compare (on this client's queue);
    /// done(.ok) once that device added this one and its list is merged here.
    public func join(kind: String, onNumber: @escaping (_ sas: String, _ peerName: String) -> Void, _ done: @escaping (Outcome) -> Void) {
        var finished = false
        let finish: (Outcome) -> Void = { [weak self] o in if !finished { finished = true; self?.close(); done(o) } }
        queue.async { [self] in
            conn.start(queue: queue) { why in finish(.failed(why)) }
            let eph = Curve25519.KeyAgreement.PrivateKey(), ek = eph.publicKey.rawRepresentation
            let hello = encode(["v": 1, "mode": "join", "id": keyring.selfId, "name": keyring.selfName, "kind": kind,
                                "commit": KeyringJoin.commit(ek: ek, idk: keyring.publicKey).base64EncodedString()])
            writeFrame(hello)
            readReply { [self] b in
                guard let b, let r = json(b) else { return finish(.failed("no answer")) }
                if let e = r["err"] as? String { return finish(.failed(e)) }
                guard let id = r["id"] as? String, let ekS = (r["ek"] as? String).flatMap({ Data(base64Encoded: $0) }),
                      let idkS = (r["idk"] as? String).flatMap({ Data(base64Encoded: $0) }), idkS.count == 32,
                      let pk = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: ekS),
                      let sh = try? eph.sharedSecretFromKeyAgreement(with: pk) else { return finish(.failed("bad answer")) }
                let skS = (r["sk"] as? String).flatMap { Data(base64Encoded: $0) } ?? Data()
                guard skS.isEmpty || skS.count == 32 else { return finish(.failed("bad answer")) }
                let reveal = encode(["ek": ek.base64EncodedString(), "idk": keyring.publicKey.base64EncodedString(),
                                     "sk": keyring.signPublicKey.base64EncodedString()])
                writeFrame(reveal)
                let k = KeyringJoin.keys(dh: sh.withUnsafeBytes { Data($0) }, transcript: hello + b + reveal)
                tx = FrameCipher(key: k.c2s); rx = FrameCipher(key: k.s2c)
                peerId = id; peerName = r["name"] as? String ?? "Mac"
                let voucherKey = idkS
                onNumber(k.sas, peerName)
                var got: KeyringList?
                onMessage = { [self] m in
                    switch m["t"] as? String {
                    case "keyring": got = (m["list"] as? String).flatMap { KeyringList(text: $0) }
                    case "join_ok":
                        // The list must hold both of us with the keys this handshake saw; anything else is refused.
                        guard let l = got, l.member(id: keyring.selfId)?.key == keyring.publicKey, l.member(id: id)?.key == voucherKey,
                              l.member(id: id)?.skey == skS else {
                            return finish(.failed("the list from \(peerName) doesn't match this handshake"))
                        }
                        keyring.merge(l)
                        keyring.vouch(id: id)   // this device's person compared the number too: it signs the voucher's add
                        finish(.ok(peerId: id))
                    case "join_no": finish(.failed(m["why"] as? String ?? "declined"))
                    default: break
                    }
                }
                readLoop { [self] in finish(.failed("\(peerName) closed the connection")) }
            }
        }
    }
}

// MARK: - Mac <-> Mac dialer

/// Keeps the Macs of the keyring in step: browses Bonjour for _ferrylink._tcp (each Ferry Mac puts its id in TXT "id"),
/// and dials every other Mac member whose list may differ from ours, now and every 15 s until it has compared lists
/// since our last change. Only runs while the keyring has another Mac, or while this Mac looks for one to join.
public final class KeyringSync {
    let keyring: Keyring
    let queue = DispatchQueue(label: "ferrylink.keyring")
    private var browser: NWBrowser?
    private var timer: DispatchSourceTimer?
    /// Ferry Macs seen on the network: id -> (name, endpoint). On the sync queue.
    private var seen: [String: (name: String, endpoint: NWEndpoint)] = [:]
    /// The list digest both sides had when we last compared with each Mac. On the sync queue.
    private var compared: [String: String] = [:]
    private var dialing: Set<String> = []
    private var lastFail: [String: String] = [:]
    /// Looking for Macs to join (the join menu), so browse even with no other Mac in the keyring.
    public var browsingForJoin = false { didSet { kick() } }

    public init(keyring: Keyring) { self.keyring = keyring }

    /// Ferry Macs on this network that are not in this keyring (for joining one).
    public func strangers(_ done: @escaping ([(id: String, name: String, endpoint: NWEndpoint)]) -> Void) {
        queue.async { [self] in
            let l = keyring.list
            done(seen.filter { l.member(id: $0.key) == nil && $0.key != keyring.selfId }
                .map { (id: $0.key, name: $0.value.name, endpoint: $0.value.endpoint) }.sorted { $0.name < $1.name })
        }
    }

    /// A peer Mac just compared lists with us (it dialed in): no need to dial it.
    public func compared(with id: String) { queue.async { [self] in compared[id] = keyring.list.digest } }

    public func describe(_ done: @escaping ([String]) -> Void) {
        queue.async { [self] in
            let others = keyring.list.live.filter { $0.kind == "mac" && $0.id != keyring.selfId }
            done(others.map { m in
                "  sync with mac \(m.name): " + (seen[m.id] == nil ? "not seen on this network" : "seen") + ", "
                    + (compared[m.id] == keyring.list.digest ? "same list" : "not compared since the last change")
                    + (lastFail[m.id].map { " (last try: \($0))" } ?? "")
            } + ["  browsing: \(browser != nil)"])
        }
    }

    /// Check now (after a change, and from the 15 s timer).
    public func kick() {
        queue.async { [self] in
            let digest = keyring.list.digest
            // A removed Mac stops comparing lists; the others are refusing it anyway.
            let me = keyring.selfRemoved
            let others = me ? [] : keyring.list.live.filter { $0.kind == "mac" && $0.id != keyring.selfId }
            // A Mac that was just removed is told once (as long as it is reachable), so it lets go of its phones too.
            let farewell = me ? [] : keyring.removedMacs.filter { compared[$0.id] != digest }
            let want = !others.isEmpty || !farewell.isEmpty || browsingForJoin
            if want && browser == nil { startBrowsing() } else if !want && browser != nil { stopBrowsing() }
            for m in others + farewell where compared[m.id] != digest && !dialing.contains(m.id) {
                guard let ep = seen[m.id]?.endpoint else { continue }
                dialing.insert(m.id)
                let c = KeyringClient(transport: NWTransport(NWConnection(to: ep, using: Self.tcp())), queue: queue, keyring: keyring)
                if keyring.list.member(id: m.id) == nil { c.secretsFor = keyring.farewellSecrets }
                var finished = false
                let timeout = DispatchWorkItem { [weak self, weak c] in
                    guard let self, !finished else { return }
                    finished = true
                    c?.close()
                    self.dialing.remove(m.id)
                    if self.lastFail[m.id] != "timeout" { linkLog("keyring: couldn't compare lists with \(m.name): timeout") }
                    self.lastFail[m.id] = "timeout"
                }
                queue.asyncAfter(deadline: .now() + 10, execute: timeout)
                c.sync { [self] o in
                    queue.async { [self] in
                        guard !finished else { return }
                        finished = true
                        timeout.cancel()
                        dialing.remove(m.id)
                        switch o {
                        case .ok: compared[m.id] = keyring.list.digest; lastFail[m.id] = nil
                            linkLog("keyring: compared lists with \(m.name)")
                        case .failed(let why):
                            if lastFail[m.id] != why { linkLog("keyring: couldn't compare lists with \(m.name): \(why)") }
                            lastFail[m.id] = why
                        }
                    }
                }
            }
        }
    }

    static func tcp() -> NWParameters {
        let t = NWProtocolTCP.Options(); t.connectionTimeout = 5
        return NWParameters(tls: nil, tcp: t)
    }

    private func startBrowsing() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_ferrylink._tcp", domain: nil), using: NWParameters())
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var s: [String: (name: String, endpoint: NWEndpoint)] = [:]
            for r in results {
                guard case .bonjour(let txt) = r.metadata, let id = txt["id"], id != self.keyring.selfId else { continue }
                var name = "Mac"
                if case .service(let n, _, _, _) = r.endpoint { name = n }
                s[id] = (name: name, endpoint: r.endpoint)
            }
            self.seen = s
            self.kick()
        }
        b.start(queue: queue)
        browser = b
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 15, repeating: 15)
        t.setEventHandler { [weak self] in self?.kick() }
        t.resume(); timer = t
    }

    private func stopBrowsing() {
        browser?.cancel(); browser = nil
        timer?.cancel(); timer = nil
        seen = [:]
    }

    /// Joins the keyring of a Ferry Mac found on the network. close() on the result gives up.
    @discardableResult
    public func join(_ endpoint: NWEndpoint, onNumber: @escaping (String, String) -> Void, _ done: @escaping (KeyringClient.Outcome) -> Void) -> KeyringClient {
        let c = KeyringClient(transport: NWTransport(NWConnection(to: endpoint, using: Self.tcp())), queue: queue, keyring: keyring)
        c.join(kind: "mac", onNumber: onNumber) { [self] o in
            if case .ok(let id) = o { queue.async { [self] in compared[id] = keyring.list.digest } }
            done(o)
        }
        return c
    }
}

// MARK: - in-memory transport (tests)

/// Two connected in-memory byte pipes, for driving a Session and a KeyringClient in one process (ferry-harness).
public final class PipeTransport: LinkTransport {
    public let kind = "test"
    public var host: String? { nil }
    weak var peer: PipeTransport?
    private var buf = Data()
    private var waiting: (n: Int, cb: (Data?, String?) -> Void)?
    private var queue: DispatchQueue?
    private var onFail: ((String) -> Void)?
    private var dead = false
    private let lock = NSLock()

    public static func pair() -> (PipeTransport, PipeTransport) {
        let a = PipeTransport(), b = PipeTransport(); a.peer = b; b.peer = a; return (a, b)
    }
    public func start(queue: DispatchQueue, onFail: @escaping (String) -> Void) {
        lock.withLock { self.queue = queue; self.onFail = onFail }
        pump()
    }
    public func receive(exactly n: Int, _ cb: @escaping (Data?, String?) -> Void) {
        let deadNow: Bool = lock.withLock { if dead && buf.count < n { return true }; waiting = (n, cb); return false }
        if deadNow { return cb(nil, "eof") }
        pump()
    }
    public func send(_ d: Data, done: @escaping (String?) -> Void) {
        guard let p = peer, !lock.withLock({ dead }) else { return done("closed") }
        p.lock.withLock { p.buf.append(d) }
        p.pump()
        done(nil)
    }
    public func cancel() {
        let first: Bool = lock.withLock { let f = !dead; dead = true; return f }
        guard first else { return }
        fail("cancelled")
        peer?.peerGone()
    }
    func peerGone() {
        let first: Bool = lock.withLock { let f = !dead; dead = true; return f }
        if first { fail("eof") }
    }
    private func fail(_ why: String) {
        let (q, w, f): (DispatchQueue?, ((Data?, String?) -> Void)?, ((String) -> Void)?) = lock.withLock {
            defer { waiting = nil; onFail = nil }
            return (queue, waiting?.cb, onFail)
        }
        q?.async { w?(nil, why); f?(why) }
    }
    private func pump() {
        let out: (DispatchQueue, (Data?, String?) -> Void, Data)? = lock.withLock {
            guard let q = queue, let w = waiting, buf.count >= w.n else { return nil }
            let d = Data(buf.prefix(w.n)); buf = Data(buf.dropFirst(w.n)); waiting = nil
            return (q, w.cb, d)
        }
        if let (q, cb, d) = out { q.async { cb(d, nil) } }
    }
}
