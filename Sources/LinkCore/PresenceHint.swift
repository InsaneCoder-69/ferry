import Foundation

/// Walk-away lock (P4.6): say plainly when it can't work because the phone's beacon is off or never seen, instead of
/// silently never locking (the Mac counts "no beacon" as near).
public enum PresenceHint {
    /// How long the beacon may stay unseen before the line shows.
    public static let unseenLimit: TimeInterval = 30

    /// The Needs-you line, or nil.
    /// - phoneWhy: the phone's own report that its beacon is off ("bluetooth off", "permission", "cannot advertise"), nil if on or unknown.
    /// - trackingSince: when the Mac sent this session's token; lastSeen: the last time the beacon was seen (any session).
    public static func line(lockOn: Bool, linked: Bool, phoneWhy: String?, trackingSince: Date?, lastSeen: Date?, now: Date) -> String? {
        guard lockOn, linked else { return nil }
        if let since = trackingSince, let seen = lastSeen, seen >= since { return nil }     // seen this session: fine
        if let why = phoneWhy { return text(why) }
        guard let since = trackingSince, now.timeIntervalSince(since) > unseenLimit else { return nil }
        return text(nil)
    }

    static func text(_ why: String?) -> String {
        switch why {
        case "bluetooth off": return "Walk-away lock needs Bluetooth on your phone. Turn Bluetooth on there; the lock starts working by itself."
        case "permission": return "Walk-away lock needs “Nearby devices” allowed for Ferry on your phone."
        case "cannot advertise": return "Walk-away lock can't work with this phone: it can't send the Bluetooth signal the Mac listens for."
        default: return "Walk-away lock can't see your phone over Bluetooth. Check that Bluetooth is on on your phone and on this Mac."
        }
    }
}
