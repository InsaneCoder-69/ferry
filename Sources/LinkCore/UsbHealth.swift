import Foundation

/// Tracks USB cable session stability and failure backoff across opens and closes.
///
/// Before this existed, `usbFails` was reset to 0 the instant a USB session opened — even if the phone froze 4 s later
/// and the Mac hit `send: usb write: Unable to send IO.` at 19–27 s. That meant exponential backoff never kicked in and
/// `replugInSoftware()` tore down and re-enumerated the phone into MTP and back every ~60 s forever.
public struct UsbHealth: Equatable {
    /// A USB session must stay open this long before previous failures are forgiven.
    public static let stableSeconds: TimeInterval = 60

    public struct Outcome: Equatable {
        public let fails: Int
        public let backoff: TimeInterval
        public let nextTry: Date
        public let shouldReplug: Bool
    }

    public private(set) var fails = 0
    public private(set) var lastWasWriteTimeout = false
    private var sessionOpenedAt: Date?

    public init() {}

    /// Skip the blind 1.5 s `endStalePeer()` zero-burst right after a write timeout (the phone is usually frozen, not
    /// misaligned mid-frame; garbled/leftover bytes still trigger clearing). After 2 failed retries, allow it again as a
    /// fallback in case the peer truly is stuck mid-frame.
    public var shouldSkipStaleClear: Bool { lastWasWriteTimeout && fails < 3 }

    /// Records that a USB session opened; does NOT clear `fails` until it survives `stableSeconds`.
    public mutating func opened(at now: Date) {
        sessionOpenedAt = now
    }

    /// Forgives previous failures once the current USB session has stayed up for `stableSeconds`.
    public mutating func checkStable(at now: Date) {
        guard let opened = sessionOpenedAt, now.timeIntervalSince(opened) >= Self.stableSeconds else { return }
        fails = 0
        lastWasWriteTimeout = false
    }

    /// Physical unplug: start completely fresh for the next plug-in.
    public mutating func physicalUnplug() {
        fails = 0
        lastWasWriteTimeout = false
        sessionOpenedAt = nil
    }

    /// A handshake timed out before a session ever opened.
    public mutating func handshakeFailed(at now: Date) -> Outcome {
        sessionOpenedAt = nil
        fails += 1
        let backoff = Self.backoffSeconds(for: fails)
        // Re-plug once at fail 2 and fail 5 while keeping exponential backoff intact (since fails only resets after
        // 60 s stable, this avoids the old infinite 60 s re-plug loop without leaving an offline phone stranded).
        let replug = (fails == 2 || fails == 5)
        return Outcome(fails: fails, backoff: backoff, nextTry: now.addingTimeInterval(backoff), shouldReplug: replug)
    }

    /// A USB session closed. Returns nil for benign closes (`replaced by ...`, `test`, `busy`, or sessions that lasted
    /// at least `stableSeconds`).
    public mutating func closed(at now: Date, reason: String) -> Outcome? {
        let opened = sessionOpenedAt
        sessionOpenedAt = nil
        if Self.isIgnorableClose(reason) { return nil }
        let writeTimeout = reason.hasPrefix("send: usb write:")
        if let opened, now.timeIntervalSince(opened) >= Self.stableSeconds {
            fails = 0
            lastWasWriteTimeout = writeTimeout
            return nil
        }
        lastWasWriteTimeout = writeTimeout
        fails += 1
        let backoff = Self.backoffSeconds(for: fails)
        let replug = (fails == 2 || fails == 5)
        return Outcome(fails: fails, backoff: backoff, nextTry: now.addingTimeInterval(backoff), shouldReplug: replug)
    }

    /// Clears the open-session timestamp when Ferry intentionally left cable mode without treating it as a failure.
    public mutating func clearOpen() {
        sessionOpenedAt = nil
    }

    public static func isIgnorableClose(_ reason: String) -> Bool {
        reason.hasPrefix("replaced by ") || reason == "test" || reason == "busy with another phone"
    }

    public static func backoffSeconds(for fails: Int) -> TimeInterval {
        guard fails > 0 else { return 0 }
        return min(5.0 * pow(2.0, Double(min(fails - 1, 6))), 300.0)
    }
}
