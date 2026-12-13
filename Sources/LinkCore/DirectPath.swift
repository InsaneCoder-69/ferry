import Foundation
import CryptoKit
import Darwin

// P3.5 "Direct path before relay", first part (docs/P3.5-DIRECT.md): a STUN Binding client (RFC 5389), candidate
// gathering, and UDP hole punching with authenticated probes, all on ONE UDP socket so the port STUN reports is the
// port that punches (and, later, carries the link). The phone's DirectPath.java is byte-for-byte compatible; the
// harness (DirectPathTests.swift) and android/test/.../DirectPathTest.java check the same vectors.
// Not wired into the link yet. Addresses are personal data: never log them (LogRedact).

/// A UDP address: a numeric IP literal (IPv4 dotted, IPv6 in inet_ntop form, never a name) and a port.
public struct DirectAddress: Hashable, CustomStringConvertible {
    public let ip: String
    public let port: UInt16
    /// The raw address bytes (4 or 16).
    public let bytes: Data

    /// Accepts only numeric literals (no DNS); no scope ids. The text is normalized (e.g. "2001:DB8::0:1" → "2001:db8::1").
    public init?(ip: String, port: UInt16) {
        guard port != 0, !ip.contains("%") else { return nil }
        var a4 = in_addr(), a6 = in6_addr()
        if inet_pton(AF_INET, ip, &a4) == 1 {
            self.init(raw: withUnsafeBytes(of: &a4) { Data($0) }, port: port)
        } else if inet_pton(AF_INET6, ip, &a6) == 1 {
            self.init(raw: withUnsafeBytes(of: &a6) { Data($0) }, port: port)
        } else { return nil }
    }

    /// From raw bytes; an IPv4-mapped IPv6 address (::ffff:a.b.c.d) becomes the IPv4 address.
    public init?(raw: Data, port: UInt16) {
        var b = Data(raw)
        if b.count == 16, b.prefix(10).allSatisfy({ $0 == 0 }), b[b.startIndex + 10] == 0xff, b[b.startIndex + 11] == 0xff {
            b = Data(b.suffix(4))
        }
        guard b.count == 4 || b.count == 16 else { return nil }
        var out = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let ok = b.withUnsafeBytes { inet_ntop(b.count == 4 ? AF_INET : AF_INET6, $0.baseAddress, &out, socklen_t(out.count)) }
        guard ok != nil else { return nil }
        ip = String(cString: out)
        self.port = port
        bytes = b
    }

    public var isIPv6: Bool { bytes.count == 16 }
    /// Not for logs: the address is personal data.
    public var description: String { isIPv6 ? "[\(ip)]:\(port)" : "\(ip):\(port)" }
}

// MARK: - STUN (RFC 5389 Binding only)

public enum Stun {
    public static let cookie: UInt32 = 0x2112_A442
    /// The free public server the plan names (MASTER-PLAN 3, P3.5). Resolved by the caller, never in tests.
    public static let defaultServer = (host: "stun.cloudflare.com", port: UInt16(3478))
    static let bindingRequestType: UInt16 = 0x0001, bindingSuccessType: UInt16 = 0x0101
    static let attrMapped: UInt16 = 0x0001, attrXorMapped: UInt16 = 0x0020, attrFingerprint: UInt16 = 0x8028
    static let fingerprintXor: UInt32 = 0x5354_554E

    public static func newTransactionId() -> Data { Data((0..<12).map { _ in UInt8.random(in: 0...255) }) }

    /// A Binding request with no attributes: type 0x0001, length 0, the magic cookie, the 12-byte transaction id.
    public static func bindingRequest(transactionId: Data) -> Data {
        precondition(transactionId.count == 12)
        var d = Data(); d.u16(bindingRequestType); d.u16(0); d.u32(cookie); d.append(transactionId)
        return d
    }

    /// Looks like STUN: top two bits 0, at least a header, the magic cookie in place. (Probes start with 0xFD.)
    public static func isStun(_ d: Data) -> Bool {
        d.count >= 20 && d[d.startIndex] & 0xC0 == 0 && d.be32(4) == cookie
    }

