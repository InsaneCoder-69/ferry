import Foundation
import LinkCore

/// Blocking requests to the phone's file server (Phone Files over the link). Called from the file browser's worker
/// thread; answers and chunks arrive on the link's network queue.
public final class FsClient {
    public struct Failure: LocalizedError, CustomStringConvertible {
        public let description: String
        public var errorDescription: String? { description }
        public init(description: String) { self.description = description }
    }

    private let lock = NSLock()
    private var next: UInt32 = 0x7000_0000
    private final class Wait { let sem = DispatchSemaphore(value: 0); var answer: [String: Any]?; var data = Data() }
    private var waits: [Int: Wait] = [:]
    weak var session: Session? { didSet { if session != nil { lastLive = Date() } } }
    /// 12-13 (P1.6): set by LinkController. A request the phone doesn't answer while Android holds Ferry back waits
    /// and goes once more instead of failing (HeldBack).
    var gate: HeldBackGate?
    private var lastLive = Date.distantPast
    public var isAlive: Bool { session?.isClosed == false }
    /// P3.4: why a copy of this many bytes may not go on the current link (nil: it may). Big copies stay on local
    /// links; far apart only over a direct path with the Mac's opt-in on; never the relay.
    public func farCopyWhy(bytes: Int64) -> FarGuard.Why? {
        guard let s = session, !s.isClosed else { return nil }
        return FarGuard.copyWhy(kind: s.transportKind, overData: UserDefaults.standard.bool(forKey: FarGuard.defaultsKey), bytes: bytes)
    }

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
        let t0 = Date()
        do { return try collectOnce(m, timeout: timeout) }
        catch let e as Failure where e.description == Self.noAnswer && Self.repeatable.contains(m["t"] as? String ?? "") {
            guard let g = gate, g.waitAfterNoAnswer(startedAt: t0, what: m["t"] as? String ?? "request") else { throw e }
            return try collectOnce(m, timeout: timeout)
        }
    }
    static let noAnswer = "The phone did not answer"
    /// Safe to send twice: reads, and the phone's delete and mkdir answer ok when it is already done. Not rename, move
    /// or commit: the second would fail if the first got through and only its answer was lost.
    static let repeatable: Set<String> = ["fs_list", "fs_read", "fs_stat", "fs_delete", "fs_mkdir", "fs_sha"]

    private func collectOnce(_ m: [String: Any], timeout: TimeInterval) throws -> ([String: Any], Data) {
        guard var s = liveSession() else { throw Failure(description: "The phone is not connected") }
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
            let curAns = lock.withLock { w.answer }
            // The phone answers "link gone" (on the new session) when the old one died while it streamed: ask again.
            if r == .success, repeatable, curAns?["err"] as? String == "link gone", let n = liveSession() {
                lock.withLock { w.answer = nil; w.data = Data() }; s = n; n.send(o); continue
            }
            if r == .success, curAns != nil || !repeatable { break }
            r = .timedOut                     // woken by the old session closing: wait for the next one
            if repeatable, let n = session, n !== s, !n.isClosed {
                s = n; lock.withLock { w.data = Data() }; n.send(o)
            }
        }
        let (finalAns, finalData) = lock.withLock { waits[req] = nil; return (w.answer, w.data) }
        guard r == .success, let a = finalAns else { throw Failure(description: r == .success ? "The phone disconnected" : Self.noAnswer) }
        guard a["ok"] as? Bool == true else { throw Failure(description: a["err"] as? String ?? "failed") }
        return (a, finalData)
    }

    public func list(_ path: String) throws -> [[String: Any]] {
        (try call(["t": "fs_list", "path": path])["items"] as? [[String: Any]]) ?? []
    }

    public func read(_ path: String, offset: UInt64, length: UInt64) throws -> Data {
        let (a, d) = try collect(["t": "fs_read", "path": path, "off": offset, "len": length], timeout: 60 + Double(length) / 2_000_000)
        guard (a["n"] as? NSNumber)?.intValue == d.count else { throw Failure(description: "short read from the phone") }
        return d
    }

    /// Writes `data` at `offset` (trunc cuts the file there first, which also creates it). A write at a fixed offset
    /// is safe to repeat, so when the link moves (Wi-Fi ↔ cable) mid-write the whole piece is sent again on the new
    /// session instead of failing after the timeouts (seen 2026-12-08: an upload died 66 s after the cable came in).
    /// The phone app (0.4.108+) writes a new upload under a hidden name and shows it only at `commit`, so an upload
    /// cut off by the Mac app dying never leaves a half file under the real name (3.24).
    public var phoneHasParts = false
    public func write(_ path: String, offset: UInt64, data: Data, trunc: Bool, mtime: Date? = nil, part: Bool = false) throws {
        var tries = 0, held = false
        let t0 = Date()
        while true {
            guard let s = liveSession() else { throw Failure(description: "The phone is not connected") }
            do { try write(on: s, path, offset: offset, data: data, trunc: trunc, mtime: mtime, part: part && phoneHasParts); return }
            catch let e as Moved { tries += 1; if tries > 3 { throw Failure(description: "The connection kept changing: \(e)") } }
            catch let e as Failure where !held && (e.description == Self.noAnswer || e.description == Self.notOpened) {
                // 12-13 (P1.6): a write at a fixed offset is safe to repeat; once, after Android lets Ferry run again.
                held = true
                guard let g = gate, g.waitAfterNoAnswer(startedAt: t0, what: "fs_w") else { throw e }
            }
        }
    }
    static let notOpened = "The phone did not open the file"

    private struct Moved: Error {}
    /// The open session; if the link is between sessions (cable pulled or cut, Wi-Fi coming back), waits up to 15 s.
    private func liveSession() -> Session? {
        if let s = session, !s.isClosed { lastLive = Date(); return s }
        guard Date().timeIntervalSince(lastLive) < 30 else { return nil }      // not just a hand-over: fail at once
        let deadline = Date().addingTimeInterval(15)
        while true {
            if let s = session, !s.isClosed { lastLive = Date(); return s }
            if Date() >= deadline { return nil }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }
    /// Waits for `sem` while `s` stays the link's session; throws Moved as soon as another session takes over.
    private func wait(_ sem: DispatchSemaphore, on s: Session, timeout: TimeInterval) throws -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if sem.wait(timeout: .now() + min(0.5, max(0.01, deadline.timeIntervalSinceNow))) == .success { return true }
            if let n = session, n !== s, !n.isClosed { throw Moved() }
            if s.isClosed { if nextSession(after: s) { throw Moved() }; return false }
        }
        return false
    }

    /// True when another session has taken over from `s`, waiting up to 15 s for one if `s` closed (cable pulled:
    /// Wi-Fi takes a few seconds to come back).
    private func nextSession(after s: Session) -> Bool {
        let deadline = Date().addingTimeInterval(s.isClosed ? 15 : 0)
        repeat {
            if let n = session, n !== s, !n.isClosed { return true }
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.25)
        } while true
    }

    /// Shows a finished upload under its real name (see `phoneHasParts`).
    public func commit(_ path: String, mtime: Date?) throws {
        guard phoneHasParts else { return }
        var m: [String: Any] = ["t": "fs_commit", "path": path]
        if let mtime { m["mtime"] = Int64(mtime.timeIntervalSince1970 * 1000) }
        let a = try call(m)
        guard a["ok"] as? Bool == true else { throw Failure(description: a["err"] as? String ?? "The phone could not finish the file") }
    }

    private func write(on s: Session, _ path: String, offset: UInt64, data: Data, trunc: Bool, mtime: Date?, part: Bool) throws {
        let open = newReq()
        lock.lock(); let w0 = Wait(); waits[open] = w0; lock.unlock()
        defer { lock.lock(); waits[open] = nil; lock.unlock() }
        var msg: [String: Any] = ["t": "fs_w", "req": open, "path": path, "off": offset, "trunc": trunc]
        if part { msg["part"] = true }
        s.send(msg)
        // Chunks follow at once (the phone handles everything in order); back-pressure by waiting for each hand-off.
        var o = 0
        let step = 256 * 1024
        while o < data.count {
            let piece = data.subdata(in: o..<min(o + step, data.count))
            let sent = DispatchSemaphore(value: 0)
            s.sendChunk(UInt32(open), piece) { sent.signal() }
            if try !wait(sent, on: s, timeout: 30) { break }
            o += piece.count
        }
        let opened = try wait(w0.sem, on: s, timeout: 30)
        let w0Ans = lock.withLock { w0.answer }
        if w0Ans == nil, nextSession(after: s) { throw Moved() }       // the old session closed under us
        guard opened, w0Ans?["ok"] as? Bool == true else {
            throw Failure(description: w0Ans?["err"] as? String ?? Self.notOpened)
        }
        let req = newReq(), w = Wait()
        lock.lock(); waits[req] = w; lock.unlock()
        defer { lock.lock(); waits[req] = nil; lock.unlock() }
        var end: [String: Any] = ["t": "fs_wend", "id": open, "req": req]
        if let mtime { end["mtime"] = Int64(mtime.timeIntervalSince1970 * 1000) }
        s.send(end)
        let done = try wait(w.sem, on: s, timeout: 60)
        let wAns = lock.withLock { w.answer }
        if wAns == nil, nextSession(after: s) { throw Moved() }
        guard done, let a = wAns else { throw Failure(description: Self.noAnswer) }
        guard a["ok"] as? Bool == true else { throw Failure(description: a["err"] as? String ?? "failed") }
    }

    // From the link (network queue).
    func answer(_ m: [String: Any]) {
        guard let req = m["req"] as? Int else { return }
        let w: Wait? = lock.withLock {
            let w = waits[req]
            w?.answer = m
            return w
        }
        w?.sem.signal()
    }
    func chunk(_ id: UInt32, _ d: Data) {
        lock.withLock { waits[Int(id)]?.data.append(d) }
    }
    func dropAll() {
        lock.lock(); let all = waits.values; lock.unlock()
        for w in all { w.sem.signal() }
    }
}
