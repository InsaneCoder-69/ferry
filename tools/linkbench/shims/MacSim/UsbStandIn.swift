// Linux stand-in for UsbAoa's two bulk pipes (IOUSBHost on the Mac): one SOCK_SEQPACKET socket to the bench's cable
// bridge, where each message is one bulk transfer. Ferry's own UsbTransport (copied unchanged from FerryLink) runs
// on top: its zero-frame reopen, its whole-packet split and its stale-peer clearing are the code under test.
import Foundation
import Glibc

final class UsbAoa {
    let fd: Int32
    private(set) var packet = 512
    private var closed = false
    private let lock = NSLock()
    init(path: String) throws {
        fd = socket(AF_UNIX, Int32(SOCK_SEQPACKET.rawValue), 0)
        var big: Int32 = 8 << 20   // one message per bulk transfer, up to the Mac's 2 MiB + 64 KB reads
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &big, socklen_t(4)); setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &big, socklen_t(4))
        var a = sockaddr_un(); a.sun_family = sa_family_t(AF_UNIX)
        _ = withUnsafeMutableBytes(of: &a.sun_path) { p in path.utf8CString.withUnsafeBytes { p.copyBytes(from: $0.prefix(p.count - 1)) } }
        let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        if r != 0 { let e = errno; Glibc.close(fd); throw NSError(domain: "usb", code: Int(e), userInfo: [NSLocalizedDescriptionKey: "no cable (\(e))"]) }
    }
    func close() { lock.withLock { if !closed { closed = true; shutdown(fd, Int32(SHUT_RDWR)); Glibc.close(fd) } } }
    var isClosed: Bool { lock.withLock { closed } }
    func write(_ d: Data, timeout: TimeInterval = 5) throws {
        // As IOUSBHost's bulk out: a transfer nobody on the phone reads times out instead of waiting for ever.
        var tv = timeval(tv_sec: Int(timeout), tv_usec: Int((timeout - Double(Int(timeout))) * 1e6))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let n = d.withUnsafeBytes { send(fd, $0.baseAddress, d.count, Int32(MSG_NOSIGNAL)) }
        if n != d.count { throw NSError(domain: "usb", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "bulk out failed (\(errno))"]) }
    }
    /// One bulk read (up to 2 MiB + 64 KB, as the Mac's read buffer). timeout 0 = wait forever.
    func read(timeout: TimeInterval) throws -> Data {
        var buf = [UInt8](repeating: 0, count: (2 << 20) + (1 << 16))
        let n = recv(fd, &buf, buf.count, 0)
        if n <= 0 { throw NSError(domain: "usb", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: n == 0 ? "cable gone" : "bulk in failed (\(errno))"]) }
        return Data(buf[0..<n])
    }
}
