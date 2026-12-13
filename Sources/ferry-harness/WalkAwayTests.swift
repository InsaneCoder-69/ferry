import Foundation
import LinkCore

/// Review fixes of 12-13: walk-away lock re-arm (7d7703b) and the relay room's phone (1cb7747).
func walkAwayTests() {
    test("walk-away lock: one lock per absence; re-armed only by 10 s near in a row, so flicker can't lock again") {
        var w = WalkAwayLock(); let t0 = Date()
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        check(w.tick(near: false, now: at(0)) == .watching, "far: watching")
        check(w.tick(near: false, now: at(30)) == .none, "30 s: not yet")
        check(w.tick(near: false, now: at(35)) == .lock, "over 30 s: lock")
        var locks = 0
        // a phone resting at the threshold: near 5 s, far 40 s, again and again
        var t = 35.0
        for _ in 0..<10 {
            t += 5; _ = w.tick(near: true, now: at(t)); t += 5; if w.tick(near: true, now: at(t)) == .lock { locks += 1 }
            for _ in 0..<8 { t += 5; if w.tick(near: false, now: at(t)) == .lock { locks += 1 } }
        }
        check(locks == 0 && !w.armed, "near for under 10 s at a time never re-arms (\(locks) extra locks)")
        t += 5; _ = w.tick(near: true, now: at(t)); t += 10
        check(w.tick(near: true, now: at(t)) == .rearmed && w.armed, "near 10 s in a row: armed again")
        t += 5; _ = w.tick(near: false, now: at(t)); t += 31
        check(w.tick(near: false, now: at(t)) == .lock, "the next absence locks (no 5 min gap)")
        var u = WalkAwayLock()
        _ = u.tick(near: false, now: at(0)); _ = u.tick(near: nil, now: at(20))
        check(u.tick(near: false, now: at(40)) == .watching, "no reading in between restarts the far count (never locks on unknown)")
    }

    test("relay room: the main phone, else the beacon phone; while another phone holds the Mac, the main phone only") {
        let has: (String) -> Bool = { $0 != "keyonly" }
        check(RelayRoomFor.id(sessionPeer: nil, primary: "A", beacon: "B", hasSecret: has) == "A", "no session: main phone")
        check(RelayRoomFor.id(sessionPeer: nil, primary: "keyonly", beacon: "B", hasSecret: has) == "B", "main phone with no secret: the beacon phone still gets a room")
        check(RelayRoomFor.id(sessionPeer: nil, primary: nil, beacon: "B", hasSecret: has) == "B", "no main phone: beacon phone")
        check(RelayRoomFor.id(sessionPeer: "B", primary: "A", beacon: "B", hasSecret: has) == "A", "another phone linked: a room for the main one")
        check(RelayRoomFor.id(sessionPeer: "A", primary: "A", beacon: "A", hasSecret: has) == nil, "the main phone linked: no room")
        check(!RelayRoomFor.closeOnSessionOpen(roomFor: "A", sessionPeer: "B", transport: "wifi"), "another phone joins on Wi-Fi: the main phone's room stays open (12-13 live)")
        check(RelayRoomFor.closeOnSessionOpen(roomFor: "A", sessionPeer: "A", transport: "wifi"), "the room's own phone joins nearby: the room closes")
        check(!RelayRoomFor.closeOnSessionOpen(roomFor: "A", sessionPeer: "A", transport: "relay"), "a relay session never closes the room here")
        check(RelayRoomFor.closeOnSessionOpen(roomFor: nil, sessionPeer: "B", transport: "usb"), "a room for no known phone closes as before")
        check(RelayRoomFor.id(sessionPeer: "B", primary: nil, beacon: "A", hasSecret: has) == nil, "linked, no main phone: no room")
        check(RelayRoomFor.id(sessionPeer: "B", primary: "keyonly", beacon: "A", hasSecret: has) == nil, "linked, main phone without a secret: no room")
        check(RelayRoomFor.id(sessionPeer: nil, primary: "", beacon: "", hasSecret: has) == nil, "empty ids: no room")
        check(WalkAwayHold.reason(otherPhoneNearAgo: nil, soloTest: false) == nil, "no other phone, no test: lock")
        check(WalkAwayHold.reason(otherPhoneNearAgo: 1e9, soloTest: false) == nil, "other phone heard long ago: lock")
        check(WalkAwayHold.reason(otherPhoneNearAgo: 120, soloTest: false) == nil, "other phone heard 2 min ago: lock")
        check(WalkAwayHold.reason(otherPhoneNearAgo: 40, soloTest: false) != nil, "other phone heard 40 s ago: no lock")
        check(WalkAwayHold.reason(otherPhoneNearAgo: nil, soloTest: true) != nil, "one-phone test on: no lock (12-13 the Mac locked mid-test)")
        check(WalkAwayHold.reason(otherPhoneNearAgo: -5, soloTest: false) == nil, "clock went back: lock as before")
        check(WalkAwayHold.reason(otherPhoneNearAgo: nil, soloTest: false, phoneOnCable: true) != nil, "phone plugged in, link stuck: no lock (12-13 21:40 live)")
        check(WalkAwayHold.reason(otherPhoneNearAgo: nil, soloTest: false, lostLink: "relay") != nil, "relay link dropped: no lock")
        check(WalkAwayHold.reason(otherPhoneNearAgo: nil, soloTest: false, lostLink: "direct") != nil, "far direct link dropped: no lock (12-13 23:53 live)")
        check(WalkAwayHold.reason(otherPhoneNearAgo: nil, soloTest: false, lostLink: "wifi") == nil, "nearby Wi-Fi link dropped: lock as before")
        check(WalkAwayHold.reason(otherPhoneNearAgo: nil, soloTest: false, lostLink: "usb") == nil, "cable link dropped with no phone plugged in: lock as before")
    }
}
