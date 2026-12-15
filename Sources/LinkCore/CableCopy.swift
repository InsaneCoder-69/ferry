import Foundation

/// Big copies on the cable (MASTER-PLAN P1.14, the owner's spec of 12-13). Pure rules; LinkController and FastLane wire them.
///
/// A. The person picked File transfer: Ferry's copies use the phone's file mode (MTP); the rest runs on Wi-Fi; the
///    pick holds until the phone is unplugged or leaves file mode itself (CablePick).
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

    /// - pickedFiles: the person picked File transfer and Ferry holds it (CablePick).
    /// - overUsb: the link runs on the cable accessory. sameWifi: the phone is on a Wi-Fi this Mac is on (nil: not asked).
    /// - laneOk: the fast lane may be tried (no mirror, nothing else on the cable, not failed recently, Mac unlocked).
    public static func route(size: Int64, pickedFiles: Bool, overUsb: Bool, sameWifi: Bool?, laneOk: Bool) -> Route {
        if pickedFiles { return .fileMode }
        guard overUsb else { return .link }
        guard size >= fastLaneMinBytes, laneOk else { return .cableLink(offerFaster: false) }
        if sameWifi == false { return .cableLink(offerFaster: true) }
        return .fastLane
    }

    // MARK: the person chooses the lane (owner 12-13: "let them choose it")

    /// From this size a copy over the cable asks: fast lane or cable link. Smaller ones take the cable link without a
    /// question: switching the phone's USB mode and back takes longer than such a copy does.
    public static let askMinBytes: Int64 = 50_000_000
    /// Speeds measured on the realme over USB 2.0 (12-13): file mode ~41 MB/s, the cable link ~15 MB/s.
    public static let fastRate = 40e6, linkRate = 15e6
    public static let fastButton = "Fast lane", linkButton = "Cable link"

    /// The question's title and text. sameWifi: the phone is on a Wi-Fi this Mac is on (false: nothing else to move to).
    public static func laneQuestion(size: Int64, files: Int, phone: String, sameWifi: Bool) -> (title: String, text: String) {
        question(size: size, files: files, to: phone.isEmpty ? "the phone" : phone, sameWifi: sameWifi)
    }

    /// 12-13: the same question on the phone, for a big file it sends to the Mac (PhoneLane.java builds the identical
    /// text; CableCopyTests and PhoneLaneTest check the same vectors).
    public static func laneQuestionFromPhone(size: Int64, files: Int, mac: String, sameWifi: Bool) -> (title: String, text: String) {
        question(size: size, files: files, to: mac.isEmpty ? "your Mac" : mac, sameWifi: sameWifi)
    }

    private static func question(size: Int64, files: Int, to: String, sameWifi: Bool) -> (title: String, text: String) {
        func secs(_ r: Double) -> String {
            let s = Int((Double(size) / r).rounded(.up))
            return s < 90 ? "about \(max(s, 1)) s" : "about \(Int((Double(s) / 60).rounded())) min"
        }
        let what = files == 1 ? String(format: "%.1f GB", Double(size) / 1e9) : String(format: "%d files, %.1f GB", files, Double(size) / 1e9)
        let title = "Send \(what) to \(to) over the cable?"
        let rest = sameWifi
            ? "everything else (clipboard, notifications, Phone Screen, control) moves to Wi-Fi and keeps working, then comes back to the cable"
            : "everything else (clipboard, notifications, Phone Screen, control) pauses, because the phone and this Mac share no Wi-Fi; it comes back on the cable when the copy ends"
        let text = "\(fastButton): about 40 MB/s, \(secs(fastRate)). While it copies, \(rest).\n\n"
            + "\(linkButton): about 15 MB/s, \(secs(linkRate)). Everything stays on the cable and keeps working."
        return (title, text)
    }

    /// The line shown with a big copy on the cable link when there is no Wi-Fi in common (D).
    public static let slowerLine = "Copying over the cable link (about 14 MB/s) so everything else keeps working. Faster lane: about 3× faster, but other features pause until the copy ends."
    public static let fasterButton = "Use the faster lane"
    public static let pausedLine = "Faster lane: copying over the phone's file mode. Clipboard, notifications, Phone Screen and control pause until the copy ends."
}

