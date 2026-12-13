import Foundation
import LinkCore

/// 12-13: the Mac's trackpad on the phone feels like the Mac's (LinkCore/PointerFeel.swift).
func pointerFeelTests() {
    let start = ScrollFinger.Rect(minX: 100, minY: 200, maxX: 900, maxY: 1800)
    let travel = ScrollFinger.Rect(minX: 1, minY: 1, maxX: 998, maxY: 1998)

    test("scroll: deltas as macOS reports them (its direction setting), finger down at the pointer, clear of the edges") {
        var f = ScrollFinger(start: start, travel: travel)
        var a = f.event(phase: .began, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (500, 1000), now: 0)
        check(a == [.down(500, 1000)], "down where the pointer is (\(a))")
        a = f.event(phase: .changed, momentum: .none, dx: 3, dy: -20, precise: true, anchor: (0, 0), now: 0.01)
        check(a == [.move(503, 980)], "moves by the delta itself: negative y (natural, fingers up) moves the finger up (\(a))")
        _ = f.cancel()
        a = f.event(phase: .began, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (5, 1995), now: 1)
        check(a == [.down(100, 1800)], "a pointer at the corner puts the finger down inside, not on Back or Home (\(a))")
    }

    test("scroll: macOS momentum carries the finger, then it rests and lifts (no Android fling on top)") {
        var f = ScrollFinger(start: start, travel: travel)
        _ = f.event(phase: .began, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (500, 1000), now: 0)
        _ = f.event(phase: .changed, momentum: .none, dx: 0, dy: -30, precise: true, anchor: (0, 0), now: 0.01)
        var a = f.event(phase: .ended, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (0, 0), now: 0.02)
        check(a.isEmpty && f.isDown, "fingers left: the finger stays down for the momentum")
        check(f.tick(now: 0.03).isEmpty, "no lift before the momentum wait")
        a = f.event(phase: .none, momentum: .began, dx: 0, dy: -20, precise: true, anchor: (0, 0), now: 0.035)
        check(a == [.move(500, 950)], "momentum moves the finger (\(a))")
        check(f.tick(now: 0.1).isEmpty, "the momentum wait no longer lifts it")
        a = f.event(phase: .none, momentum: .ended, dx: 0, dy: 0, precise: true, anchor: (0, 0), now: 0.5)
        check(a.isEmpty && f.isDown, "momentum ended: rests first")
        check(f.tick(now: 0.55).isEmpty, "still resting at 50 ms")
        a = f.tick(now: 0.5 + ScrollFinger.settle)
        check(a == [.up(500, 950)] && !f.isDown && f.deadline == nil, "lifts still after the rest (\(a))")
    }

    test("scroll: fingers touching again catch the glide with the same finger; no momentum means a lift after the wait") {
        var f = ScrollFinger(start: start, travel: travel)
        _ = f.event(phase: .began, momentum: .none, dx: 0, dy: -10, precise: true, anchor: (500, 1000), now: 0)
        _ = f.event(phase: .ended, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (0, 0), now: 0.01)
        _ = f.event(phase: .none, momentum: .changed, dx: 0, dy: -10, precise: true, anchor: (0, 0), now: 0.02)
        var a = f.event(phase: .mayBegin, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (300, 300), now: 0.03)
        check(a.isEmpty && f.isDown, "touch again: no lift, no new finger: the content stops under it (\(a))")
        a = f.event(phase: .changed, momentum: .none, dx: 0, dy: 5, precise: true, anchor: (300, 300), now: 0.04)
        check(a == [.move(500, 985)], "and scrolling goes on with the same finger (\(a))")
        _ = f.event(phase: .ended, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (0, 0), now: 0.05)
        a = f.tick(now: 0.05 + ScrollFinger.momentumWait)
        check(a == [.up(500, 985)], "no momentum followed: lifted (\(a))")
        a = f.event(phase: .mayBegin, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (500, 1000), now: 1)
        a += f.event(phase: .cancelled, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (0, 0), now: 1.1)
        check(a.isEmpty && !f.isDown, "fingers resting and leaving without scrolling touch nothing (no tap, no two-finger-click tap) (\(a))")
        check(f.event(phase: .none, momentum: .changed, dx: 0, dy: 9, precise: true, anchor: (0, 0), now: 1.2).isEmpty, "stray momentum moves nothing")
    }

    test("scroll: at the screen's edge, momentum hands over to Android's fling; fingers re-grip from the far side") {
        var f = ScrollFinger(start: start, travel: travel)
        _ = f.event(phase: .began, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (500, 300), now: 0)
        var a = f.event(phase: .changed, momentum: .none, dx: 0, dy: -400, precise: true, anchor: (0, 0), now: 0.01)
        check(a == [.move(500, 1), .up(500, 1), .down(500, 1800), .move(500, 1699)], "re-grip at the bottom, the rest carried on (\(a))")
        _ = f.event(phase: .ended, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (0, 0), now: 0.02)
        a = f.event(phase: .none, momentum: .began, dx: 0, dy: -2000, precise: true, anchor: (0, 0), now: 0.03)
        check(a == [.move(500, 1), .up(500, 1)], "momentum past the edge: lifted while moving (\(a))")
        check(f.event(phase: .none, momentum: .changed, dx: 0, dy: -50, precise: true, anchor: (0, 0), now: 0.04).isEmpty, "the rest of the glide is Android's")
        a = f.event(phase: .mayBegin, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (400, 900), now: 0.1)
        check(a == [.down(400, 900)], "touching again puts a finger down, which stops Android's fling (\(a))")
        _ = f.cancel()
        _ = f.event(phase: .began, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (500, 300), now: 1)
        _ = f.event(phase: .ended, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (0, 0), now: 1.01)
        _ = f.event(phase: .none, momentum: .began, dx: 0, dy: -2000, precise: true, anchor: (0, 0), now: 1.02)
        a = f.event(phase: .mayBegin, momentum: .none, dx: 0, dy: 0, precise: true, anchor: (400, 900), now: 1.02 + ScrollFinger.catchFling + 0.1)
        check(a.isEmpty, "long after the handoff a rest touches nothing (\(a))")
    }

    test("scroll: a mouse wheel makes short drags that lift after a pause") {
        var f = ScrollFinger(start: start, travel: travel)
        var a = f.event(phase: .none, momentum: .none, dx: 0, dy: 60, precise: false, anchor: (500, 1000), now: 0)
        check(a == [.down(500, 1000), .move(500, 1060)], "wheel up: the finger moves down, the content with it (\(a))")
        a = f.event(phase: .none, momentum: .none, dx: 0, dy: 60, precise: false, anchor: (500, 1000), now: 0.05)
        check(a == [.move(500, 1120)], "the burst goes on with the same finger")
        check(f.tick(now: 0.1).isEmpty && f.tick(now: 0.05 + ScrollFinger.wheelIdle) == [.up(500, 1120)], "lifted after the pause")
    }

    test("pointer: Android's speed-up undone, so the phone pointer goes the pixels the Mac's motion asks for") {
        check(AndroidPointerCurve.factor(300) == 1 && AndroidPointerCurve.factor(5000) == 3 && abs(AndroidPointerCurve.factor(1750) - 2) < 1e-9, "AOSP curve")
        let cmf = AndroidPointerCurve.speedScale(gain: 2.2), realme = AndroidPointerCurve.speedScale(gain: 8)
        check(abs(cmf - 1) < 0.01, "the CMF's measured gain is the default pointer speed (\(cmf))")
        check(realme > 2.5 && realme < 2.8, "the realme's is a faster setting (\(realme))")
        for p in [100.0, 800, 2500, 6000, 20000] {
            let v = AndroidPointerCurve.androidSpeed(forPixelSpeed: p)
            check(abs(v * AndroidPointerCurve.factor(v) - p) < 0.01, "curve inverted at \(p) px/s")
        }
        // Simulate Android on the units sent: same pace, its curve (from the sent units' speed), and compare distances.
        for s in [1.0, 2.67] {
            for speed in [60.0, 1500, 6000] {           // phone px/s wanted: slow, medium, a fast sweep
                var c = PointerCompensator(speedScale: s)
                var units: [(Double, Int)] = [], wanted = 0.0
                let step = 1.0 / 120
                for i in 0..<120 { let d = speed * step; wanted += d; let u = c.units(dx: d, dy: 0, now: Double(i) * step); units.append((Double(i) * step, u.x)) }
                var got = 0.0
                for (i, u) in units.enumerated() {
                    let win = units[max(0, i - 5)...i].reduce(0) { $0 + $1.1 }
                    let v = s * Double(win) / PointerCompensator.window
                    got += Double(u.1) * s * AndroidPointerCurve.factor(v)
                }
                check(abs(got - wanted) / wanted < 0.08, "scale \(s), \(Int(speed)) px/s: Android moves \(Int(got)) px for \(Int(wanted)) wanted")
            }
        }
        var c = PointerCompensator(speedScale: 1)
        var total = 0
        for i in 0..<11 { total += c.units(dx: 0.3, dy: 0, now: Double(i) * 0.01).x }
        check(total == 3, "slow motion below a unit adds up instead of being dropped (\(total))")
    }
}
