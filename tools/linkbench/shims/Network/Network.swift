// Linux stand-in for the part of Apple's Network.framework that Ferry's LinkCore and ferry-harness use.
// Real kernel TCP sockets underneath (no in-memory fakes), so the Mac link code runs over the Linux network stack.
// Bonjour is not implemented: a Service is recorded but not advertised, and NWBrowser finds nothing.
import Foundation
import Crypto
#if canImport(Glibc)
import Glibc
#endif

private let ignoreSigpipe: Void = { signal(SIGPIPE, SIG_IGN); return () }()

public enum NWError: Error, CustomStringConvertible, CustomDebugStringConvertible, Equatable {
    case posix(POSIXErrorCode)
    case dns(Int32)
    case tls(Int32)
    public var description: String {
        switch self {
        case .posix(let c): return "POSIXErrorCode(rawValue: \(c.rawValue)): \(String(cString: strerror(c.rawValue)))"
        case .dns(let c): return "dns \(c)"
        case .tls(let c): return "tls \(c)"
        }
    }
    public var debugDescription: String { description }
    static func errno_(_ e: Int32) -> NWError { .posix(POSIXErrorCode(rawValue: e) ?? .EIO) }
}

public struct NWInterface: Hashable {}

public enum NWEndpoint: Hashable, CustomStringConvertible {
    case hostPort(host: Host, port: Port)
    case service(name: String, type: String, domain: String, interface: NWInterface?)

    public struct Host: Hashable, ExpressibleByStringLiteral, CustomStringConvertible {
        let s: String
        public init(_ s: String) { self.s = s }
        public init(stringLiteral s: String) { self.s = s }
        public var description: String { s }
    }
    public struct Port: Hashable, RawRepresentable, ExpressibleByIntegerLiteral, CustomStringConvertible {
        public let rawValue: UInt16
        public init?(rawValue: UInt16) { self.rawValue = rawValue }
        public init(integerLiteral v: UInt16) { rawValue = v }
        public static let any = Port(integerLiteral: 0)
        public var description: String { "\(rawValue)" }
    }
    public var description: String {
        switch self {
        case .hostPort(let h, let p): return "\(h):\(p)"
        case .service(let n, let t, let d, _): return "\(n).\(t)\(d)"
        }
    }
}

public class NWProtocolOptions {}
public class NWProtocolMetadata {}
public final class NWProtocolDefinition { init() {} }

public enum NWProtocolTCP {
    public final class Options: NWProtocolOptions {
        public var noDelay = false
        public var connectionTimeout = 0
        public var enableKeepalive = false
        public var keepaliveIdle = 0
        public var keepaliveInterval = 0
        public var keepaliveCount = 0
        public override init() {}
    }
}
public enum NWProtocolTLS { public final class Options: NWProtocolOptions {} }

public enum NWProtocolWebSocket {
    public enum Opcode { case cont, text, binary, close, ping, pong }
    public enum CloseCode: Equatable {
        public enum Defined: UInt16 { case normalClosure = 1000, goingAway = 1001, protocolError = 1002 }
        case protocolCode(Defined), applicationCode(UInt16), privateCode(UInt16)
        var raw: UInt16 {
            switch self { case .protocolCode(let d): return d.rawValue; case .applicationCode(let v), .privateCode(let v): return v }
        }
        init(raw: UInt16) {
            if let d = Defined(rawValue: raw) { self = .protocolCode(d) } else if raw >= 4000 { self = .privateCode(raw) } else { self = .applicationCode(raw) }
        }
    }
    public static let definition = NWProtocolDefinition()
    public final class Metadata: NWProtocolMetadata {
        public let opcode: Opcode
        public var closeCode: CloseCode = .protocolCode(.normalClosure)
        public init(opcode: Opcode) { self.opcode = opcode }
    }
    public struct Response {
        public enum Status { case accept, reject }
        let status: Status
        public init(status: Status, subprotocol: String?, additionalHeaders: [(name: String, value: String)]? = nil) { self.status = status }
    }
    public final class Options: NWProtocolOptions {
        public var autoReplyPing = false
        var requestHandler: (queue: DispatchQueue, handler: ([String], [(name: String, value: String)]) -> Response)?
        public override init() {}
        public func setClientRequestHandler(_ queue: DispatchQueue, handler: @escaping (_ subprotocols: [String], _ additionalHeaders: [(name: String, value: String)]) -> Response) {
            requestHandler = (queue, handler)
        }
    }
}

