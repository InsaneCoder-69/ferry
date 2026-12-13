import Foundation

/// MASTER-PLAN P1.6, 12-13: while Android holds Ferry back on the phone (its battery mode flipped back to "optimised",
/// which the realme does after every update), the link stays up but the phone answers nothing for seconds to minutes
/// (12-13 13:11-13:13: universal control and an fs get "did not answer", the fs delete right after the flip ended
/// worked at once). A request that gets no answer in that state is not a failure: it waits (the person sees `line`)
/// and goes once more when the phone is allowed again or is heard from, within `bound` of its start. A phone that is
/// really gone still fails on the usual timeouts. Pure rules; HeldBackGate (FerryLink) wires them. The phone's
/// BatteryGapTest sends the timeline heldBackTests reads.
public struct HeldBack: Equatable {
    /// The longest a request waits in all, from its first send.
    public static let bound: TimeInterval = 180
    /// A flip older than this is not "the gap" any more (the phone looks for 15 min, then only at unlock or session):
    /// requests fail as usual instead of each waiting 3 minutes.
    public static let window: TimeInterval = 20 * 60
    public static let line = "Waiting for the phone (Android is holding Ferry back)"

    /// When the phone said it was flipped (optimised after being allowed); nil: not held back.
    public private(set) var since: Date?
    /// Messages from the phone other than battery_mode since the start: one means it got through again.
    public private(set) var heard = 0
    public init() {}

    public func holding(now: Date) -> Bool { since.map { now.timeIntervalSince($0) < Self.window } ?? false }

    /// A battery_mode message. Returns true when it ends a hold (allowed again): parked requests go now.
    @discardableResult
    public mutating func battery(allowed: Bool, flipped: Bool, now: Date) -> Bool {
        if flipped { if since == nil { since = now }; return false }
        let was = since != nil
        since = nil
        return was
    }

    /// Any other message from the phone.
    public mutating func phoneSpoke() { heard += 1 }

    public enum Decision: Equatable {
        case fail
        /// Wait until the phone is allowed again or heard from, then send once more; give up at `until`.
        case wait(until: Date)
    }

    /// A request that got no answer. startedAt: its first send; retried: this was already its second send.
    public static func onNoAnswer(holding: Bool, startedAt: Date, retried: Bool, now: Date) -> Decision {
        guard holding, !retried else { return .fail }
        let until = startedAt.addingTimeInterval(bound)
        return until > now ? .wait(until: until) : .fail
    }

    /// While a request waits: go again now? heardAtPark: `heard` when it started waiting.
    public func release(heardAtPark: Int, now: Date) -> Bool { !holding(now: now) || heard > heardAtPark }
}
