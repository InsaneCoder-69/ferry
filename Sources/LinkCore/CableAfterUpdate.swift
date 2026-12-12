import Foundation

/// After the phone app updates itself over the cable, its new copy opens the same accessory and sends a fresh hello.
/// The Mac's old cable session reads that plain hello as a sealed frame and ends ("decrypt: nonce out of order").
/// Re-plugging the phone in software at that moment (0.4.23, when a restarted app could not reopen the old accessory)
/// tore the new copy's handshake down ("EIO") and cost ~12 s on Wi-Fi. Now the Mac reopens the cable at once (its
/// zero-length frame makes the phone send its hello again) and re-plugs only if no cable session is up after `grace`.
public enum CableAfterUpdate {
    /// An update sent this long ago still counts.
    public static let window: TimeInterval = 180
    /// How long the reopen gets before the re-plug fallback.
    public static let grace: TimeInterval = 8

    public enum Step: Equatable {
        /// Not after an update: nothing special.
        case none
        /// Reopen the cable now; check again after `after` seconds.
        case reopen(after: TimeInterval)
    }

    /// The cable session ended; `updateAt`: when an update last went over the cable.
    public static func onCableClosed(updateAt: Date?, now: Date) -> Step {
        guard let t = updateAt, now.timeIntervalSince(t) < window else { return .none }
        return .reopen(after: grace)
    }

    public enum Check: Equatable { case done, waitMore(TimeInterval), replug }

    /// At the check: a cable session is up (done); one is being opened (give it a little longer, once); else re-plug.
    public static func check(cableUp: Bool, opening: Bool, waitedOnce: Bool) -> Check {
        if cableUp { return .done }
        if opening && !waitedOnce { return .waitMore(4) }
        return .replug
    }
}
