import Foundation
import LinkCore

/// P1.14: big copies on the cable, File transfer picks, Wired Internet's route and status.
func cableCopyTests() {
    test("cable copy: the person chooses the lane (owner 12-13)") {
        check(CableCopy.askMinBytes == 50_000_000, "asks from 50 MB; smaller copies take the cable link")
        let a = CableCopy.laneQuestion(size: 1_073_741_824, files: 1, phone: "realme RMX3853", sameWifi: true)
        check(a.title == "Send 1.1 GB to realme RMX3853 over the cable?", "title names size and phone: \(a.title)")
        check(a.text.contains("Fast lane: about 40 MB/s, about 27 s"), "fast lane time from 40 MB/s: \(a.text)")
        check(a.text.contains("Cable link: about 15 MB/s, about 72 s"), "cable link time from 15 MB/s")
        check(a.text.contains("moves to Wi-Fi and keeps working"), "shared Wi-Fi: the rest moves there")
        let b = CableCopy.laneQuestion(size: 3_000_000_000, files: 3, phone: "", sameWifi: false)
        check(b.title == "Send 3 files, 3.0 GB to the phone over the cable?", "several files, no name: \(b.title)")
        check(b.text.contains("pauses, because the phone and this Mac share no Wi-Fi"), "no shared Wi-Fi: the rest pauses, and says why")
        check(b.text.contains("about 3 min"), "long copies in minutes: \(b.text)")
    }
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

    test("File transfer pick: read from the cable, held until unplug (owner 12-13)") {
        check(CablePick.inferred(cableEndedAgo: 0.2, gap: 0.6, fileMode: true, ferryCaused: false), "12-13 06:26:12: link ended, back in file mode 1 s later: a pick")
        check(CablePick.inferred(cableEndedAgo: 1, gap: 0, fileMode: true, ferryCaused: false), "never seen absent: a pick")
        check(!CablePick.inferred(cableEndedAgo: 1, gap: 0.5, fileMode: true, ferryCaused: true), "Ferry left the link (fast lane, Phone Files, re-plug, update): not a pick")
        check(!CablePick.inferred(cableEndedAgo: 1, gap: 0.5, fileMode: false, ferryCaused: false), "back as tethering or charging: not a pick")
        check(!CablePick.inferred(cableEndedAgo: 8, gap: 6, fileMode: true, ferryCaused: false), "unplugged for 6 s, then the phone's own file mode: a plug-in, not a pick")
        check(!CablePick.inferred(cableEndedAgo: nil, gap: 0, fileMode: true, ferryCaused: false), "no cable link before (plain plug-in): not a pick")
        check(!CablePick.inferred(cableEndedAgo: 30, gap: 0, fileMode: true, ferryCaused: false), "long after: not a pick")
        check(!CablePick.unplugged(absentFor: 0), "12-13 06:28:42: gone for an instant while switching modes: still plugged in")
        check(!CablePick.unplugged(absentFor: 1.2), "a slow mode change: still plugged in")
        check(CablePick.unplugged(absentFor: 3), "gone 3 s: unplugged")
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