    static func messageType(_ d: Data) -> UInt16? { isStun(d) ? d.be16(0) : nil }
    static func transactionId(_ d: Data) -> Data? { isStun(d) ? Data(d[(d.startIndex + 8)..<(d.startIndex + 20)]) : nil }

    /// The mapped address of a Binding success response: XOR-MAPPED-ADDRESS, else MAPPED-ADDRESS. Nil for anything
    /// else: another type, a transaction id other than `transactionId` (when given), a bad length or padding, or a
    /// FINGERPRINT attribute that doesn't match. MESSAGE-INTEGRITY is skipped (Binding to a public server has no credentials).
    public static func parseBindingResponse(_ raw: Data, transactionId want: Data? = nil) -> DirectAddress? {
        let d = Data(raw)                                  // index from 0
        guard isStun(d), d.be16(0) == bindingSuccessType else { return nil }
        let len = Int(d.be16(2))
        guard len % 4 == 0, 20 + len == d.count else { return nil }
        let txid = d.subdata(in: 8..<20)
        if let want, want != txid { return nil }
        var xor: DirectAddress?, plain: DirectAddress?
        var off = 20
        while off < d.count {
            guard off + 4 <= d.count else { return nil }
            let type = d.be16(off), alen = Int(d.be16(off + 2))
            let vstart = off + 4, vend = vstart + alen
            guard vend <= d.count else { return nil }
            let value = d.subdata(in: vstart..<vend)
            switch type {
            case attrXorMapped: if xor == nil { guard let a = address(value, xor: true, txid: txid) else { return nil }; xor = a }
            case attrMapped: if plain == nil { plain = address(value, xor: false, txid: txid) }
            case attrFingerprint:
                guard alen == 4, vend == d.count, value.be32(0) == crc32(d.prefix(off)) ^ fingerprintXor else { return nil }
            default: break
            }
            off = vstart + ((alen + 3) & ~3)
            guard off <= d.count else { return nil }
        }
        return xor ?? plain
    }

    static func address(_ v: Data, xor: Bool, txid: Data) -> DirectAddress? {
        guard v.count >= 4 else { return nil }
        let family = v[1]
        var port = v.be16(2)
        var a: Data
        if family == 0x01, v.count == 8 { a = v.subdata(in: 4..<8) }
        else if family == 0x02, v.count == 20 { a = v.subdata(in: 4..<20) }
        else { return nil }
        if xor {
            port ^= UInt16(cookie >> 16)
            var pad = Data(); pad.u32(cookie); pad.append(txid)
            a = Data(zip(a, pad).map { $0 ^ $1 })
        }
        return DirectAddress(raw: a, port: port)
    }

    /// A Binding success response carrying XOR-MAPPED-ADDRESS (and FINGERPRINT): what a STUN server sends. For the
    /// loopback stand-in server in tests.
    public static func bindingResponse(transactionId txid: Data, mapped: DirectAddress, fingerprint: Bool = true) -> Data {
        var pad = Data(); pad.u32(cookie); pad.append(txid)
        var attr = Data(); attr.u16(attrXorMapped); attr.u16(UInt16(4 + mapped.bytes.count))
        attr.append(0); attr.append(mapped.isIPv6 ? 0x02 : 0x01); attr.u16(mapped.port ^ UInt16(cookie >> 16))
        attr.append(Data(zip(mapped.bytes, pad).map { $0 ^ $1 }))
        var d = Data(); d.u16(bindingSuccessType); d.u16(UInt16(attr.count + (fingerprint ? 8 : 0))); d.u32(cookie)
        d.append(txid); d.append(attr)
        if fingerprint { let c = crc32(d) ^ fingerprintXor; d.u16(attrFingerprint); d.u16(4); d.u32(c) }
        return d
    }

    /// CRC-32 (IEEE 802.3, as zlib), for FINGERPRINT.
    static func crc32(_ d: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for b in d {
            c ^= UInt32(b)
            for _ in 0..<8 { c = (c >> 1) ^ (0xEDB8_8320 & (0 &- (c & 1))) }
        }
        return ~c
    }
}

