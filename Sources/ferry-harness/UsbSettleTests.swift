import Foundation
import LinkCore

/// P1.14: the cable link's settle wait after a plug.
func usbSettleTests() {
    test("usb settle: 6 s still by default, restarted by a mode change; 1 s for file mode once two plugs proved it final; a knock-off forgets") {
        let t0 = Date(); func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        let charging = "22d9:2764 SER [ff/42]", files = "22d9:2764 SER [06/01,ff/42]"
        var u = UsbSettle()
        check(UsbSettle.fileMode(files) && !UsbSettle.fileMode(charging), "file mode is an 06 interface")
        check(u.wait(sig: charging, now: at(0)) == 6, "a new phone: 6 s")
        check(u.wait(sig: files, now: at(4)) == 6, "System UI's flip at 4 s restarts the wait")
        check(u.wait(sig: files, now: at(10)) == 0, "still for 6 s: go")
        u.switched(now: at(10)); check(u.finalPlugs == 1 && !u.trusted, "one plug's file mode was final")
        u.gone()
        check(u.wait(sig: files, now: at(100)) == 6, "not trusted yet: still 6 s")
        u.switched(now: at(106)); u.gone()
        check(u.trusted, "two plugs in a row: trusted")
        check(u.wait(sig: files, now: at(200)) == 1, "trusted and already in file mode: 1 s")
        check(u.wait(sig: files, now: at(201)) == 0, "go after 1 s")
        u.switched(now: at(201))
        check(u.wait(sig: charging, now: at(205)) == 6, "back in normal mode 4 s after the switch (knocked off): 6 s")
        check(!u.trusted && u.finalPlugs == 0, "and the short wait is forgotten")
        var q = UsbSettle()
        q.leftFileMode(now: at(0))
        check(q.wait(sig: charging, now: at(1)) == 1 && q.wait(sig: files, now: at(5)) == 1, "after leaving File transfer: 1 s waits, mode changes included")
        check(q.wait(sig: files, now: at(6)) == 0, "then go")
        check(q.wait(sig: charging, now: at(30)) == 6, "15 s later: back to 6 s")
        var v = UsbSettle(finalPlugs: 2)
        check(v.wait(sig: charging, now: at(0)) == 6, "trusted, but not in file mode yet: 6 s (the flip may still come)")
    }
}
