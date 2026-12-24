// Wired Internet: the phone's own USB tethering, used by the Mac over the cable.
//
// Every Android phone shares its internet over USB as RNDIS, which macOS has no driver for. Ferry speaks RNDIS itself,
// from user space: it opens the phone's two RNDIS interfaces, leases an address from the phone (DHCP), and moves every
// Ethernet frame both ways between the cable and a utun network interface that Ferry's helper (ferry-netd, installed
// once with the user's password) creates and makes the Mac's internet. Nothing is dropped on purpose: when one side is
// slow the other waits (bounded in-flight transfers on the cable, blocking writes to the interface).
import Foundation
import IOKit
import IOUSBHost
import Darwin
import LinkCore
import AppKit
import Security

public final class WiredInternet {
    public enum State: Equatable {
        case off                     // no phone sharing over the cable
        case needsHelper             // the phone is sharing, the one-time password step hasn't been done
        case starting
        case on(address: String)
        case failed(String)
    }
    public private(set) var state: State = .off {
        didSet {
            if case .on = state {} else if case .starting = state {} else { WiredInternet.tunName = nil }
            if state != oldValue { linkLog("wired internet: \(state)"); DispatchQueue.main.async { self.onChange?() } }
        }
    }
    /// Called on the main thread when state changes.
    public var onChange: (() -> Void)?
    /// Called on the main thread with the phone's address on the cable network when the link comes up.
    public var onUp: ((String) -> Void)?
    public var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "wiredInternet") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "wiredInternet"); if !newValue { stop("turned off") } }
    }
    /// Bytes moved since the link came up (phone → Mac, Mac → phone).
    public var bytesIn: UInt64 { lock.lock(); defer { lock.unlock() }; return inBytes }
    public var bytesOut: UInt64 { lock.lock(); defer { lock.unlock() }; return outBytes }

    private let q = DispatchQueue(label: "wired.control")
    private var timer: Timer?
    private var session: RndisSession?
    /// Whether a phone was offering its internet on the last look (a new offer turns Wired Internet back on).
    private var wasSharing = false
    /// When the phone's current tether offer first appeared (early failures are retried, not held).
    private var firstSeen: (serial: String, at: Date)?
    private var helperDeclined = false
    private var installing = false
    /// The phone's address on the cable network while Wired Internet is on (main thread).
    public private(set) var phoneAddress = ""
    private let lock = NSLock()
    private var inBytes: UInt64 = 0, outBytes: UInt64 = 0

    public init() {}
    /// The utun interface carrying the phone's internet while Wired Internet is on (E: the menu's status line).
    public static var tunName: String? { get { nameLock.withLock { _tunName } } set { nameLock.withLock { _tunName = newValue } } }
    private static var _tunName: String?
    private static let nameLock = NSLock()

    /// Watches the cable every 5 s (backstop; lookNow fires immediately on USB changes) for a phone sharing its internet.
    public func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.tick() }
        tick()
    }

    /// 12-15: look now, and twice more shortly (a phone's RNDIS interfaces arrive a moment apart), instead of waiting up
    /// to 2 s for the next look. Called on every USB change and when a turn-on is asked.
    public func lookNow() {
        tick()
        for d in [0.4, 1.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.tick() } }
    }

    /// A phone currently offering RNDIS tethering on the cable (used by the cable link to leave it alone).
    public static func phoneIsSharing() -> Bool { RndisSession.find() != nil }

    private func tick() {
        q.async { [self] in
            if let s = session {
                if s.dead { session = nil; s.teardown(); WiredInternet.tunName = nil; state = .off }
                return
            }
            let offer = RndisSession.find()
            // The phone just started sharing (USB tethering switched on, or plugged in while on): that is the person
            // asking for it, so an earlier "off" from the Mac no longer holds. Off stays off only while the same offer lasts.
            if offer != nil && !wasSharing && !enabled {
                linkLog("wired internet: the phone started sharing, turning Wired Internet on")
                UserDefaults.standard.set(true, forKey: "wiredInternet")
            }
            wasSharing = offer != nil
            guard enabled, let found = offer else {
                offer?.release()
                RndisSession.lastFailedSerial = nil                // unplugged or sharing stopped: a later try starts fresh
                if state != .off { state = .off }
                return
            }
            if case .failed = state, RndisSession.lastFailedSerial == found.serial { found.release(); return }
            if firstSeen?.serial != found.serial { firstSeen = (found.serial, Date()) }
            guard NetHelper.installed else {
                found.release()
                if NetHelper.refusesUs {
                    RndisSession.lastFailedSerial = found.serial
                    linkLog("wired internet: the network helper refused this build (ad hoc signed); not reinstalling it")
                    state = .failed(NetHelper.refusedText)
                    return
                }
                if state != .needsHelper { state = .needsHelper }
                if !helperDeclined && !installing { installing = true; DispatchQueue.main.async { self.installHelper() } }
                return
            }
            state = .starting
            do {
                let s = try RndisSession(found, counters: { [weak self] i, o in
                    guard let self else { return }
                    self.lock.lock(); self.inBytes &+= UInt64(i); self.outBytes &+= UInt64(o); self.lock.unlock()
                })
                lock.lock(); inBytes = 0; outBytes = 0; lock.unlock()
                session = s
                state = .on(address: s.address)
                let gw = s.gateway
                DispatchQueue.main.async { self.phoneAddress = gw; self.onUp?(gw) }
            } catch {
                // 12-15: tries now start on the USB change itself, maybe before the phone's tethering is ready. A failure in
                // the first 8 s is tried again on the next look instead of holding until the cable is re-plugged.
                if let f = firstSeen, f.serial == found.serial, Date().timeIntervalSince(f.at) < 8 {
                    linkLog("wired internet: early try failed (\(error.localizedDescription)); trying again"); state = .off; return
                }
                RndisSession.lastFailedSerial = found.serial
                state = .failed(error.localizedDescription)
            }
        }
    }

    /// The one-time password step. Asked only when a phone is actually sharing over the cable.
    public func installHelper() {
        guard !NetHelper.installed else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let r = NetHelper.install()
            q.async { [self] in
                installing = false
                switch r {
                case .ok: helperDeclined = false
                case .cancelled: helperDeclined = true; linkLog("wired internet: the password step was cancelled")
                case .failed(let why): helperDeclined = true; state = .failed(why)
                }
            }
            DispatchQueue.main.async { self.tick() }
        }
    }

    /// Lets a cancelled password step be asked again (from the menu).
    public func retry() { q.async { [self] in helperDeclined = false; RndisSession.lastFailedSerial = nil; if case .failed = state { state = .off } }; tick() }

    public func stop(_ why: String) {
        q.async { [self] in
            guard let s = session else { return }
            linkLog("wired internet: stopping (\(why))")
            session = nil; s.teardown(); state = .off
        }
    }
}

