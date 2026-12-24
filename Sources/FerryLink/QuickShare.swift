import AppKit
import CommonCrypto
import CryptoKit
import Network
import UniformTypeIdentifiers
import UserNotifications
import LinkCore

// Quick Share (Nearby Share) receive over the LAN: Android phones see the Mac in their Quick Share sheet and can send
// files, text and links to it, with no app on the phone. Protocol as documented by NearDrop (github.com/grishka/NearDrop,
// Unlicense): mDNS advert, UKEY2 (P-256) handshake, SecureMessage (AES-256-CBC + HMAC-SHA256), payload frames.
// Written against CryptoKit/CommonCrypto with a minimal protobuf codec, so Ferry gains no dependencies.

// MARK: - Minimal protobuf

struct PBWriter {
    private(set) var data = Data()
    mutating func varint(_ f: Int, _ v: UInt64) { key(f, 0); put(v) }
    mutating func int(_ f: Int, _ v: Int64) { varint(f, UInt64(bitPattern: v)) }
    mutating func bool(_ f: Int, _ v: Bool) { varint(f, v ? 1 : 0) }
    mutating func bytes(_ f: Int, _ d: Data) { key(f, 2); put(UInt64(d.count)); data.append(d) }
    mutating func string(_ f: Int, _ s: String) { bytes(f, Data(s.utf8)) }
    mutating func msg(_ f: Int, _ build: (inout PBWriter) -> Void) { var w = PBWriter(); build(&w); bytes(f, w.data) }
    private mutating func key(_ f: Int, _ wt: Int) { put(UInt64(f << 3 | wt)) }
    private mutating func put(_ v: UInt64) { var v = v; while v >= 0x80 { data.append(UInt8(v & 0x7F) | 0x80); v >>= 7 }; data.append(UInt8(v)) }
    static func build(_ b: (inout PBWriter) -> Void) -> Data { var w = PBWriter(); b(&w); return w.data }
    static func concat(_ w: PBWriter, _ d: Data) -> PBWriter { var n = w; n.data.append(d); return n }
}

struct PBMessage {
    enum Value { case int(UInt64), bytes(Data) }
    private(set) var fields: [Int: [Value]] = [:]

    init?(_ d: Data) {
        let b = [UInt8](d); var i = 0
        func varint() -> UInt64? {
            var v: UInt64 = 0, s: UInt64 = 0
            while i < b.count { let x = b[i]; i += 1; v |= UInt64(x & 0x7F) << s; if x < 0x80 { return v }; s += 7; if s > 63 { return nil } }
            return nil
        }
        while i < b.count {
            guard let k = varint() else { return nil }
            let f = Int(k >> 3)
            switch k & 7 {
            case 0: guard let v = varint() else { return nil }; fields[f, default: []].append(.int(v))
            case 1: guard i + 8 <= b.count else { return nil }; i += 8
            case 2: guard let n = varint(), i + Int(n) <= b.count else { return nil }
                    fields[f, default: []].append(.bytes(Data(b[i..<(i + Int(n))]))); i += Int(n)
            case 5: guard i + 4 <= b.count else { return nil }; i += 4
            default: return nil
            }
        }
    }
    func int(_ f: Int) -> Int64? { if case .int(let v)? = fields[f]?.last { return Int64(bitPattern: v) }; return nil }
    func bytes(_ f: Int) -> Data? { if case .bytes(let v)? = fields[f]?.last { return v }; return nil }
    func string(_ f: Int) -> String? { bytes(f).flatMap { String(data: $0, encoding: .utf8) } }
    func msg(_ f: Int) -> PBMessage? { bytes(f).flatMap { PBMessage($0) } }
    func msgs(_ f: Int) -> [PBMessage] { (fields[f] ?? []).compactMap { if case .bytes(let d) = $0 { return PBMessage(d) }; return nil } }
}

// MARK: - Advertiser

