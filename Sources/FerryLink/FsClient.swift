import Foundation
import LinkCore

/// Blocking requests to the phone's file server (Phone Files over the link). Called from the file browser's worker
/// thread; answers and chunks arrive on the link's network queue.
public final class FsClient {
    public struct Failure: Error, CustomStringConvertible { public let description: String; public init(description: String) { self.description = description } }

    private let lock = NSLock()
    private var next: UInt32 = 0x7000_0000
    private final class Wait { let sem = DispatchSemaphore(value: 0); var answer: [String: Any]?; var data = Data() }
    private var waits: [Int: Wait] = [:]
    weak var session: Session?
    public var isAlive: Bool { session?.isClosed == false }

    private func newReq() -> Int {
        lock.lock(); defer { lock.unlock() }
        next = next >= 0x7FFF_FFF0 ? 0x7000_0000 : next + 1
        return Int(next)
    }

    @discardableResult
    public func call(_ m: [String: Any], timeout: TimeInterval = 30) throws -> [String: Any] {
        try collect(m, timeout: timeout).0
    }

    private func collect(_ m: [String: Any], timeout: TimeInterval) throws -> ([String: Any], Data) {
        guard var s = session, !s.isClosed else { throw Failure(description: "The phone is not connected") }
        let req = newReq(), w = Wait()
        lock.lock(); waits[req] = w; lock.unlock()
        var o = m; o["req"] = req
        s.send(o)
        // Reads are safe to repeat: when the link moves (Wi-Fi ↔ cable) mid-request, ask again on the new session
        // instead of waiting out the timeout for an answer the old one will never carry.
        let repeatable = ["fs_list", "fs_read", "fs_stat"].contains(m["t"] as? String ?? "")
        let deadline = Date().addingTimeInterval(timeout)
        var r = DispatchTimeoutResult.timedOut
        while Date() < deadline {
            r = w.sem.wait(timeout: .now() + min(0.5, max(0.01, deadline.timeIntervalSinceNow)))
            if r == .success { break }
            if repeatable, let n = session, n !== s, !n.isClosed {
                s = n; w.data = Data(); n.send(o)
            }
        }
        lock.lock(); waits[req] = nil; lock.unlock()
        guard r == .success, let a = w.answer else { throw Failure(description: r == .success ? "The phone disconnected" : "The phone did not answer") }
        guard a["ok"] as? Bool == true else { throw Failure(description: a["err"] as? String ?? "failed") }
        return (a, w.data)
    }

    public func list(_ path: String) throws -> [[String: Any]] {
        (try call(["t": "fs_list", "path": path])["items"] as? [[String: Any]]) ?? []
    }

    public func read(_ path: String, offset: UInt64, length: UInt64) throws -> Data {
        let (a, d) = try collect(["t": "fs_read", "path": path, "off": offset, "len": length], timeout: 60 + Double(length) / 2_000_000)
        guard (a["n"] as? NSNumber)?.intValue == d.count else { throw Failure(description: "short read from the phone") }
        return d
    }

    /// Writes `data` at `offset` (trunc cuts the file there first, which also creates it).
    public func write(_ path: String, offset: UInt64, data: Data, trunc: Bool, mtime: Date? = nil) throws {
        guard let s = session, !s.isClosed else { throw Failure(description: "The phone is not connected") }
        let open = newReq()
        lock.lock(); let w0 = Wait(); waits[open] = w0; lock.unlock()
        s.send(["t": "fs_w", "req": open, "path": path, "off": offset, "trunc": trunc])
        // Chunks follow at once (the phone handles everything in order); back-pressure by waiting for each hand-off.
        var o = 0
        let step = 256 * 1024
        while o < data.count {
            let piece = data.subdata(in: o..<min(o + step, data.count))
            let sent = DispatchSemaphore(value: 0)
            s.sendChunk(UInt32(open), piece) { sent.signal() }
            if sent.wait(timeout: .now() + 30) != .success { break }
            o += piece.count
        }
        var end: [String: Any] = ["t": "fs_wend", "id": open]
        if let mtime { end["mtime"] = Int64(mtime.timeIntervalSince1970 * 1000) }
        let ok = w0.sem.wait(timeout: .now() + 30)
        lock.lock(); waits[open] = nil; lock.unlock()
        guard ok == .success, w0.answer?["ok"] as? Bool == true else { throw Failure(description: w0.answer?["err"] as? String ?? "The phone did not open the file") }
        try call(end, timeout: 60)
    }

    // From the link (network queue).
    func answer(_ m: [String: Any]) {
        guard let req = m["req"] as? Int else { return }
        lock.lock(); let w = waits[req]; lock.unlock()
        w?.answer = m; w?.sem.signal()
    }
    func chunk(_ id: UInt32, _ d: Data) {
        lock.lock(); let w = waits[Int(id)]; lock.unlock()
        w?.data.append(d)
    }
    func dropAll() {
        lock.lock(); let all = waits.values; lock.unlock()
        for w in all { w.sem.signal() }
    }
}
