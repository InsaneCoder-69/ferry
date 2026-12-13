import Foundation
import LinkCore

/// Every transfer between this Mac and a phone (Ferry link files both ways, Quick Share both ways), combined into
/// one progress: Ferry's window shows it, and so does the notch island when Ferry is not in front.
/// All methods may be called from any thread; the callbacks run on the main thread, at most ~12 times a second.
public final class TransferBoard: NSObject {
    public static let shared = TransferBoard()
    private override init() { super.init() }

    /// fraction 0...1, title (file name, "+N more"), detail ("12.3 of 40 MB · 8.1 MB/s"), toPhone.
    public var onChange: ((Double, String, String, Bool) -> Void)?
    /// The batch ended (ok = nothing failed; cancelled files are not failures), with a one-line summary.
    public var onFinish: ((LinkBatchSummary) -> Void)?
    /// Extra listeners inside FerryLink (the hub window).
    var hubChange: ((Double, String, String, Bool) -> Void)?
    var hubFinish: ((Bool, String) -> Void)?
    /// Stops every running transfer that can be stopped (the island's Stop, the hub's Cancel). Set by LinkController.
    var cancelAllHandler: (() -> Void)?
    public func cancelAll() { DispatchQueue.main.async { self.cancelAllHandler?() } }
    @objc func cancelAllClicked() { cancelAll() }

    /// How a transfer ended.
    enum Outcome { case ok, failed, cancelled }

    private struct Item { var name: String; var size: Int64; var done: Int64; let toPhone: Bool; var counted = false }
    private let q = DispatchQueue(label: "ferry.transfers")
    private var items: [String: Item] = [:]
    private var order: [String] = []
    private var batchStart = Date(), batchBytes: Int64 = 0, finishedBytes: Int64 = 0
    private var okFiles = 0, failed = 0, cancelled = 0, batchToPhone = true, batchQuiet = true
    private var lastPush = Date.distantPast, pending = false
    /// Bytes really moved in this batch (a resumed file's first jump is its earlier part, not counted) and the speed
    /// over the last 3 s (RateMeter; 12-13: the average since the start read 500, then sank).
    private var moved: Int64 = 0, meter = RateMeter()
    private var routeNow: String?
    /// The path the link runs on now ("the cable link", "Wi-Fi", "far apart"…), shown with the speed. Any thread.
    func setRoute(_ kind: String?) {
        let name: String? = kind.map { ["usb": "the cable link", "wifi": "Wi-Fi", "relay": "far apart (relay)", "direct": "far apart (direct)", "ble": "Bluetooth"][$0] ?? $0 }
        q.async { self.routeNow = name }
    }

    public var isBusy: Bool { q.sync { !items.isEmpty } }

    /// quiet: Ferry's own file (the phone app update): progress shows, but no "Sent 1 file" line when it ends.
    func start(_ id: String, name: String, size: Int64, toPhone: Bool, quiet: Bool = false) {
        q.async {
            if self.items.isEmpty { self.batchStart = Date(); self.okFiles = 0; self.failed = 0; self.cancelled = 0; self.finishedBytes = 0; self.batchToPhone = toPhone; self.batchQuiet = true; self.moved = 0; self.meter.reset() }
            if !quiet { self.batchQuiet = false }
            self.items[id] = Item(name: name, size: max(size, 0), done: 0, toPhone: toPhone)
            self.order.append(id)
            self.push(force: true)
        }
    }

    func progress(_ id: String, done: Int64) {
        q.async {
            guard let it = self.items[id] else { return }
            // The first report of a resumed file is where it resumes: no bytes moved for it.
            if it.counted { self.moved += max(0, done - it.done) } else { self.items[id]!.counted = true; if done < 4_000_000 { self.moved += done } }
            self.items[id]!.done = done
            self.push(force: false)
        }
    }

    func add(_ id: String, bytes: Int64) {
        q.async {
            guard self.items[id] != nil else { return }
            // The first add of a resumed file is where it resumes (LinkController adds `from`): not moved now.
            if self.items[id]!.counted || bytes < 4_000_000 { self.moved += max(0, bytes) }
            self.items[id]!.done += bytes; self.items[id]!.counted = true
            self.push(force: false)
        }
    }

    func end(_ id: String, ok: Bool) { end(id, ok ? .ok : .failed) }

    /// A transfer that ended already (cancelled, say) is not counted again.
    func end(_ id: String, _ outcome: Outcome) {
        q.async {
            guard let it = self.items.removeValue(forKey: id) else { return }
            self.order.removeAll { $0 == id }
            switch outcome {
            case .ok: self.okFiles += 1; self.finishedBytes += it.size
            case .failed: self.failed += 1
            case .cancelled: self.cancelled += 1
            }
            if self.items.isEmpty { self.finishBatch() } else { self.push(force: true) }
        }
    }