/// Listens for Quick Share senders and advertises the Mac as a laptop named after the Mac.
final class QuickShareReceiver {
    let queue = DispatchQueue(label: "ferry.quickshare")
    private var listener: NWListener?
    private var connections: [String: QuickShareConnection] = [:]
    var serviceName: String { Data([0x23] + endpointId + [0xFC, 0x9F, 0x5E, 0, 0]).base64URL }
    let endpointId: [UInt8] = (0..<4).map { _ in UInt8("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8.randomElement()!) }
    static var endpointInfo: Data {
        var info = Data([3 << 1])                                  // device type 3 = laptop, visible
        info.append(Data((0..<16).map { _ in UInt8.random(in: 0...255) }))
        let rawName = (Host.current().localizedName ?? "Mac")
        var mac: [UInt8] = []
        for ch in rawName {
            let bytes = Array(String(ch).utf8)
            if mac.count + bytes.count > 255 { break }
            mac.append(contentsOf: bytes)
        }
        info.append(UInt8(mac.count)); info.append(contentsOf: mac)
        return info
    }

    /// Sends files (or one piece of text) to an Android phone that is in Quick Share receive mode.
    /// onPin reports the PIN to show (it must match the phone's); onDone gets nil on success or an error message.
    func send(to endpoint: NWEndpoint, files: [URL], text: String?, onPin: @escaping (String) -> Void,
              onProgress: @escaping (Double) -> Void, onDone: @escaping (String?) -> Void) {
        queue.async {
            let id = UUID().uuidString
            let qc = QuickShareConnection(NWConnection(to: endpoint, using: .tcp), id: id, owner: self)
            qc.outgoing = files; qc.outgoingText = text
            qc.clientPin = { p in DispatchQueue.main.async { onPin(p) } }
            qc.clientProgress = { p in DispatchQueue.main.async { onProgress(p) } }
            qc.clientDone = { e in DispatchQueue.main.async { onDone(e) } }
            self.connections[id] = qc
            qc.start()
        }
    }
    /// Asks the user (main thread). Called with a summary; answer with `respond(id, accept)`.
    var onAsk: ((_ id: String, _ from: String, _ summary: String, _ pin: String) -> Void)?
    var onDone: ((_ id: String, _ files: [URL], _ text: String?, _ error: String?) -> Void)?

    func start() {
        guard listener == nil else { return }
        do {
            let l = try NWListener(using: .tcp)
            let name = serviceName
            let info = Self.endpointInfo
            l.service = NWListener.Service(name: name, type: "_FC9F5ED42C8A._tcp", domain: nil, txtRecord: NWTXTRecord(["n": info.base64URL]))
            l.stateUpdateHandler = { linkLog("quick share: listener \($0)") }
            l.newConnectionHandler = { [weak self] c in
                guard let self else { return }
                let id = UUID().uuidString
                let qc = QuickShareConnection(c, id: id, owner: self)
                self.connections[id] = qc
                qc.start()
            }
            l.start(queue: queue)
            listener = l
        } catch { linkLog("quick share: listen failed \(error)") }
    }

    func stop() { listener?.cancel(); listener = nil }
    /// Cancel all: every Quick Share transfer, both ways.
    func cancelAll() { queue.async { for c in self.connections.values { c.cancelByPerson() } } }

    func respond(_ id: String, accept: Bool) { queue.async { self.connections[id]?.consent(accept) } }

    fileprivate func finished(_ c: QuickShareConnection, files: [URL], text: String?, error: String?) {
        connections[c.id] = nil
        if let done = c.clientDone { return done(error) }
        DispatchQueue.main.async { self.onDone?(c.id, files, text, error) }
    }

    fileprivate func ask(_ c: QuickShareConnection, from: String, summary: String, pin: String) {
        DispatchQueue.main.async { self.onAsk?(c.id, from, summary, pin) }
    }
}

// MARK: - One incoming transfer

final class QuickShareConnection {
    enum State { case initial, gotRequest, sentServerInit, gotFinish, secure, waitingConsent, receiving, done,
                 sentClientInit, sentClientFinish, sentIntroduction, sending }
    // Client (sending) role
    var outgoing: [URL] = [], outgoingText: String?
    var clientPin: ((String) -> Void)?, clientProgress: ((Double) -> Void)?, clientDone: ((String?) -> Void)?
    private var isClient: Bool { clientDone != nil }
    private var clientFinishRaw = Data()
    private struct Outgoing { let url: URL; let pid: Int64; let size: Int64; var handle: FileHandle? }
    private var sendQueue: [Outgoing] = []
    private var textPid: Int64 = 0
    private var totalOut: Int64 = 0, sentOut: Int64 = 0
    let conn: NWConnection, id: String
    unowned let owner: QuickShareReceiver
    private var state = State.initial
    private var peerName = "Android"
    private var clientInitRaw = Data(), serverInitRaw = Data(), commitment = Data()
    private let key = P256.KeyAgreement.PrivateKey()
    private var encKey = Data(), decKey = Data(), sendMac = SymmetricKey(size: .bits256), recvMac = SymmetricKey(size: .bits256)
    private var sendSeq: Int32 = 0, recvSeq: Int32 = 0
    private var pin = ""
    private var buffers: [Int64: Data] = [:]
    private struct Incoming { let url: URL; let size: Int64; var handle: FileHandle?; var got: Int64 }
    private var files: [Int64: Incoming] = [:]
    private var finishedFiles: [URL] = []
    private var textPayload: (id: Int64, isURL: Bool)?
    private var receivedText: String?
    private var keepAlive: DispatchSourceTimer?
    private var closed = false
    private var finishError: String?

    init(_ c: NWConnection, id: String, owner: QuickShareReceiver) { conn = c; self.id = id; self.owner = owner }

    func start() {
        conn.stateUpdateHandler = { [weak self] s in
            if case .failed(let e) = s { self?.close("failed: \(e)") }
        }
        if isClient {
            conn.stateUpdateHandler = { [weak self] s in
                guard let self else { return }
                switch s {
                case .ready: self.clientHello()
                case .failed(let e): self.close("failed: \(e)")
                case .waiting(let e): self.close("can't reach the phone: \(e)")
                default: break
                }
            }
        }
        conn.start(queue: owner.queue)
        read()
        let t = DispatchSource.makeTimerSource(queue: owner.queue)
        t.schedule(deadline: .now() + 10, repeating: 10)
        t.setEventHandler { [weak self] in self?.sendKeepAlive(ack: false) }
        t.resume(); keepAlive = t
    }

    // MARK: framing

    private func read() {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] d, _, eof, _ in
            guard let self, !self.closed else { return }
            guard let d, d.count == 4 else { return self.close(eof ? "peer closed" : "read error") }
            let n = Int(d[d.startIndex]) << 24 | Int(d[d.startIndex + 1]) << 16 | Int(d[d.startIndex + 2]) << 8 | Int(d[d.startIndex + 3])
            guard n > 0, n < 5 << 20 else { return self.close("bad frame length \(n)") }
            self.conn.receive(minimumIncompleteLength: n, maximumLength: n) { b, _, _, _ in
                guard let b, b.count == n else { return self.close("short frame") }
                do { try self.handle(Data(b)) } catch { return self.close("protocol: \(error)") }
                if !self.closed { self.read() }
            }
        }
    }

