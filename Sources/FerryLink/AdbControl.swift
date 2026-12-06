import Foundation

/// Controls the phone over Wi-Fi with adb, for when there is no USB cable (opt-in: the user enables
/// "Wireless debugging" on the phone and has adb installed).
///
/// Input goes through one long-lived `adb -s <serial> shell` process: each event is a line written to its
/// stdin, so there is no adb spawn per event. (The phone still starts one `input` program per command.)
///
/// Threading: every Process and every stdin write runs on a private serial queue, never the main thread.
/// Completion handlers are called on the main thread. `log` is called from the adb queue.
/// Arguments are always passed as arrays, never through a shell on the Mac.
final class AdbControl {
    private let log: (String) -> Void
    private let adbExe: String?
    private let q = DispatchQueue(label: "ferry.adb")

    // State below is only touched on `q`.
    private var serial: String?          // "ip:port" of the connected wireless device
    var connectedSerial: String? { serial }
    private var wanted = false           // false after disconnect(): do not restart the shell
    private var shell: Process?          // the long-lived `adb -s <serial> shell`
    private var stdin: FileHandle?       // its stdin pipe, kept open while the shell runs
    private var shellStarted = Date.distantPast
    private var retries = 0

    // Read from any thread; the lock is held only for the read or write itself.
    private let stateLock = NSLock()
    private var live = false

    init(log: @escaping (String) -> Void) {
        self.log = log
        self.adbExe = Self.adbPath()
    }

