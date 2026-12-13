import Foundation

/// Walk-away lock (P4.6): locks once per absence. Far for 30 s locks; the lock re-arms only after the phone has read
/// near for `rearmAfter` in a row, so a phone resting near the RSSI threshold (near/far flicker) can't lock the Mac
/// every half minute while the owner sits at it (before 7d7703b a fixed 5 min gap bounded that).
public struct WalkAwayLock {
    public static let farFor: TimeInterval = 30, rearmAfter: TimeInterval = 10
    public private(set) var armed = true
    private var farSince: Date?, nearSince: Date?
    public init() {}

    public enum Event: Equatable { case none, watching, lock, rearmed }

    /// One presence check: near (true), far (false) or unknown (nil: no reading, Bluetooth off).
    public mutating func tick(near: Bool?, now: Date) -> Event {
        switch near {
        case false?:
            nearSince = nil
            if farSince == nil { farSince = now; return .watching }
            if armed, now.timeIntervalSince(farSince!) > Self.farFor { armed = false; farSince = nil; return .lock }
        case true?:
            farSince = nil
            if !armed {
                if nearSince == nil { nearSince = now }
                if now.timeIntervalSince(nearSince!) >= Self.rearmAfter { armed = true; nearSince = nil; return .rearmed }
            }
        case nil:
            farSince = nil; nearSince = nil
        }
        return .none
    }
    /// Lock off, asleep or no phone: forget a far run under way (armed state stays).
    public mutating func reset() { farSince = nil; nearSince = nil }
}

/// The phone the Mac's relay room is for (1cb7747): with no session, the main phone if it has a secret, else the
/// beacon phone; while another phone holds the Mac, the main phone only.
/// 12-13: when the link is lost, reasons the walk-away lock must hold off even though the linked phone's beacon is gone.
public enum WalkAwayHold {
    /// nil = lock. `otherPhoneNearAgo`: seconds since another paired phone was last turned away on Wi-Fi or the cable.
    public static func reason(otherPhoneNearAgo: TimeInterval?, soloTest: Bool, phoneOnCable: Bool = false, lostLink: String? = nil) -> String? {
        // 12-13 23:53: the realme on mobile data lost its far-apart link and the Mac locked with the owner at it. A far-apart
        // link ("relay", or "direct" over mobile data) dropping says nothing about where the person is.
        if let k = lostLink, ["relay", "direct"].contains(k) { return "the link that dropped was a far-apart one (\(k))" }
        if phoneOnCable { return "a phone is plugged into this Mac" }
        if soloTest { return "a one-phone test is on" }
        if let a = otherPhoneNearAgo, a >= 0, a < 90 { return "another paired phone is here (heard \(Int(a)) s ago)" }
        return nil
    }
}

public enum RelayRoomFor {
    public static func id(sessionPeer: String?, primary: String?, beacon: String?, hasSecret: (String) -> Bool) -> String? {
        if let p = sessionPeer {
            guard let m = primary, !m.isEmpty, m != p, hasSecret(m) else { return nil }
            return m
        }
        return [primary, beacon].compactMap { $0 }.first { !$0.isEmpty && hasSecret($0) }
    }
    /// 12-13 live: a session opening nearby closes the waiting room only when it is the room's own phone. Before, the
    /// second phone joining on home Wi-Fi closed the main phone's room; the main phone (on mobile data, just updated)
    /// timed out on the relay and came back ~50 s later instead of ~3 s.
    public static func closeOnSessionOpen(roomFor: String?, sessionPeer: String, transport: String) -> Bool {
        guard transport != "relay" else { return false }
        guard let r = roomFor, !r.isEmpty, !sessionPeer.isEmpty else { return true }
        return r == sessionPeer
    }
}
