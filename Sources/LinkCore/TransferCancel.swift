import Foundation

/// Cancelling a Ferry link file transfer from either device (docs/LINK-PROTOCOL.md, `file_cancel`).
///
/// One transfer: `{"t":"file_cancel","dir":"to_mac"|"to_phone","id":N,"rid":"…"}`; `dir` is the way the file flows,
/// `id` the stream's file id on the wire, `rid` its resume id (kept across re-sends). Either `id` or `rid` is enough.
/// Every transfer both ways: `{"t":"file_cancel","all":true}`.
/// The side that cancels stops at once, removes its half file and tells the other side, which does the same and never
/// answers with a cancel of its own. A cancel that matches nothing (unknown or finished) is ignored. Peers from before
/// this message ignore it: their chunks for a cancelled stream are dropped by the receiver.
public enum TransferCancel: Equatable {
    case one(dir: FileDirection?, id: UInt32?, rid: String?)
    case all

    public enum FileDirection: String { case toMac = "to_mac", toPhone = "to_phone" }

    /// nil for anything that is not a well-formed cancel (then nothing happens).
    public init?(message m: [String: Any]) {
        guard m["t"] as? String == "file_cancel" else { return nil }
        if m["all"] as? Bool == true { self = .all; return }
        let id = (m["id"] as? NSNumber).flatMap { n -> UInt32? in
            let v = n.int64Value; return v > 0 && v <= Int64(UInt32.max) ? UInt32(v) : nil }
        let rid = (m["rid"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard id != nil || rid != nil else { return nil }
        var dir: FileDirection?
        if let d = m["dir"] as? String { guard let k = FileDirection(rawValue: d) else { return nil }; dir = k }
        self = .one(dir: dir, id: id, rid: rid)
    }

    public var message: [String: Any] {
        switch self {
        case .all: return ["t": "file_cancel", "all": true]
        case let .one(dir, id, rid):
            var m: [String: Any] = ["t": "file_cancel"]
            if let dir { m["dir"] = dir.rawValue }
            if let id { m["id"] = id }
            if let rid { m["rid"] = rid }
            return m
        }
    }

    /// Does this cancel name the transfer flowing `dir` with wire id `id` and resume id `rid`?
    public func matches(dir: FileDirection, id: UInt32, rid: String?) -> Bool {
        switch self {
        case .all: return true
        case let .one(d, i, r):
            if let d, d != dir { return false }
            if let i, i == id { return true }
            if let r, let rid, r == rid { return true }
            return false
        }
    }
}

/// Resume ids of cancelled transfers, kept a while so that no resume, re-send or late `file` brings one back.
/// A lookup does not consume the entry. Thread-safe.
public final class CancelledRids {
    /// Longer than the 15 min a half file waits for its resume, and the 2 min a cut send waits for the link.
    public static let keep: TimeInterval = 20 * 60
    private let lock = NSLock()
    private var at: [String: Date] = [:]
    public init() {}

    public func add(_ rid: String?, now: Date = Date()) {
        guard let rid, !rid.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        at = at.filter { now.timeIntervalSince($0.value) < Self.keep }
        at[rid] = now
    }

    public func contains(_ rid: String?, now: Date = Date()) -> Bool {
        guard let rid, !rid.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let t = at[rid] else { return false }
        return now.timeIntervalSince(t) < Self.keep
    }
}

/// The line shown when a batch of transfers ends (notch island, Ferry's window). Cancelled files are not failures.
public struct LinkBatchSummary: Equatable {
    /// Nothing failed (cancelled files don't count as failed).
    public let ok: Bool
    /// Every file that didn't arrive was cancelled, and none arrived: the island shows "Cancelled".
    public let cancelledOnly: Bool
    public let title: String

    public init(ok: Bool, cancelledOnly: Bool, title: String) { self.ok = ok; self.cancelledOnly = cancelledOnly; self.title = title }

    public init(done n: Int, failed f: Int, cancelled c: Int, toPhone: Bool) {
        let what = n == 1 ? "1 file" : "\(n) files"
        let cut = c > 0 ? ", \(c) cancelled" : ""
        ok = f == 0
        cancelledOnly = c > 0 && f == 0 && n == 0
        if f > 0 {
            title = (n > 0 ? "\(what) done, \(f) didn't copy" + cut + ": send those again"
                     : (f == 1 ? "The file didn't copy" + cut + ": send it again" : "\(f) files didn't copy" + cut + ": send them again"))
        } else if n == 0 && c > 0 {
            title = c == 1 ? "Cancelled" : "Cancelled \(c) files"
        } else {
            title = (toPhone ? "Sent \(what) to the phone" : "Received \(what) from the phone") + cut
        }
    }
}