public final class NWParameters {
    public final class ProtocolStack { public var applicationProtocols: [NWProtocolOptions] = [] }
    public let tcpOptions: NWProtocolTCP.Options
    public var requiredLocalEndpoint: NWEndpoint?
    public var allowLocalEndpointReuse = false
    public let defaultProtocolStack = ProtocolStack()
    public init(tls: NWProtocolTLS.Options?, tcp: NWProtocolTCP.Options = .init()) { tcpOptions = tcp }
    public init() { tcpOptions = .init() }
    public static var tcp: NWParameters { NWParameters(tls: nil, tcp: .init()) }
    var webSocket: NWProtocolWebSocket.Options? { defaultProtocolStack.applicationProtocols.compactMap { $0 as? NWProtocolWebSocket.Options }.first }
}

public struct NWTXTRecord: Hashable {
    public var dictionary: [String: String]
    public init(_ d: [String: String]) { dictionary = d }
    public subscript(key: String) -> String? { dictionary[key] }
    public var data: Data {
        var out = Data()
        for (k, v) in dictionary.sorted(by: { $0.key < $1.key }) { let e = Data("\(k)=\(v)".utf8); out.append(UInt8(min(e.count, 255))); out.append(e.prefix(255)) }
        return out
    }
}

// MARK: - sockets

private func sockaddrFor(host: String, port: UInt16) -> (sockaddr_storage, socklen_t, Int32)? {
    var hints = addrinfo(); hints.ai_socktype = Int32(SOCK_STREAM.rawValue)
    var res: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, String(port), &hints, &res) == 0, let r = res else { return nil }
    defer { freeaddrinfo(res) }
    var ss = sockaddr_storage()
    memcpy(&ss, r.pointee.ai_addr, Int(r.pointee.ai_addrlen))
    return (ss, r.pointee.ai_addrlen, r.pointee.ai_family)
}

private func describePeer(_ ss: sockaddr_storage) -> (String, UInt16) {
    var s = ss
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST)), serv = [CChar](repeating: 0, count: Int(NI_MAXSERV))
    let len = socklen_t(ss.ss_family == sa_family_t(AF_INET6) ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
    _ = withUnsafePointer(to: &s) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getnameinfo($0, len, &host, socklen_t(host.count), &serv, socklen_t(serv.count), NI_NUMERICHOST | NI_NUMERICSERV) } }
    var h = String(cString: host)
    if h.hasPrefix("::ffff:") { h = String(h.dropFirst(7)) }
    return (h, UInt16(String(cString: serv)) ?? 0)
}

private func setNoDelay(_ fd: Int32, _ on: Bool) {
    var v: Int32 = on ? 1 : 0
    setsockopt(fd, Int32(IPPROTO_TCP), TCP_NODELAY, &v, socklen_t(MemoryLayout<Int32>.size))
}

public final class NWConnection {
    public enum State: CustomStringConvertible {
        case setup, waiting(NWError), preparing, ready, failed(NWError), cancelled
        public var description: String {
            switch self { case .setup: return "setup"; case .waiting(let e): return "waiting(\(e))"; case .preparing: return "preparing"
            case .ready: return "ready"; case .failed(let e): return "failed(\(e))"; case .cancelled: return "cancelled" }
        }
    }
    public enum SendCompletion { case contentProcessed((NWError?) -> Void); case idempotent }
    public final class ContentContext {
        public let identifier: String
        public let metadata: [NWProtocolMetadata]
        public init(identifier: String, expiration: UInt64 = 0, priority: Double = 0.5, isFinal: Bool = false, antecedent: ContentContext? = nil, metadata: [NWProtocolMetadata]? = nil) {
            self.identifier = identifier; self.metadata = metadata ?? []
        }
        public static let defaultMessage = ContentContext(identifier: "default")
        public static let finalMessage = ContentContext(identifier: "final")
        public func protocolMetadata(definition: NWProtocolDefinition) -> NWProtocolMetadata? { metadata.first }
    }