// MARK: - The helper (root): makes the interface, sets the route and DNS

enum NetHelper {
    static let socketPath = "/var/run/dev.ferrylink.netd.sock"
    static let label = "dev.ferrylink.netd"
    static let installedPath = "/Library/PrivilegedHelperTools/dev.ferrylink.netd"
    static let plistPath = "/Library/LaunchDaemons/dev.ferrylink.netd.plist"
    static let wantVersion = "2"           // 2: SECURITY fix 8 (serves only Ferry-signed apps); a bump reinstalls it

    static var installed: Bool {
        guard let c = try? Conn() else { return false }
        defer { c.close() }
        return (try? c.call(["op": "version"]))?["version"] as? String == wantVersion
    }

    /// The helper is there and answers others, but closes on this app (SECURITY fix 8: an ad-hoc build). Installing it
    /// again would only ask for the admin password for nothing.
    static var refusesUs: Bool {
        guard FileManager.default.fileExists(atPath: installedPath), let c = try? Conn() else { return false }
        defer { c.close() }
        return (try? c.call(["op": "version"])) == nil
    }
    static let refusedText = "Ferry's network helper serves only Ferry builds signed with Ferry's certificate, and this one is ad hoc signed. Install a signed Ferry build (developers: sudo defaults write /Library/Preferences/dev.ferrylink.netd AllowAdHocPeers -bool true)."

    enum InstallResult { case ok, cancelled, failed(String) }

