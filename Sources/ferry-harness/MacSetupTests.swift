import Foundation
import LinkCore

/// P5.1 (12-13): the Mac's setup list, the twin of the phone's.
func macSetupTests() {
    test("mac setup: one ordered list, ticks, header, buttons") {
        let fresh = MacSetup.State(paired: false, notifications: .notAsked, openAtLogin: false, bluetooth: .notAsked, accessibility: false)
        let s = MacSetup.steps(fresh)
        check(s.map(\.id) == [.pair, .notifications, .login, .bluetooth, .accessibility], "order: pair, notifications, login, Bluetooth, then the optional one")
        check(s.filter(\.optional).map(\.id) == [.accessibility], "only Accessibility is optional")
        check(MacSetup.header(fresh) == "SET UP FERRY: 0 of 4 done", "fresh Mac: 0 of 4")
        check(s[1].button == "Allow" && s[3].button == "Allow", "never asked: the button asks")
        check(MacSetup.blocked(s[3], fresh) == "after pairing", "Bluetooth waits for a paired phone")
        var d = fresh; d.notifications = .denied; d.bluetooth = .denied; d.paired = true
        let sd = MacSetup.steps(d)
        check(sd[1].button == "Open Settings" && sd[3].button == "Open Settings", "refused once: the button opens the Settings page")
        check(MacSetup.blocked(sd[3], d) == nil, "paired: Bluetooth's button works")
        check(MacSetup.header(d) == "SET UP FERRY: 1 of 4 done", "paired only: 1 of 4")
        let all = MacSetup.State(paired: true, notifications: .allowed, openAtLogin: true, bluetooth: .allowed, accessibility: false)
        check(MacSetup.header(all) == nil, "every needed step done: the list hides, the optional one doesn't hold it open")
    }
}
