import Foundation

/// Media controls (plan, "Next: media controls and Now Playing"): what plays on the phone, as the phone's "now_playing"
/// message says it, and the "media" commands the Mac sends back. Pure; FerryLink/PhoneMedia.swift puts it in macOS's
/// Now Playing (Control Center, the media keys, AirPods and headset buttons) and the menu shows it too.
/// The same vectors are in android/test/.../NowPlayingTest.java.
public enum NowPlaying {
    public struct Info: Equatable {
        public var app, pkg, title, artist, album, state: String
        /// pos: ms at `at` (phone epoch ms); dur: ms, 0 when unknown.
        public var pos, at, dur: Int64
        public var rate: Double
        public var can: [String]
        public init(app: String = "", pkg: String = "", title: String = "", artist: String = "", album: String = "", state: String,
                    pos: Int64 = 0, at: Int64 = 0, dur: Int64 = 0, rate: Double = 1, can: [String] = []) {
            self.app = app; self.pkg = pkg; self.title = title; self.artist = artist; self.album = album; self.state = state
            self.pos = max(0, pos); self.at = at; self.dur = max(0, dur); self.can = can
            self.rate = rate.isFinite && abs(rate) <= 16 ? rate : 1     // a wild rate can't make position() trap
        }
        public var playing: Bool { state == "playing" }

        /// Where the track is at `now` (ms since 1970, the phone's clock: pass now + the clock offset if known).
        public func position(at now: Int64) -> Int64 {
            var p = pos
            if playing { p += Int64(Double(now - at) * (rate == 0 ? 1 : rate)) }
            if dur > 0 { p = min(p, dur) }
            return max(0, p)
        }

        /// One line for the menu: "Song · Artist", or the app's name when the player gives no title.
        public var line: String {
            let t = clean(title), a = clean(artist)
            if t.isEmpty { return clean(app).isEmpty ? "Playing on phone" : clean(app) }
            return a.isEmpty ? t : "\(t) · \(a)"
        }
    }

    /// Titles come from any app on the phone: one line, no control characters, at most 80 characters in the menu.
    public static func clean(_ s: String) -> String {
        let one = s.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : String($0) }.joined()
        let t = one.trimmingCharacters(in: .whitespaces)
        return t.count <= 80 ? t : String(t.prefix(79)) + "…"
    }

    static let states: Set<String> = ["playing", "paused", "buffering", "stopped", "none"]
    static let commands: Set<String> = ["play", "pause", "next", "prev", "seek", "stop"]

    /// The phone's message; nil when it isn't one, Info(state: "none") when nothing plays.
    public static func parse(_ m: [String: Any]) -> Info? {
        guard m["t"] as? String == "now_playing", let st = m["state"] as? String, states.contains(st) else { return nil }
        if st == "none" { return Info(state: "none") }
        func s(_ k: String) -> String { m[k] as? String ?? "" }
        func i(_ k: String) -> Int64 { num(m[k]).flatMap { abs($0) < 9e15 ? Int64($0) : nil } ?? 0 }   // a wild number can't trap
        let can = (m["can"] as? [Any] ?? []).compactMap { $0 as? String }.filter { commands.contains($0) }
        return Info(app: s("app"), pkg: s("pkg"), title: s("title"), artist: s("artist"), album: s("album"), state: st,
                    pos: i("pos"), at: i("at"), dur: i("dur"), rate: num(m["rate"]) ?? 1, can: can)
    }

    /// A JSON number as JSONSerialization gives it (NSNumber) or as a Swift literal gives it (Int, Double), on macOS and Linux.
    static func num(_ v: Any?) -> Double? {
        switch v {
        case let x as Int: return Double(x)
        case let x as Int64: return Double(x)
        case let x as Double: return x.isFinite ? x : nil
        case let x as NSNumber: return x.doubleValue.isFinite ? x.doubleValue : nil
        default: return nil
        }
    }

    /// The message for a command, or nil when the player can't do it (same rules as the phone's NowPlaying.command).
    public static func command(_ cmd: String, pos: Int64 = 0, for now: Info?) -> [String: Any]? {
        guard let n = now, n.state != "none" else { return nil }
        switch cmd {
        case "toggle":
            let c = n.playing ? "pause" : "play"
            return n.can.contains(c) ? ["t": "media", "cmd": c] : nil
        case "play", "pause", "next", "prev", "stop":
            return n.can.contains(cmd) ? ["t": "media", "cmd": cmd] : nil
        case "seek":
            guard n.can.contains("seek"), pos >= 0 else { return nil }
            return ["t": "media", "cmd": "seek", "pos": n.dur > 0 ? min(pos, n.dur) : pos]
        default: return nil
        }
    }
}
