import Foundation
import LinkCore

/// 12-13: a big file the phone sends over the cable asks fast lane or cable link; on the fast lane the Mac pulls it
/// over the phone's file mode. The phone's PhoneLaneTest checks the same question vectors word for word.
func phoneLaneTests() {
    test("phone lane: the phone's question, word for word the phone's (same vectors as PhoneLaneTest)") {
        let a = CableCopy.laneQuestionFromPhone(size: 1_073_741_824, files: 1, mac: "MacBook Air", sameWifi: true)
        check(a.title == "Send 1.1 GB to MacBook Air over the cable?", a.title)
        check(a.text == "Fast lane: about 40 MB/s, about 27 s. While it copies, everything else (clipboard, notifications, Phone Screen, control) moves to Wi-Fi and keeps working, then comes back to the cable.\n\n"
              + "Cable link: about 15 MB/s, about 72 s. Everything stays on the cable and keeps working.", a.text)
        let b = CableCopy.laneQuestionFromPhone(size: 3_000_000_000, files: 1, mac: "", sameWifi: false)
        check(b.title == "Send 3.0 GB to your Mac over the cable?", b.title)
        check(b.text.hasPrefix("Fast lane: about 40 MB/s, about 75 s. While it copies, everything else (clipboard, notifications, Phone Screen, control) pauses, because the phone and this Mac share no Wi-Fi;"), b.text)
        check(b.text.hasSuffix("Cable link: about 15 MB/s, about 3 min. Everything stays on the cable and keeps working."), b.text)
        let c = CableCopy.laneQuestionFromPhone(size: 52_000_000, files: 1, mac: "Mac", sameWifi: true)
        check(c.title == "Send 0.1 GB to Mac over the cable?" && c.text.contains("about 2 s") && c.text.contains("about 4 s"), c.title + " " + c.text)
        // The Mac's own question is unchanged by the shared builder.
        check(CableCopy.laneQuestion(size: 1_073_741_824, files: 1, phone: "", sameWifi: true).title == "Send 1.1 GB to the phone over the cable?", "Mac side title")
    }

    test("phone lane: pull path, lane_pull message, folder pick, lane_q answer") {
        check(PhoneLane.components("/Download/Ferry/a.mkv") == ["Download", "Ferry", "a.mkv"], "plain path splits")
        check(PhoneLane.components("/DCIM/Camera/VID 1.mp4") == ["DCIM", "Camera", "VID 1.mp4"], "spaces kept")
        for bad in ["", "Download/a", "/", "/Download//a", "/Download/../a", "/./a", "/Download/a/", "/Down\\load/a"] {
            check(PhoneLane.components(bad) == nil, "refused: \(bad)")
        }
        let p = PhoneLane.Pull(["t": "lane_pull", "id": "x1", "path": "/Download/Ferry/a.mkv", "name": "a.mkv", "size": NSNumber(value: 900_000_000), "same": true])
        check(p == PhoneLane.Pull(id: "x1", path: "/Download/Ferry/a.mkv", name: "a.mkv", size: 900_000_000, sameWifi: true), "lane_pull parsed")
        check(PhoneLane.Pull(["id": "x2", "path": "/Download/b.zip", "size": NSNumber(value: 60_000_000)])?.name == "b.zip", "no name: the path's last part; no same: false")
        check(PhoneLane.Pull(["id": "x3", "path": "/Download/../etc", "size": NSNumber(value: 1)]) == nil, "bad path refused")
        check(PhoneLane.Pull(["id": "x4", "path": "/Download/c", "size": NSNumber(value: 0)]) == nil, "no size refused")
        check(PhoneLane.Pull(["path": "/Download/c", "size": NSNumber(value: 5)]) == nil, "no id refused")
        check(PhoneLane.pick("Download", among: ["DCIM", "download", "Download"]) == 2, "exact name first")
        check(PhoneLane.pick("download", among: ["DCIM", "Download"]) == 1, "else any case")
        check(PhoneLane.pick("Movies", among: ["DCIM", "Download"]) == nil, "absent")
        let subnet: (String) -> Bool = { $0.hasPrefix("192.168.1.") }
        check(PhoneLane.answer(free: true, pulls: true, phoneIp: "192.168.1.20/24", sharesSubnet: subnet) == (true, true), "free, same Wi-Fi")
        check(PhoneLane.answer(free: true, pulls: true, phoneIp: "", sharesSubnet: subnet) == (true, false), "phone Wi-Fi off: free, nothing in common")
        check(PhoneLane.answer(free: false, pulls: true, phoneIp: "192.168.1.20", sharesSubnet: subnet).ok == false, "busy (mirror, locked, a copy): not ok")
        check(PhoneLane.answer(free: true, pulls: false, phoneIp: "10.0.0.2", sharesSubnet: subnet) == (false, false), "no pull wired: not ok")
        check(PhoneLane.State(rawValue: "running") == .running && PhoneLane.State(rawValue: "cancelled") == .cancelled, "lane_done states")
    }
}
