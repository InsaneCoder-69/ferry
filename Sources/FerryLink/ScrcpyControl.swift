import Foundation

/// Low-latency control of an Android phone over Wi-Fi through the scrcpy server (control channel only,
/// no video or audio). The Mac pushes the server jar with adb, starts it with `adb shell app_process`, then
/// speaks the scrcpy v5 control protocol over a TCP socket that adb forwards to the server.
///
/// Wire format: scrcpy 5.0.1 (app/src/control_msg.c; server ControlMessageReader.java). All integers are big-endian.
/// The server jar must match `version` exactly. Provenance and license: vendor/scrcpy/NOTICE.md.
///
/// Threading: every Process, socket write and piece of state runs on one private serial queue.
/// `isRunning` is a lock-protected read. Completions are called on the main thread. `log` is called from background threads.
final class ScrcpyControl {

    /// Android MotionEvent actions used for touch.
    enum TouchAction: UInt8 {
        case down = 0, up = 1, move = 2
    }

    // Control message types (server ControlMessage.TYPE_*).
    static let typeInjectKeycode: UInt8 = 0
    static let typeInjectText: UInt8 = 1
    static let typeInjectTouch: UInt8 = 2
    static let typeInjectScroll: UInt8 = 3
    static let typeBackOrScreenOn: UInt8 = 4
    static let typeSetClipboard: UInt8 = 9

    static let pointerIdGenericFinger: Int64 = -2   // SC_POINTER_ID_GENERIC_FINGER: touch from a finger
    static let injectTextMaxBytes = 300             // server INJECT_TEXT_MAX_LENGTH
    static let clipboardMaxBytes = 256 * 1024 - 14  // server CLIPBOARD_TEXT_MAX_LENGTH
    static let devicePath = "/data/local/tmp/scrcpy-server.jar"
    static let portFirst = 27183, portLast = 27199  // scrcpy's default forward port range
    static let deviceNameBytes = 64                 // device name field sent by the server

    private let adbPath: String
    private let serial: String
    private let serverJar: URL
    private let version: String
    private let log: (String) -> Void
    /// Mirror mode: the server also streams the screen as H.264. No MediaProjection, so no "start casting?" prompt.
    let video: Bool
    /// Called on the main thread with (flags, Annex B data): flags bit 0 = stream header (SPS/PPS), bit 1 = key frame.
    var onVideo: ((UInt8, Data) -> Void)?
    private var videoFD: Int32 = -1

    private let q = DispatchQueue(label: "ferry.scrcpy")
    // Touched only on q.
    private var process: Process?
    private var socketFD: Int32 = -1
    private var forwardedPort: Int?
    private var generation = 0          // bumped by every teardown, so stale reader callbacks are ignored
    private var clipboardSequence: UInt64 = 0

    private let stateLock = NSLock()
    private var running = false

    init(adbPath: String, serial: String, serverJar: URL, version: String, video: Bool = false, log: @escaping (String) -> Void) {
        self.video = video
        self.adbPath = adbPath
        self.serial = serial
        self.serverJar = serverJar
        self.version = version
        self.log = log
    }