// MARK: - Probes

/// The punch probe (52 bytes, big-endian):
///
///     0  0xFD magic (never STUN: STUN's first byte is 0x00–0x3F)
///     1  version 1
///     2  kind: 1 probe, 2 reply
///     3  sender: 0 Mac, 1 phone (a reflected copy of one's own probe is refused)
///     4  nonce (16, fresh random per packet)
///    20  echo (16): in a reply, the nonce of the probe it answers; zeros in a probe
///    36  tag (16): first 16 bytes of HMAC-SHA256(probe key, bytes 0..<36)
///
/// probe key = HKDF(punch secret, "ferry-direct-probe"); punch secret = HKDF(LT ‖ macNonce ‖ phoneNonce,
/// "ferry-direct-v1") with the link's HKDF (salt "ferrylink-v1"); the two 16-byte nonces come fresh in each side's
/// candidate message, so probes from an earlier attempt never authenticate.
public enum DirectProbe {
    public static let magic: UInt8 = 0xFD, version: UInt8 = 1, size = 52
    public enum Kind: UInt8 { case probe = 1, reply = 2 }
    public enum Role: UInt8 { case mac = 0, phone = 1 }

    public struct Parsed: Equatable {
        public let kind: Kind; public let from: Role; public let nonce: Data; public let echo: Data
        public init(kind: Kind, from: Role, nonce: Data, echo: Data) { self.kind = kind; self.from = from; self.nonce = nonce; self.echo = echo }
    }

    public static func punchSecret(pairSecret: Data, macNonce: Data, phoneNonce: Data) -> Data {
        LinkCrypto.bytes(LinkCrypto.hkdf(pairSecret + macNonce + phoneNonce, "ferry-direct-v1"))
    }
    public static func probeKey(punchSecret: Data) -> Data { LinkCrypto.bytes(LinkCrypto.hkdf(punchSecret, "ferry-direct-probe")) }

    public static func encode(_ kind: Kind, from: Role, nonce: Data, echo: Data = Data(count: 16), key: Data) -> Data {
        precondition(nonce.count == 16 && echo.count == 16)
        let head = Data([magic, version, kind.rawValue, from.rawValue]) + nonce + echo
        return head + tag(head, key)
    }

    /// Nil unless the size, magic, version, kind, sender and tag (constant-time) are all right.
    public static func open(_ raw: Data, key: Data) -> Parsed? {
        let d = Data(raw)
        guard d.count == size, d[0] == magic, d[1] == version, let k = Kind(rawValue: d[2]), let r = Role(rawValue: d[3]),
              LinkCrypto.equal(tag(d.prefix(36), key), d.subdata(in: 36..<52)) else { return nil }
        return Parsed(kind: k, from: r, nonce: d.subdata(in: 4..<20), echo: d.subdata(in: 20..<36))
    }

    static func tag(_ head: Data, _ key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: head, using: SymmetricKey(data: key))).prefix(16)
    }
}

// MARK: - Candidates

/// One address the peer may reach this side at. Wire form: "<kind> <ip> <port>", kind h (host: an address of this
/// device) or s (server-reflexive: what STUN saw).
public struct DirectCandidate: Hashable {
    public enum Kind: String { case host = "h", mapped = "s" }
    public let kind: Kind
    public let address: DirectAddress
    public init(_ kind: Kind, _ address: DirectAddress) { self.kind = kind; self.address = address }
    public var wire: String { "\(kind.rawValue) \(address.ip) \(address.port)" }
    public init?(wire: String) {
        let p = wire.split(separator: " ", omittingEmptySubsequences: false)
        guard p.count == 3, wire.count <= 64, let k = Kind(rawValue: String(p[0])), let port = UInt16(p[2]),
              String(port) == p[2], let a = DirectAddress(ip: String(p[1]), port: port) else { return nil }
        self.init(k, a)
    }
}

