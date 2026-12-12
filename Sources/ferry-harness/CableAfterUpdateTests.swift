import Foundation
import LinkCore

/// After an update over the cable: reopen the cable (the new app copy re-sends its hello), re-plug only as a fallback.
func cableAfterUpdateTests() {
    test("cable after an update: reopen at once, re-plug only if the cable isn't back") {
        let now = Date()
        check(CableAfterUpdate.onCableClosed(updateAt: now.addingTimeInterval(-5), now: now) == .reopen(after: 8), "just after an update: reopen, check in 8 s (no re-plug now)")
        check(CableAfterUpdate.onCableClosed(updateAt: nil, now: now) == .none, "no update: nothing special")
        check(CableAfterUpdate.onCableClosed(updateAt: now.addingTimeInterval(-200), now: now) == .none, "an update over 3 min ago: nothing special")
        check(CableAfterUpdate.check(cableUp: true, opening: false, waitedOnce: false) == .done, "cable back: no re-plug")
        check(CableAfterUpdate.check(cableUp: false, opening: true, waitedOnce: false) == .waitMore(4), "a cable handshake under way gets 4 s more")
        check(CableAfterUpdate.check(cableUp: false, opening: true, waitedOnce: true) == .replug, "but only once")
        check(CableAfterUpdate.check(cableUp: false, opening: false, waitedOnce: false) == .replug, "nothing on the cable: re-plug (older phone apps)")
    }
}
