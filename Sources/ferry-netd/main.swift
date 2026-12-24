// ferry-netd: Ferry's network helper for Wired Internet (the phone's own USB tethering, translated by Ferry).
//
// Runs as root (a LaunchDaemon the user approves once with their password). It does only three things, and only for
// the Ferry app (checked by code signature):
//   open    create a utun network interface and hand its file descriptor to Ferry
//   config  give that interface the address the phone leased, and make it the Mac's internet (route + DNS)
//   down    take the route and DNS back
// The packets themselves never pass through this helper: Ferry reads and writes the interface it was given.
// When Ferry's connection closes (quit, crash), everything it set up is removed.
import Foundation
import Darwin
import Security
import SystemConfiguration
import CryptoKit

let version = "2"     // must match NetHelper.wantVersion; 2 = SECURITY fix 8
let socketPath = "/var/run/dev.ferrylink.netd.sock"
let serviceID = "dev.ferrylink.wired"

func log(_ s: String) {
    let line = "\(ISO8601DateFormatter().string(from: Date())) ferry-netd: \(s)\n"
    FileHandle.standardError.write(line.data(using: .utf8)!)
}

// MARK: Who may talk to us

/// The Ferry app, signed by the same certificate as this helper (or, for an ad-hoc build, the app at its installed path).
let peerRequirement: SecRequirement? = {
    var me: SecCode?
    var text = "identifier \"io.github.ferry-mtp.Ferry\""
    if SecCodeCopySelf([], &me) == errSecSuccess, let me {
        var st: SecStaticCode?
        SecCodeCopyStaticCode(me, [], &st)
        var info: CFDictionary?
        if let st, SecCodeCopySigningInformation(st, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
           let certs = (info as? [String: Any])?[kSecCodeInfoCertificates as String] as? [SecCertificate], let leaf = certs.first {
            let der = SecCertificateCopyData(leaf) as Data
            let hex = Insecure.SHA1.hash(data: der).map { String(format: "%02x", $0) }.joined()
            text += " and certificate leaf = H\"\(hex)\""
        }
    }
    var req: SecRequirement?
    guard SecRequirementCreateWithString(text as CFString, [], &req) == errSecSuccess else { log("bad requirement \(text)"); return nil }
    log("peer requirement: \(text)")
    return req
}()
let adHoc = !(peerRequirement.map { r in var s: CFString?; SecRequirementCopyString(r, [], &s); return (s as String?)?.contains("certificate") == true } ?? false)

/// SECURITY fix 8: the developer switch, read on every connection so it takes effect without a restart.
func allowAdHoc() -> Bool {
    CFPreferencesCopyValue(allowAdHocKey as CFString, "dev.ferrylink.netd" as CFString, kCFPreferencesAnyUser, kCFPreferencesAnyHost) as? Bool == true
}

/// Who may talk to us (PeerPolicy.swift); logs why a client was refused.
func peerAllowed(_ fd: Int32) -> Bool {
    var token = audit_token_t()
    var len = socklen_t(MemoryLayout<audit_token_t>.size)
    guard getsockopt(fd, 0 /* SOL_LOCAL */, 6 /* LOCAL_PEERTOKEN */, &token, &len) == 0 else { return false }
    let tokenData = withUnsafeBytes(of: &token) { Data($0) }
    var code: SecCode?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: tokenData] as CFDictionary, [], &code) == errSecSuccess,
          let code, let req = peerRequirement else { log("refused a client: its code signature can't be read"); return false }
    let matches = SecCodeCheckValidity(code, [], req) == errSecSuccess
    var path: CFURL?
    var st: SecStaticCode?
    SecCodeCopyStaticCode(code, [], &st)
    if let st { SecCodeCopyPath(st, [], &path) }
    switch peerDecision(signing: adHoc ? .adHoc : .certificate, matchesRequirement: matches, peerPath: (path as URL?)?.path,
                        allowAdHoc: adHoc && allowAdHoc()) {
    case .allow: return true
    case .refuse(let why): log("refused a client: \(why)"); return false
    }
}

// MARK: utun