    public let endpoint: NWEndpoint
    public var stateUpdateHandler: ((State) -> Void)? {
        get { lock.withLock { stateHandler } } set { lock.withLock { stateHandler = newValue } }
    }
    private var stateHandler: ((State) -> Void)?
    let params: NWParameters
    private var fd: Int32 = -1
    private let accepted: Bool
    private let lock = NSLock()
    private var queue: DispatchQueue?
    private var buf = Data()
    private var eof = false
    private var readErr: NWError?
    private var pending: [(min: Int, max: Int, message: Bool, cb: (Data?, ContentContext?, Bool, NWError?) -> Void)] = []
    private var wsMessages: [(Data, NWProtocolWebSocket.Metadata)] = []
    private var state: State = .setup
    private var finished = false
    private let writeQueue = DispatchQueue(label: "nw.write")
    private let ws: NWProtocolWebSocket.Options?
    private var wsReady = false

    public init(to endpoint: NWEndpoint, using p: NWParameters) {
        _ = ignoreSigpipe
        self.endpoint = endpoint; params = p; accepted = false; ws = nil
    }
    public convenience init(host: NWEndpoint.Host, port: NWEndpoint.Port, using p: NWParameters) {
        self.init(to: .hostPort(host: host, port: port), using: p)
    }
    init(acceptedFd: Int32, peer: NWEndpoint, params p: NWParameters) {
        fd = acceptedFd; endpoint = peer; params = p; accepted = true; ws = p.webSocket
    }

    private func setState(_ s: State) {
        let (h, q): (((State) -> Void)?, DispatchQueue?) = lock.withLock {
            if case .cancelled = state { return (nil, nil) }
            if case .failed = state, case .failed = s { return (nil, nil) }
            state = s; return (stateHandler, queue)
        }
        if let h, let q { q.async { h(s) } }
    }

