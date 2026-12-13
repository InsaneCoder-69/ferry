import Foundation

/// Cable link replug (P1.14 / 3.13): how long a phone that just appeared in its normal USB mode must sit still before
/// the Mac switches it to the cable link.
///
/// Why wait at all (decision 12-08): realme's System UI puts the phone in file mode about 4 s after every plug-in; a
/// cable link switched before that is knocked straight off (and every extra re-connection is another chance for
/// macOS's accessory security to block the port). So the default is 6 s of no USB change.
///
/// Faster, learned per Mac: when the phone shows up already in file mode (an interface of class 06, the mode System UI
/// puts it in) and two plugs in a row showed that file mode was final (nothing changed in the next 6 s), file mode is
/// taken as settled after `short`. A switch that gets knocked off (the phone back in normal mode within 15 s of a
/// switch) forgets that, and the 6 s wait is back.
public struct UsbSettle: Equatable {
    public static let long: TimeInterval = 6, short: TimeInterval = 1, knockWindow: TimeInterval = 15
    /// Plugs in a row whose file mode stayed for the full long wait (2 = trusted).
    public private(set) var finalPlugs: Int
    private var since: Date?, sig = "", lastSwitch: Date?, lastSwitchShort = false

    public init(finalPlugs: Int = 0) { self.finalPlugs = finalPlugs }
    public var trusted: Bool { finalPlugs >= 2 }

    public static func fileMode(_ sig: String) -> Bool { sig.contains("[06/") || sig.contains(",06/") }

    /// The phone is in its normal mode with this USB signature: seconds left to wait (0: switch now).
    public mutating func wait(sig s: String, now: Date) -> TimeInterval {
        if since == nil || s != sig {
            // Back in normal mode right after a switch: knocked off (or a quick replug): don't trust short waits.
            if since == nil, let w = lastSwitch, now.timeIntervalSince(w) < Self.knockWindow {
                if finalPlugs > 0 || lastSwitchShort { finalPlugs = 0 }
                lastSwitch = nil
            }
            since = now; sig = s
        }
        let quick = quickUntil.map { now < $0 } ?? false
        let need = quick || (Self.fileMode(s) && trusted) ? Self.short : Self.long
        return max(0, need - now.timeIntervalSince(since!))
    }

    /// The Mac switched the phone (after `wait` returned 0).
    public mutating func switched(now: Date) {
        if let t = since {
            let stillFor = now.timeIntervalSince(t)
            lastSwitchShort = stillFor < Self.long
            if Self.fileMode(sig) && stillFor >= Self.long { finalPlugs = min(finalPlugs + 1, 2) }
        }
        since = nil; lastSwitch = now
    }

    /// The person left File transfer on the phone (no plug, so no System UI flip to wait out): short waits for 15 s.
    public mutating func leftFileMode(now: Date) { quickUntil = now.addingTimeInterval(Self.knockWindow); since = nil }
    private var quickUntil: Date?

    /// No phone in normal mode (unplugged, or in the cable link): the next sighting starts a new wait.
    public mutating func gone() { since = nil }
}
