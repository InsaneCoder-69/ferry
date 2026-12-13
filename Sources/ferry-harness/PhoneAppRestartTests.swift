import Foundation
import LinkCore

/// After a phone-app update over direct/relay: a fresh hello on the parked session closes the OLD current one at once,
/// never a fresh session the updated phone already opened.
func phoneAppRestartTests() {
    test("phone app update goes only to the phone it is for (12-13 live)") {
        check(PhoneAppRestart.updateStillFor(target: "cmf", current: "cmf"), "same phone: send")
        check(!PhoneAppRestart.updateStillFor(target: "cmf", current: "realme"), "another phone took the Mac: wait for the CMF")
        check(PhoneAppRestart.updateStillFor(target: "cmf", current: nil), "no session yet: keep waiting as before")
        check(PhoneAppRestart.updateStillFor(target: nil, current: "realme"), "an old phone with no id: as before")
    }
    test("phone app restart: clear reason and drop only the stale session at once") {
        let now = Date()
        check(PhoneAppRestart.decryptReason("nonce out of order", updateAt: now.addingTimeInterval(-10), now: now) == "replaced by the updated phone app", "10 s after an update: says so")
        check(PhoneAppRestart.decryptReason("nonce out of order", updateAt: now.addingTimeInterval(-200), now: now) == "decrypt: nonce out of order", "an update over 3 min ago: the plain reason")
        check(PhoneAppRestart.decryptReason("nonce out of order", updateAt: nil, now: now) == "decrypt: nonce out of order", "no update: the plain reason")
        let upd = now.addingTimeInterval(-10), old = now.addingTimeInterval(-51)
        func d(_ why: String = "replaced by the updated phone app", _ ck: String = "relay", cur: String? = "direct",
               opened: Date = old, heard: Date, update: Date? = upd) -> Bool {
            PhoneAppRestart.dropCurrent(closedWhy: why, closedKind: ck, currentKind: cur, currentOpenedAt: opened, currentLastHeard: heard, updateAt: update, now: now)
        }
        // 11:33 live: direct opened before the update, phone silent since.
        check(d(heard: now.addingTimeInterval(-8)), "old direct opened before the update: drop now")
        check(d(heard: now.addingTimeInterval(-0.2)), "old direct opened before the update: drop even if a late frame just came")
        check(d("decrypt: nonce out of order", "direct", cur: "relay", heard: now.addingTimeInterval(-3)), "any decrypt close of another session counts")
        // 12:00:08 live: a fresh relay session opened in the same second as the parked close.
        check(!d(cur: "relay", opened: now.addingTimeInterval(-0.4), heard: now.addingTimeInterval(-0.1)), "fresh session after the update, receiving: keep")
        check(!d(cur: "relay", opened: now.addingTimeInterval(-0.4), heard: now.addingTimeInterval(-0.4)), "fresh session after the update, quiet < 1.5 s: keep")
        check(!d(cur: "relay", opened: now.addingTimeInterval(0.2), heard: now.addingTimeInterval(-9)), "session opened after the failure: keep")
        check(!d(opened: now.addingTimeInterval(-5), heard: now.addingTimeInterval(-0.3), update: nil), "no update, still receiving: keep")
        check(d(opened: now.addingTimeInterval(-5), heard: now.addingTimeInterval(-2), update: nil), "no update, silent 2 s: drop")
        check(!d("nearby link is up", heard: now.addingTimeInterval(-9)), "a normal standby close: keep direct")
        check(!d("replaced by usb", "wifi", cur: "usb", heard: now.addingTimeInterval(-9)), "a replaced link: keep the cable")
        check(!d("decrypt: nonce out of order", "usb", cur: "wifi", heard: now.addingTimeInterval(-9)), "cable closes go through CableAfterUpdate")
        check(!d("decrypt: x", "relay", cur: "usb", heard: now.addingTimeInterval(-9)), "the cable session is never dropped this way")
        check(!d("decrypt: x", "relay", cur: nil, heard: now.addingTimeInterval(-9)), "no current session: nothing to drop")
    }
}
