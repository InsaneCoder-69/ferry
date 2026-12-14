import Foundation
import LinkCore

/// The phone rings, controls and reads the Mac (MacSide.swift); the phone's half is MacSideTest.java.
func macSideTests() {
    check(MacSide.mediaKey("play_pause") == 16 && MacSide.mediaKey("next") == 17 && MacSide.mediaKey("previous") == 18, "mac side: the three media keys")
    check(MacSide.mediaKey("volume_up") == nil && MacSide.mediaKey("") == nil && MacSide.mediaKey("eject") == nil, "mac side: no other key")

    var g = MacSide.EchoGuard()
    check(!g.isEcho(at: 10), "mac side: the person's own key goes through")
    g.pressed(at: 100)
    check(g.isEcho(at: 100.4), "mac side: the echo of a phone-asked key is dropped")
    check(!g.isEcho(at: 100.5), "mac side: only once per press")
    g.pressed(at: 200)
    check(!g.isEcho(at: 201.6), "mac side: after the window it is the person's own")
    g.pressed(at: 300)
    check(!g.isEcho(at: 299), "mac side: a key from before the press is not an echo")

    check(MacSide.battery(current: 54, max: 100, charging: false, isInternal: true) == .init(pct: 54, charging: false), "mac side: battery")
    check(MacSide.battery(current: 4321, max: 5000, charging: true, isInternal: true) == .init(pct: 86, charging: true), "mac side: battery in mAh")
    check(MacSide.battery(current: 50, max: 100, charging: nil, isInternal: false) == nil, "mac side: a UPS is not the Mac's battery")
    check(MacSide.battery(current: nil, max: 100, charging: true, isInternal: true) == nil
          && MacSide.battery(current: 5, max: 0, charging: true, isInternal: true) == nil, "mac side: no numbers, nothing sent")
    check(MacSide.Battery(pct: 140, charging: false).pct == 100 && MacSide.Battery(pct: -3, charging: false).pct == 0, "mac side: clamped")
    let msg = MacSide.Battery(pct: 54, charging: true).message
    check(msg["t"] as? String == "mac_battery" && msg["pct"] as? Int == 54 && msg["charging"] as? Bool == true, "mac side: battery message")

    var t = MacSide.BatteryThrottle()
    let b54 = MacSide.Battery(pct: 54, charging: false), b53 = MacSide.Battery(pct: 53, charging: false)
    check(t.shouldSend(b54, at: 0), "mac side: first reading goes")
    check(!t.shouldSend(b53, at: 10), "mac side: a change within 30 s waits")
    check(t.shouldSend(b53, at: 31), "mac side: after 30 s it goes")
    check(t.shouldSend(.init(pct: 53, charging: true), at: 32), "mac side: plugging in goes at once")
    check(!t.shouldSend(.init(pct: 53, charging: true), at: 300), "mac side: no change, no message")
    check(t.shouldSend(.init(pct: 53, charging: true), at: 633), "mac side: refreshed every 10 minutes")
    t.reset()
    check(t.shouldSend(.init(pct: 53, charging: true), at: 634), "mac side: a new link gets it at once")
}
