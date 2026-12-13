import Foundation
import LinkCore

/// P1.14: big copies on the cable, File transfer picks, Wired Internet's route and status.
func cableCopyTests() {
    test("cable copy: where a file goes (A picked, B cable, D no shared Wi-Fi)") {
        let big: Int64 = 500_000_000, small: Int64 = 5_000_000
        check(CableCopy.route(size: small, pickedFiles: true, overUsb: false, sameWifi: nil, laneOk: false) == .fileMode, "A: picked File transfer: any file over it")
        check(CableCopy.route(size: small, pickedFiles: false, overUsb: true, sameWifi: nil, laneOk: true) == .cableLink(offerFaster: false), "B: small file on the cable link")
        check(CableCopy.route(size: big, pickedFiles: false, overUsb: true, sameWifi: true, laneOk: true) == .fastLane, "big, Wi-Fi in common: today's fast lane")
        check(CableCopy.route(size: big, pickedFiles: false, overUsb: true, sameWifi: false, laneOk: true) == .cableLink(offerFaster: true), "D: no Wi-Fi in common: cable link, faster lane offered")
        check(CableCopy.route(size: big, pickedFiles: false, overUsb: true, sameWifi: false, laneOk: false) == .cableLink(offerFaster: false), "lane not allowed (mirror, locked…): no offer")
        check(CableCopy.route(size: big, pickedFiles: false, overUsb: false, sameWifi: true, laneOk: true) == .link, "no cable: unchanged")
        check(CableCopy.slowerLine.contains("about 14 MB/s") && CableCopy.slowerLine.contains("3× faster"), "D's line says both speeds")
    }

    test("File transfer pick: back to the cable 5 s after Ferry's copies; 2 min grace when unused; held while another app has it") {
        let t0 = Date(); func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        var h = FilePickHold(pickedAt: t0)
        check(!h.shouldReturn(now: at(1), copying: true, outside: false), "copying: hold")
        check(!h.shouldReturn(now: at(40), copying: true, outside: false), "still copying")
        check(!h.shouldReturn(now: at(44), copying: false, outside: false), "4 s after the copy: hold")
        check(h.shouldReturn(now: at(46), copying: false, outside: false), "5 s quiet after Ferry's copy: back (no 2 min wait)")
        var g = FilePickHold(pickedAt: t0)
        check(!g.shouldReturn(now: at(60), copying: false, outside: false), "unused 1 min: hold (the person may be using Finder)")
        check(g.shouldReturn(now: at(121), copying: false, outside: false), "unused 2 min: back")
        var o = FilePickHold(pickedAt: t0)
        check(!o.shouldReturn(now: at(300), copying: false, outside: true), "another app holds the phone: hold past 2 min")
        check(!o.shouldReturn(now: at(303), copying: false, outside: false), "it just let go: 5 s quiet first")
        check(o.shouldReturn(now: at(306), copying: false, outside: false), "then back")
    }

    test("Wired Internet: the link moves onto the tether; the menu says where the internet comes from") {
        check(TetherMove.ask(kind: "wifi", peerHost: "192.168.1.20", phoneTether: "192.168.42.129"), "Wi-Fi session: ask to move")
        check(!TetherMove.ask(kind: "wifi", peerHost: "192.168.42.129", phoneTether: "192.168.42.129"), "already on the tether")
        check(!TetherMove.ask(kind: "usb", peerHost: nil, phoneTether: "192.168.42.129"), "cable accessory: leave")
        check(!TetherMove.ask(kind: "relay", peerHost: nil, phoneTether: "192.168.42.129"), "far apart: leave")
        check(!TetherMove.ask(kind: "wifi", peerHost: "192.168.1.20", phoneTether: ""), "Wired Internet off: nothing")
        check(WiredStatus.line(wiredOn: true, tunName: "utun7", primaryInterface: "utun7") == "Internet: from your phone over the cable", "primary route: the line")
        check(WiredStatus.badge(wiredOn: true, tunName: "utun7", primaryInterface: "utun7"), "and the badge")
        check(!WiredStatus.badge(wiredOn: true, tunName: "utun7", primaryInterface: "en0"), "not primary: no badge")
        check(WiredStatus.line(wiredOn: true, tunName: "utun7", primaryInterface: "en0")?.contains("still goes another way (en0)") == true, "not primary: said plainly")
        check(WiredStatus.line(wiredOn: false, tunName: "utun7", primaryInterface: "utun7") == nil, "off: cleared")
    }
}
