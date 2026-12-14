import Foundation

/// The menu bar menu as a quick panel (owner's walkthrough, 12-13): what shows, in which order, in which state.
/// Pure; LinkController turns each entry into an NSMenuItem on ONE persistent menu, rebuilt when it opens.
public enum MenuModel {
    public struct State {
        public var paired: Bool, linked: Bool
        public var phoneName: String, battery: String
        /// usb, wifi, relay, direct (nil when not linked); onTether: a Wi-Fi session that runs over Wired Internet.
        public var kind: String?, onTether: Bool
        public var needs: [String]
        public var browserName: String?          // the front browser for "Open Page on Phone"
        public var loginOn, lockOn, dndOn, edgeOn, bigOverDataOn: Bool
        public var relaySet: Bool
        /// What plays on the phone (NowPlaying.Info.line), nil when nothing does; its state and what its player can do.
        public var nowPlaying: String?, mediaPlaying: Bool, mediaCan: [String]
        public init(paired: Bool, linked: Bool, phoneName: String = "", battery: String = "", kind: String? = nil, onTether: Bool = false,
                    needs: [String] = [], browserName: String? = nil, loginOn: Bool = false, lockOn: Bool = false, dndOn: Bool = false,
                    edgeOn: Bool = false, bigOverDataOn: Bool = false, relaySet: Bool = false,
                    nowPlaying: String? = nil, mediaPlaying: Bool = false, mediaCan: [String] = []) {
            self.paired = paired; self.linked = linked; self.phoneName = phoneName; self.battery = battery; self.kind = kind
            self.onTether = onTether; self.needs = needs; self.browserName = browserName; self.loginOn = loginOn; self.lockOn = lockOn
            self.dndOn = dndOn; self.edgeOn = edgeOn; self.bigOverDataOn = bigOverDataOn; self.relaySet = relaySet
            self.nowPlaying = nowPlaying; self.mediaPlaying = mediaPlaying; self.mediaCan = mediaCan
        }
    }

    public enum Kind: Equatable { case info, needs, action, toggle(Bool), separator, more }
    public struct Entry: Equatable {
        public let id: String, title: String, kind: Kind, enabled: Bool
    }

    /// How the phone is linked, in plain words.
    public static func how(kind: String?, onTether: Bool) -> String {
        switch kind {
        case "usb"?: return "over the cable"
        case "wifi"?: return onTether ? "over the cable (Wired Internet)" : "over Wi-Fi"
        case "relay"?: return "far apart (through the relay)"
        case "direct"?: return "far apart (direct)"
        default: return ""
        }
    }

    public static func status(_ s: State) -> String {
        guard s.paired else { return "No phone paired" }
        guard s.linked else { return "Phone not connected" }
        let name = s.phoneName.isEmpty ? "Phone" : s.phoneName
        let how = Self.how(kind: s.kind, onTether: s.onTether)
        return name + (s.battery.isEmpty ? "" : " — \(s.battery)") + (how.isEmpty ? "" : ", \(how)")
    }

    public static func entries(_ s: State) -> [Entry] {
        var e: [Entry] = [Entry(id: "status", title: status(s), kind: .info, enabled: false)]
        for (i, n) in s.needs.enumerated() { e.append(Entry(id: "needs\(i)", title: "⚠️ " + n, kind: .needs, enabled: true)) }
        if s.linked, let np = s.nowPlaying {                    // media controls: only while something plays (or is paused)
            e.append(Entry(id: "np", title: (s.mediaPlaying ? "▶︎ " : "❚❚ ") + np, kind: .info, enabled: false))
            let toggle = s.mediaPlaying ? "pause" : "play"
            e.append(Entry(id: "npToggle", title: s.mediaPlaying ? "Pause" : "Play", kind: .action, enabled: s.mediaCan.contains(toggle)))
            if s.mediaCan.contains("prev") { e.append(Entry(id: "npPrev", title: "Previous Track", kind: .action, enabled: true)) }
            if s.mediaCan.contains("next") { e.append(Entry(id: "npNext", title: "Next Track", kind: .action, enabled: true)) }
        }
        e.append(Entry(id: "sep1", title: "", kind: .separator, enabled: false))
        if !s.paired {
            e.append(Entry(id: "pair", title: "Pair a Phone…", kind: .action, enabled: true))
        } else {
            let on = s.linked
            e.append(Entry(id: "screen", title: "Phone Screen", kind: .action, enabled: on))
            e.append(Entry(id: "send", title: "Send File to Phone…", kind: .action, enabled: on))
            e.append(Entry(id: "files", title: "Phone Files", kind: .action, enabled: true))      // also over USB file mode
            e.append(Entry(id: "photos", title: "Recent Photos", kind: .action, enabled: on))
            e.append(Entry(id: "messages", title: "Messages", kind: .action, enabled: on))
            e.append(Entry(id: "ring", title: "Ring Phone", kind: .action, enabled: on))
            e.append(Entry(id: "page", title: s.browserName.map { "Open \($0) Page on Phone" } ?? "Open Page on Phone",
                           kind: .action, enabled: on && s.browserName != nil))
        }
        e.append(Entry(id: "sep2", title: "", kind: .separator, enabled: false))
        e.append(Entry(id: "login", title: "Open at Login", kind: .toggle(s.loginOn), enabled: true))
        if s.paired {
            e.append(Entry(id: "lock", title: "Lock Mac When Phone Leaves", kind: .toggle(s.lockOn), enabled: true))
            e.append(Entry(id: "dnd", title: "Phone Do Not Disturb", kind: .toggle(s.dndOn), enabled: s.linked))
            e.append(Entry(id: "edge", title: "Use Phone Past the Right Edge", kind: .toggle(s.edgeOn), enabled: true))
            if s.relaySet { e.append(Entry(id: "bigdata", title: "Phone Screen and Big Files over Mobile Data", kind: .toggle(s.bigOverDataOn), enabled: true)) }
        }
        e.append(Entry(id: "more", title: "More", kind: .more, enabled: true))
        e.append(Entry(id: "sep3", title: "", kind: .separator, enabled: false))
        e.append(Entry(id: "open", title: "Open Ferry", kind: .action, enabled: true))
        e.append(Entry(id: "log", title: "Save Log…", kind: .action, enabled: true))
        e.append(Entry(id: "quit", title: "Quit Ferry", kind: .action, enabled: true))
        return e
    }
}

/// The menu bar icon: always Ferry's logo (the app icon's two opposing arrows); state is a small badge only.
public enum MenuIconState: Equatable {
    case linked, notLinked, unpaired, wired
    public static func pick(paired: Bool, linked: Bool, wiredPrimary: Bool) -> MenuIconState {
        if wiredPrimary { return .wired }          // the tether carries the Mac's internet (only while linked or not)
        if !paired { return .unpaired }
        return linked ? .linked : .notLinked
    }
    /// The badge drawn at the bottom right: none, a hollow ring (not connected), a filled dot with a cable bar (wired).
    public var badge: String { switch self { case .linked: return "none"; case .notLinked, .unpaired: return "ring"; case .wired: return "cable" } }
}