    private func send(_ d: Data, then: (() -> Void)? = nil) {
        var n = UInt32(d.count).bigEndian
        conn.send(content: Data(bytes: &n, count: 4) + d, completion: .contentProcessed { [weak self] e in
            guard let self else { return }
            if let e {
                self.owner.queue.async { self.close("send failed: \(e.localizedDescription)") }
                return
            }
            if let then { self.owner.queue.async(execute: then) }
        })
    }

    // MARK: client role (Mac sends to a phone)

    private func clientHello() {
        let info = QuickShareReceiver.endpointInfo
        send(PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 1); v.msg(2) { r in
            r.string(1, String(decoding: owner.endpointId, as: UTF8.self))
            r.string(2, Host.current().localizedName ?? "Mac")
            r.bytes(6, info)
            r.varint(5, 5)                                              // mediums: WIFI_LAN
        } } })
        let raw = key.publicKey.x963Representation
        let x = Data([0]) + raw[1..<33], y = Data([0]) + raw[33..<65]
        let pub = PBWriter.build { w in w.varint(1, 1); w.msg(2) { $0.bytes(1, x); $0.bytes(2, y) } }
        clientFinishRaw = PBWriter.build { w in w.varint(1, 4); w.msg(2) { $0.bytes(1, pub) } }
        let commit = Data(SHA512.hash(data: clientFinishRaw))
        let ci = PBWriter.build { w in
            w.int(1, 1); w.bytes(2, Data((0..<32).map { _ in UInt8.random(in: 0...255) }))
            w.msg(3) { $0.varint(1, 100); $0.bytes(2, commit) }
            w.string(4, "AES_256_CBC-HMAC_SHA256")
        }
        clientInitRaw = PBWriter.build { w in w.varint(1, 2); w.bytes(2, ci) }
        send(clientInitRaw)
        state = .sentClientInit
    }

    private func clientIntroduction() throws {
        var v1 = PBWriter()
        v1.varint(1, 1)
        if let t = outgoingText {
            textPid = Int64.random(in: 1...Int64.max)
            let isURL = URL(string: t)?.scheme?.hasPrefix("http") == true
            v1.msg(2) { i in i.msg(2) { m in
                m.string(2, isURL ? (URL(string: t)?.host ?? "Link") : String(t.prefix(40)))
                m.varint(3, isURL ? 2 : 1); m.int(4, textPid); m.int(5, Int64(t.utf8.count)) } }
        } else {
            var metas: [Data] = []
            for url in outgoing {
                let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                let pid = Int64.random(in: 1...Int64.max)
                sendQueue.append(Outgoing(url: url, pid: pid, size: size, handle: nil))
                totalOut += size
                let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                let type: UInt64 = mime.hasPrefix("image/") ? 1 : mime.hasPrefix("video/") ? 2 : mime.hasPrefix("audio/") ? 4
                    : url.pathExtension.lowercased() == "apk" ? 3 : 0
                metas.append(PBWriter.build { m in
                    m.string(1, url.lastPathComponent.replacingOccurrences(of: "[\\/\\\\?%*:|\"<>=]", with: "_", options: .regularExpression))
                    m.varint(2, type); m.int(3, pid); m.int(4, size); m.string(5, mime) })
            }
            v1.msg(2) { i in for m in metas { i.bytes(1, m) } }
        }
        let body = v1.data
        sendSharing { $0 = Self.raw(body) }
        state = .sentIntroduction
    }

    /// Lets sendSharing take pre-built V1Frame bytes.
    private static func raw(_ d: Data) -> PBWriter { var w = PBWriter(); w.appendRaw(d); return w }

    private func sendBytesPayload(_ pid: Int64, _ body: Data) {
        for last in [false, true] {
            sendOffline(PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 3); v.msg(4) { p in
                p.varint(1, 1)
                p.msg(2) { h in h.int(1, pid); h.varint(2, 1); h.int(3, Int64(body.count)); h.bool(4, false) }
                p.msg(3) { c in c.int(1, last ? 1 : 0); c.int(2, last ? Int64(body.count) : 0); if !last { c.bytes(3, body) } } } } })
        }
    }

    private func sendNextChunk() {
        guard !closed else { return }
        guard var f = sendQueue.first else {
            clientProgress?(1)
            state = .done
            return disconnect()
        }
        if f.handle == nil {
            guard let h = try? FileHandle(forReadingFrom: f.url) else {
                finishError = "couldn't read \(f.url.lastPathComponent)"
                return disconnect()
            }
            f.handle = h
            sendQueue[0] = f
        }
        guard let h = f.handle else { return disconnect() }
        let chunk = (try? h.read(upToCount: 512 * 1024)) ?? Data()
        let offset = Int64((try? h.offset()) ?? 0) - Int64(chunk.count)
        let last = offset + Int64(chunk.count) >= f.size
        sentOut += Int64(chunk.count)
        clientProgress?(totalOut > 0 ? Double(sentOut) / Double(totalOut) : 1)
        func frame(_ off: Int64, _ flags: Int64, _ body: Data?) -> Data {
            PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 3); v.msg(4) { p in
                p.varint(1, 1)
                p.msg(2) { h in h.int(1, f.pid); h.varint(2, 2); h.int(3, f.size); h.bool(4, false) }
                p.msg(3) { c in c.int(1, flags); c.int(2, off); if let body { c.bytes(3, body) } } } } }
        }
        if !chunk.isEmpty { sendOffline(frame(offset, 0, chunk), then: last ? nil : { [weak self] in self?.sendNextChunk() }) }
        if last || chunk.isEmpty {
            try? h.close()
            sendQueue.removeFirst()
            sendOffline(frame(f.size, 1, nil)) { [weak self] in self?.sendNextChunk() }
            linkLog("quick share: sent \(f.url.lastPathComponent) (\(f.size) bytes)")
        }
    }

    struct Err: Error, CustomStringConvertible { let description: String; init(_ s: String) { description = s } }

    // MARK: state machine

    private func handle(_ d: Data) throws {
        switch state {
        case .sentClientInit:
            serverInitRaw = d
            guard let m = PBMessage(d), m.int(1) == 3, let si = m.msg(2), si.int(1) == 1, si.int(3) == 100,
                  let pk = si.msg(4), let ec = pk.msg(2), let x = ec.bytes(1), let y = ec.bytes(2) else { throw Err("bad server init") }
            let peer = try P256.KeyAgreement.PublicKey(x963Representation: Data([4]) + (try pad32(x)) + (try pad32(y)))
            let shared = try key.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
            deriveKeys(dhs: shared)
            clientPin?(pin)
            send(clientFinishRaw)
            send(PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 2)
                v.msg(3) { r in r.int(1, 0); r.varint(3, 1); r.msg(4) { $0.varint(1, 4) } } } })
            state = .sentClientFinish
        case .sentClientFinish:
            guard let v1 = PBMessage(d)?.msg(2), v1.int(1) == 2 else { throw Err("expected connection response") }
            guard v1.msg(3)?.int(3) == 1 else { throw Err("the phone refused the connection") }
            state = .secure
            sendSharing { v in v.varint(1, 3); v.msg(4) { p in
                p.bytes(1, Data((0..<72).map { _ in UInt8.random(in: 0...255) }))
                p.bytes(2, Data((0..<6).map { _ in UInt8.random(in: 0...255) })) } }
        case .initial:
            guard let v1 = PBMessage(d)?.msg(2), v1.int(1) == 1, let info = v1.msg(2)?.bytes(6), info.count > 17 else { throw Err("expected connection request") }
            let b = [UInt8](info), n = Int(b[17])
            if b.count >= 18 + n { peerName = String(decoding: b[18..<(18 + n)], as: UTF8.self) }
            state = .gotRequest
        case .gotRequest:
            clientInitRaw = d
            guard let m = PBMessage(d), m.int(1) == 2, let ci = m.msg(2) else { throw Err("expected UKEY2 client init") }
            guard ci.int(1) == 1, ci.bytes(2)?.count == 32 else { throw Err("bad client init") }
            guard let c = ci.msgs(3).first(where: { $0.int(1) == 100 }), let com = c.bytes(2) else { throw Err("no P256_SHA512 commitment") }
            guard ci.string(4) == "AES_256_CBC-HMAC_SHA256" else { throw Err("unsupported next protocol") }
            commitment = com
            let raw = key.publicKey.x963Representation      // 04 ‖ X ‖ Y
            let x = Data([0]) + raw[1..<33], y = Data([0]) + raw[33..<65]   // signed big-endian, as Java's BigInteger writes them
            let pub = PBWriter.build { w in w.varint(1, 1); w.msg(2) { $0.bytes(1, x); $0.bytes(2, y) } }
            let si = PBWriter.build { w in w.int(1, 1); w.bytes(2, Data((0..<32).map { _ in UInt8.random(in: 0...255) })); w.varint(3, 100); w.bytes(4, pub) }
            serverInitRaw = PBWriter.build { w in w.varint(1, 3); w.bytes(2, si) }
            send(serverInitRaw)
            state = .sentServerInit
        case .sentServerInit:
            guard !commitment.isEmpty, Self.ctEqual(Data(SHA512.hash(data: d)), commitment) else { throw Err("client finish does not match its commitment") }
            guard let m = PBMessage(d), m.int(1) == 4, let pk = m.msg(2)?.msg(1), let ec = pk.msg(2),
                  let x = ec.bytes(1), let y = ec.bytes(2) else { throw Err("bad client finish") }
            let peer = try P256.KeyAgreement.PublicKey(x963Representation: Data([4]) + (try pad32(x)) + (try pad32(y)))
            let shared = try key.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
            deriveKeys(dhs: shared)
            state = .gotFinish
        case .gotFinish:
            guard let v1 = PBMessage(d)?.msg(2), v1.int(1) == 2 else { throw Err("expected connection response") }
            send(PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 2)
                v.msg(3) { r in r.int(1, 0); r.varint(3, 1); r.msg(4) { $0.varint(1, 4) } } } })   // ACCEPT, os = APPLE
            state = .secure
            sendSharing { v in v.varint(1, 3); v.msg(4) { p in
                p.bytes(1, Data((0..<72).map { _ in UInt8.random(in: 0...255) }))
                p.bytes(2, Data((0..<6).map { _ in UInt8.random(in: 0...255) })) } }
        default:
            try decrypt(d)
        }
    }

    private func pad32(_ d: Data) throws -> Data {
        if d.count == 32 { return d }
        if d.count == 33, d[d.startIndex] == 0 { return Data(d.dropFirst()) }
        guard d.count < 32 else { throw Err("invalid EC coordinate length \(d.count)") }
        return Data(count: 32 - d.count) + d
    }

    private func deriveKeys(dhs: Data) {
        let secret = SymmetricKey(data: SHA256.hash(data: dhs))
        let info = clientInitRaw + serverInitRaw
        let auth = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data("UKEY2 v1 auth".utf8), info: info, outputByteCount: 32)
        let next = HKDF<SHA256>.deriveKey(inputKeyMaterial: secret, salt: Data("UKEY2 v1 next".utf8), info: info, outputByteCount: 32)
        pin = Self.pin(auth.withUnsafeBytes { [UInt8]($0) })
        let d2dSalt = Data(SHA256.hash(data: Data("D2D".utf8)))
        let client = HKDF<SHA256>.deriveKey(inputKeyMaterial: next, salt: d2dSalt, info: Data("client".utf8), outputByteCount: 32)
        let server = HKDF<SHA256>.deriveKey(inputKeyMaterial: next, salt: d2dSalt, info: Data("server".utf8), outputByteCount: 32)
        let smSalt = Data(SHA256.hash(data: Data("SecureMessage".utf8)))
        func k(_ ikm: SymmetricKey, _ i: String) -> SymmetricKey { HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: smSalt, info: Data(i.utf8), outputByteCount: 32) }
        let (mine, theirs) = isClient ? (client, server) : (server, client)
        decKey = k(theirs, "ENC:2").withUnsafeBytes { Data($0) }; recvMac = k(theirs, "SIG:1")
        encKey = k(mine, "ENC:2").withUnsafeBytes { Data($0) }; sendMac = k(mine, "SIG:1")
    }

    static func pin(_ key: [UInt8]) -> String {
        var hash = 0, mult = 1
        for b in key { hash = (hash + Int(Int8(bitPattern: b)) * mult) % 9973; mult = (mult * 31) % 9973 }
        return String(format: "%04d", abs(hash))
    }

    // MARK: secure messages

    private func cbc(_ op: Int, _ key: Data, _ iv: Data, _ input: Data) throws -> Data {
        var out = Data(count: input.count + 16), n = 0
        let st = out.withUnsafeMutableBytes { o in key.withUnsafeBytes { k in iv.withUnsafeBytes { v in input.withUnsafeBytes { i in
            CCCrypt(CCOperation(op), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding), k.baseAddress, key.count,
                    v.baseAddress, i.baseAddress, input.count, o.baseAddress, o.count, &n) } } } }
        guard st == kCCSuccess else { throw Err("AES-CBC \(st)") }
        return out.prefix(n)
    }

    private func sendOffline(_ frame: Data, then: (() -> Void)? = nil) {
        sendSeq += 1
        let d2d = PBWriter.build { $0.bytes(1, frame); $0.int(2, Int64(sendSeq)) }
        let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        guard let body = try? cbc(kCCEncrypt, encKey, iv, d2d) else { return }
        let meta = PBWriter.build { $0.varint(1, 13); $0.int(2, 1) }         // DEVICE_TO_DEVICE_MESSAGE, version 1
        let hb = PBWriter.build { w in w.msg(1) { h in h.varint(1, 1); h.varint(2, 2); h.bytes(5, iv); h.bytes(6, meta) }; w.bytes(2, body) }
        let sig = Data(HMAC<SHA256>.authenticationCode(for: hb, using: sendMac))
        send(PBWriter.build { $0.bytes(1, hb); $0.bytes(2, sig) }, then: then)
    }

    /// Wraps a Sharing frame (wire_format.proto V1Frame contents) in a bytes payload, sent as Android does: data, then an empty last chunk.
    private func sendSharing(_ v1: (inout PBWriter) -> Void) {
        let body = PBWriter.build { w in w.varint(1, 1); w.msg(2, v1) }
        let pid = Int64.random(in: 1...Int64.max)
        for last in [false, true] {
            sendOffline(PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 3); v.msg(4) { p in
                p.varint(1, 1)
                p.msg(2) { h in h.int(1, pid); h.varint(2, 1); h.int(3, Int64(body.count)); h.bool(4, false) }
                p.msg(3) { c in c.int(1, last ? 1 : 0); c.int(2, last ? Int64(body.count) : 0); if !last { c.bytes(3, body) } } } } })
        }
    }

    private func sendKeepAlive(ack: Bool) {
        guard !closed else { return }
        let f = PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 5); v.msg(6) { $0.bool(1, ack) } } }
        if state == .initial || state == .gotRequest || state == .sentServerInit || state == .gotFinish { send(f) } else { sendOffline(f) }
    }

    private static func ctEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= x ^ y }
        return diff == 0
    }

    private func decrypt(_ d: Data) throws {
        guard let sm = PBMessage(d), let hb = sm.bytes(1), let sig = sm.bytes(2) else { throw Err("bad secure message") }
        guard Self.ctEqual(Data(HMAC<SHA256>.authenticationCode(for: hb, using: recvMac)), sig) else { throw Err("bad signature") }
        guard let hbm = PBMessage(hb), let iv = hbm.msg(1)?.bytes(5), let body = hbm.bytes(2) else { throw Err("bad header") }
        guard let d2d = PBMessage(try cbc(kCCDecrypt, decKey, iv, body)), let frame = d2d.bytes(1) else { throw Err("bad d2d message") }
        recvSeq += 1
        guard d2d.int(2) == Int64(recvSeq) else { throw Err("sequence \(d2d.int(2) ?? -1), expected \(recvSeq)") }
        guard let v1 = PBMessage(frame)?.msg(2) else { throw Err("bad offline frame") }
        switch v1.int(1) {
        case 3: try payload(v1.msg(4))
        case 5: if v1.msg(6)?.int(1) != 1 { sendKeepAlive(ack: true) }
        case 6: finish(nil)
        default: break
        }
    }

    private func payload(_ p: PBMessage?) throws {
        guard let p, let h = p.msg(2), let c = p.msg(3), let pid = h.int(1) else { throw Err("bad payload frame") }
        let flags = c.int(1) ?? 0, offset = c.int(2) ?? 0, body = c.bytes(3) ?? Data()
        if h.int(2) == 2 {                                 // FILE
            guard var f = files[pid], state == .receiving else { throw Err("unexpected file payload") }
            guard offset == f.got, f.got + Int64(body.count) <= f.size else { throw Err("bad file chunk offset") }
            let tid = "qsr:\(ObjectIdentifier(self).hashValue):\(pid)"
            if f.got == 0 { TransferBoard.shared.start(tid, name: f.url.lastPathComponent, size: f.size, toPhone: false) }
            if !body.isEmpty {
                do { try f.handle?.write(contentsOf: body) }
                catch { throw Err("could not write file: \(error.localizedDescription)") }
                f.got += Int64(body.count); TransferBoard.shared.add(tid, bytes: Int64(body.count))
            }
            if flags & 1 == 1 { TransferBoard.shared.end(tid, ok: true) }
            if flags & 1 == 1 {
                try? f.handle?.close(); f.handle = nil
                files[pid] = nil
                finishedFiles.append(f.url)
                linkLog("quick share: received \(f.url.lastPathComponent) (\(f.got) bytes)")
                if files.isEmpty && textPayload == nil { disconnect() }
            } else { files[pid] = f }
            return
        }
        var buf = buffers[pid] ?? Data()                   // BYTES
        guard offset == Int64(buf.count), buf.count + body.count < 5 << 20 else { throw Err("bad bytes chunk") }
        buf.append(body)
        if flags & 1 == 0 { buffers[pid] = buf; return }
        buffers[pid] = nil
        if let t = textPayload, t.id == pid {
            receivedText = String(decoding: buf, as: UTF8.self)
            textPayload = nil
            if files.isEmpty { disconnect() }
            return
        }
        guard let v1 = PBMessage(buf)?.msg(2) else { return }
        switch v1.int(1) {
        case 3: sendSharing { v in v.varint(1, 4); v.msg(5) { $0.varint(1, 3) } }       // our paired key result: UNABLE
        case 4: if isClient && state == .secure { try clientIntroduction() }             // theirs
        case 2 where isClient && state == .sentIntroduction:                             // their answer to our introduction
            let status = v1.msg(3)?.int(1) ?? 0
            guard status == 1 else {
                let why = [2: "declined on the phone", 3: "not enough space on the phone", 4: "the phone doesn't accept this type", 5: "timed out"][Int(status)] ?? "declined"
                finishError = why
                return disconnect()
            }
            state = .sending
            if let t = outgoingText { sendBytesPayload(textPid, Data(t.utf8)); state = .done; clientProgress?(1)
                owner.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.disconnect() }
            } else { sendNextChunk() }
        case 1: try introduction(v1.msg(2))
        case 6: linkLog("quick share: sender cancelled"); finish("cancelled by the sender")
        default: break
        }
    }

    private func introduction(_ m: PBMessage?) throws {
        guard let m else { throw Err("empty introduction") }
        let fileMeta = m.msgs(1), textMeta = m.msgs(2)
        var parts: [String] = []
        var totalIncoming: Int64 = 0
        let maxSingle: Int64 = 50 * 1024 * 1024 * 1024
        for f in fileMeta {
            guard let pid = f.int(3) else { continue }
            let name = (f.string(1) ?? "file") as NSString
            let size = f.int(4) ?? 0
            guard size >= 0, size <= maxSingle, totalIncoming <= Int64.max - size else {
                sendSharing { v in v.varint(1, 2); v.msg(3) { $0.varint(1, 3) } }      // NOT_ENOUGH_SPACE
                return disconnect()
            }
            totalIncoming += size
            let url = Self.unique(name.lastPathComponent)
            files[pid] = Incoming(url: url, size: size, handle: nil, got: 0)
            parts.append("\(url.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)))")
        }
        if totalIncoming > 0, let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first,
           let vals = try? dl.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = vals.volumeAvailableCapacityForImportantUsage, totalIncoming > free {
            linkLog("quick share: refused \(totalIncoming) bytes (only \(free) free)")
            sendSharing { v in v.varint(1, 2); v.msg(3) { $0.varint(1, 3) } }          // NOT_ENOUGH_SPACE
            return disconnect()
        }
        if let t = textMeta.first, let pid = t.int(4) {
            let isURL = t.int(3) == 2
            textPayload = (pid, isURL)
            parts.append(isURL ? "a link" : "some text")
        }
        guard !parts.isEmpty else {
            sendSharing { v in v.varint(1, 2); v.msg(3) { $0.varint(1, 4) } }          // UNSUPPORTED_ATTACHMENT_TYPE
            return disconnect()
        }
        state = .waitingConsent
        linkLog("quick share: \(peerName) wants to send \(parts.count) item(s), PIN \(pin)")
        owner.ask(self, from: peerName, summary: parts.joined(separator: ", "), pin: pin)
    }

    func consent(_ accept: Bool) {
        guard state == .waitingConsent else { return }
        if !accept {
            sendSharing { v in v.varint(1, 2); v.msg(3) { $0.varint(1, 2) } }          // REJECT
            files.removeAll(); textPayload = nil
            return disconnect()
        }
        for (pid, f) in files {
            FileManager.default.createFile(atPath: f.url.path, contents: nil)
            files[pid]?.handle = try? FileHandle(forWritingTo: f.url)
        }
        state = .receiving
        sendSharing { v in v.varint(1, 2); v.msg(3) { $0.varint(1, 1) } }              // ACCEPT
    }

    static func unique(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let safe = name.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).isEmpty ? "file" : name
        var url = dir.appendingPathComponent(safe), i = 2
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"); i += 1
        }
        return url
    }

    /// Cancel from this Mac (the hub's or the island's cancel): tell the phone we're leaving, then end; anything not
    /// complete is removed (finish).
    func cancelByPerson() {
        owner.queue.async { [weak self] in
            guard let self, !self.closed else { return }
            linkLog("quick share: cancelled on this Mac")
            self.sendOffline(PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 6); v.msg(7) { _ in } } })
            self.owner.queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.finish("cancelled on this Mac") }
        }
    }

    private func disconnect() {
        sendOffline(PBWriter.build { w in w.varint(1, 1); w.msg(2) { v in v.varint(1, 6); v.msg(7) { _ in } } })
        owner.queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.finish(nil) }
    }

    private func finish(_ error: String?) {
        guard !closed else { return }
        closed = true
        keepAlive?.cancel()
        conn.cancel()
        // Anything not complete is removed: no half-written file is left looking finished.
        for (_, f) in files { try? f.handle?.close(); if f.handle != nil || state == .receiving { try? FileManager.default.removeItem(at: f.url) } }
        for o in sendQueue { try? o.handle?.close() }
        TransferBoard.shared.endAll(prefix: "qsr:\(ObjectIdentifier(self).hashValue):", ok: false)
        let err = isClient ? (finishError ?? error ?? (state == .done ? nil : "the phone ended the transfer"))
                           : (error ?? (files.isEmpty ? nil : "transfer interrupted"))
        owner.finished(self, files: finishedFiles, text: receivedText.map { (textPayload?.isURL ?? false, $0).1 }, error: err)
    }

    private func close(_ why: String) {
        if !closed { linkLog("quick share: connection ended (\(why))") }
        finish(state == .done || why == "peer closed" ? nil : why)
    }
}

extension PBWriter { mutating func appendRaw(_ d: Data) { self = PBWriter.concat(self, d) } }

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
