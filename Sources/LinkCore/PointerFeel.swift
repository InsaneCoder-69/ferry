import Foundation

/// The Mac's trackpad on the phone, so it feels the way it does on the Mac (12-13, owner: "it does not work the way our
/// trackpad has been curated, for the Android cursor ... It's bad"). Pure logic, shared by the Phone Screen window and
/// Universal Control, tested in ferry-harness (PointerFeelTests.swift).

/// Two fingers on the trackpad drive one finger on the phone, with macOS's own scrolling: its precise deltas, its
/// direction setting, and its momentum.
///
/// 12-13: before, momentum was dropped and Android flung from the speed at lift instead (a different glide), the finger
/// went the "natural" way whatever the Mac's scroll-direction setting, and a long scroll stopped dead when the finger
/// reached the edge of the screen. Now:
/// - Deltas are taken as macOS reports them: they already follow the Mac's scroll-direction setting (positive y moves
///   the content down), and a phone finger moves the content with it, so the finger simply moves by the delta.
/// - The finger stays down through macOS's momentum and moves with it, so the glide is the Mac's; when the momentum
///   ends the finger rests a moment before it lifts, so Android adds no fling of its own on top.
/// - Fingers touching the trackpad again (mayBegin/began) during the glide catch the finger that is still down, as a
///   finger on the glass stops a list; scrolling on continues with the same finger.
/// - At the edge of the screen: during momentum the finger lets go while moving, so Android's own fling carries on from
///   the same speed (no hitch); while the fingers are still on the trackpad it lets go and grips again from the far
///   side, as a person re-grips a long list.
/// - A mouse wheel (no phases) makes short drags that lift after a short pause.
/// Coordinates are any y-down space the caller picks (view points, phone pixels); deltas in the same units.
public struct ScrollFinger {
    public enum Phase { case none, mayBegin, began, changed, stationary, ended, cancelled }
    public enum Act: Equatable { case down(Double, Double), move(Double, Double), up(Double, Double) }
    public struct Rect: Equatable {
        public var minX, minY, maxX, maxY: Double
        public init(minX: Double, minY: Double, maxX: Double, maxY: Double) { self.minX = minX; self.minY = minY; self.maxX = maxX; self.maxY = maxY }
        func clamp(_ x: Double, _ y: Double) -> (Double, Double) { (max(minX, min(maxX, x)), max(minY, min(maxY, y))) }
    }

    /// Wait after the fingers leave for macOS's momentum to start (it follows within a frame or two).
    public static let momentumWait = 0.06
    /// Rest before lifting once the glide ends: Android then reads no speed at the lift (it treats a pointer still for
    /// 40 ms as stopped; 100 ms clears older phones' 100 ms velocity window too). The content is not moving meanwhile.
    public static let settle = 0.1
    /// Lift if the trackpad never says the fingers left.
    public static let safety = 0.4
    /// A mouse wheel's burst of notches ends after this pause.
    public static let wheelIdle = 0.12
    /// Fingers resting on the trackpad this soon after the glide was handed to Android's fling put a finger down to stop
    /// it; later a rest touches nothing (it would be a tap, and the start of a two-finger click).
    public static let catchFling = 1.5

    private enum Mode { case idle, fingers, waitMomentum, momentum, settling, wheel, flung }
    /// Where a finger may be put down (clear of the system's edge gestures: Back, the shade, Home) and where it may go.
    public var start: Rect, travel: Rect
    public private(set) var finger: (x: Double, y: Double)?
    /// When the caller must call tick(now:) next (nil: no timer needed).
    public private(set) var deadline: Double?
    private var mode = Mode.idle
    private var flungAt = -Double.infinity

    public init(start: Rect, travel: Rect) { self.start = start; self.travel = travel }

    public var isDown: Bool { finger != nil }

