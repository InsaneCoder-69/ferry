import Foundation
import LinkCore

/// Media controls: the same vectors as android/test/.../NowPlayingTest.java.
func nowPlayingTests() {
    func info(_ st: String, _ pos: Int64, _ at: Int64, _ dur: Int64, _ can: [String]) -> NowPlaying.Info {
        NowPlaying.Info(app: "Music", pkg: "com.example.music", title: "Song", artist: "Artist", album: "Album", state: st, pos: pos, at: at, dur: dur, can: can)
    }
    test("now playing: position") {
        let p = info("playing", 10_000, 1_000_000, 180_000, ["play", "pause"])
        check(p.position(at: 1_005_000) == 15_000, "playing: +5 s after 5 s")
        check(p.position(at: 2_000_000) == 180_000, "playing: never past the end")
        check(p.position(at: 999_000) == 9_000, "clock behind: goes back")
        check(info("paused", 10_000, 1_000_000, 180_000, ["play"]).position(at: 1_005_000) == 10_000, "paused: stays")
        let fast = NowPlaying.Info(state: "playing", pos: 0, at: 0, dur: 0, rate: 2)
        check(fast.position(at: 1_000) == 2_000, "rate 2, unknown length")
    }
    test("now playing: parse") {
        let m: [String: Any] = ["t": "now_playing", "state": "playing", "app": "Music", "pkg": "com.example.music", "title": "Song",
                                "artist": "Artist", "album": "Album", "pos": 10_000, "at": 1_000_000, "dur": 180_000, "rate": 1.0,
                                "can": ["play", "pause", "launch", 7]]
        let i = NowPlaying.parse(m)
        check(i == info("playing", 10_000, 1_000_000, 180_000, ["play", "pause"]), "fields (unknown abilities dropped)")
        check(NowPlaying.parse(["t": "now_playing", "state": "none"]) == NowPlaying.Info(state: "none"), "nothing playing")
        check(NowPlaying.parse(["t": "now_playing", "state": "dancing"]) == nil && NowPlaying.parse(["t": "notif"]) == nil, "junk refused")
        check(NowPlaying.parse(["t": "now_playing", "state": "paused", "pos": -4, "dur": -1])?.pos == 0, "negatives are 0")
    }
    test("now playing: menu line") {
        check(info("playing", 0, 0, 0, []).line == "Song · Artist", "title and artist")
        check(NowPlaying.Info(app: "Podcasts", title: "Ep 4", state: "paused").line == "Ep 4", "no artist")
        check(NowPlaying.Info(app: "Radio", state: "playing").line == "Radio", "no title: the app")
        check(NowPlaying.Info(title: "a\nb\u{7}c", state: "playing").line == "a b c", "one line, no control characters")
        check(NowPlaying.clean(String(repeating: "x", count: 100)).count == 80, "clipped to 80")
    }
    test("now playing: commands (same rules as the phone)") {
        let full = info("playing", 10_000, 1_000_000, 180_000, ["play", "pause", "next", "prev", "seek"])
        check(NowPlaying.command("toggle", for: full)?["cmd"] as? String == "pause", "toggle while playing")
        check(NowPlaying.command("toggle", for: info("paused", 0, 0, 0, ["play"]))?["cmd"] as? String == "play", "toggle while paused")
        check(NowPlaying.command("toggle", for: info("playing", 0, 0, 0, ["next"])) == nil, "toggle it can't do")
        check(NowPlaying.command("next", for: full)?["cmd"] as? String == "next", "next")
        check(NowPlaying.command("prev", for: info("playing", 0, 0, 0, ["next"])) == nil, "prev it can't do")
        check(NowPlaying.command("seek", pos: 500_000, for: full)?["pos"] as? Int64 == 180_000, "seek clamped")
        check(NowPlaying.command("seek", pos: 42_000, for: full)?["pos"] as? Int64 == 42_000, "seek")
        check(NowPlaying.command("seek", pos: -1, for: full) == nil, "negative seek")
        check(NowPlaying.command("launch_missiles", for: full) == nil, "unknown")
        check(NowPlaying.command("play", for: NowPlaying.Info(state: "none")) == nil && NowPlaying.command("play", for: nil) == nil, "nothing playing")
    }
}

func nowPlayingWildNumbers() {
    test("now playing: wild numbers don't crash") {
        check(NowPlaying.parse(["t": "now_playing", "state": "playing", "pos": 1e300, "at": Double.nan])?.pos == 0, "huge and NaN are 0")
        let r = NowPlaying.parse(["t": "now_playing", "state": "playing", "rate": 1e300, "at": 0])
        check(r?.rate == 1 && r?.position(at: 5_000) == 5_000, "wild rate is 1")
    }
}

func nowPlayingMenuTests() {
    test("menu: what plays on the phone, under the status, only while linked") {
        let s = MenuModel.State(paired: true, linked: true, phoneName: "Pixel", nowPlaying: "Song · Artist", mediaPlaying: true, mediaCan: ["play", "pause", "next"])
        let e = MenuModel.entries(s), ids = e.map(\.id)
        check(Array(ids.prefix(3)) == ["status", "np", "npToggle"], "right under the status: \(ids.prefix(4))")
        check(e[1].title == "▶︎ Song · Artist" && e[1].kind == .info, "the line")
        check(e[2].title == "Pause" && e[2].enabled, "pause while playing")
        check(ids.contains("npNext") && !ids.contains("npPrev"), "next only when the player has it")
        var p = s; p.mediaPlaying = false; p.mediaCan = ["pause"]
        let pe = MenuModel.entries(p)
        check(pe[2].title == "Play" && !pe[2].enabled, "play greyed when the player can't")
        var off = s; off.linked = false
        check(!MenuModel.entries(off).map(\.id).contains("np"), "not linked: nothing about media")
        check(!MenuModel.entries(MenuModel.State(paired: true, linked: true)).map(\.id).contains("np"), "nothing playing: no media lines")
    }
}