    /// True from a successful start() until stop() or the server going away.
    var isRunning: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return running
    }

    private func setRunning(_ value: Bool) {
        stateLock.lock(); running = value; stateLock.unlock()
    }

    // MARK: session

    /// Pushes the server, forwards a port, starts the server, and connects its control socket (retrying for about 3 s).
    func start(completion: @escaping (Bool, String) -> Void) {
        q.async {
            let result = self.startOnQueue()
            DispatchQueue.main.async { completion(result.0, result.1) }
        }
    }

    /// Ends the session: closes the socket, kills the server process, and removes the port forward.
    func stop() {
        q.async { self.teardown(reason: "stopped") }
    }

    private func startOnQueue() -> (Bool, String) {
        teardown(reason: nil)
        func fail(_ message: String) -> (Bool, String) {
            teardown(reason: nil)
            log("scrcpy: \(message)")
            return (false, message)
        }

        guard FileManager.default.fileExists(atPath: serverJar.path) else {
            return fail("server jar not found at \(serverJar.path)")
        }
        let push = run(["-s", serial, "push", serverJar.path, Self.devicePath], timeout: 60)
        guard push.status == 0 else { return fail("adb push failed: \(push.out)") }

        // scid is a 31-bit value; the server listens on the abstract socket "scrcpy_<scid as 8 hex digits>".
        let scid = UInt32.random(in: 0...0x7FFF_FFFF)
        let socketName = "scrcpy_" + String(format: "%08x", scid)
        guard let port = forwardLocalPort(socketName: socketName) else {
            return fail("no free forward port in \(Self.portFirst)-\(Self.portLast)")
        }
        forwardedPort = port

        guard let proc = launchServer(scid: scid) else { return fail("could not start adb shell") }
        process = proc

        // With video the server accepts the video socket first (it carries the dummy byte and the name), then control.
        // With video: the server sends the dummy byte on the video socket as soon as it is accepted, but the device
        // name and codec header only after the control socket is connected too.
        if video {
            guard let vfd = connectDummy(port: port, proc: proc, deadline: Date().addingTimeInterval(5)) else {
                return fail(proc.isRunning ? "server did not answer on port \(port)" : "server exited during startup (status \(proc.terminationStatus))")
            }
            guard let cfd = plainConnect(port: port) else { close(vfd); return fail("control socket refused") }
            // 64-byte device name, then the 4-byte codec id ("h264"); sizes come later as session packets.
            guard let meta = Self.readExact(vfd, Self.deviceNameBytes + 4) else { close(vfd); close(cfd); return fail("no video header") }
            let name = String(decoding: meta.prefix(Self.deviceNameBytes).prefix(while: { $0 != 0 }), as: UTF8.self)
            videoFD = vfd
            startVideoReader(fd: vfd)
            socketFD = cfd
            startReader(fd: cfd)
            setRunning(true)
            log("scrcpy: mirroring \(name) (port \(port))")
            return (true, "Connected to \(name)")
        }
        guard let conn = connectControl(port: port, proc: proc, deadline: Date().addingTimeInterval(3)) else {
            if proc.isRunning {
                return fail("server did not answer on port \(port)")
            }
            return fail("server exited during startup (status \(proc.terminationStatus))")
        }
        socketFD = conn.fd
        startReader(fd: conn.fd)
        setRunning(true)
        log("scrcpy: connected to \(conn.name) (port \(port), scid \(String(format: "%08x", scid)))")
        return (true, "Connected to \(conn.name)")
    }

    /// Tries the scrcpy port range in order; the first forward that adb accepts wins.
    private func forwardLocalPort(socketName: String) -> Int? {
        for port in Self.portFirst...Self.portLast {
            if run(["-s", serial, "forward", "tcp:\(port)", "localabstract:\(socketName)"], timeout: 10).status == 0 {
                return port
            }
        }
        return nil
    }

    /// `adb -s <serial> shell CLASSPATH=... app_process / com.genymobile.scrcpy.Server <version> key=value...`
    /// This is the argument order the official client uses (app/src/server.c). Output is drained to the log.
    private func launchServer(scid: UInt32) -> Process? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adbPath)
        p.arguments = ["-s", serial, "shell",
                       "CLASSPATH=" + Self.devicePath, "app_process", "/", "com.genymobile.scrcpy.Server",
                       version,
                       "scid=" + String(format: "%08x", scid),
                       "log_level=info", "tunnel_forward=true",
                       ] + (video ? ["video=true", "video_codec=h264", "stay_awake=true"] + Self.mirrorTuning()
                                  : ["video=false"]) + ["audio=false", "control=true", "cleanup=true",
                       "clipboard_autosync=false"]   // the phone's clipboard is not streamed to the Mac
        let pipe = Pipe()
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = pipe
        p.standardError = pipe
        let log = self.log
        pipe.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty { h.readabilityHandler = nil; return }
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                log("scrcpy server: \(line)")
            }
        }
        p.terminationHandler = { [weak self] ended in
            self?.q.async { self?.processEnded(ended) }
        }
        do {
            try p.run()
            return p
        } catch {
            log("scrcpy: cannot run adb: \(error.localizedDescription)")
            return nil
        }
    }

    /// Connects to the forwarded port until the server answers, or the deadline passes. Runs on q.
    /// adb accepts TCP even before the server listens, so an answer is proven by reading the 1 dummy byte
    /// plus the 64-byte device name (the server sends these on the first socket it accepts: this one).
    private func connectControl(port: Int, proc: Process, deadline: Date) -> (fd: Int32, name: String)? {
        while Date() < deadline && proc.isRunning {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var handshakeTimeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &handshakeTimeout, socklen_t(MemoryLayout<timeval>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(port).bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
            if connected, let info = Self.readExact(fd, 1 + Self.deviceNameBytes) {
                var blocking = timeval(tv_sec: 0, tv_usec: 0)   // the reader thread blocks until the socket closes
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &blocking, socklen_t(MemoryLayout<timeval>.size))
                let name = info.dropFirst().prefix(while: { $0 != 0 })
                return (fd, String(decoding: name, as: UTF8.self))
            }
            close(fd)
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }

    /// Connects until the server answers with its 1 dummy byte (adb accepts TCP before the server listens).
    private func connectDummy(port: Int, proc: Process, deadline: Date) -> Int32? {
        while Date() < deadline && proc.isRunning {
            if let fd = plainConnect(port: port) {
                var t = timeval(tv_sec: 2, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
                if Self.readExact(fd, 1) != nil {
                    var blocking = timeval(tv_sec: 0, tv_usec: 0)
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &blocking, socklen_t(MemoryLayout<timeval>.size))
                    return fd
                }
                close(fd)
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }

    /// A TCP connection to the forwarded port with no handshake read (the control socket after the video socket).
    private func plainConnect(port: Int) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 } }
        if ok { return fd }
        close(fd); return nil
    }

    /// scrcpy 5 video stream, 12-byte headers. Bit 63 set: a session packet (u32 marker, u32 width, u32 height, no payload),
    /// sent at start and on every rotation. Otherwise a media packet: u64 pts with flags (bit 62 config, bit 61 key frame),
    /// u32 size, then Annex B data.
    private func startVideoReader(fd: Int32) {
        let gen = generation
        let thread = Thread { [weak self] in
            while let h = ScrcpyControl.readExact(fd, 12) {
                if h[0] & 0x80 != 0 { continue }
                let size = ScrcpyControl.beValue(Array(h[8..<12]))
                guard size > 0, size < 32 << 20, let data = ScrcpyControl.readExact(fd, size) else { break }
                let flags: UInt8 = (h[0] & 0x40 != 0 ? 1 : 0) | (h[0] & 0x20 != 0 ? 2 : 0)
                let d = Data(data)
                DispatchQueue.main.async { self?.onVideo?(flags, d) }
            }
            self?.q.async { self?.readerEnded(gen: gen) }
        }
        thread.start()
    }

    private func startReader(fd: Int32) {
        let gen = generation
        let log = self.log
        let thread = Thread { [weak self] in
            ScrcpyControl.readDeviceMessages(fd: fd, log: log)
            self?.q.async { self?.readerEnded(gen: gen) }
        }
        thread.start()
    }

    /// Reads phone-to-Mac messages until the socket closes. Clipboard text is read and discarded, never logged.
    private static func readDeviceMessages(fd: Int32, log: (String) -> Void) {
        while let type = readExact(fd, 1)?.first {
            switch type {
            case 0:   // clipboard text: u32 length + UTF-8
                guard let len = readExact(fd, 4), readExact(fd, beValue(len)) != nil else { return }
            case 1:   // ack for set_clipboard: u64 sequence
                guard readExact(fd, 8) != nil else { return }
            case 2:   // UHID output: u16 id, u16 size, data
                guard let header = readExact(fd, 4), readExact(fd, beValue(Array(header[2...3]))) != nil else { return }
            default:
                log("scrcpy: unexpected device message \(type); closing the control connection")
                return
            }
        }
    }

    private func readerEnded(gen: Int) {
        guard gen == generation else { return }   // already torn down by stop() or a new start()
        teardown(reason: "connection to the scrcpy server closed")
    }

    private func processEnded(_ ended: Process) {
        guard ended === process else { return }
        teardown(reason: "scrcpy server process exited (status \(ended.terminationStatus))")
    }

    /// Runs on q. Safe to call when nothing is running.
    private func teardown(reason: String?) {
        generation += 1
        if socketFD >= 0 {
            shutdown(socketFD, SHUT_RDWR)   // wakes the reader thread
            close(socketFD)
            socketFD = -1
        }
        if videoFD >= 0 { shutdown(videoFD, SHUT_RDWR); close(videoFD); videoFD = -1 }
        if let p = process {
            p.terminationHandler = nil
            if p.isRunning { p.terminate() }
            process = nil
        }
        if let port = forwardedPort {
            _ = run(["-s", serial, "forward", "--remove", "tcp:\(port)"], timeout: 5)
            forwardedPort = nil
        }
        setRunning(false)
        if let reason = reason { log("scrcpy: \(reason)") }
    }

    // MARK: input (each call returns at once; bytes go out in order on q)

    /// Touch at display pixels (`screenW` x `screenH` is the size the coordinates refer to).
    func touch(action: TouchAction, x: Int, y: Int, screenW: Int, screenH: Int) {
        enqueue(Self.touchBytes(action: action, x: x, y: y, screenW: screenW, screenH: screenH))
    }

    /// Android keycode (KeyEvent.KEYCODE_*). `metaState` is KeyEvent meta flags (0 for none).
    func key(androidKeycode: Int, down: Bool, metaState: Int = 0) {
        enqueue(Self.keyBytes(keycode: androidKeycode, down: down, metaState: metaState))
    }

    /// Types text. Long strings are split into chunks of at most 300 UTF-8 bytes, on character boundaries.
    func text(_ s: String) {
        for chunk in Self.textChunks(s) {
            enqueue(Self.textBytes(chunk))
        }
    }

    /// Encoder settings for mirroring. Overridable for tuning: defaults write io.github.ferry-mtp.Ferry mirrorArgs "k=v k=v".
    static func mirrorTuning() -> [String] {
        if let s = UserDefaults.standard.string(forKey: "mirrorArgs"), !s.isEmpty { return s.split(separator: " ").map(String.init) }
        return ["max_size=1920", "video_bit_rate=8000000", "max_fps=60"]
    }

    /// Turns the phone's physical display off or on; mirroring and input keep working (scrcpy SET_DISPLAY_POWER).
    /// The server restores the display when the session ends (cleanup=true).
    func setDisplayPower(_ on: Bool) { enqueue([10, on ? 1 : 0]) }

    /// The Android BACK key: a press and a release (BACK_OR_SCREEN_ON, as scrcpy sends it).
    func back() {
        enqueue(Self.backBytes(down: true))
        enqueue(Self.backBytes(down: false))
    }

    /// Scroll at a position. Values are in scroll "clicks" in the range [-16, 16], as scrcpy uses.
    func scroll(x: Int, y: Int, w: Int, h: Int, hscroll: Float, vscroll: Float) {
        enqueue(Self.scrollBytes(x: x, y: y, w: w, h: h, hscroll: hscroll, vscroll: vscroll))
    }

    /// Sets the phone clipboard. With `paste: true` the phone also pastes it into the focused field.
    func setClipboard(_ text: String, paste: Bool) {
        q.async {
            self.clipboardSequence += 1
            self.write(Self.clipboardBytes(sequence: self.clipboardSequence, text: text, paste: paste))
        }
    }

    private func enqueue(_ bytes: [UInt8]) {
        q.async { self.write(bytes) }
    }

    /// Sends a whole message on the socket. Runs on q.
    private func write(_ bytes: [UInt8]) {
        guard socketFD >= 0, !bytes.isEmpty else { return }   // not connected: drop the event
        bytes.withUnsafeBytes { buf in
            var sent = 0
            while sent < buf.count {
                let n = send(socketFD, buf.baseAddress! + sent, buf.count - sent, 0)
                if n <= 0 {
                    log("scrcpy: send failed (errno \(errno)); waiting for the reader to report the drop")
                    return
                }
                sent += n
            }
        }
    }

    // MARK: wire encoding (pure, so the layouts can be checked without a phone)

    /// 32 bytes. Pressure is u16 fixed point: 1.0 (0xFFFF) while touching, 0 on release.
    static func touchBytes(action: TouchAction, x: Int, y: Int, screenW: Int, screenH: Int) -> [UInt8] {
        var b: [UInt8] = [typeInjectTouch, action.rawValue]
        b += be64(UInt64(bitPattern: pointerIdGenericFinger))
        b += position(x: x, y: y, w: screenW, h: screenH)   // 12 bytes
        b += be16(action == .up ? 0 : 0xFFFF)                // pressure
        b += be32(0)                                         // action_button
        b += be32(0)                                         // buttons
        return b
    }

    /// 14 bytes. KeyEvent.ACTION_DOWN is 0 and ACTION_UP is 1.
    static func keyBytes(keycode: Int, down: Bool, metaState: Int) -> [UInt8] {
        var b: [UInt8] = [typeInjectKeycode, down ? 0 : 1]
        b += be32(i32bits(keycode))
        b += be32(0)                    // repeat
        b += be32(i32bits(metaState))
        return b
    }

    /// Variable length: type, u32 length, UTF-8 bytes.
    static func textBytes(_ chunk: String) -> [UInt8] {
        let data = Array(chunk.utf8)
        var b: [UInt8] = [typeInjectText]
        b += be32(UInt32(data.count))
        b += data
        return b
    }

    /// 2 bytes: type, then the KeyEvent action for BACK.
    static func backBytes(down: Bool) -> [UInt8] {
        [typeBackOrScreenOn, down ? 0 : 1]
    }

    /// 21 bytes: type, position (12), hscroll i16 fixed point, vscroll i16 fixed point, buttons (4).
    static func scrollBytes(x: Int, y: Int, w: Int, h: Int, hscroll: Float, vscroll: Float) -> [UInt8] {
        var b: [UInt8] = [typeInjectScroll]
        b += position(x: x, y: y, w: w, h: h)
        b += be16(UInt16(bitPattern: scrollFixed(hscroll)))
        b += be16(UInt16(bitPattern: scrollFixed(vscroll)))
        b += be32(0)
        return b
    }

    /// Variable length: type, u64 sequence, paste flag, u32 length, UTF-8 (truncated to the server limit).
    static func clipboardBytes(sequence: UInt64, text: String, paste: Bool) -> [UInt8] {
        let data = Array(utf8Prefix(text, maxBytes: clipboardMaxBytes).utf8)
        var b: [UInt8] = [typeSetClipboard]
        b += be64(sequence)
        b.append(paste ? 1 : 0)
        b += be32(UInt32(data.count))
        b += data
        return b
    }

    /// scrcpy's scroll encoding: value / 16 clamped to [-1, 1], then 2^15 fixed point, clamped to Int16.
    static func scrollFixed(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        let norm = min(max(value / 16, -1), 1)
        let i = Int32(norm * 32768)          // truncates, as the C code does (f * 0x1p15)
        return Int16(clamping: min(i, 32767))
    }

    static func position(x: Int, y: Int, w: Int, h: Int) -> [UInt8] {
        var b: [UInt8] = []
        b += be32(i32bits(x))
        b += be32(i32bits(y))
        b += be16(UInt16(clamping: w))
        b += be16(UInt16(clamping: h))
        return b
    }

    /// Splits text into pieces of at most `injectTextMaxBytes` UTF-8 bytes, never splitting a scalar.
    static func textChunks(_ s: String) -> [String] {
        var chunks: [String] = []
        var current = ""
        var currentBytes = 0
        for scalar in s.unicodeScalars {
            let n = String(scalar).utf8.count
            if currentBytes + n > injectTextMaxBytes {
                chunks.append(current)
                current = ""
                currentBytes = 0
            }
            current.unicodeScalars.append(scalar)
            currentBytes += n
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }

    /// The longest prefix of `s` that fits in `maxBytes` UTF-8 bytes, cut at a scalar boundary.
    static func utf8Prefix(_ s: String, maxBytes: Int) -> String {
        var out = ""
        var bytes = 0
        for scalar in s.unicodeScalars {
            let n = String(scalar).utf8.count
            if bytes + n > maxBytes { break }
            out.unicodeScalars.append(scalar)
            bytes += n
        }
        return out
    }

    static func i32bits(_ v: Int) -> UInt32 {
        UInt32(bitPattern: Int32(truncatingIfNeeded: v))
    }

    static func be16(_ v: UInt16) -> [UInt8] {
        [UInt8(truncatingIfNeeded: v >> 8), UInt8(truncatingIfNeeded: v)]
    }

    static func be32(_ v: UInt32) -> [UInt8] {
        (0..<4).reversed().map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) }
    }

    static func be64(_ v: UInt64) -> [UInt8] {
        (0..<8).reversed().map { UInt8(truncatingIfNeeded: v >> ($0 * 8)) }
    }

    static func beValue(_ bytes: [UInt8]) -> Int {
        bytes.reduce(0) { ($0 << 8) | Int($1) }
    }

    // MARK: socket and process helpers

    /// Reads exactly `n` bytes. Returns nil on EOF, error, or the handshake timeout.
    static func readExact(_ fd: Int32, _ n: Int) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: n)
        var got = 0
        while got < n {
            let r = out.withUnsafeMutableBytes { recv(fd, $0.baseAddress! + got, n - got, 0) }
            if r <= 0 { return nil }
            got += r
        }
        return out
    }

    /// Runs adb once and waits for it. Call only on q. Output goes to a temp file (not a pipe), so a
    /// daemon that inherits the descriptors cannot hang the read. The process is killed after `timeout`.
    private func run(_ args: [String], timeout: TimeInterval) -> (status: Int32, out: String) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-scrcpy-\(UUID().uuidString).txt")
        _ = FileManager.default.createFile(atPath: tmp.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let outHandle = try? FileHandle(forWritingTo: tmp) else { return (-1, "cannot create temp file") }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: adbPath)
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = outHandle
        p.standardError = outHandle
        do { try p.run() } catch {
            try? outHandle.close()
            return (-1, error.localizedDescription)
        }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        p.waitUntilExit()
        killer.cancel()
        try? outHandle.close()

        let text = (try? String(contentsOf: tmp, encoding: .utf8)) ?? ""
        return (p.terminationStatus, text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