/// One side's candidate message, JSON-able: {"v":1,"n":"<32 hex: this side's punch nonce>","c":["h 192.0.2.7 50000", …]}.
/// At most `maxCount` candidates (≈ 400 bytes of JSON), well under the relay's 64 KB frame.
public struct DirectCandidates: Equatable {
    public static let maxCount = 8
    public let nonce: Data
    public let list: [DirectCandidate]
    public init(nonce: Data, list: [DirectCandidate]) {
        precondition(nonce.count == 16)
        self.nonce = nonce
        var seen = Set<DirectCandidate>()
        self.list = Array(list.filter { seen.insert($0).inserted }.prefix(Self.maxCount))
    }
    public var dictionary: [String: Any] { ["v": 1, "n": RelayToken.hex(nonce), "c": list.map(\.wire)] }
    /// Bad entries are skipped; more than maxCount are cut. Nil without version 1 or a 16-byte hex nonce.
    public init?(dictionary d: [String: Any]) {
        guard (d["v"] as? Int) == 1, let n = d["n"] as? String, n.count == 32, let nonce = Self.unhex(n),
              let c = d["c"] as? [String] else { return nil }
        self.init(nonce: nonce, list: c.prefix(4 * Self.maxCount).compactMap(DirectCandidate.init(wire:)))
    }
    public var addresses: [DirectAddress] { list.map(\.address) }
    static func unhex(_ s: String) -> Data? {
        var d = Data(); var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2, limitedBy: s.endIndex) ?? s.endIndex
            guard j != i, s.distance(from: i, to: j) == 2, let b = UInt8(s[i..<j], radix: 16) else { return nil }
            d.append(b); i = j
        }
        return d
    }
}

// MARK: - The socket

/// One UDP socket (dual-stack IPv6 with IPv4-mapped addresses, else IPv4 only), bound once. STUN, probes and
/// (later) link data all use it, so the NAT mapping STUN learns is the one that punches. Callbacks run on the
/// object's own serial queue: keep them short. Call `close()` when done.
public final class DirectPath {
    public struct Win: Equatable { public let address: DirectAddress; public let rtt: TimeInterval }

    public let role: DirectProbe.Role
    public let localPort: UInt16
    public let dualStack: Bool
    /// Packets that are neither STUN responses nor probes (STUN requests too), for the framing layer to come and the
    /// tests' stand-in STUN server. Set before traffic arrives.
    public var onOther: ((Data, DirectAddress) -> Void)?

    private let fd: Int32
    /// Guards the fd's lifetime: send() runs on any thread (DirectStream's timers), and the reader's cancel handler
    /// closes the fd on `q`. Without it a send racing close() wrote to a closed fd NUMBER that a new socket had just
    /// reused; sendto on that fresh, unbound socket bound it implicitly, so its own bind() failed with EINVAL
    /// (CI: "threw socket(22)" in DirectStreamTests). sendto now runs only while the fd is ours.
    private final class FdState { let lock = NSLock(); var open = true }
    private let fdState = FdState()      // its own object: the cancel handler may run after deinit
    private let q = DispatchQueue(label: "ferry.direct")
    private let onQueue = DispatchSpecificKey<Bool>()
    /// Runs f on the queue, inline when already there (so close() works from inside a callback).
    private func sync<T>(_ f: () -> T) -> T { DispatchQueue.getSpecific(key: onQueue) == true ? f() : q.sync(execute: f) }
    private let reader: DispatchSourceRead
    // Queue-confined state.
    private var closed = false
    private var stunWaiting: [Data: (DirectAddress?) -> Void] = [:]
    private var keys: [Data] = []                 // probe keys this side answers for (kept after a win)
    private var punching: Punch?
    private var rejectedCount = 0

    private final class Punch {
        let key: Data, every: TimeInterval
        var targets: [DirectAddress]
        var sent: [Data: (to: DirectAddress, at: TimeInterval)] = [:]
        var timer: DispatchSourceTimer?
        var done: ((Win?) -> Void)?
        init(key: Data, every: TimeInterval, targets: [DirectAddress], done: @escaping (Win?) -> Void) {
            self.key = key; self.every = every; self.targets = targets; self.done = done
        }
    }