    static func install() -> InstallResult {
        let src = Bundle.main.bundlePath + "/Contents/Helpers/ferry-netd"
        guard FileManager.default.fileExists(atPath: src) else { return .failed("Ferry's network helper is missing from the app") }
        // Verify the helper's code signature before requesting admin privileges to install it as root.
        let cs = Process()
        cs.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        cs.arguments = ["--verify", "--strict", src]
        cs.standardOutput = Pipe(); cs.standardError = Pipe()
        do { try cs.run(); cs.waitUntilExit() } catch { return .failed("could not verify Ferry's network helper") }
        guard cs.terminationStatus == 0 else { return .failed("Ferry's network helper failed its signature check") }
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>Label</key><string>\(label)</string>
            <key>ProgramArguments</key><array><string>\(installedPath)</string></array>
            <key>RunAtLoad</key><true/>
            <key>KeepAlive</key><true/>
            <key>StandardErrorPath</key><string>/var/log/ferry-netd.log</string>
        </dict></plist>
        """
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dev.ferrylink.netd.plist")
        do { try plist.write(to: tmp, atomically: true, encoding: .utf8) } catch { return .failed("could not prepare the helper") }
        func sq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let script = [
            "mkdir -p /Library/PrivilegedHelperTools",
            "launchctl bootout system/\(label) 2>/dev/null; true",
            "cp \(sq(src)) \(installedPath)", "chown root:wheel \(installedPath)", "chmod 755 \(installedPath)",
            "cp \(sq(tmp.path)) \(plistPath)", "chown root:wheel \(plistPath)", "chmod 644 \(plistPath)",
            "launchctl bootstrap system \(plistPath)",
        ].joined(separator: " && ")
        // macOS's password box can't explain itself (it says only "Ferry wants to make changes"), so Ferry says why first.
        var go = false
        DispatchQueue.main.sync {
            NSApp.activate(ignoringOtherApps: true)
            let a = NSAlert()
            a.messageText = "Use your phone's internet on this Mac, over the USB cable?"
            a.informativeText = "This permission lets Ferry pass your phone's internet to this Mac through the USB cable, "
                + "like a wired Ethernet connection, with no hotspot or Wi-Fi.\n\n"
                + "macOS can't do this by itself, so Ferry adds its own wired connection. Adding a network connection "
                + "needs your Mac password. You're asked once; after that it works whenever the phone shares its internet."
            a.addButton(withTitle: "Continue")
            a.addButton(withTitle: "Not Now")
            go = a.runModal() == .alertFirstButtonReturn
        }
        if !go { return .cancelled }
        let prompt = "Enter your password to let Ferry pass your phone's internet to this Mac over the USB cable (Wired Internet)."
        switch runAsRoot(script, prompt: prompt) {
        case .some(true): break
        case .some(false): return .cancelled
        case .none:   // no AuthorizationExecuteWithPrivileges on this macOS: AppleScript's password box (it ignores the prompt)
            func esc(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "do shell script \"\(esc(script))\" with prompt \"\(esc(prompt))\" with administrator privileges"]
            let err = Pipe(); p.standardError = err
            do { try p.run() } catch { return .failed("could not ask for the password") }
            p.waitUntilExit()
            let msg = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            if p.terminationStatus != 0 {
                if msg.contains("-128") || msg.lowercased().contains("cancel") { return .cancelled }
                return .failed("helper install failed: \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        for _ in 0..<30 { if installed { linkLog("wired internet: helper installed"); return .ok }; Thread.sleep(forTimeInterval: 0.2) }
        return .failed("the helper did not start")
    }

    /// Runs `script` as root behind macOS's password box, with Ferry's reason shown in it. true: ran; false: cancelled;
    /// nil: this macOS has no way to do it (the caller falls back to AppleScript).
    private static func runAsRoot(_ script: String, prompt: String) -> Bool? {
        typealias AEWP = @convention(c) (AuthorizationRef, UnsafePointer<CChar>, AuthorizationFlags,
                                         UnsafePointer<UnsafeMutablePointer<CChar>?>, UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>?) -> OSStatus
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AuthorizationExecuteWithPrivileges") else { return nil }
        let exec = unsafeBitCast(sym, to: AEWP.self)
        let envName = strdup(kAuthorizationEnvironmentPrompt)!, promptC = strdup(prompt)!, rightName = strdup(kAuthorizationRightExecute)!
        defer { free(envName); free(promptC); free(rightName) }
        var envItem = AuthorizationItem(name: envName, valueLength: strlen(promptC), value: promptC, flags: 0)
        var rightItem = AuthorizationItem(name: rightName, valueLength: 0, value: nil, flags: 0)
        var auth: AuthorizationRef?
        let st: OSStatus = withUnsafeMutablePointer(to: &envItem) { e in
            withUnsafeMutablePointer(to: &rightItem) { r in
                var env = AuthorizationEnvironment(count: 1, items: e)
                var rights = AuthorizationRights(count: 1, items: r)
                return AuthorizationCreate(&rights, &env, [.interactionAllowed, .extendRights, .preAuthorize], &auth)
            }
        }
        guard st == errAuthorizationSuccess, let auth else {
            if let auth { AuthorizationFree(auth, []) }
            linkLog("wired internet: password step ended (\(st))")
            return st == errAuthorizationCanceled || st == errAuthorizationDenied ? false : nil
        }
        defer { AuthorizationFree(auth, [.destroyRights]) }
        let dashC = strdup("-c")!, body = strdup(script + "; echo ferry-netd-install:$?")!
        defer { free(dashC); free(body) }
        let args: [UnsafeMutablePointer<CChar>?] = [dashC, body, nil]
        var pipe: UnsafeMutablePointer<FILE>?
        let rs = args.withUnsafeBufferPointer { exec(auth, "/bin/sh", [], $0.baseAddress!, &pipe) }
        guard rs == errAuthorizationSuccess else { linkLog("wired internet: could not run the install (\(rs))"); return nil }
        var out = ""
        if let pipe {   // reading to the end waits for the install to finish
            var buf = [CChar](repeating: 0, count: 512)
            while fgets(&buf, 512, pipe) != nil { out += String(cString: buf) }
            fclose(pipe)
        }
        let trimmed = out.trimmingCharacters(in: .whitespacesAndNewlines)
        linkLog("wired internet: install said \(trimmed)")
        if let r = trimmed.range(of: "ferry-netd-install:") {
            let code = trimmed[r.upperBound...].prefix { $0.isNumber || $0 == "-" }
            if code != "0" { return false }
        }
        return true
    }

    /// One connection to the helper. Closing it (or Ferry quitting) removes the route, DNS and interface.
    final class Conn {
        let fd: Int32
        private var pending = Data()
        init() throws {
            fd = socket(AF_UNIX, SOCK_STREAM, 0)
            var sun = sockaddr_un()
            sun.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &sun.sun_path) { p in for (i, b) in socketPath.utf8.enumerated() { p[i] = b } }
            let r = withUnsafePointer(to: &sun) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            if r != 0 { Darwin.close(fd); throw err("Ferry's network helper isn't running") }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }
        func close() { Darwin.close(fd) }

        /// Sends a request; returns the reply and, for "open", the descriptor that came with it.
        func call(_ req: [String: Any], receiveFd: UnsafeMutablePointer<Int32>? = nil) throws -> [String: Any] {
            var d = try JSONSerialization.data(withJSONObject: req); d.append(0x0a)
            let sent = d.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            guard sent == d.count else { throw err("the helper connection closed") }
            while true {
                if let nl = pending.firstIndex(of: 0x0a) {
                    let line = pending[pending.startIndex..<nl]; pending = Data(pending[(nl + 1)...])
                    guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { throw err("bad reply from the helper") }
                    if obj["ok"] as? Bool != true { throw err(obj["error"] as? String ?? "the helper refused") }
                    return obj
                }
                var buf = [UInt8](repeating: 0, count: 2048)
                let space = MemoryLayout<cmsghdr>.size + MemoryLayout<Int32>.size
                let ctl = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: 8); defer { ctl.deallocate() }
                let n: Int = buf.withUnsafeMutableBytes { raw in
                    var iov = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
                    var msg = msghdr()
                    return withUnsafeMutablePointer(to: &iov) { iovp in
                        msg.msg_iov = iovp; msg.msg_iovlen = 1
                        msg.msg_control = ctl; msg.msg_controllen = socklen_t(space)
                        let n = recvmsg(fd, &msg, 0)
                        if n > 0, msg.msg_controllen >= socklen_t(MemoryLayout<cmsghdr>.size) {
                            let c = ctl.assumingMemoryBound(to: cmsghdr.self).pointee
                            if c.cmsg_level == SOL_SOCKET, c.cmsg_type == SCM_RIGHTS {
                                receiveFd?.pointee = (ctl + MemoryLayout<cmsghdr>.size).load(as: Int32.self)
                            }
                        }
                        return n
                    }
                }
                guard n > 0 else { throw err("the helper did not answer") }
                pending.append(contentsOf: buf[0..<n])
            }
        }
    }
}

private func err(_ s: String) -> NSError { NSError(domain: "wired", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }

// MARK: - RNDIS over the cable, translated to and from the utun interface

private func le32(_ v: UInt32) -> [UInt8] { [UInt8(v & 0xff), UInt8(v >> 8 & 0xff), UInt8(v >> 16 & 0xff), UInt8(v >> 24 & 0xff)] }
private func rd32(_ p: UnsafeRawBufferPointer, _ o: Int) -> UInt32 { p.loadUnaligned(fromByteOffset: o, as: UInt32.self).littleEndian }
private func rd32(_ d: [UInt8], _ o: Int) -> UInt32 { UInt32(d[o]) | UInt32(d[o+1]) << 8 | UInt32(d[o+2]) << 16 | UInt32(d[o+3]) << 24 }
private func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 0xff), UInt8(v & 0xff)] }
private func ipString(_ b: [UInt8]) -> String { b.map(String.init).joined(separator: ".") }
private func checksum(_ b: [UInt8]) -> [UInt8] {
    var s: UInt32 = 0; var i = 0
    while i + 1 < b.count { s += UInt32(b[i]) << 8 | UInt32(b[i+1]); i += 2 }
    if i < b.count { s += UInt32(b[i]) << 8 }
    while s >> 16 != 0 { s = (s & 0xffff) + (s >> 16) }
    return be16(Int(~s & 0xffff))
}

final class RndisSession {
    /// The phone's RNDIS interfaces, found on the cable (retained until opened or released).
    struct Found {
        let control: io_service_t, data: io_service_t, serial: String
        func release() { IOObjectRelease(control); IOObjectRelease(data) }
    }
    static var lastFailedSerial: String?

    static func find() -> Found? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        while case let dev = IOIteratorNext(it), dev != 0 {
            defer { IOObjectRelease(dev) }
            if prop(dev, "idVendor") == 0x05ac { continue }
            var ctl: io_service_t = 0, dat: io_service_t = 0
            var kids: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(dev, kIOServicePlane, &kids) == KERN_SUCCESS else { continue }
            while case let k = IOIteratorNext(kids), k != 0 {
                let c = prop(k, "bInterfaceClass") ?? -1, sc = prop(k, "bInterfaceSubClass") ?? -1, pr = prop(k, "bInterfaceProtocol") ?? -1
                if ctl == 0, (c == 0xE0 && sc == 1 && pr == 3) || (c == 2 && sc == 2 && pr == 0xFF) { ctl = k }   // RNDIS (wireless, or CDC vendor)
                else if dat == 0, c == 0x0A { dat = k }
                else { IOObjectRelease(k) }
            }
            IOObjectRelease(kids)
            if ctl != 0, dat != 0 {
                let serial = (IORegistryEntryCreateCFProperty(dev, "USB Serial Number" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String) ?? ""
                return Found(control: ctl, data: dat, serial: serial)
            }
            if ctl != 0 { IOObjectRelease(ctl) }
            if dat != 0 { IOObjectRelease(dat) }
        }
        return nil
    }
    private static func prop(_ s: io_registry_entry_t, _ k: String) -> Int? {
        (IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue
    }

    private let usbQ = DispatchQueue(label: "wired.usb", qos: .userInitiated)
    private let ctl: IOUSBHostInterface, dat: IOUSBHostInterface
    private let pipeIn: IOUSBHostPipe, pipeOut: IOUSBHostPipe
    private let ifNum: UInt16
    private var reqId: UInt32 = 1
    private var maxPkts = 1, maxXfer = 1514 + 44, align = 1
    private let outPacketSize: Int
    private let helper: NetHelper.Conn
    private let tunLock = NSLock()
    private var tun: Int32 = -1
    private let counters: (Int, Int) -> Void
    private(set) var dead = false
    private var stopping = false

    let myMac: [UInt8]
    private var phoneMac: [UInt8] = [UInt8](repeating: 0xff, count: 6)
    private(set) var address = "", gateway = ""
    private var myIp: [UInt8] = [], gwIp: [UInt8] = [], serverId: [UInt8] = []
    private var leaseSeconds: UInt32 = 3600
    private var renewTimer: DispatchSourceTimer?

    // DHCP exchange (only while starting or renewing), synchronized across usbQ and IOUSBHost callbacks.
    private let dhcpLock = NSLock()
    private var dhcpWait: DispatchSemaphore?
    private var dhcpXid: [UInt8] = []
    private var dhcpReply: (type: UInt8, yiaddr: [UInt8], opts: [UInt8: [UInt8]], src: [UInt8])?

    // Cable writes in flight (backpressure instead of dropping)
    private let inFlight = DispatchSemaphore(value: 6)
    private var reader: Thread?

    init(_ f: RndisSession.Found, counters: @escaping (Int, Int) -> Void) throws {
        self.counters = counters
        let key = "wiredMac-\(f.serial)"
        if let m = UserDefaults.standard.data(forKey: key), m.count == 6 { myMac = [UInt8](m) }
        else {
            var m = (0..<6).map { _ in UInt8.random(in: 0...255) }; m[0] = (m[0] & 0xfc) | 0x02     // locally administered, unicast
            UserDefaults.standard.set(Data(m), forKey: key); myMac = m
        }
        defer { f.release() }
        do {
            ctl = try IOUSBHostInterface(__ioService: f.control, options: [], queue: usbQ, interestHandler: nil)
            dat = try IOUSBHostInterface(__ioService: f.data, options: [], queue: usbQ, interestHandler: nil)
        } catch { throw err("could not open the phone's USB tethering (\(error.localizedDescription))") }
        ifNum = UInt16(ctl.interfaceDescriptor.pointee.bInterfaceNumber)
        var inAddr = 0, outAddr = 0, mps = 512
        var cur = UnsafeRawPointer(dat.interfaceDescriptor).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        while let ep = IOUSBGetNextEndpointDescriptor(dat.configurationDescriptor, dat.interfaceDescriptor, cur) {
            if IOUSBGetEndpointType(ep) == 2 {
                if IOUSBGetEndpointDirection(ep) == 1 { inAddr = Int(IOUSBGetEndpointAddress(ep)) | 0x80 }
                else { outAddr = Int(IOUSBGetEndpointAddress(ep)); mps = max(Int(ep.pointee.wMaxPacketSize & 0x7FF), 64) }
            }
            cur = UnsafeRawPointer(ep).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        }
        outPacketSize = mps
        guard inAddr != 0, outAddr != 0, let pi = try? dat.copyPipe(withAddress: inAddr), let po = try? dat.copyPipe(withAddress: outAddr) else {
            ctl.destroy(); dat.destroy(); throw err("the phone's USB tethering has no data pipes")
        }
        pipeIn = pi; pipeOut = po
        do { helper = try NetHelper.Conn() } catch { ctl.destroy(); dat.destroy(); throw error }
        do { try bringUp() } catch { teardown(); throw error }
    }

    // MARK: Start-up

    private func bringUp() throws {
        // RNDIS: initialize, then accept directed, multicast and broadcast frames.
        let r = try control(le32(2) + le32(24) + le32(reqId) + le32(1) + le32(0) + le32(0x4000))
        guard r.count >= 44, rd32(r, 12) == 0 else { throw err("the phone refused to start USB tethering") }
        maxPkts = max(1, min(Int(rd32(r, 32)), 32))
        maxXfer = max(1600, min(Int(rd32(r, 36)), 1 << 16))
        let a = Int(rd32(r, 40)); align = a <= 6 ? 1 << a : 1
        let s = try control(le32(5) + le32(32) + le32(reqId) + le32(0x0001010E) + le32(4) + le32(20) + le32(0) + le32(0x0F))
        guard s.count >= 16, rd32(s, 12) == 0 else { throw err("the phone refused the packet filter") }
        linkLog("wired internet: RNDIS up (\(maxPkts) packets / \(maxXfer) bytes per transfer, align \(align))")

        for _ in 0..<8 { postRead(NSMutableData(length: 1 << 15)!) }       // keep the phone's sends always landing somewhere

        // Address from the phone
        try dhcp()

        // Interface from the helper
        var fd: Int32 = -1
        let o = try helper.call(["op": "open"], receiveFd: &fd)
        guard fd >= 0 else { throw err("the helper sent no interface") }
        tun = fd
        let ifname = o["ifname"] as? String ?? "utun"
        WiredInternet.tunName = ifname
        let mtu = dhcpMtu ?? 1500
        let dns = dnsServers.isEmpty ? [gateway] : dnsServers
        _ = try helper.call(["op": "config", "addr": address, "gw": gateway, "mtu": mtu, "dns": dns])
        linkLog("wired internet: \(ifname) \(address) via phone \(gateway), mtu \(mtu), dns \(dns.joined(separator: ","))")

        let t = Thread { [weak self] in self?.tunReadLoop() }
        t.name = "wired.tun"; t.qualityOfService = .userInitiated
        reader = t; t.start()
        // Non-blocking upstream probe bound to the new utun interface so logs show immediately if the phone tether has no upstream.
        // Note: RNDIS forwarding is currently IPv4-only; IPv6 packets on the tether are ignored until DHCPv6/SLAAC support lands.
        let probeIf = ifname
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
            let ok = RndisSession.probeUpstream(ifname: probeIf, host: "1.1.1.1", port: 443, timeoutMs: 1500)
            linkLog("wired internet: upstream probe \(ok ? "reachable" : "no answer (phone may have no mobile data)")")
        }
        scheduleRenew()
    }

    private static func probeUpstream(ifname: String, host: String, port: UInt16, timeoutMs: Int32) -> Bool {
        let idx = if_nametoindex(ifname)
        guard idx != 0 else { return false }
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { close(s) }
        var ifIdx = Int32(idx)
        setsockopt(s, IPPROTO_IP, IP_BOUND_IF, &ifIdx, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(s, F_GETFL, 0)
        _ = fcntl(s, F_SETFL, flags | O_NONBLOCK)
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: s, events: Int16(POLLOUT), revents: 0)
        guard poll(&pfd, 1, timeoutMs) > 0 else { return false }
        var err: Int32 = 0; var len = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(s, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0
    }

    private func control(_ msg: [UInt8]) throws -> [UInt8] {
        reqId &+= 1
        var n = 0
        let out = NSMutableData(bytes: msg, length: msg.count)
        try ctl.__send(IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0, wValue: 0, wIndex: ifNum, wLength: UInt16(msg.count)), data: out, bytesTransferred: &n, completionTimeout: 2)
        for _ in 0..<100 {
            let inb = NSMutableData(length: 1025)!; var m = 0
            try ctl.__send(IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 1, wValue: 0, wIndex: ifNum, wLength: 1025), data: inb, bytesTransferred: &m, completionTimeout: 2)
            if m >= 8 {
                let b = [UInt8](Data(bytes: inb.bytes, count: m))
                if rd32(b, 0) == 0x8000_0000 | rd32(msg, 0) { return b }
                if rd32(b, 0) == 8 { continue }                       // keepalive from the phone: not ours
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        throw err("the phone's USB tethering did not answer")
    }

    // MARK: DHCP

    private var dhcpMtu: Int?
    private var dnsServers: [String] = []

    private func dhcp() throws {
        guard let offer = try dhcpExchange(type: 1, requestIp: nil, server: nil) else { throw err("the phone gave no address (DHCP)") }
        guard let ack = try dhcpExchange(type: 3, requestIp: offer.yiaddr, server: offer.opts[54]), ack.type == 5 else { throw err("the phone did not confirm the address") }
        applyLease(ack)
    }

    private func applyLease(_ ack: (type: UInt8, yiaddr: [UInt8], opts: [UInt8: [UInt8]], src: [UInt8])) {
        myIp = ack.yiaddr; address = ipString(myIp)
        serverId = ack.opts[54] ?? []
        gwIp = (ack.opts[3].flatMap { $0.count >= 4 ? Array($0[0..<4]) : nil }) ?? serverId
        gateway = ipString(gwIp)
        phoneMac = ack.src
        if let l = ack.opts[51], l.count == 4 { leaseSeconds = max(60, UInt32(l[0]) << 24 | UInt32(l[1]) << 16 | UInt32(l[2]) << 8 | UInt32(l[3])) }
        if let m = ack.opts[26], m.count == 2 { let v = Int(m[0]) << 8 | Int(m[1]); if v >= 576 && v <= 9000 { dhcpMtu = v } }
        if let d = ack.opts[6] { dnsServers = stride(from: 0, to: d.count - 3, by: 4).map { ipString(Array(d[$0..<$0+4])) } }
    }

    private func dhcpExchange(type: UInt8, requestIp: [UInt8]?, server: [UInt8]?, renewing: Bool = false) throws -> (type: UInt8, yiaddr: [UInt8], opts: [UInt8: [UInt8]], src: [UInt8])? {
        for attempt in 0..<4 {
            let xid = (0..<4).map { _ in UInt8.random(in: 0...255) }
            let sem = DispatchSemaphore(value: 0)
            dhcpLock.withLock { dhcpXid = xid; dhcpReply = nil; dhcpWait = sem }
            var bootp: [UInt8] = [1, 1, 6, 0] + xid + [0, 0, renewing ? 0 : 0x80, 0]
            bootp += renewing ? myIp : [0, 0, 0, 0]
            bootp += [UInt8](repeating: 0, count: 12) + myMac + [UInt8](repeating: 0, count: 10 + 192)
            bootp += [99, 130, 83, 99, 53, 1, type, 55, 5, 1, 3, 6, 26, 51, 57, 2, 0x05, 0xdc]
            if let ip = requestIp, !renewing { bootp += [50, 4] + ip }
            if let s = server, s.count == 4, !renewing { bootp += [54, 4] + s }
            bootp += [12, 3] + Array("Mac".utf8) + [255]
            let udp = be16(68) + be16(67) + be16(8 + bootp.count) + [0, 0] + bootp
            let src: [UInt8] = renewing ? myIp : [0, 0, 0, 0]
            let dst: [UInt8] = renewing ? serverId : [255, 255, 255, 255]
            let dstMac: [UInt8] = renewing ? phoneMac : [UInt8](repeating: 0xff, count: 6)
            sendFrames([dstMac + myMac + [0x08, 0x00] + ipv4(proto: 17, src: src, dst: dst, payload: udp)])
            if sem.wait(timeout: .now() + Double(1 + attempt)) == .success {
                let r: (type: UInt8, yiaddr: [UInt8], opts: [UInt8: [UInt8]], src: [UInt8])? = dhcpLock.withLock { dhcpWait = nil; return dhcpReply }
                if let r { return r }
            }
            dhcpLock.withLock { dhcpWait = nil }
            if dead { throw err("the cable was unplugged") }
        }
        return nil
    }

    private func scheduleRenew() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        t.schedule(deadline: .now() + .seconds(Int(leaseSeconds / 2)), repeating: .seconds(Int(max(30, leaseSeconds / 8))))
        t.setEventHandler { [weak self] in
            guard let self, !self.dead else { return }
            if let ack = try? self.dhcpExchange(type: 3, requestIp: nil, server: nil, renewing: true), ack.type == 5, ack.yiaddr == self.myIp {
                self.applyLease(ack)
                linkLog("wired internet: lease renewed for \(self.leaseSeconds) s")
                t.schedule(deadline: .now() + .seconds(Int(self.leaseSeconds / 2)), repeating: .seconds(Int(max(30, self.leaseSeconds / 8))))
            }
        }
        renewTimer = t; t.resume()
    }

    private func ipv4(proto: UInt8, src: [UInt8], dst: [UInt8], payload: [UInt8]) -> [UInt8] {
        var h: [UInt8] = [0x45, 0] + be16(20 + payload.count) + [0, 0, 0x40, 0, 64, proto, 0, 0] + src + dst
        let c = checksum(h); h[10] = c[0]; h[11] = c[1]
        return h + payload
    }

    // MARK: Phone → Mac

    private func postRead(_ b: NSMutableData) {
        guard !dead else { return }
        do {
            try pipeIn.enqueueIORequest(with: b, completionTimeout: 0) { [weak self] status, n in
                guard let self else { return }
                if status != kIOReturnSuccess {
                    if !self.stopping { linkLog(String(format: "wired internet: cable read ended (0x%x)", status)) }
                    self.dead = true; return
                }
                self.received(UnsafeRawBufferPointer(start: b.bytes, count: n))
                self.postRead(b)
            }
        } catch { dead = true }
    }

    /// One USB transfer from the phone: one or more RNDIS packet messages, each holding one Ethernet frame.
    private func received(_ p: UnsafeRawBufferPointer) {
        var o = 0, total = 0
        while o + 44 <= p.count {
            guard rd32(p, o) == 1 else { break }
            let ml = Int(rd32(p, o + 4)), doff = Int(rd32(p, o + 8)), dl = Int(rd32(p, o + 12))
            let st = o + 8 + doff
            if dl >= 14, st + dl <= p.count { total += frame(UnsafeRawBufferPointer(rebasing: p[st..<st + dl])) }
            if ml <= 0 { break }
            o += ml
        }
        if total > 0 { counters(total, 0) }
    }

    /// Returns the IP bytes passed to the Mac.
    private func frame(_ f: UnsafeRawBufferPointer) -> Int {
        let type = Int(f[12]) << 8 | Int(f[13])
        if type == 0x0800, f.count >= 34 {
            // DHCP replies to us while starting or renewing
            let dhcpState = dhcpLock.withLock { (dhcpWait, dhcpXid) }
            if dhcpState.0 != nil, f[23] == 17, f.count >= 14 + 20 + 8 + 240 {
                let ihl = Int(f[14] & 0x0f) * 4, u = 14 + ihl, b = u + 8
                if f[u] == 0, f[u+1] == 67, f[u+2] == 0, f[u+3] == 68, b + 240 <= f.count, Array(f[b+4..<b+8]) == dhcpState.1 {
                    var opts: [UInt8: [UInt8]] = [:]
                    var i = b + 240
                    while i + 1 < f.count, f[i] != 255 { if f[i] == 0 { i += 1; continue }; let l = Int(f[i+1]); if i + 2 + l > f.count { break }; opts[f[i]] = Array(f[i+2..<i+2+l]); i += 2 + l }
                    let reply = (opts[53]?.first ?? 0, Array(f[b+16..<b+20]), opts, Array(f[6..<12]))
                    let wait = dhcpLock.withLock { () -> DispatchSemaphore? in
                        guard dhcpWait != nil, dhcpXid == dhcpState.1 else { return nil }
                        dhcpReply = reply
                        return dhcpWait
                    }
                    wait?.signal()
                    return 0
                }
            }
            let fd = tunLock.withLock { tun }
            guard fd >= 0 else { return 0 }
            let ipLen = f.count - 14
            var af: UInt32 = UInt32(AF_INET).bigEndian
            // Blocking write; retried when the kernel is momentarily out of buffers, never dropped while running.
            var tries = 0
            let writeOk: Bool = withUnsafeMutableBytes(of: &af) { afBuf in
                var iov = [iovec(iov_base: afBuf.baseAddress, iov_len: 4),
                           iovec(iov_base: UnsafeMutableRawPointer(mutating: f.baseAddress! + 14), iov_len: ipLen)]
                while writev(fd, &iov, 2) < 0 {
                    if (errno == ENOBUFS || errno == EAGAIN || errno == EINTR) && tries < 2000 && !stopping { tries += 1; usleep(50); continue }
                    return false
                }
                return true
            }
            if !writeOk { return 0 }
            return ipLen
        }
        if type == 0x0806, f.count >= 42 {                         // ARP: answer "who has <our address>"
            let op = Int(f[20]) << 8 | Int(f[21])
            if op == 1, !myIp.isEmpty, Array(f[38..<42]) == myIp {
                let senderMac = Array(f[22..<28]), senderIp = Array(f[28..<32])
                let arpHeader: [UInt8] = [0x08, 0x06, 0, 1, 0x08, 0, 6, 4, 0, 2]
                var reply: [UInt8] = senderMac                          // built step by step: one long `+` chain is too slow for some compilers
                reply += myMac; reply += arpHeader; reply += myMac; reply += myIp; reply += senderMac; reply += senderIp
                usbQ.async { [weak self] in self?.sendFrames([reply]) }
            }
        }
        return 0                                                   // IPv6 and the rest: not carried yet
    }

    // MARK: Mac → Phone

    private func tunReadLoop() {
        let fd = tunLock.withLock { tun }
        guard fd >= 0 else { return }
        var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let cap = 1 << 16
        let buf = UnsafeMutableRawPointer.allocate(byteCount: cap, alignment: 16); defer { buf.deallocate() }
        while !dead && !stopping {
            let r = poll(&pfd, 1, 500)
            if r <= 0 || dead || stopping { continue }
            // Gather what's waiting into one cable transfer (up to the phone's per-transfer limits).
            var batch: [[UInt8]] = [], bytes = 0
            while batch.count < maxPkts && !dead && !stopping {
                let n = read(fd, buf, cap)
                if n <= 4 { break }
                let family = buf.load(as: UInt32.self).bigEndian
                if family == UInt32(AF_INET) {
                    let ip = UnsafeRawBufferPointer(start: buf + 4, count: n - 4)
                    let f = phoneMac + myMac + [0x08, 0x00] + Array(ip)
                    if bytes + 44 + f.count + align > maxXfer && !batch.isEmpty { sendBatch(batch); batch = []; bytes = 0 }
                    batch.append(f); bytes += 44 + f.count + align
                }
                var more = pollfd(fd: tun, events: Int16(POLLIN), revents: 0)
                if poll(&more, 1, 0) <= 0 { break }
            }
            if !batch.isEmpty { sendBatch(batch) }
        }
    }

    private func sendBatch(_ frames: [[UInt8]]) {
        inFlight.wait()                                           // wait for the cable rather than drop
        if dead { inFlight.signal(); return }
        sendFrames(frames, counted: true)
    }

    /// Wraps frames as RNDIS packet messages in one bulk transfer.
    private func sendFrames(_ frames: [[UInt8]], counted: Bool = false) {
        var msg: [UInt8] = []
        msg.reserveCapacity(frames.reduce(0) { $0 + $1.count + 44 + align })
        var ipBytes = 0
        for (i, f) in frames.enumerated() {
            var len = 44 + f.count
            if align > 1 { len = (len + align - 1) / align * align }
            if i == frames.count - 1, (msg.count + len) % outPacketSize == 0 { len += 1 }     // never end on a packet boundary (no ZLP needed)
            msg += le32(1) + le32(UInt32(len)) + le32(36) + le32(UInt32(f.count)) + [UInt8](repeating: 0, count: 28) + f
            if len > 44 + f.count { msg += [UInt8](repeating: 0, count: len - 44 - f.count) }
            ipBytes += f.count - 14
        }
        let data = NSMutableData(bytes: msg, length: msg.count)
        do {
            try pipeOut.enqueueIORequest(with: data, completionTimeout: 5) { [weak self] status, _ in
                guard let self else { return }
                if counted { self.inFlight.signal(); if status == kIOReturnSuccess { self.counters(0, ipBytes) } }
                if status != kIOReturnSuccess && !self.stopping { linkLog(String(format: "wired internet: cable write failed (0x%x)", status)); self.dead = true }
            }
        } catch {
            if counted { inFlight.signal() }
            dead = true
        }
    }

    // MARK: Teardown

    func teardown() {
        stopping = true; dead = true
        renewTimer?.cancel(); renewTimer = nil
        _ = try? helper.call(["op": "down"])
        helper.close()                                             // the helper also removes everything when this closes
        // Let tunReadLoop exit its poll before closing the fd so it never reads a recycled descriptor.
        if let r = reader, r !== Thread.current {
            for _ in 0..<15 where r.isExecuting { Thread.sleep(forTimeInterval: 0.05) }
        }
        let fdToClose = tunLock.withLock { let old = tun; tun = -1; return old }
        if fdToClose >= 0 { close(fdToClose) }
        try? pipeIn.__abort(with: .synchronous); try? pipeOut.__abort(with: .synchronous)
        // RNDIS HALT, then let go of the interfaces
        let halt = le32(3) + le32(12) + le32(reqId)
        _ = try? ctl.__send(IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0, wValue: 0, wIndex: ifNum, wLength: 12), data: NSMutableData(bytes: halt, length: 12), bytesTransferred: nil, completionTimeout: 1)
        ctl.destroy(); dat.destroy()
        linkLog("wired internet: closed")
    }
}