    /// One scroll event. dx, dy: as macOS reports them (scrollingDelta, y down = content down), scaled to this space.
    /// anchor: where a new finger would go (the pointer); clamped into `start`.
    public mutating func event(phase: Phase, momentum: Phase, dx: Double, dy: Double, precise: Bool,
                               anchor: (Double, Double), now: Double) -> [Act] {
        self.now = now
        var acts: [Act] = []
        if !precise {                                   // a mouse wheel: short drags
            if mode == .flung { mode = .idle }
            if finger == nil { put(anchor, &acts) }
            mode = .wheel
            moveBy(dx, dy, momentum: false, &acts)
            if finger != nil { deadline = now + Self.wheelIdle }
            return acts
        }
        if momentum != .none {
            // The glide after the fingers left. Nothing to move once the finger was handed to Android's fling or lifted.
            guard let _ = finger, mode != .flung, mode != .idle, mode != .wheel else { return acts }
            switch momentum {
            case .ended, .cancelled:
                moveBy(dx, dy, momentum: true, &acts)
                if finger != nil { mode = .settling; deadline = now + Self.settle }
            default:
                mode = .momentum
                moveBy(dx, dy, momentum: true, &acts)
                if finger != nil { deadline = now + Self.safety }
            }
            return acts
        }
        switch phase {
        case .mayBegin where finger == nil || mode == .wheel:
            // Fingers resting: only a catch. Nothing is held (no tap), except to stop a fling Android is still running.
            if mode == .wheel { lift(&acts) }
            if mode == .flung && now - flungAt < Self.catchFling { put(anchor, &acts); mode = .fingers; deadline = now + Self.safety }
        case .cancelled:
            lift(&acts)
        case .ended:
            if finger != nil {
                moveBy(dx, dy, momentum: false, &acts)
                if finger != nil { mode = .waitMomentum; deadline = now + Self.momentumWait }
            }
        default:
            // mayBegin/began catch a finger still down from the glide; any other phase starts one if none is down.
            if finger == nil || mode == .wheel || mode == .flung {
                if mode == .wheel { lift(&acts) }
                put(anchor, &acts)
            }
            mode = .fingers
            moveBy(dx, dy, momentum: false, &acts)
            if finger != nil { deadline = now + Self.safety }
        }
        return acts
    }

    /// Timers: the lift after the glide, after fingers left without one, after a wheel burst, or the safety lift.
    public mutating func tick(now: Double) -> [Act] {
        guard let d = deadline, now >= d - 0.0005 else { return [] }
        var acts: [Act] = []
        lift(&acts)
        return acts
    }

    /// Lift at once (a click, the window losing focus, leaving the phone).
    public mutating func cancel() -> [Act] {
        var acts: [Act] = []
        lift(&acts)
        if mode == .flung { mode = .idle }
        return acts
    }

    private mutating func put(_ p: (Double, Double), _ acts: inout [Act]) {
        let q = start.clamp(p.0, p.1)
        finger = (q.0, q.1)
        acts.append(.down(q.0, q.1))
    }

    private mutating func lift(_ acts: inout [Act]) {
        if let f = finger { acts.append(.up(f.x, f.y)) }
        finger = nil; deadline = nil
        if mode != .flung { mode = .idle }
    }

    private var now = 0.0
    private mutating func moveBy(_ dx: Double, _ dy: Double, momentum: Bool, _ acts: inout [Act]) {
        guard var f = finger, dx != 0 || dy != 0 else { return }
        let tx = f.x + dx, ty = f.y + dy
        let (cx, cy) = travel.clamp(tx, ty)
        if cx == tx && cy == ty { finger = (tx, ty); acts.append(.move(tx, ty)); return }
        // At the edge of the screen.
        if cx != f.x || cy != f.y { acts.append(.move(cx, cy)) }
        f = (cx, cy)
        acts.append(.up(f.x, f.y))
        finger = nil; deadline = nil
        if momentum { mode = .flung; flungAt = now; return }   // Android's fling carries on from this speed
        // Grip again from the far side of the axis that ran out, and carry on with what was left over.
        var gx = f.x, gy = f.y
        if cx != tx { gx = dx < 0 ? start.maxX : start.minX }
        if cy != ty { gy = dy < 0 ? start.maxY : start.minY }
        let g = start.clamp(gx, gy)
        finger = (g.0, g.1)
        acts.append(.down(g.0, g.1))
        let rest = travel.clamp(g.0 + (tx - cx), g.1 + (ty - cy))
        if rest.0 != g.0 || rest.1 != g.1 { finger = (rest.0, rest.1); acts.append(.move(rest.0, rest.1)) }
    }
}

