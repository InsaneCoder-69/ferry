import Foundation

/// Big copies on the cable (MASTER-PLAN P1.14, the owner's spec of 12-13). Pure rules; LinkController and FastLane wire them.
///
/// A. The person picked File transfer: Ferry's copies use the phone's file mode (MTP); the rest runs on Wi-Fi; the
///    cable link comes back once the copies are done (FilePickHold).
/// B. Plugged in, no pick: everything on the cable link, files included (unchanged).
/// C. Wired Internet on: the link runs over the tether (the phone moves its session there).
/// D. Cable only (no Wi-Fi in common): files go over the cable link so the rest keeps working; the person may choose
///    the faster lane for that copy, which pauses the rest until it ends.
public enum CableCopy {
    public enum Route: Equatable {
        /// Over the phone's file mode, which is already up (the person's pick).
        case fileMode
        /// The fast lane with the rest on Wi-Fi (today's automatic lane, 300 MB and up).
        case fastLane
        /// Over the cable link; `offerFaster`: tell the person and offer the faster lane (no Wi-Fi in common).
        case cableLink(offerFaster: Bool)
        /// Whatever link is up (no cable): unchanged.
        case link
    }

    public static let fastLaneMinBytes: Int64 = 300_000_000

    /// - pickedFiles: the person picked File transfer and Ferry holds it (FilePickHold).
    /// - overUsb: the link runs on the cable accessory. sameWifi: the phone is on a Wi-Fi this Mac is on (nil: not asked).
    /// - laneOk: the fast lane may be tried (no mirror, nothing else on the cable, not failed recently, Mac unlocked).
    public static func route(size: Int64, pickedFiles: Bool, overUsb: Bool, sameWifi: Bool?, laneOk: Bool) -> Route {
        if pickedFiles { return .fileMode }
        guard overUsb else { return .link }
        guard size >= fastLaneMinBytes, laneOk else { return .cableLink(offerFaster: false) }
        if sameWifi == false { return .cableLink(offerFaster: true) }
        return .fastLane
    }

    /// The line shown with a big copy on the cable link when there is no Wi-Fi in common (D).
    public static let slowerLine = "Copying over the cable link (about 14 MB/s) so everything else keeps working. Faster lane: about 3× faster, but other features pause until the copy ends."
    public static let fasterButton = "Use the faster lane"
    public static let pausedLine = "Faster lane: copying over the phone's file mode. Clipboard, notifications, Phone Screen and control pause until the copy ends."
}

/// A. How long Ferry keeps a person's File transfer pick before switching the phone back to the cable link.
///
/// - Ferry copied something during the pick: back once nothing has been copied for `idleAfterCopy` (5 s).
/// - Ferry copied nothing (the person picked it for Finder, Android File Transfer, Image Capture…): held for `grace`
///   (2 min) from the pick, and for as long as another app holds the phone's file mode; then back after 5 s quiet.
/// - Unplugging ends it as before; the phone leaving file mode itself ends it at once.
public struct FilePickHold: Equatable {
    public static let idleAfterCopy: TimeInterval = 5, grace: TimeInterval = 120
    public let pickedAt: Date
    public private(set) var lastBusy: Date?
    public private(set) var copied = false

    public init(pickedAt: Date) { self.pickedAt = pickedAt }

    /// One look (every tick while held). copying: Ferry's own file-mode copies run; outside: another app holds the phone.
    /// True: switch back to the cable link now.
    public mutating func shouldReturn(now: Date, copying: Bool, outside: Bool) -> Bool {
        if copying { copied = true }
        if copying || outside { lastBusy = now; return false }
        if let b = lastBusy, now.timeIntervalSince(b) < Self.idleAfterCopy { return false }
        if !copied && now.timeIntervalSince(pickedAt) < Self.grace { return false }
        return true
    }
}

/// E. Where the Mac's internet comes from, for the menu: the phone's tether only when it is the primary route.
public enum WiredStatus {
    public static func line(wiredOn: Bool, tunName: String?, primaryInterface: String?) -> String? {
        guard wiredOn, let t = tunName, !t.isEmpty else { return nil }
        return primaryInterface == t ? "Internet: from your phone over the cable"
                                     : "Wired Internet is up, but the Mac's internet still goes another way (\(primaryInterface ?? "none"))"
    }
    /// The menu bar badge only when the phone really carries the Mac's internet.
    public static func badge(wiredOn: Bool, tunName: String?, primaryInterface: String?) -> Bool {
        wiredOn && tunName != nil && tunName == primaryInterface
    }
}

/// C. Wired Internet on: the link belongs on the tether (the cable), not on Wi-Fi. The Mac wakes the phone on the tether
/// when it has no session; with a Wi-Fi session up, it asks the phone to move ("cable_ip").
public enum TetherMove {
    /// - kind: the session's transport; peerHost: the phone's address as this Mac sees it; phoneTether: the phone's
    ///   address on the tether network ("" when Wired Internet is off).
    public static func ask(kind: String?, peerHost: String?, phoneTether: String) -> Bool {
        guard !phoneTether.isEmpty, let k = kind, k == "wifi" else { return false }     // the cable or far apart: leave it
        return peerHost.map { $0 != phoneTether && !$0.hasSuffix("%" + phoneTether) } ?? true
    }
}