/// 12-13 (owner): a big file the PHONE sends to the Mac over the cable asks the same question. On the fast lane the
/// Mac pulls the file over the phone's file mode (MTP) instead of the phone pushing it over the cable link. Pure parts;
/// LinkController (lane_q, lane_pull, lane_poll) and FastLane.pull wire them.
///
///   phone → Mac  {"t":"lane_q","ip":<phone Wi-Fi IPv4 or "">,"auto":<Ferry taps File transfer itself>}
///   Mac → phone  {"t":"lane_a","ok":<the fast lane is free>,"same":<Wi-Fi in common>}       (no answer: an old Mac)
///   phone → Mac  {"t":"lane_pull","id":<id>,"path":"/Download/Ferry/a.mkv","name":"a.mkv","size":<bytes>,"same":<bool>}
///   phone → Mac  {"t":"lane_poll","id":<id>}                                            (every few s while it waits)
///   Mac → phone  {"t":"lane_done","id":<id>,"state":"running"|"ok"|"failed"|"cancelled"|"unknown","why":<text>}
public enum PhoneLane {
    public struct Pull: Equatable {
        public let id: String, path: String, name: String, size: Int64, sameWifi: Bool
        public init(id: String, path: String, name: String, size: Int64, sameWifi: Bool) {
            self.id = id; self.path = path; self.name = name; self.size = size; self.sameWifi = sameWifi
        }
        /// From a lane_pull message; nil if anything is missing or the path isn't a plain one.
        public init?(_ m: [String: Any]) {
            guard let id = m["id"] as? String, !id.isEmpty, let path = m["path"] as? String, PhoneLane.components(path) != nil,
                  let size = (m["size"] as? NSNumber)?.int64Value, size > 0 else { return nil }
            let name = (m["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? PhoneLane.components(path)!.last!
            self.init(id: id, path: path, name: name, size: size, sameWifi: m["same"] as? Bool ?? false)
        }
    }

    public enum State: String { case running, ok, failed, cancelled, unknown }

    /// "/Download/Ferry/a.mkv" → ["Download", "Ferry", "a.mkv"]: the folders to walk from the storage's root, then the
    /// file. Nil for anything but a plain absolute path (no "..", ".", empty parts, or backslashes).
    public static func components(_ path: String) -> [String]? {
        guard path.hasPrefix("/"), !path.contains("\\") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        return parts
    }

    /// The folder among `names` for one path step: the exact name, else one that differs only in case (MTP shows
    /// "Download"; a phone may report "download/" in its relative path).
    public static func pick(_ want: String, among names: [String]) -> Int? {
        names.firstIndex(of: want) ?? names.firstIndex { $0.caseInsensitiveCompare(want) == .orderedSame }
    }

    /// The Mac's answer to lane_q. overUsb/free: LinkController.canUseFastLane; pulls: the app wired FastLane.pull.
    public static func answer(free: Bool, pulls: Bool, phoneIp: String, sharesSubnet: (String) -> Bool) -> (ok: Bool, same: Bool) {
        let ip = phoneIp.split(separator: "/").first.map(String.init) ?? ""
        return (free && pulls, !ip.isEmpty && sharesSubnet(ip))
    }
}

/// A. The person's File transfer pick (owner, 12-13: "Why can't I just select and use whatever I want?").
///
/// - It holds until the phone is unplugged or the phone leaves file mode itself (Charging, No data transfer…). Ferry
///   never switches the phone back on its own, and Ferry's copies use the file mode while it lasts.
/// - The Mac reads the pick from the cable itself, not only from the phone's message: picking File transfer ends the
///   cable link, so that message often has no link to travel on (12-13 live: no shared Wi-Fi, the relay slow, and the
///   Mac switched the phone back 6 s later, three times in a row).
/// - Changing the USB mode makes the phone leave the Mac's USB briefly (every Android re-enumerates its gadget; seen
///   0-1 s). Only a longer absence is an unplug (0.4.195 took the gap for an unplug and undid every pick).
public enum CablePick {
    /// Gaps shorter than this are a USB mode change, not an unplug.
    public static let modeChangeGap: TimeInterval = 3
    /// How soon after the cable link ended the phone must turn up in file mode for that to be the person's pick.
    public static let pickWindow: TimeInterval = 10

