import Foundation
import LinkCore

/// P4.6: the walk-away lock says why it can't work instead of failing silently.
func presenceHintTests() {
    test("walk-away lock: a line when the phone's beacon is off or unseen, cleared once seen") {
        let t0 = Date(), L = PresenceHint.line
        check(L(false, true, "bluetooth off", t0, nil, t0) == nil, "lock off: nothing")
        check(L(true, false, "bluetooth off", t0, nil, t0) == nil, "no phone linked: nothing")
        check(L(true, true, "bluetooth off", t0, nil, t0)?.contains("needs Bluetooth on your phone") == true, "the phone says Bluetooth is off: at once")
        check(L(true, true, "permission", t0, nil, t0)?.contains("Nearby devices") == true, "permission missing: named")
        check(L(true, true, nil, t0, nil, t0.addingTimeInterval(29)) == nil, "unseen 29 s: not yet")
        check(L(true, true, nil, t0, nil, t0.addingTimeInterval(31)) != nil, "unseen over 30 s: shown")
        check(L(true, true, nil, t0, t0.addingTimeInterval(-100), t0.addingTimeInterval(60)) != nil, "seen only before this session's token: still shown")
        check(L(true, true, nil, t0, t0.addingTimeInterval(5), t0.addingTimeInterval(60)) == nil, "seen this session: cleared")
        check(L(true, true, "bluetooth off", t0, t0.addingTimeInterval(5), t0.addingTimeInterval(60)) == nil, "seen wins over a stale 'off'")
        check(L(true, true, nil, nil, nil, t0) == nil, "no token sent yet: nothing")
    }
}
