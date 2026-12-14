import Foundation

/// The phone's side of two-device features that used to go one way only (owner, 12-14: "all these things that are
/// two device things should be two devicely functional"): the phone rings the Mac, plays, pauses and skips what plays
/// on the Mac, and shows the Mac's battery. Pure; FerryLink/LinkController.swift does the sound, the media keys and
/// the power source. The same vectors are in android/test/.../MacSideTest.java.
///
/// Messages, phone to Mac: {"t":"mac_ring"}, {"t":"mac_ring_stop"}, {"t":"mac_media","cmd":"play_pause"|"next"|"previous"}.
/// Mac to phone: {"t":"mac_ring_state","on":Bool}, {"t":"mac_media_result","cmd":..,"ok":Bool,"why":String},
/// {"t":"mac_battery","pct":0...100,"charging":Bool} (only Macs that have a battery send it).
public enum MacSide {
    /// A ring stops by itself after this long, as the phone's own ring does after 20 s.
    public static let ringSeconds: TimeInterval = 30

    // MARK: media

    /// The commands the phone may send, and the macOS media key each one presses (NX_KEYTYPE_PLAY, _NEXT, _PREVIOUS
    /// from IOKit's ev_keymap.h). Anything else is refused: the phone can't press other keys on the Mac.
    public static func mediaKey(_ cmd: String) -> Int32? {
        switch cmd {
        case "play_pause": return 16
        case "next": return 17
        case "previous": return 18
        default: return nil
        }
    }

    /// While this Mac shows the phone's own player in Now Playing (FerryLink/PhoneMedia.swift), macOS gives a media
    /// key to Ferry, which would send it straight back to the phone. So a key the phone asked for is not passed back:
    /// a command that reaches Ferry's own Now Playing handler within this window of a phone-asked key press is dropped,
    /// and the phone is told the Mac has nothing else playing.
    public struct EchoGuard {
        public static let window: TimeInterval = 1.5
        private var pressedAt: TimeInterval?
        public init() {}
        public mutating func pressed(at t: TimeInterval) { pressedAt = t }
        /// True once per press: the echo is dropped, and later commands (the person's own media keys) go through.
        public mutating func isEcho(at t: TimeInterval) -> Bool {
            guard let p = pressedAt, t >= p, t - p <= EchoGuard.window else { return false }
            pressedAt = nil
            return true
        }
    }

    // MARK: battery

    public struct Battery: Equatable {
        public var pct: Int, charging: Bool
        public init(pct: Int, charging: Bool) { self.pct = max(0, min(100, pct)); self.charging = charging }
        public var message: [String: Any] { ["t": "mac_battery", "pct": pct, "charging": charging] }
    }

    /// From IOKit's power source description: current and max capacity, charging, and whether it is the internal
    /// battery. A Mac with no battery (a desktop, or a UPS only) gives nil: nothing is sent and the phone shows nothing.
    public static func battery(current: Int?, max: Int?, charging: Bool?, isInternal: Bool) -> Battery? {
        guard isInternal, let c = current, let m = max, m > 0, c >= 0 else { return nil }
        let pct = Int((Double(c) * 100 / Double(m)).rounded())
        return Battery(pct: pct, charging: charging ?? false)
    }

    /// Battery messages are small but the link may be Bluetooth or the relay, so: send when it changed by a whole
    /// percent and 30 s passed since the last one, at once when charging starts or stops, and again every 10 minutes
    /// so a phone that just linked has it (the Mac also sends it right after each link comes up).
    public struct BatteryThrottle {
        public static let minGap: TimeInterval = 30, refresh: TimeInterval = 600
        private var last: Battery?, lastAt: TimeInterval = -.infinity
        public init() {}
        public mutating func reset() { last = nil; lastAt = -.infinity }
        public mutating func shouldSend(_ b: Battery, at t: TimeInterval) -> Bool {
            let go: Bool
            if let l = last {
                if l.charging != b.charging { go = true }
                else if l.pct != b.pct { go = t - lastAt >= BatteryThrottle.minGap }
                else { go = t - lastAt >= BatteryThrottle.refresh }
            } else { go = true }
            if go { last = b; lastAt = t }
            return go
        }
    }
}
