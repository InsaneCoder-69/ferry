import Foundation
import LinkCore

/// 12-13 (P1.6): requests the phone doesn't answer while Android holds Ferry back wait and go once more. The timeline
/// is the one the phone's BatteryGapTest produces (what the phone sends, from the 12-13 13:10-13:13 gap).
func heldBackTests() {
    test("held back: the phone's battery_mode timeline holds, then releases, requests") {
        // BatteryGapTest.SENT: (seconds, allowed, flipped)
        let sent: [(Int, Bool, Bool)] = [(0, false, true), (150, true, false)]
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        func at(_ s: Double) -> Date { t0.addingTimeInterval(s) }
        var h = HeldBack()
        check(!h.holding(now: t0), "not held before any message")
        check(!h.battery(allowed: sent[0].1, flipped: sent[0].2, now: at(Double(sent[0].0))), "flip starts a hold, releases nothing")
        check(h.holding(now: at(60)), "held at 60 s")
        // The fs get of 12-13: sent at 61 s, no answer by 123 s.
        let d = HeldBack.onNoAnswer(holding: h.holding(now: at(123)), startedAt: at(61), retried: false, now: at(123))
        check(d == .wait(until: at(61 + HeldBack.bound)), "no answer while held: wait (bound from its start)")
        let parked = h.heard
        check(!h.release(heardAtPark: parked, now: at(140)), "still held at 140 s: keeps waiting")
        check(h.battery(allowed: sent[1].1, flipped: sent[1].2, now: at(Double(sent[1].0))), "allowed again: releases")
        check(h.release(heardAtPark: parked, now: at(150)), "the parked request goes now (150 s < 61 + 180)")
        check(HeldBack.onNoAnswer(holding: h.holding(now: at(151)), startedAt: at(151), retried: false, now: at(181)) == .fail, "not held: the usual failure")
    }

    test("held back: once, bounded, and a stale flip doesn't hold") {
        let t0 = Date(timeIntervalSince1970: 2_000_000)
        var h = HeldBack()
        h.battery(allowed: false, flipped: true, now: t0)
        check(HeldBack.onNoAnswer(holding: true, startedAt: t0, retried: true, now: t0.addingTimeInterval(30)) == .fail, "the second silence fails")
        check(HeldBack.onNoAnswer(holding: true, startedAt: t0, retried: false, now: t0.addingTimeInterval(180)) == .fail, "bound used up: fail")
        check(HeldBack.onNoAnswer(holding: false, startedAt: t0, retried: false, now: t0.addingTimeInterval(30)) == .fail, "not held: fail as today")
        let parked = h.heard
        h.phoneSpoke()
        check(h.release(heardAtPark: parked, now: t0.addingTimeInterval(40)), "any other message from the phone releases")
        check(h.holding(now: t0.addingTimeInterval(HeldBack.window - 1)) && !h.holding(now: t0.addingTimeInterval(HeldBack.window)), "a flip older than 20 min isn't the gap any more")
        var g = HeldBack()
        g.battery(allowed: false, flipped: true, now: t0)
        g.battery(allowed: false, flipped: true, now: t0.addingTimeInterval(600))
        check(g.since == t0, "a repeated flip message keeps the first time")
        g.battery(allowed: false, flipped: false, now: t0.addingTimeInterval(700))
        check(!g.holding(now: t0.addingTimeInterval(700)), "optimised but never allowed (not a flip): not held")
        check(HeldBack.line == "Waiting for the phone (Android is holding Ferry back)", "the person's line")
    }
}