    public enum Failure: Error { case socket(Int32) }

    /// Binds the socket on all addresses, `port` 0 = any free port.
    public init(role: DirectProbe.Role, port: UInt16 = 0) throws {
        self.role = role
        let s: Int32, dual: Bool
        do { (s, dual) = try Self.openSocket(port: port) } catch Failure.socket(EINVAL) where port == 0 {
            // Belt and braces (the cause, fd reuse after close, is fixed above): one more try with a new socket.
            linkLog("direct: bind on a new socket failed (EINVAL); trying once more with another socket")
            (s, dual) = try Self.openSocket(port: port)
        }
        localPort = Self.boundPort(s)
        fd = s
        dualStack = dual
        q.setSpecific(key: onQueue, value: true)
        reader = DispatchSource.makeReadSource(fileDescriptor: s, queue: q)
        reader.setEventHandler { [weak self] in self?.drain() }
        let st = fdState
        reader.setCancelHandler { st.lock.lock(); st.open = false; Darwin.close(s); st.lock.unlock() }
        reader.resume()
    }

    private static func boundPort(_ s: Int32) -> UInt16 {
        var ss = sockaddr_storage(); var sl = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &sl) } }
        return portOnly(ss)
    }

    private static func openSocket(port: UInt16) throws -> (Int32, Bool) {
        var s = socket(AF_INET6, SOCK_DGRAM, IPPROTO_UDP)
        var dual = s >= 0
        if dual {
            var off: Int32 = 0
            if setsockopt(s, IPPROTO_IPV6, IPV6_V6ONLY, &off, socklen_t(MemoryLayout<Int32>.size)) != 0 { Darwin.close(s); dual = false }
        }
        if dual {
            var a = sockaddr_in6(); a.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); a.sin6_family = sa_family_t(AF_INET6)
            a.sin6_port = port.bigEndian; a.sin6_addr = in6addr_any
            let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
            if r != 0 { let e = errno; Darwin.close(s); throw Failure.socket(e) }
        } else {
            s = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
            guard s >= 0 else { throw Failure.socket(errno) }
            var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
            a.sin_port = port.bigEndian
            let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
            if r != 0 { let e = errno; Darwin.close(s); throw Failure.socket(e) }
        }
        _ = fcntl(s, F_SETFL, fcntl(s, F_GETFL) | O_NONBLOCK)
        var nosig: Int32 = 1
        _ = setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        var bufSize: Int32 = 1 << 20                      // a DirectStream window in flight (P3.5 part 2)
        _ = setsockopt(s, SOL_SOCKET, SO_RCVBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(s, SOL_SOCKET, SO_SNDBUF, &bufSize, socklen_t(MemoryLayout<Int32>.size))
        return (s, dual)
    }

    deinit { if !closed { reader.cancel() } }

    /// Stops everything; a punch in progress reports nil. The socket closes.
    public func close() {
        sync {
            guard !closed else { return }
            closed = true
            finish(nil)
            let w = stunWaiting; stunWaiting = [:]
            for (_, cb) in w { cb(nil) }
            reader.cancel()
        }
    }

    /// Packets that failed authentication (wrong key, tampered, or this side's own probe reflected back).
    public var rejected: Int { sync { rejectedCount } }

    /// Sends one datagram. False if the family can't be reached from this socket or sendto failed (ignored while punching).
    @discardableResult
    public func send(_ d: Data, to a: DirectAddress) -> Bool {
        var ss = sockaddr_storage(); var len: socklen_t
        if dualStack {
            var s6 = sockaddr_in6(); s6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size); s6.sin6_family = sa_family_t(AF_INET6)
            s6.sin6_port = a.port.bigEndian
            let raw = a.isIPv6 ? a.bytes : Data(count: 10) + Data([0xff, 0xff]) + a.bytes
            withUnsafeMutableBytes(of: &s6.sin6_addr) { $0.copyBytes(from: raw) }
            withUnsafeMutableBytes(of: &ss) { $0.copyBytes(from: withUnsafeBytes(of: &s6) { Data($0) }) }
            len = socklen_t(MemoryLayout<sockaddr_in6>.size)
        } else {
            guard !a.isIPv6 else { return false }
            var s4 = sockaddr_in(); s4.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); s4.sin_family = sa_family_t(AF_INET)
            s4.sin_port = a.port.bigEndian
            withUnsafeMutableBytes(of: &s4.sin_addr) { $0.copyBytes(from: a.bytes) }
            withUnsafeMutableBytes(of: &ss) { $0.copyBytes(from: withUnsafeBytes(of: &s4) { Data($0) }) }
            len = socklen_t(MemoryLayout<sockaddr_in>.size)
        }
        fdState.lock.lock(); defer { fdState.lock.unlock() }
        guard fdState.open else { return false }
        let n = d.withUnsafeBytes { b in
            withUnsafePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, b.baseAddress, d.count, 0, $0, len) } }
        }
        return n == d.count
    }

    // MARK: STUN

    /// Asks `server` what address and port it sees this socket at. Sends at 0, 0.25, 0.75, 1.75 s… (gaps doubling) until
    /// an answer or `timeout`; done(nil) on timeout. done runs on the internal queue.
    public func stun(server: DirectAddress, timeout: TimeInterval = 1.5, done: @escaping (DirectAddress?) -> Void) {
        let txid = Stun.newTransactionId(), req = Stun.bindingRequest(transactionId: txid)
        q.async { [self] in
            guard !closed else { return done(nil) }
            stunWaiting[txid] = done
            var at: TimeInterval = 0, gap = 0.25
            while at < timeout {
                q.asyncAfter(deadline: .now() + at) { [weak self] in
                    guard let self, !self.closed, self.stunWaiting[txid] != nil else { return }
                    self.send(req, to: server)
                }
                at += gap; gap *= 2
            }
            q.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.stunWaiting.removeValue(forKey: txid)?(nil) }
        }
    }

    /// This side's candidates: local addresses (IPv4, global IPv6) on this socket's port, plus the STUN-mapped one
    /// when `stunServer` answers within `timeout`. A fresh punch nonce is drawn.
    public func gather(stunServer: DirectAddress?, timeout: TimeInterval = 1.0, done: @escaping (DirectCandidates) -> Void) {
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        let port = localPort, dual = dualStack
        var host = Self.localAddresses().compactMap { DirectAddress(ip: $0, port: port) }.filter { dual || !$0.isIPv6 }
        host = Array(host.filter { !$0.isIPv6 }.prefix(4) + host.filter(\.isIPv6).prefix(3))
        let local = host.map { DirectCandidate(.host, $0) }
        guard let stunServer else { return q.async { done(DirectCandidates(nonce: nonce, list: local)) } }
        stun(server: stunServer, timeout: timeout) { mapped in
            var list = local
            if let m = mapped, !host.contains(m) { list.insert(DirectCandidate(.mapped, m), at: 0) }
            done(DirectCandidates(nonce: nonce, list: list))
        }
    }

    /// The device's own addresses worth offering: up, not loopback; IPv4 except 169.254/16; IPv6 global unicast
    /// (2000::/3) only. Apple's peer-to-peer interfaces (awdl, llw) are skipped.
    public static func localAddresses() -> [String] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var out: [String] = []
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            let flags = Int32(i.ifa_flags), name = String(cString: i.ifa_name)
            guard flags & IFF_UP != 0, flags & IFF_RUNNING != 0, flags & IFF_LOOPBACK == 0,
                  !name.hasPrefix("awdl"), !name.hasPrefix("llw"), let sa = i.ifa_addr else { continue }
            var ss = sockaddr_storage()
            withUnsafeMutableBytes(of: &ss) { $0.copyBytes(from: UnsafeRawBufferPointer(start: sa, count: Int(sa.pointee.sa_len))) }
            guard let a = Self.address(ss) else { continue }
            let b = [UInt8](a.bytes)
            if a.isIPv6 ? (b[0] & 0xE0 != 0x20) : (b[0] == 127 || b[0] == 0 || (b[0] == 169 && b[1] == 254)) { continue }
            if !out.contains(a.ip) { out.append(a.ip) }
        }
        return out
    }

    /// The STUN server to ask, from a lookup's results: the first IPv4 address (the public IPv4 mapping is the one
    /// that matters; a global IPv6 address is already a host candidate), else the first result. Same rule as the phone.
    public static func pickStun(_ list: [DirectAddress]) -> DirectAddress? { list.first { !$0.isIPv6 } ?? list.first }

    /// Looks the STUN server up off the caller's thread and gives `pickStun` of the results, or nil after `timeout`
    /// (getaddrinfo can't be cancelled; a late answer is dropped). done runs on a global queue.
    public static func resolveStun(host: String = Stun.defaultServer.host, port: UInt16 = Stun.defaultServer.port,
                                   timeout: TimeInterval = 1.0, done: @escaping (DirectAddress?) -> Void) {
        let lock = NSLock(); var fired = false
        let once: (DirectAddress?) -> Void = { a in
            let go: Bool = lock.withLock { if fired { return false }; fired = true; return true }
            if go { done(a) }
        }
        DispatchQueue.global(qos: .userInitiated).async { once(pickStun(resolve(host: host, port: port))) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once(nil) }
    }

    /// Numeric addresses for a host name (getaddrinfo; does DNS). For the STUN server; never called by the tests.
    public static func resolve(host: String, port: UInt16) -> [DirectAddress] {
        var hints = addrinfo(); hints.ai_socktype = SOCK_DGRAM; hints.ai_protocol = IPPROTO_UDP
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else { return [] }
        defer { freeaddrinfo(res) }
        var out: [DirectAddress] = []
        for p in sequence(first: first, next: { $0.pointee.ai_next }) {
            guard let sa = p.pointee.ai_addr else { continue }
            var ss = sockaddr_storage()
            withUnsafeMutableBytes(of: &ss) { $0.copyBytes(from: UnsafeRawBufferPointer(start: sa, count: Int(p.pointee.ai_addrlen))) }
            if let a = address(ss), !out.contains(a) { out.append(a) }
        }
        return out
    }

    // MARK: Punch

    /// Punches toward every `peer` address: a probe to each every `every` seconds (the first at once) for up to
    /// `budget`. An authenticated probe from the peer is answered at once (and its source added as a target); the
    /// first authenticated reply that echoes a probe this side sent to the address it came from wins: done(Win) with
    /// that address and the probe's round trip. done(nil) after `budget`. After a win this side keeps answering the
    /// peer's probes (so the peer can finish too) until `close()`. `punchSecret` is DirectProbe.punchSecret(...).
    public func punch(peer: [DirectAddress], punchSecret: Data, budget: TimeInterval = 2.0, every: TimeInterval = 0.1,
                      done: @escaping (Win?) -> Void) {
        let key = DirectProbe.probeKey(punchSecret: punchSecret)
        q.async { [self] in
            guard !closed else { return done(nil) }
            finish(nil)                                         // one punch at a time
            if !keys.contains(key) { keys.append(key); if keys.count > 4 { keys.removeFirst() } }
            var seen = Set<DirectAddress>()
            let targets = peer.filter { (dualStack || !$0.isIPv6) && seen.insert($0).inserted }
            let p = Punch(key: key, every: every, targets: Array(targets.prefix(16)), done: done)
            punching = p
            let t = DispatchSource.makeTimerSource(queue: q)
            t.schedule(deadline: .now(), repeating: every)
            t.setEventHandler { [weak self, weak p] in
                guard let self, let p, self.punching === p else { return }
                for a in p.targets { self.probe(p, a) }
            }
            p.timer = t
            t.resume()
            q.asyncAfter(deadline: .now() + budget) { [weak self, weak p] in
                guard let self, let p, self.punching === p else { return }
                self.finish(nil)
            }
        }
    }

    private func probe(_ p: Punch, _ a: DirectAddress) {
        let nonce = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        p.sent[nonce] = (a, Self.now())
        send(DirectProbe.encode(.probe, from: role, nonce: nonce, key: p.key), to: a)
    }

    private func finish(_ w: Win?) {
        guard let p = punching else { return }
        punching = nil
        p.timer?.cancel()
        let cb = p.done; p.done = nil
        cb?(w)
    }

    // MARK: Receive

    private func drain() {
        var buf = [UInt8](repeating: 0, count: 2048)
        while !closed {
            var ss = sockaddr_storage(); var sl = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let n = buf.withUnsafeMutableBytes { b in
                withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, b.baseAddress, b.count, 0, $0, &sl) } }
            }
            guard n >= 0 else { return }                       // EAGAIN: drained
            guard let from = Self.address(ss) else { continue }
            handle(Data(buf[0..<n]), from: from)
        }
    }

    private func handle(_ d: Data, from: DirectAddress) {
        if Stun.messageType(d) == Stun.bindingSuccessType {
            guard let txid = Stun.transactionId(d), let cb = stunWaiting[txid],
                  let mapped = Stun.parseBindingResponse(d, transactionId: txid) else { return }
            stunWaiting[txid] = nil
            return cb(mapped)
        }
        guard d.first == DirectProbe.magic else { onOther?(d, from); return }
        guard let (pk, m) = keys.lazy.compactMap({ k in DirectProbe.open(d, key: k).map { (k, $0) } }).first,
              m.from != role else { rejectedCount += 1; return }
        switch m.kind {
        case .probe:
            send(DirectProbe.encode(.reply, from: role, nonce: Self.randomNonce(), echo: m.nonce, key: pk), to: from)
            if let p = punching, p.key == pk, !p.targets.contains(from), p.targets.count < 16 { p.targets.append(from) }
        case .reply:
            guard let p = punching, p.key == pk, let s = p.sent[m.echo], s.to == from else { return }
            finish(Win(address: from, rtt: Self.now() - s.at))
        }
    }

    static func randomNonce() -> Data { Data((0..<16).map { _ in UInt8.random(in: 0...255) }) }
    static func now() -> TimeInterval { TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1e9 }

    static func address(_ ss: sockaddr_storage) -> DirectAddress? {
        var ss = ss
        switch Int32(ss.ss_family) {
        case AF_INET:
            let s4 = withUnsafeBytes(of: &ss) { $0.load(as: sockaddr_in.self) }
            return DirectAddress(raw: withUnsafeBytes(of: s4.sin_addr) { Data($0) }, port: UInt16(bigEndian: s4.sin_port))
        case AF_INET6:
            let s6 = withUnsafeBytes(of: &ss) { $0.load(as: sockaddr_in6.self) }
            return DirectAddress(raw: withUnsafeBytes(of: s6.sin6_addr) { Data($0) }, port: UInt16(bigEndian: s6.sin6_port))
        default: return nil
        }
    }
    static func portOnly(_ ss: sockaddr_storage) -> UInt16 {
        var ss = ss
        if Int32(ss.ss_family) == AF_INET6 { return UInt16(bigEndian: withUnsafeBytes(of: &ss) { $0.load(as: sockaddr_in6.self) }.sin6_port) }
        return UInt16(bigEndian: withUnsafeBytes(of: &ss) { $0.load(as: sockaddr_in.self) }.sin_port)
    }
}

private extension Data {
    mutating func u16(_ v: UInt16) { append(UInt8(v >> 8)); append(UInt8(v & 0xff)) }
    mutating func u32(_ v: UInt32) { u16(UInt16(v >> 16)); u16(UInt16(v & 0xffff)) }
    func be16(_ o: Int) -> UInt16 { let i = startIndex + o; return UInt16(self[i]) << 8 | UInt16(self[i + 1]) }
    func be32(_ o: Int) -> UInt32 { UInt32(be16(o)) << 16 | UInt32(be16(o + 2)) }
}