func openUtun() -> (fd: Int32, name: String)? {
    let fd = socket(PF_SYSTEM, SOCK_DGRAM, 2 /* SYSPROTO_CONTROL */)
    guard fd >= 0 else { return nil }
    var info = ctl_info()
    withUnsafeMutableBytes(of: &info.ctl_name) { p in
        let name = Array("com.apple.net.utun_control".utf8)
        for (i, b) in name.enumerated() { p[i] = b }
    }
    guard ioctl(fd, 0xc064_4e03 /* CTLIOCGINFO */, &info) == 0 else { close(fd); return nil }
    var addr = sockaddr_ctl()
    addr.sc_len = UInt8(MemoryLayout<sockaddr_ctl>.size)
    addr.sc_family = UInt8(AF_SYSTEM)
    addr.ss_sysaddr = UInt16(AF_SYS_CONTROL)
    addr.sc_id = info.ctl_id
    addr.sc_unit = 0                                         // the next free utunN
    let r = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_ctl>.size)) } }
    guard r == 0 else { close(fd); return nil }
    var name = [CChar](repeating: 0, count: 32)
    var nlen = socklen_t(32)
    guard getsockopt(fd, 2 /* SYSPROTO_CONTROL */, 2 /* UTUN_OPT_IFNAME */, &name, &nlen) == 0 else { close(fd); return nil }
    return (fd, String(cString: name))
}

func run(_ tool: String, _ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: tool)
    p.arguments = args
    do { try p.run(); p.waitUntilExit() } catch { return false }
    if p.terminationStatus != 0 { log("\(tool) \(args.joined(separator: " ")) exited \(p.terminationStatus)") }
    return p.terminationStatus == 0
}

func isIPv4(_ s: String) -> Bool { var a = in_addr(); return inet_pton(AF_INET, s, &a) == 1 }

// MARK: Making the interface the Mac's internet

let store = SCDynamicStoreCreate(nil, "ferry-netd" as CFString, nil, nil)
func publish(ifname: String, addr: String, gw: String, dns: [String]) {
    let base = "State:/Network/Service/\(serviceID)"
    let ipv4: [String: Any] = ["Addresses": [addr], "DestAddresses": [gw], "SubnetMasks": ["255.255.255.255"],
                               "InterfaceName": ifname, "Router": gw, "OverridePrimary": 1]
    SCDynamicStoreSetValue(store, "\(base)/IPv4" as CFString, ipv4 as CFDictionary)
    if !dns.isEmpty { SCDynamicStoreSetValue(store, "\(base)/DNS" as CFString, ["ServerAddresses": dns] as CFDictionary) }
}
func unpublish() {
    let base = "State:/Network/Service/\(serviceID)"
    SCDynamicStoreRemoveValue(store, "\(base)/IPv4" as CFString)
    SCDynamicStoreRemoveValue(store, "\(base)/DNS" as CFString)
}

// MARK: Messages: one JSON object per line each way; the reply to "open" carries the utun descriptor.

func sendLine(_ fd: Int32, _ obj: [String: Any], passing passFd: Int32? = nil) {
    var data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
    data.append(0x0a)
    data.withUnsafeMutableBytes { raw in
        var iov = iovec(iov_base: raw.baseAddress, iov_len: raw.count)
        var msg = msghdr()
        msg.msg_iov = withUnsafeMutablePointer(to: &iov) { $0 }
        msg.msg_iovlen = 1
        if let passFd {
            let space = MemoryLayout<cmsghdr>.size + MemoryLayout<Int32>.size
            let ctl = UnsafeMutableRawPointer.allocate(byteCount: space, alignment: 8)
            defer { ctl.deallocate() }
            let c = ctl.assumingMemoryBound(to: cmsghdr.self)
            c.pointee.cmsg_len = socklen_t(space)
            c.pointee.cmsg_level = SOL_SOCKET
            c.pointee.cmsg_type = SCM_RIGHTS
            (ctl + MemoryLayout<cmsghdr>.size).storeBytes(of: passFd, as: Int32.self)
            msg.msg_control = ctl
            msg.msg_controllen = socklen_t(space)
            _ = sendmsg(fd, &msg, 0)
        } else {
            _ = sendmsg(fd, &msg, 0)
        }
    }
}