    public func start(queue q: DispatchQueue) {
        lock.withLock { queue = q }
        setState(.preparing)
        Thread.detachNewThread { [self] in
            if !accepted {
                guard case .hostPort(let h, let p) = endpoint, let (ss, len, fam) = sockaddrFor(host: h.s, port: p.rawValue) else {
                    setState(.failed(.dns(-2))); return
                }
                let s = socket(fam, Int32(SOCK_STREAM.rawValue), 0)
                guard s >= 0 else { setState(.failed(.errno_(errno))); return }
                setNoDelay(s, params.tcpOptions.noDelay)
                let fl = fcntl(s, F_GETFL); _ = fcntl(s, F_SETFL, fl | O_NONBLOCK)
                var a = ss
                var r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Glibc.connect(s, $0, len) } }
                if r != 0 && errno == EINPROGRESS {
                    var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
                    let t = params.tcpOptions.connectionTimeout > 0 ? params.tcpOptions.connectionTimeout * 1000 : 30_000
                    let n = poll(&pfd, 1, Int32(t))
                    if n == 0 { close(s); setState(.failed(.posix(.ETIMEDOUT))); return }
                    var err: Int32 = 0; var el = socklen_t(MemoryLayout<Int32>.size)
                    getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &el)
                    r = err == 0 ? 0 : -1; if err != 0 { errno = err }
                }
                if r != 0 { let e = errno; close(s); setState(.failed(.errno_(e))); return }
                _ = fcntl(s, F_SETFL, fl)
                let cancelled: Bool = lock.withLock { if finished { return true }; fd = s; return false }
                if cancelled { close(s); return }
            } else {
                setNoDelay(fd, params.tcpOptions.noDelay)
            }
            if ws != nil {
                guard serverHandshake() else { return }
            }
            setState(.ready)
            readLoop()
        }
    }

    // MARK: reading

    private func rawRead(_ out: inout Data) -> Bool {
        let s: Int32 = lock.withLock { fd }
        guard s >= 0 else { return false }
        var tmp = [UInt8](repeating: 0, count: 65536)
        let n = recv(s, &tmp, tmp.count, 0)
        if n > 0 { out.append(contentsOf: tmp[0..<n]); return true }
        let e = errno
        lock.withLock {
            if n == 0 { eof = true } else if !finished { readErr = .errno_(e) }
        }
        if n < 0, !lock.withLock({ finished }) { setState(.failed(.errno_(e))) }
        return false
    }

    private func readLoop() {
        if ws != nil { wsReadLoop(); return }
        while true {
            var d = Data()
            let ok = rawRead(&d)
            lock.withLock { buf.append(d) }
            serve()
            if !ok { return }
        }
    }

    /// Hands buffered bytes to waiting receives, in order, on the connection's queue.
    private func serve() {
        var calls: [() -> Void] = []
        let q: DispatchQueue? = lock.withLock {
            while let p = pending.first {
                if p.message {
                    if let m = wsMessages.first {
                        wsMessages.removeFirst(); pending.removeFirst()
                        let ctx = ContentContext(identifier: "ws", metadata: [m.1])
                        calls.append { p.cb(m.0, ctx, true, nil) }; continue
                    }
                    if eof || readErr != nil || finished {
                        pending.removeFirst()
                        let e = readErr ?? (finished ? NWError.posix(.ECANCELED) : nil)
                        calls.append { p.cb(nil, nil, true, e) }; continue
                    }
                    break
                }
                if buf.count >= p.min {
                    let n = min(buf.count, p.max)
                    let d = Data(buf.prefix(n)); buf.removeFirst(n); pending.removeFirst()
                    calls.append { p.cb(d, nil, false, nil) }; continue
                }
                if eof {
                    pending.removeFirst()
                    let d = buf.isEmpty ? nil : Data(buf); buf.removeAll()
                    calls.append { p.cb(d, nil, true, nil) }; continue
                }
                if let e = readErr ?? (finished ? NWError.posix(.ECANCELED) : nil) {
                    pending.removeFirst()
                    calls.append { p.cb(nil, nil, false, e) }; continue
                }
                break
            }
            return queue
        }
        guard let q, !calls.isEmpty else { return }
        q.async { calls.forEach { $0() } }
    }

    public func receive(minimumIncompleteLength: Int, maximumLength: Int, completion: @escaping (Data?, ContentContext?, Bool, NWError?) -> Void) {
        lock.withLock { pending.append((max(1, minimumIncompleteLength), maximumLength, false, completion)) }
        serve()
    }
    public func receiveMessage(completion: @escaping (Data?, ContentContext?, Bool, NWError?) -> Void) {
        lock.withLock { pending.append((0, 0, true, completion)) }
        serve()
    }

    // MARK: writing

    public func send(content: Data?, contentContext: ContentContext = .defaultMessage, isComplete: Bool = true, completion: SendCompletion) {
        var bytes = content ?? Data()
        if ws != nil {
            let m = contentContext.metadata.first as? NWProtocolWebSocket.Metadata
            bytes = wsFrame(m?.opcode ?? .binary, bytes, closeCode: m?.closeCode)
        }
        writeQueue.async { [self] in
            let s: Int32 = lock.withLock { fd }
            var err: NWError? = s < 0 ? .posix(.ENOTCONN) : nil
            if err == nil {
                var off = 0
                bytes.withUnsafeBytes { p in
                    while off < p.count {
                        let n = Glibc.send(s, p.baseAddress! + off, p.count - off, Int32(MSG_NOSIGNAL))
                        if n <= 0 { if errno == EINTR { continue }; err = .errno_(errno); return }
                        off += n
                    }
                }
            }
            if let e = err, !lock.withLock({ finished }) { setState(.failed(e)) }
            if case .contentProcessed(let cb) = completion, let q = lock.withLock({ queue }) { q.async { cb(err) } }
        }
    }

    public func cancel() {
        let s: Int32? = lock.withLock {
            if finished { return nil }
            finished = true; let s = fd; return s
        }
        guard let s else { return }
        if s >= 0 { shutdown(s, Int32(SHUT_RDWR)) }
        writeQueue.async { if s >= 0 { close(s) } }
        let (h, q): (((State) -> Void)?, DispatchQueue?) = lock.withLock { state = .cancelled; return (stateHandler, queue) }
        if let h, let q { q.async { h(.cancelled) } }
        serve()
    }

    // MARK: WebSocket (server side, for the harness's stand-in relay)

    private func serverHandshake() -> Bool {
        var head = Data()
        while head.range(of: Data("\r\n\r\n".utf8)) == nil {
            if !rawRead(&head) { cancel(); return false }
            if head.count > 65536 { cancel(); return false }
        }
        let r = head.range(of: Data("\r\n\r\n".utf8))!
        let rest = head[r.upperBound...]
        let lines = String(decoding: head[..<r.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        var headers: [(name: String, value: String)] = []
        for l in lines.dropFirst() { if let c = l.firstIndex(of: ":") {
            headers.append((String(l[..<c]), String(l[l.index(after: c)...]).trimmingCharacters(in: .whitespaces))) } }
        let key = headers.first { $0.name.lowercased() == "sec-websocket-key" }?.value ?? ""
        var resp = NWProtocolWebSocket.Response(status: .accept, subprotocol: nil)
        if let (q, h) = ws?.requestHandler { q.sync { resp = h([], headers) } }
        let s: Int32 = lock.withLock { fd }
        if resp.status != .accept {
            let no = "HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n"; _ = no.withCString { Glibc.send(s, $0, strlen($0), Int32(MSG_NOSIGNAL)) }
            cancel(); return false
        }
        let accept = Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
        let ok = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(accept)\r\n\r\n"
        _ = ok.withCString { Glibc.send(s, $0, strlen($0), Int32(MSG_NOSIGNAL)) }
        lock.withLock { buf = Data(rest) }
        return true
    }

    private func wsFrame(_ op: NWProtocolWebSocket.Opcode, _ payload: Data, closeCode: NWProtocolWebSocket.CloseCode?) -> Data {
        let code: UInt8 = { switch op { case .cont: return 0; case .text: return 1; case .binary: return 2; case .close: return 8; case .ping: return 9; case .pong: return 10 } }()
        var p = payload
        if op == .close { let c = (closeCode ?? .protocolCode(.normalClosure)).raw; p = Data([UInt8(c >> 8), UInt8(c & 0xff)]) + payload.prefix(123) }
        var f = Data([0x80 | code])
        if p.count < 126 { f.append(UInt8(p.count)) }
        else if p.count < 65536 { f.append(126); f.append(UInt8(p.count >> 8)); f.append(UInt8(p.count & 0xff)) }
        else { f.append(127); for i in (0..<8).reversed() { f.append(UInt8((UInt64(p.count) >> (8 * UInt64(i))) & 0xff)) } }
        return f + p
    }

    private func wsReadLoop() {
        var frag = Data(); var fragOp: UInt8 = 0
        func need(_ n: Int) -> Bool {
            while lock.withLock({ buf.count }) < n {
                var d = Data(); let ok = rawRead(&d); lock.withLock { buf.append(d) }
                if !ok { serve(); return false }
            }
            return true
        }
        func take(_ n: Int) -> Data { lock.withLock { let d = Data(buf.prefix(n)); buf.removeFirst(n); return d } }
        while true {
            guard need(2) else { return }
            let h = take(2)
            let fin = h[h.startIndex] & 0x80 != 0, op = h[h.startIndex] & 0x0f
            let masked = h[h.startIndex + 1] & 0x80 != 0
            var len = Int(h[h.startIndex + 1] & 0x7f)
            if len == 126 { guard need(2) else { return }; let e = take(2); len = Int(e[e.startIndex]) << 8 | Int(e[e.startIndex + 1]) }
            else if len == 127 { guard need(8) else { return }; let e = take(8); len = e.reduce(0) { $0 << 8 | Int($1) } }
            var mask = Data(repeating: 0, count: 4)
            if masked { guard need(4) else { return }; mask = take(4) }
            guard need(len) else { return }
            var payload = take(len)
            if masked { payload = Data(payload.enumerated().map { $0.element ^ mask[mask.startIndex + $0.offset % 4] }) }
            switch op {
            case 9:
                if ws?.autoReplyPing == true { send(content: payload, contentContext: .init(identifier: "pong", metadata: [NWProtocolWebSocket.Metadata(opcode: .pong)]), completion: .idempotent) }
                deliver(payload, .ping)
            case 10: deliver(payload, .pong)
            case 8:
                let m = NWProtocolWebSocket.Metadata(opcode: .close)
                var body = payload
                if payload.count >= 2 { m.closeCode = .init(raw: UInt16(payload[payload.startIndex]) << 8 | UInt16(payload[payload.startIndex + 1])); body = payload.dropFirst(2) }
                lock.withLock { wsMessages.append((Data(body), m)) }; serve()
            case 0:
                frag += payload
                if fin { deliver(frag, fragOp == 1 ? .text : .binary); frag = Data() }
            default:
                if fin { deliver(payload, op == 1 ? .text : .binary) } else { frag = payload; fragOp = op }
            }
        }
    }
    private func deliver(_ d: Data, _ op: NWProtocolWebSocket.Opcode) {
        lock.withLock { wsMessages.append((d, NWProtocolWebSocket.Metadata(opcode: op))) }
        serve()
    }
}

public final class NWListener {
    public enum State: CustomStringConvertible {
        case setup, waiting(NWError), ready, failed(NWError), cancelled
        public var description: String {
            switch self { case .setup: return "setup"; case .waiting(let e): return "waiting(\(e))"; case .ready: return "ready"
            case .failed(let e): return "failed(\(e))"; case .cancelled: return "cancelled" }
        }
    }
    public struct Service {
        public let name: String?, type: String, domain: String?, txtRecord: Data?
        public init(name: String? = nil, type: String, domain: String? = nil, txtRecord: Data? = nil) {
            self.name = name; self.type = type; self.domain = domain; self.txtRecord = txtRecord
        }
    }
    /// Recorded only (no Bonjour on Linux). The last advertised name is readable for tests.
    public var service: Service?
    public var stateUpdateHandler: ((State) -> Void)?
    public var newConnectionHandler: ((NWConnection) -> Void)?
    public private(set) var port: NWEndpoint.Port?
    let params: NWParameters
    private var fd: Int32 = -1
    private let lock = NSLock()
    private var done = false

    public init(using p: NWParameters, on port: NWEndpoint.Port) throws {
        _ = ignoreSigpipe
        params = p
        var host = "0.0.0.0"
        if case .hostPort(let h, let lp)? = p.requiredLocalEndpoint { host = h.s; if port.rawValue == 0 { self.port = lp } }
        let want = port.rawValue != 0 ? port.rawValue : (self.port?.rawValue ?? 0)
        guard let (ss, len, fam) = sockaddrFor(host: host, port: want) else { throw NWError.dns(-2) }
        let s = socket(fam, Int32(SOCK_STREAM.rawValue), 0)
        guard s >= 0 else { throw NWError.errno_(errno) }
        var one: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var a = ss
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(s, $0, len) } }
        if r != 0 { let e = errno; close(s); throw NWError.errno_(e) }
        guard listen(s, 64) == 0 else { let e = errno; close(s); throw NWError.errno_(e) }
        var bound = sockaddr_storage(); var bl = socklen_t(MemoryLayout<sockaddr_storage>.size)
        _ = withUnsafeMutablePointer(to: &bound) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(s, $0, &bl) } }
        self.port = NWEndpoint.Port(rawValue: describePeer(bound).1)
        fd = s
    }
    public convenience init(using p: NWParameters) throws { try self.init(using: p, on: .any) }

    public func start(queue: DispatchQueue) {
        let h = stateUpdateHandler
        queue.async { h?(.ready) }
        Thread.detachNewThread { [self] in
            while true {
                var ss = sockaddr_storage(); var l = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let s: Int32 = lock.withLock { fd }
                let c = withUnsafeMutablePointer(to: &ss) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(s, $0, &l) } }
                if c < 0 { if errno == EINTR { continue }; return }
                if lock.withLock({ done }) { close(c); return }
                let (h, p) = describePeer(ss)
                let conn = NWConnection(acceptedFd: c, peer: .hostPort(host: .init(h), port: NWEndpoint.Port(rawValue: p)!), params: params)
                let handler = newConnectionHandler
                queue.async { if let handler { handler(conn) } else { conn.cancel() } }
            }
        }
    }
    public func cancel() {
        let s: Int32 = lock.withLock { done = true; return fd }
        shutdown(s, Int32(SHUT_RDWR)); close(s)
        stateUpdateHandler?(.cancelled)
    }
}

public final class NWBrowser {
    public enum Descriptor { case bonjour(type: String, domain: String?); case bonjourWithTXTRecord(type: String, domain: String?) }
    public struct Result: Hashable {
        public enum Metadata: Hashable { case none; case bonjour(NWTXTRecord) }
        public let endpoint: NWEndpoint
        public let metadata: Metadata
        public enum Change: Hashable { case identical }
    }
    public var browseResultsChangedHandler: ((Set<Result>, Set<Result.Change>) -> Void)?
    public var stateUpdateHandler: ((Any) -> Void)?
    public init(for: Descriptor, using: NWParameters) {}
    /// No Bonjour on Linux: never reports a result.
    public func start(queue: DispatchQueue) {}
    public func cancel() {}
}
