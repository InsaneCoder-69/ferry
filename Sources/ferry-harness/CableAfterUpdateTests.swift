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

    test("relay room open: the stale frame only after a relay session that ended < 10 min ago with nothing after it") {
        let now = Date()
        check(RelayTransport.staleAtRoomOpen(lastEndedKind: "relay", endedAt: now.addingTimeInterval(-30), now: now), "relay ended 30 s ago: send")
        check(!RelayTransport.staleAtRoomOpen(lastEndedKind: "relay", endedAt: now.addingTimeInterval(-700), now: now), "over 10 min ago: not")
        for k in ["wifi", "usb", "direct"] {
            check(!RelayTransport.staleAtRoomOpen(lastEndedKind: k, endedAt: now, now: now), "last ended was \(k): not")
        }
        check(!RelayTransport.staleAtRoomOpen(lastEndedKind: nil, endedAt: nil, now: now), "nothing ended since the last session (or app start): not")
    }

    test("plain status: every link state says what works and how to get the rest") {
        for k in ["usb", "wifi"] { check(LinkStatus.linked(kind: k, privateNet: false, overData: false).hasSuffix("everything works"), "\(k): everything works") }
        check(LinkStatus.linked(kind: "wifi", privateNet: true, overData: false).contains("phone's own network"), "own network named")
        let relay = LinkStatus.linked(kind: "relay", privateNet: false, overData: true)
        check(relay.contains("work") && relay.contains("same Wi-Fi or the cable"), "relay: what works, what waits and until when")
        check(LinkStatus.linked(kind: "direct", privateNet: false, overData: false).contains(FarGuard.settingName), "direct without the opt-in names the setting")
        check(LinkStatus.linked(kind: "direct", privateNet: false, overData: true).contains("mobile data"), "direct with it says what it costs")
        check(LinkStatus.notLinked(paired: true, bluetooth: true).contains("Bluetooth, Ring and Clipboard still work"), "Bluetooth only: what still works")
        check(LinkStatus.notLinked(paired: true, bluetooth: false).contains("same Wi-Fi") && LinkStatus.notLinked(paired: true, bluetooth: false).contains("cable"), "not linked: how to link")
        check(LinkStatus.notLinked(paired: false, bluetooth: true).hasPrefix("Click Pair a Phone"), "not paired: pairing first")
    }
}