func serve(_ fd: Int32) {
    var utun: (fd: Int32, name: String)?
    var published = false
    defer {
        if published { unpublish(); log("route and DNS removed") }
        if let u = utun { close(u.fd); log("\(u.name) closed") }
        close(fd)
    }
    var pending = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    let maxPending = 64 * 1024
    while true {
        let n = read(fd, &buf, buf.count)
        if n <= 0 { return }
        pending.append(contentsOf: buf[0..<n])
        if pending.count > maxPending {
            sendLine(fd, ["ok": false, "error": "request too large"])
            return
        }
        while let nl = pending.firstIndex(of: 0x0a) {
            let line = pending[pending.startIndex..<nl]
            pending = Data(pending[(nl + 1)...])
            guard let req = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let op = req["op"] as? String else {
                sendLine(fd, ["ok": false, "error": "bad request"]); continue
            }
            switch op {
            case "version":
                sendLine(fd, ["ok": true, "version": version])
            case "open":
                if let u = utun { close(u.fd); utun = nil }
                guard let u = openUtun() else { sendLine(fd, ["ok": false, "error": "could not create the network interface"]); continue }
                utun = u
                log("\(u.name) created")
                sendLine(fd, ["ok": true, "ifname": u.name], passing: u.fd)
            case "config":
                guard let u = utun, let addr = req["addr"] as? String, let gw = req["gw"] as? String, isIPv4(addr), isIPv4(gw) else {
                    sendLine(fd, ["ok": false, "error": "bad config"]); continue
                }
                let mtu = max(576, min(9000, req["mtu"] as? Int ?? 1500))
                let dns = (req["dns"] as? [String] ?? []).filter(isIPv4).prefix(3)
                guard run("/sbin/ifconfig", [u.name, "inet", addr, gw, "netmask", "255.255.255.255", "mtu", String(mtu), "up"]) else {
                    sendLine(fd, ["ok": false, "error": "could not set the address"]); continue
                }
                publish(ifname: u.name, addr: addr, gw: gw, dns: Array(dns))
                published = true
                log("\(u.name) \(addr) via \(gw) mtu \(mtu) dns \(dns.joined(separator: ","))")
                sendLine(fd, ["ok": true])
            case "down":
                if published { unpublish(); published = false; log("route and DNS removed") }
                sendLine(fd, ["ok": true])
            default:
                sendLine(fd, ["ok": false, "error": "unknown op"])
            }
        }
    }
}

// MARK: Listener

signal(SIGPIPE, SIG_IGN)
unlink(socketPath)
let listener = socket(AF_UNIX, SOCK_STREAM, 0)
guard listener >= 0 else { log("cannot create socket: \(errno)"); exit(1) }
_ = fcntl(listener, F_SETFD, FD_CLOEXEC)
var sun = sockaddr_un()
sun.sun_family = sa_family_t(AF_UNIX)
guard socketPath.utf8.count < MemoryLayout.size(ofValue: sun.sun_path) else { log("socket path too long"); exit(1) }
withUnsafeMutableBytes(of: &sun.sun_path) { p in for (i, b) in socketPath.utf8.enumerated() { p[i] = b } }
let bound = withUnsafePointer(to: &sun) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
guard bound == 0, listen(listener, 4) == 0 else { log("cannot listen on \(socketPath): \(errno)"); exit(1) }
chmod(socketPath, 0o666)                                     // anyone may connect; only the Ferry app is served
unpublish()                                                  // nothing left over from a crash
log("version \(version) ready")
if adHoc { log("this helper is ad-hoc signed: it serves no app unless an admin turns on developer builds (\(allowAdHocHow))") }
let clientLimit = DispatchSemaphore(value: 4)
while true {
    let c = accept(listener, nil, nil)
    if c < 0 { continue }
    _ = fcntl(c, F_SETFD, FD_CLOEXEC)
    guard peerAllowed(c) else { close(c); continue }
    guard clientLimit.wait(timeout: .now()) == .success else { close(c); continue }
    Thread.detachNewThread { defer { clientLimit.signal() }; serve(c) }
}