    /// True while the shell process for a connected phone is running.
    var isConnected: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return live
    }

    private func setLive(_ value: Bool) {
        stateLock.lock(); live = value; stateLock.unlock()
    }

    /// The first adb binary found: Homebrew (Apple silicon), Homebrew (Intel), then the Android SDK.
    /// Serial of a phone attached over USB with debugging allowed ("device" state), if any.
    static func usbSerial() -> String? {
        guard let exe = adbPath() else { return nil }
        let p = Process(); p.executableURL = URL(fileURLWithPath: exe); p.arguments = ["devices", "-l"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        for line in out.split(separator: "\n") {
            let f = line.split(separator: " ", omittingEmptySubsequences: true)
            if f.count >= 2, f[1] == "device", line.contains("usb:") { return String(f[0]) }
        }
        return nil
    }

    static func adbPath() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                          home + "/Library/Android/sdk/platform-tools/adb"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: pairing and connection

    /// Pairs with the phone's "Pair device with pairing code" service: `adb pair host:port code`.
    func pair(hostPort: String, code: String, completion: @escaping (Bool, String) -> Void) {
        q.async {
            guard let adb = self.adbExe else { return self.deliver((false, "adb not found"), completion) }
            let r = self.run(adb, ["pair", hostPort, code], timeout: 30)
            let ok = r.out.contains("Successfully paired")
            self.log("adb: pair with \(hostPort) \(ok ? "succeeded" : "failed")")   // the code is never logged
            self.deliver((ok, r.out.isEmpty ? "No response from adb" : r.out), completion)
        }
    }

    /// Connects to the phone's Wireless debugging service. A bare host (no port) is resolved to its
    /// current connect port through mDNS. On success the serial is remembered and the shell is started.
    func connect(host: String, completion: @escaping (Bool, String) -> Void) {
        q.async {
            guard let adb = self.adbExe else { return self.deliver((false, "adb not found"), completion) }

            let target: String
            if host.contains(":") {
                target = host
            } else {
                guard let found = self.discoverConnectAddress(adb, host: host) else {
                    return self.deliver((false, "No Wireless debugging service found for \(host). Turn on "
                        + "Wireless debugging on the phone, on the same Wi-Fi."), completion)
                }
                target = found
            }

            self.stopShell()
            let r = self.run(adb, ["connect", target], timeout: 10)
            guard r.out.contains("connected to") else {
                return self.deliver((false, r.out.isEmpty ? "adb connect failed" : r.out), completion)
            }
            // "connected to" is not enough: the device must be in the "device" state (not unauthorized/offline).
            let state = self.run(adb, ["-s", target, "get-state"], timeout: 5).out
            guard state == "device" else {
                let why = state.isEmpty ? "not ready" : state
                return self.deliver((false, "Connected to \(target), but the phone is \(why). "
                    + "Accept the debugging prompt on the phone."), completion)
            }

            self.serial = target
            self.wanted = true
            self.retries = 0
            guard self.startShell() else {
                self.serial = nil
                self.wanted = false
                return self.deliver((false, "Could not start the adb shell for \(target)"), completion)
            }
            self.log("adb: connected to \(target)")
            self.deliver((true, "Connected to \(target)"), completion)
        }
    }

    /// Stops the shell, forgets the serial, and runs `adb disconnect` for wireless devices.
    func disconnect() {
        q.async {
            self.wanted = false
            self.retries = 0
            self.stopShell()
            if let s = self.serial {
                if s.contains(":"), let adb = self.adbExe { _ = self.run(adb, ["disconnect", s], timeout: 5) }
                self.log("adb: disconnected \(s)")
            }
            self.serial = nil
        }
    }

    /// Finds "ip:port" for the phone's connect service in `adb mdns services` output. Runs on `q`.
    /// Lines look like: `adb-<name>._adb-tls-connect._tcp<TAB>192.168.1.20:37011`.
    private func discoverConnectAddress(_ adb: String, host: String) -> String? {
        let out = run(adb, ["mdns", "services"], timeout: 8).out
        for line in out.split(whereSeparator: \.isNewline) where line.contains("_adb-tls-connect._tcp") {
            // The address is the last column. Require "host:" so 192.168.1.1 does not match 192.168.1.10.
            guard let addr = line.split(whereSeparator: { $0 == "\t" || $0 == " " }).last,
                  addr.hasPrefix(host + ":") else { continue }
            return String(addr)
        }
        return nil
    }

    // MARK: device size

    /// Reads the screen size with `adb shell wm size`. Coordinates passed to the input methods are in this space.
    func screenSize(completion: @escaping ((Int, Int)?) -> Void) {
        q.async {
            guard let adb = self.adbExe, let s = self.serial else { return self.deliver(nil, completion) }
            let out = self.run(adb, ["-s", s, "shell", "wm", "size"], timeout: 5).out
            // "Override size" wins when set (that is the space input coordinates use); else "Physical size".
            var size: (Int, Int)?
            for label in ["Override size:", "Physical size:"] where size == nil {
                guard let line = out.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix(label) }) else { continue }
                let dims = line.dropFirst(label.count).split(separator: "x")
                    .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
                if dims.count == 2 { size = (dims[0], dims[1]) }
            }
            self.deliver(size, completion)
        }
    }

    // MARK: input (written to the persistent shell; fire-and-forget)

    func tap(x: Int, y: Int) {
        send("input tap \(x) \(y)")
    }

    func swipe(x1: Int, y1: Int, x2: Int, y2: Int, ms: Int) {
        send("input swipe \(x1) \(y1) \(x2) \(y2) \(ms)")
    }

    func key(_ androidKeycode: Int) {
        send("input keyevent \(androidKeycode)")
    }

    func text(_ s: String) {
        guard !s.isEmpty else { return }
        send("input text \(Self.inputTextArgument(s))")
    }

    /// Low-latency drag, one event per call. `down: false` is a release (UP). `down: true` is DOWN on the
    /// first press and MOVE while the finger is held (`move: true`).
    func touch(down: Bool, x: Int, y: Int, move: Bool) {
        let action = !down ? "UP" : (move ? "MOVE" : "DOWN")
        send("input motionevent \(action) \(x) \(y)")
    }

    /// Argument for `input text`. Whitespace becomes %s (which `input` turns back into a space). Other control
    /// characters are dropped, because a newline would start a second command on the device. The result is
    /// wrapped in single quotes, so the device shell passes everything else through literally.
    static func inputTextArgument(_ s: String) -> String {
        var body = ""
        for c in s {
            if c.isWhitespace {
                body += "%s"
            } else if let a = c.asciiValue, a < 0x20 || a == 0x7F {
                continue
            } else if c == "'" {
                body += "'\\''"          // close the quote, emit an escaped quote, reopen
            } else {
                body.append(c)
            }
        }
        return "'" + body + "'"
    }

    // MARK: shell process (all of this runs on `q`)

    /// Starts `adb -s <serial> shell` with a stdin pipe that stays open. Returns false if it could not start.
    @discardableResult
    private func startShell() -> Bool {
        guard let adb = adbExe, let serial = serial else { return false }
        let inPipe = Pipe(), errPipe = Pipe()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["-s", serial, "shell"]
        p.standardInput = inPipe
        p.standardOutput = FileHandle.nullDevice      // commands go in; results are not needed
        p.standardError = errPipe

        // Drain stderr so the pipe never fills and stalls the shell. Log what it prints.
        let log = self.log
        errPipe.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            if d.isEmpty { h.readabilityHandler = nil; return }
            let s = String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { log("adb shell: \(s)") }
        }
        p.terminationHandler = { [weak self] proc in
            self?.q.async { self?.shellExited(proc) }
        }

        do { try p.run() } catch {
            log("adb: cannot start shell: \(error.localizedDescription)")
            return false
        }
        // Writing to a pipe whose reader died would raise SIGPIPE and kill Ferry. Turn it into a write error.
        _ = fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        shell = p
        stdin = inPipe.fileHandleForWriting
        shellStarted = Date()
        setLive(true)
        return true
    }

    /// Stops the shell without restarting it.
    private func stopShell() {
        let p = shell
        shell = nil
        p?.terminationHandler = nil
        try? stdin?.close()          // EOF lets the shell exit on its own
        stdin = nil
        if p?.isRunning == true { p?.terminate() }
        setLive(false)
    }

    /// Called when the shell exits. Restarts it (reconnecting Wi-Fi first) unless the user disconnected.
    private func shellExited(_ proc: Process) {
        guard proc === shell else { return }        // a shell we already replaced or stopped
        shell = nil
        stdin = nil
        setLive(false)
        guard wanted, let s = serial else { return }
        // A shell that lived a while means the link was fine and this is a fresh drop; reset the retry count.
        if Date().timeIntervalSince(shellStarted) > 10 { retries = 0 }
        log("adb: shell for \(s) ended; reconnecting")
        scheduleReconnect()
    }

    /// Retries in 2 s steps, up to 20 times in a row, then gives up until the user connects again.
    private func scheduleReconnect() {
        retries += 1
        guard retries <= 20 else {
            wanted = false
            log("adb: giving up after \(retries - 1) reconnect attempts")
            return
        }
        q.asyncAfter(deadline: .now() + 2) { [weak self] in self?.reconnectShell() }
    }

    private func reconnectShell() {
        guard wanted, shell == nil, let adb = adbExe, let s = serial else { return }
        if s.contains(":") { _ = run(adb, ["connect", s], timeout: 5) }   // re-establish the Wi-Fi link
        if !startShell() { scheduleReconnect() }
    }

    /// Queues one command line for the shell. Dropped when no shell is running (see isConnected).
    private func send(_ command: String) {
        q.async {
            guard let h = self.stdin else { return }
            do {
                try h.write(contentsOf: Data((command + "\n").utf8))
            } catch {
                // The pipe broke, so the shell died. shellExited() will restart it.
                self.log("adb: write failed (\(error.localizedDescription))")
            }
        }
    }

    // MARK: helpers

    /// Runs adb once and waits for it. Call only on `q`. Output goes to a temp file rather than a pipe,
    /// so a daemon that inherits the descriptors cannot hang the read. The process is killed after `timeout`.
    private func run(_ exe: String, _ args: [String], timeout: TimeInterval) -> (status: Int32, out: String) {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-adb-\(UUID().uuidString).txt")
        _ = FileManager.default.createFile(atPath: tmp.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let outHandle = try? FileHandle(forWritingTo: tmp) else { return (-1, "cannot create temp file") }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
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

    /// Delivers a completion on the main thread.
    private func deliver<T>(_ value: T, _ completion: @escaping (T) -> Void) {
        DispatchQueue.main.async { completion(value) }
    }
}
