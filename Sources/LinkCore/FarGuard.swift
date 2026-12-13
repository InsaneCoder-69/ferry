import Foundation

/// P3.4 / P3.5 rule (docs/MASTER-PLAN.md): Phone Screen and files over 20 MB stay on local links (the cable, Wi-Fi,
/// the phone's own network). Far apart they may use a direct path only when the person turned on "Phone Screen and
/// Big Files over Mobile Data" (off by default); never the relay. Pure functions, so the harness checks every case;
/// the phone has the same rules in FarGuard.java.
public enum FarGuard {
    /// Files above this size are "big" (decimal MB, as the transfer bar shows sizes).
    public static let bigFileBytes: Int64 = 20_000_000
    /// The Mac's opt-in (UserDefaults, off when unset). The phone learns it in the `relay` message (`bigOverData`).
    public static let defaultsKey = "bigOverMobileData"
    /// Phone Screen's bitrate far apart (MirrorService.bitrateFor: relay and direct), for the data-cost line.
    public static let screenBitsPerSecond: Double = 4_000_000

    /// Why something big waits.
    public enum Why: Equatable {
        /// Linked through the relay. `settingOn`: a direct path would be allowed once one forms.
        case relay(settingOn: Bool)
        /// Linked over a direct path, but the opt-in is off.
        case settingOff
    }

    public enum Decision: Equatable {
        case allow
        /// Held until a link that allows it comes (a local link, or direct with the setting on).
        case wait(Why)
        /// Not done at all (a copied file: a clipboard that lands hours later would surprise).
        case refuse(Why)
    }

    /// nil: big things may go on this link. kind: Session.transportKind / Link.kind() ("usb", "wifi", "relay", "direct").
    public static func why(kind: String, overData: Bool) -> Why? {
        switch kind {
        case "relay": return .relay(settingOn: overData)
        case "direct": return overData ? nil : .settingOff
        default: return nil                     // usb, wifi (and the phone's own network, which is a Wi-Fi session)
        }
    }

    public static func screen(kind: String, overData: Bool) -> Decision {
        why(kind: kind, overData: overData).map { .wait($0) } ?? .allow
    }

    /// bytes < 0 (unknown) counts as small: the size is always known on the Mac; see FarGuard.java for the phone.
    public static func file(kind: String, overData: Bool, bytes: Int64, clip: Bool = false) -> Decision {
        guard bytes > bigFileBytes, let w = why(kind: kind, overData: overData) else { return .allow }
        return clip ? .refuse(w) : .wait(w)
    }

    // MARK: words the person sees

    public static let settingName = "Phone Screen and Big Files over Mobile Data"

    /// The line under the setting: what it costs. 4 Mbit/s → "about 1.8 GB an hour".
    public static func costLine() -> String {
        let gbPerHour = screenBitsPerSecond / 8 * 3600 / 1e9
        return String(format: "Uses the phone's mobile data: about %.1f GB an hour of Phone Screen, plus each file's size", gbPerHour)
    }

    /// Phone Screen's window note.
    public static func screenNote(_ w: Why) -> (title: String, detail: String) {
        let title = "Phone Screen works when you're near"
        switch w {
        case .relay(settingOn: false):
            return (title, "Your phone is linked through the far-apart relay, which carries only small things. Phone Screen starts by itself when the phone is on the same Wi-Fi or the cable. To use it far apart over a direct path, turn on “\(settingName)” in Ferry's menu.")
        case .relay(settingOn: true):
            return (title, "Your phone is linked through the far-apart relay, which carries only small things. Phone Screen starts by itself when the phone is on the same Wi-Fi or the cable, or when a direct path to it forms.")
        case .settingOff:
            return (title, "Your phone is linked directly over the internet, which may use its mobile data. Phone Screen starts by itself when the phone is on the same Wi-Fi or the cable. To use it now, turn on “\(settingName)” in Ferry's menu.")
        }
    }

    /// A file to the phone that waits (or a copied file that is not sent).
    public static func fileNote(name: String, bytes: Int64, _ w: Why, clip: Bool) -> (title: String, body: String) {
        let size = String(format: "%.1f MB", Double(bytes) / 1e6)
        let title = clip ? "Not copied to the phone: \(name)" : "Waits until you're near: \(name)"
        let rule = clip ? "Copied files over 20 MB go to the phone only when it is on the same Wi-Fi or the cable."
                        : "\(name) (\(size)) goes when the phone is on the same Wi-Fi or the cable. Files over 20 MB never go through the far-apart relay."
        switch w {
        case .relay(settingOn: true): return (title, rule + (clip ? "" : " It also goes if a direct path to the phone forms."))
        case .relay(settingOn: false), .settingOff: return (title, rule + " To send big files over the phone's mobile data, turn on “\(settingName)” in Ferry's menu.")
        }
    }

    // MARK: Phone Files, Recent Photos and files from the phone

    /// Phone Files copies (either way), a Recent Photos pick and a file the phone offers: nil = it may go; else why
    /// not. An unknown size (< 0) counts as small, as for files to the phone.
    public static func copyWhy(kind: String, overData: Bool, bytes: Int64) -> Why? {
        guard bytes > bigFileBytes else { return nil }
        return why(kind: kind, overData: overData)
    }

    /// Phone Files: the transfer row's "didn't copy" reason. MTPKit's ResponseCode.ferryFarApart* say the same words.
    public static func copyNote(_ w: Why) -> String {
        let rule = "Files over 20 MB copy only when the phone is near (same Wi-Fi or the cable), never through the far-apart relay."
        if case .relay(settingOn: true) = w { return rule + " They also copy once a direct path to the phone forms: try again in a minute, or bring the phone near." }
        return rule + " To copy them over the phone's mobile data, turn on “\(settingName)” in Ferry's menu."
    }

    /// The phone's `photo_refused` / `file_refused` field `why`.
    public static func wireName(_ w: Why) -> String {
        switch w {
        case .relay(settingOn: false): return "relay"
        case .relay(settingOn: true): return "relay_on"
        case .settingOff: return "setting_off"
        }
    }
    public static func why(wire: String) -> Why? {
        switch wire {
        case "relay": return .relay(settingOn: false)
        case "relay_on": return .relay(settingOn: true)
        case "setting_off": return .settingOff
        default: return nil
        }
    }

    /// Recent Photos: the window's status line when the phone did not send a picked photo or video.
    public static func photoNote(name: String, bytes: Int64, _ w: Why) -> String {
        let size = bytes >= 0 ? String(format: " (%.1f MB)", Double(bytes) / 1e6) : ""
        let rule = "\(name)\(size) comes only when the phone is near (same Wi-Fi or the cable), never through the far-apart relay."
        if case .relay(settingOn: true) = w { return rule + " It can also come once a direct path to the phone forms." }
        return rule + " To bring it over the phone's mobile data, turn on “\(settingName)” in Ferry's menu."
    }

    /// A file over 20 MB an older phone app offered far apart: the Mac refuses it at the offer.
    public static func incomingNote(name: String, bytes: Int64, _ w: Why) -> (title: String, body: String) {
        let size = String(format: "%.1f MB", Double(bytes) / 1e6)
        let rule = "\(name) (\(size)) is over 20 MB: files that big come from the phone only when it is near (same Wi-Fi or the cable), never through the far-apart relay. Send it again then."
        if case .relay(settingOn: true) = w { return ("Not received: \(name)", rule) }
        return ("Not received: \(name)", rule + " To get them over the phone's mobile data, turn on “\(settingName)” in Ferry's menu.")
    }
}