/// Android's own mouse pointer speed-up, as AOSP's VelocityControl applies it to a USB mouse: the motion is multiplied
/// by the pointer-speed setting's scale, then by 1 below 500 px/s rising evenly to 3 at 3000 px/s (speeds measured after
/// the scale; InputReaderConfiguration's defaults, which phone makers keep).
///
/// 12-13: Ferry sent the Mac's already sped-up motion as USB mouse units and Android sped it up again: slow moves crept,
/// fast ones flew, and Ferry's idea of where the pointer was drifted. Measured gains fit this curve: the CMF's 2.3 px per
/// unit at Ferry's even pace of 2000 units/s is scale 1 (default pointer speed, 2.2 by the curve); the realme's ~8 is a
/// higher pointer-speed setting (scale ~2.7). Ferry now works out the pixels it wants (the Mac's curve only) and sends
/// the units that Android's curve turns into exactly those pixels.
public enum AndroidPointerCurve {
    public static let low = 500.0, high = 3000.0, acceleration = 3.0
    /// Units per second of Ferry's even pace (UsbHid.mouseSteady: 16 units every 8 ms), where the gain is learned.
    public static let steadyPace = 2000.0

    /// Android's extra factor at a (scaled) speed v in px/s.
    public static func factor(_ v: Double) -> Double {
        if v <= low { return 1 }
        if v >= high { return acceleration }
        return 1 + (v - low) / (high - low) * (acceleration - 1)
    }

    /// The pointer-speed scale s for which s * factor(s * pace) == gain (pixels per unit measured at that pace).
    public static func speedScale(gain: Double, pace: Double = steadyPace) -> Double {
        guard gain > 0 else { return 1 }
        var lo = 0.01, hi = 50.0
        for _ in 0..<60 {
            let mid = (lo + hi) / 2
            if mid * factor(mid * pace) < gain { lo = mid } else { hi = mid }
        }
        return (lo + hi) / 2
    }

    /// Android's scaled speed v whose output speed v * factor(v) is p px/s (the inverse of the curve).
    public static func androidSpeed(forPixelSpeed p: Double) -> Double {
        if p <= low { return max(0, p) }
        if p >= high * acceleration { return p / acceleration }
        let c = (acceleration - 1) / (high - low), b = 1 - c * low
        return (-b + (b * b + 4 * c * p).squareRoot()) / (2 * c)
    }
}

/// Phone pixels wanted → whole USB mouse units, undoing Android's speed-up and keeping the remainder (sub-unit motion
/// adds up instead of being dropped).
public struct PointerCompensator {
    /// Android's speed estimate looks at the last ~100 ms; half that follows a change of pace without lagging.
    public static let window = 0.05
    /// Android forgets the speed after 500 ms without motion.
    public static let stopTime = 0.5
    public var speedScale: Double
    private var recent: [(t: Double, d: Double)] = []
    private var rx = 0.0, ry = 0.0

    public init(speedScale: Double) { self.speedScale = max(0.05, speedScale) }

    public mutating func reset() { recent.removeAll(); rx = 0; ry = 0 }

    /// Pixels per unit Android will apply at the pace these pixels are wanted (px/s over the window).
    public func gain(forPixelSpeed p: Double) -> Double {
        speedScale * AndroidPointerCurve.factor(AndroidPointerCurve.androidSpeed(forPixelSpeed: p))
    }

    /// dx, dy: phone pixels this move should go (the Mac's own curve only). now: seconds, any monotonic clock.
    public mutating func units(dx: Double, dy: Double, now: Double) -> (x: Int, y: Int) {
        if let l = recent.last, now - l.t > Self.stopTime { recent.removeAll() }
        recent.append((now, (dx * dx + dy * dy).squareRoot()))
        while let f = recent.first, now - f.t > Self.window { recent.removeFirst() }
        let speed = recent.reduce(0) { $0 + $1.d } / Self.window
        let g = gain(forPixelSpeed: speed)
        rx += dx / g; ry += dy / g
        let ix = Int(rx.rounded(.towardZero)), iy = Int(ry.rounded(.towardZero))
        rx -= Double(ix); ry -= Double(iy)
        return (ix, iy)
    }
}