    /// Removes a transfer that moved elsewhere (P1.14 D: to the faster lane), counted neither done nor failed.
    func drop(_ id: String) {
        q.async {
            guard self.items.removeValue(forKey: id) != nil else { return }
            self.order.removeAll { $0 == id }
            guard self.items.isEmpty else { return self.push(force: true) }
            if self.okFiles + self.failed + self.cancelled > 0 { return self.finishBatch() }
            DispatchQueue.main.async {
                self.onFinish?(LinkBatchSummary(ok: true, cancelledOnly: false, title: "Moved to the faster lane")); self.hubFinish?(true, "") }
        }
    }

    /// Ends every transfer whose id starts with prefix (a connection that dropped).
    func endAll(prefix: String, ok: Bool) {
        q.async {
            let ids = self.items.keys.filter { $0.hasPrefix(prefix) }
            for id in ids { self.items[id] = nil; self.order.removeAll { $0 == id }; if ok { self.okFiles += 1 } else { self.failed += 1 } }
            if !ids.isEmpty { if self.items.isEmpty { self.finishBatch() } else { self.push(force: true) } }
        }
    }

    /// P3.4: one line in Ferry's transfer bar for something that did not start (a big file held while far apart).
    /// Only while no transfer runs: a running batch keeps its progress (the notification still says it).
    var hubNotice: ((String) -> Void)?
    func notice(_ title: String) {
        q.async {
            guard self.items.isEmpty else { return }
            DispatchQueue.main.async { self.hubNotice?(title) }
        }
    }

    // MARK: -

    private func push(force: Bool) {
        // A throttled update can come due after the batch ended: it must not bring the finished island back.
        guard !items.isEmpty else { return }
        let now = Date()
        if !force && now.timeIntervalSince(lastPush) < 0.08 {
            if !pending { pending = true; q.asyncAfter(deadline: .now() + 0.09) { self.pending = false; self.push(force: true) } }
            return
        }
        lastPush = now
        let total = items.values.reduce(Int64(0)) { $0 + $1.size } + finishedBytes
        let done = items.values.reduce(Int64(0)) { $0 + min($1.done, $1.size) } + finishedBytes
        let frac = total > 0 ? Double(done) / Double(total) : 0
        let cur = order.first.flatMap { items[$0] }
        let more = items.count > 1 ? "  +\(items.count - 1) more" : ""
        let title = (cur?.name ?? "Preparing…") + more
        meter.add(now: now.timeIntervalSince(batchStart), moved: moved)
        var detail = Self.mb(done) + " of " + Self.mb(total)
        if let speed = meter.rate, speed > 0 {
            detail += String(format: " · %@/s", Self.mb(Int64(speed)))
            if let left = meter.secondsLeft(remaining: total - done), left > 2 { detail += left < 60 ? " · \(Int(left)) s left" : " · \(Int(left / 60)) min left" }
        }
        detail += (cur?.toPhone ?? batchToPhone) ? " · to phone" : " · from phone"
        if let r = routeNow { detail += " · over " + r }
        let toPhone = cur?.toPhone ?? batchToPhone
        DispatchQueue.main.async {
            self.onChange?(frac, title, detail, toPhone)
            self.hubChange?(frac, title, detail, toPhone)
        }
    }

    private func finishBatch() {
        let secs = Date().timeIntervalSince(batchStart)
        linkLog(String(format: "transfers: %d ok, %d failed, %d cancelled, %@ moved %@ in %.1f s (%.1f MB/s)%@", okFiles, failed, cancelled, Self.mb(moved),
                       batchToPhone ? "to the phone" : "from the phone", secs, secs > 0 ? Double(moved) / secs / 1e6 : 0, routeNow.map { " over " + $0 } ?? ""))
        let sum = LinkBatchSummary(done: okFiles, failed: failed, cancelled: cancelled, toPhone: batchToPhone)
        let quiet = batchQuiet && failed == 0 && cancelled == 0     // the phone app update: end the progress, but no "Sent 1 file" line
        DispatchQueue.main.async {
            self.onFinish?(sum)
            self.hubFinish?(sum.ok, quiet ? "" : sum.title)
        }
    }

    static func mb(_ b: Int64) -> String {
        let v = Double(b)
        if v >= 1e9 { return String(format: "%.2f GB", v / 1e9) }
        if v >= 1e6 { return String(format: "%.1f MB", v / 1e6) }
        return String(format: "%.0f KB", max(v / 1e3, 0))
    }
}

