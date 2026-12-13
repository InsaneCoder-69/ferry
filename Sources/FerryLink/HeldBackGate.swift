import Foundation
import LinkCore

/// 12-13 (P1.6): the Mac side of "Android is holding Ferry back on the phone" (HeldBack's rules). Fed by the link
/// (battery_mode and every other message); asked by Phone Files (FsClient) and universal control when the phone
/// doesn't answer. Thread-safe: FsClient waits on its worker thread, the link calls in from the main and network queues.
public final class HeldBackGate {
    private let cond = NSCondition()
    private var state = HeldBack()
    private var waiting = 0
    /// The line for the person while something waits (nil when nothing does). Called on the main queue.
    var onLine: ((String?) -> Void)?
    /// Asks the relay for a push wake (a high-priority push lets Android run the app's network for a moment, even held
    /// back), at most once a minute.
    var wake: (() -> Void)?
    private var wokeAt = Date.distantPast

    public init() {}

    public var holding: Bool { cond.lock(); defer { cond.unlock() }; return state.holding(now: Date()) }

    func battery(allowed: Bool, flipped: Bool) {
        cond.lock()
        let released = state.battery(allowed: allowed, flipped: flipped, now: Date())
        cond.broadcast(); cond.unlock()
        if released { linkLog("held back: the phone's background run is allowed again; waiting requests go now") }
    }

    func phoneSpoke() { cond.lock(); state.phoneSpoke(); cond.broadcast(); cond.unlock() }

    /// A request started at `startedAt` got no answer. Blocks (never on the main queue) while the phone is held back;
    /// true: send it once more now. False at once when the phone isn't held back (the usual failure).
    func waitAfterNoAnswer(startedAt: Date, what: String) -> Bool {
        cond.lock()
        guard case .wait(let until) = HeldBack.onNoAnswer(holding: state.holding(now: Date()), startedAt: startedAt, retried: false, now: Date()) else {
            cond.unlock(); return false
        }
        let at = state.heard
        waiting += 1
        cond.unlock()
        linkLog("held back: \(what): no answer while Android holds Ferry back on the phone; waiting up to \(Int(until.timeIntervalSinceNow)) s, then once more")
        publish()
        askWake()
        cond.lock()
        while !state.release(heardAtPark: at, now: Date()) && Date() < until { _ = cond.wait(until: min(until, Date().addingTimeInterval(1))) }
        let go = state.release(heardAtPark: at, now: Date())
        waiting -= 1
        cond.unlock()
        publish()
        linkLog("held back: \(what): " + (go ? "the phone is answering again; sending once more" : "still held back; giving up"))
        return go
    }

    /// Main-queue form (universal control): runs `go` once the phone answers again, within the bound from `startedAt`.
    func whenReleased(startedAt: Date, what: String, _ go: @escaping () -> Void) -> Bool {
        cond.lock()
        guard case .wait(let until) = HeldBack.onNoAnswer(holding: state.holding(now: Date()), startedAt: startedAt, retried: false, now: Date()) else {
            cond.unlock(); return false
        }
        let at = state.heard
        waiting += 1
        cond.unlock()
        linkLog("held back: \(what): no answer while Android holds Ferry back on the phone; trying again when it answers")
        publish(); askWake()
        func tick() {
            cond.lock(); let r = state.release(heardAtPark: at, now: Date()); cond.unlock()
            if r || Date() >= until {
                cond.lock(); waiting -= 1; cond.unlock(); publish()
                linkLog("held back: \(what): " + (r ? "the phone is answering again" : "still held back; given up"))
                if r { go() }
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { tick() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { tick() }
        return true
    }

    private func publish() {
        cond.lock(); let line = waiting > 0 ? HeldBack.line : nil; cond.unlock()
        DispatchQueue.main.async { [weak self] in self?.onLine?(line) }
    }

    private func askWake() {
        cond.lock(); let due = Date().timeIntervalSince(wokeAt) > 60; if due { wokeAt = Date() }; cond.unlock()
        if due { DispatchQueue.main.async { [weak self] in self?.wake?() } }
    }
}
