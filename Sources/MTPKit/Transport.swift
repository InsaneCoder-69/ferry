import Foundation

/// The byte pipe under an MTP session: one bulk-OUT and one bulk-IN endpoint.
/// `USBTransport` talks to a real phone; tests plug in a simulated one.
public protocol MTPTransport: AnyObject {
    /// wMaxPacketSize of the bulk endpoints (512 at USB 2.0, 1024 at USB 3).
    var maxPacketSize: Int { get }
    /// Largest single transfer the transport performs (a multiple of maxPacketSize).
    var transferSize: Int { get }
    /// Sends one bulk-OUT transfer. An empty buffer sends a zero-length packet.
    func write(_ bytes: UnsafeRawBufferPointer, timeout: TimeInterval) throws
    /// Receives one bulk-IN transfer of at most `transferSize` bytes and hands the bytes to `body`.
    /// Returns the number of bytes received (0 for a zero-length packet). Throws `MTPError.timeout` on timeout.
    @discardableResult
    func read(timeout: TimeInterval, _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> Int
    /// Sends the PTP-over-USB class request "Cancel" for transaction `txid`.
    func cancel(transaction txid: UInt32)
    func close()
}

/// Something that can be uploaded: a byte count plus a way to fill buffers.
public protocol DataSource: AnyObject {
    var count: UInt64 { get }
    /// Fills `buffer` as fully as possible; returns bytes written (0 only at end of data).
    func fill(_ buffer: UnsafeMutableRawBufferPointer) throws -> Int
}

public final class DataBlobSource: DataSource {
    let data: Data
    var offset = 0
    public init(_ data: Data) { self.data = data }
    public var count: UInt64 { UInt64(data.count) }
    public func fill(_ buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = min(buffer.count, data.count - offset)
        if n > 0 { data.withUnsafeBytes { buffer.baseAddress!.copyMemory(from: $0.baseAddress! + offset, byteCount: n) } }
        offset += n
        return n
    }
}

/// The next `count` bytes of another source.
public final class LimitedSource: DataSource {
    let base: DataSource
    public let count: UInt64
    var left: UInt64
    public init(_ base: DataSource, count: UInt64) { self.base = base; self.count = count; left = count }
    public func fill(_ buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let n = Int(min(UInt64(buffer.count), left))
        if n == 0 { return 0 }
        let got = try base.fill(UnsafeMutableRawBufferPointer(rebasing: buffer[0..<n]))
        left -= UInt64(got)
        return got
    }
}

/// Streams a local file without loading it into memory.
public final class FileSource: DataSource {
    let fd: Int32
    public let count: UInt64
    public init(url: URL) throws {
        fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { throw MTPError.io("Cannot read \(url.path): \(String(cString: strerror(errno)))") }
        var st = stat()
        fstat(fd, &st)
        count = UInt64(st.st_size)
        _ = fcntl(fd, F_RDAHEAD, 1)
    }
    deinit { close(fd) }
    public func fill(_ buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        var total = 0
        while total < buffer.count {
            let n = read(fd, buffer.baseAddress! + total, buffer.count - total)
            if n < 0 { if errno == EINTR { continue }; throw MTPError.io("Read error: \(String(cString: strerror(errno)))") }
            if n == 0 { break }
            total += n
        }
        return total
    }
}
