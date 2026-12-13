import Foundation

/// After the phone app updates (or restarts), its new copy sends a fresh plain hello on whatever path still carries
/// the old session. The old session reads it as a sealed frame ("decrypt: nonce out of order") and ends. That is the
/// phone saying its old process is gone, so every other session of that phone is dead too.
/// 12-13 11:33 live: the update went over direct; the parked relay session read the new hello and closed at 11:33:54,
/// but the direct session waited 20 s for acknowledgements a dead process never sends (closed 11:34:13), and the phone
/// was back only at 11:34:26. Now the current direct/relay session closes at once and the relay room reopens in 1 s.
public enum PhoneAppRestart {
    /// 12-13 live: an update is for the phone whose old version asked for it. Each 10 s wait re-read the current session,
    /// so the CMF's update (223) went to the realme that had taken the Mac meanwhile (already 224): it reinstalled the
    /// same app and dropped its link. False: another phone holds the Mac; the update waits for its phone's next session.
    public static func updateStillFor(target: String?, current: String?) -> Bool {
        guard let t = target, !t.isEmpty, let c = current, !c.isEmpty else { return true }
        return t == c
    }
    /// An update sent this long ago still counts.
    public static let window: TimeInterval = 180
    public static let replacedReason = "replaced by the updated phone app"

    private static let lock = NSLock()
    private static var _updateAt: Date?
    /// When the Mac last sent the phone app an update (any link). Set by the app; read on the session queues.
    public static var updateAt: Date? {
        get { lock.lock(); defer { lock.unlock() }; return _updateAt }
        set { lock.lock(); _updateAt = newValue; lock.unlock() }
    }

    /// The close reason for a frame that didn't open: clearer just after an update.
    public static func decryptReason(_ error: String, updateAt: Date?, now: Date) -> String {
        if let t = updateAt, now.timeIntervalSince(t) < window, now >= t { return replacedReason }
        return "decrypt: \(error)"
    }

    /// Did this close mean the phone's old process is gone (a fresh hello landed on an old session)?
    public static func meansRestart(_ why: String) -> Bool {
        why == replacedReason || why.hasPrefix("decrypt:")
    }

    /// A session that isn't the current one (e.g. the parked relay) closed with `why`: close the current one now?
    /// Only links that time out slowly on a dead peer (direct, relay, wifi); the cable has its own path (CableAfterUpdate).
    /// `currentOpenedAt`/`currentLastHeard`: only the OLD session is closed. A fresh session the updated phone already
    /// opened (12-13 12:00:08: "session open (resume, relay)" and the parked close in the same second) is kept: it must
    /// have opened before the failure AND (before the update was sent, or be quiet for `quietFor`).
    public static let quietFor: TimeInterval = 1.5
    public static func dropCurrent(closedWhy: String, closedKind: String, currentKind: String?,
                                   currentOpenedAt: Date, currentLastHeard: Date, updateAt: Date?, now: Date) -> Bool {
        guard meansRestart(closedWhy), closedKind != "usb", let k = currentKind,
              k == "direct" || k == "relay" || k == "wifi" else { return false }
        guard currentOpenedAt < now else { return false }
        if let u = updateAt, currentOpenedAt < u { return true }
        return now.timeIntervalSince(currentLastHeard) >= quietFor
    }
}