    /// The phone left the cable link and came back in file mode without an unplug, and Ferry didn't make it: a pick.
    /// - cableEndedAgo: seconds since the cable session ended (nil: it didn't, lately). gap: how long the phone was
    ///   absent from USB in between (0 if never seen absent). fileMode: it is on the USB now with an MTP/PTP interface.
    public static func inferred(cableEndedAgo: TimeInterval?, gap: TimeInterval, fileMode: Bool, ferryCaused: Bool) -> Bool {
        guard fileMode, !ferryCaused, let e = cableEndedAgo, e >= 0, e < pickWindow else { return false }
        return gap < modeChangeGap
    }

    /// A pick ends when the phone has been gone from USB this long.
    public static func unplugged(absentFor: TimeInterval) -> Bool { absentFor >= modeChangeGap }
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

    /// 12-15 owner: "zero signals that wired is working", "show real-time network speed". What Wired Internet is doing,
    /// in one word for the menu, the Ferry window's tile and the menu bar.
    public enum Phase: Equatable {
        case off, switching, on, needsPassword, cableDropped, failed(String)
        /// Turning off: the link moves to Wi-Fi first, then the cable stops (a few seconds at most).
        case leaving
        /// otherRoute: on, but the Mac's internet still goes another way (not the primary route yet).
        case otherRoute
    }

    /// From the engine's state: asked: a turn-on was asked (Mac or phone) and not answered yet.
    public static func phase(engine: String, enabled: Bool, asked: Bool, primary: Bool, cableDropped: Bool, failure: String? = nil,
                             leaving: Bool = false) -> Phase {
        if leaving && engine == "on" { return .leaving }
        switch engine {
        case "on": return primary ? .on : .otherRoute
        case "starting": return .switching
        case "needsHelper": return .needsPassword
        case "failed": return .failed(failure ?? "it didn't start")
        default:
            if !enabled { return .off }
            if asked { return .switching }
            return cableDropped ? .cableDropped : .off
        }
    }

    /// "12.3 MB/s", " 512 KB/s": always nine characters wide (U+2007 figure spaces pad), so a title that shows it never
    /// changes width with the number (a menu bar button that moves under the pointer is a missed click).
    public static func speed(_ bytesPerSecond: Double) -> String {
        let fig = "\u{2007}"
        let b = max(0, bytesPerSecond)
        let s = b >= 999_500 ? String(format: "%.1f MB/s", min(b / 1_000_000, 99.9)) : String(format: "%.0f KB/s", b / 1000)
        return String(repeating: fig, count: max(0, 9 - s.count)) + s
    }

    /// The menu's top-level Wired Internet line.
    public static func menuTitle(_ p: Phase, down: Double?, up: Double?) -> String {
        switch p {
        case .on:
            guard let d = down, let u = up else { return "Wired Internet: on" }
            return "Wired Internet: on   ↓ " + trim(speed(d)) + "  ↑ " + trim(speed(u))
        case .otherRoute: return "Wired Internet: up, the Mac's internet still goes another way"
        case .switching: return "Wired Internet: switching to the cable…"
        case .leaving: return "Wired Internet: turning off, moving the link to Wi-Fi…"
        case .needsPassword: return "Wired Internet: needs your password once…"
        case .cableDropped: return "Wired Internet: the cable dropped (re-plug it)"
        case .failed(let why): return "Wired Internet: \(why)"
        case .off: return "Wired Internet"
        }
    }

    /// The Ferry window tile's second line.
    public static func tileDetail(_ p: Phase, down: Double?) -> String {
        switch p {
        case .on: return down.map { "On · ↓ " + trim(speed($0)) } ?? "On: the Mac's internet is the cable"
        case .otherRoute: return "Up, not yet the Mac's internet"
        case .switching: return "Switching to the cable…"
        case .leaving: return "Turning off…"
        case .needsPassword: return "Needs your password once"
        case .cableDropped: return "Cable dropped: re-plug it"
        case .failed: return "Didn't start: click to retry"
        case .off: return "Off · click to use the phone's internet over the cable"
        }
    }

    public static func isOn(_ p: Phase) -> Bool { p == .on || p == .otherRoute || p == .leaving }

    private static func trim(_ s: String) -> String { s.trimmingCharacters(in: CharacterSet(charactersIn: "\u{2007}")) }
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
