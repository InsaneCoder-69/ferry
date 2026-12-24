import AppKit
import LinkCore

/// Universal Control: push the Mac's pointer past the right edge of the screen and it carries on, on the phone.
/// The Mac's own cursor is frozen and hidden, and an event tap takes the mouse
/// and keyboard: moves draw a pointer on the phone, clicks and drags touch there, scrolling drags, typing goes into
/// the focused field. Move back past the phone's left edge to come back. Works over Wi-Fi and the cable alike, through
/// the phone's control service (the same path the phone-screen window uses without USB control).
/// Ways back: past the phone's left edge, ⌃⌥F, or the link dropping.
/// It starts only on a deliberate push (held against the edge for 0.25 s and 130 points), and only after the phone answers:
/// the Mac's pointer is never frozen while waiting, and stays on the Mac if the phone is slow or busy. Ferry gets ready
/// while the push is still going (asks the phone, plugs in the USB mouse), so the crossing itself is instant.
final class UniversalControl {
    private let send: ([String: Any]) -> Void
    private let canStart: () -> Bool
    private(set) var active = false
    var pointer: CGPoint { CGPoint(x: px / w, y: py / h) }
    var debug: String { "tap=\(tap != nil) moves=\(moves) keys=\(keys) typed=\(typed) scrolls=\(scrolls) lastScroll=\(lastScroll) ax=\(AXIsProcessTrusted())" }
    private var moves = 0, keys = 0, typed = 0, scrolls = 0
    private var lastScroll = ""
    private var monitors: [Any] = []
    private var push: CGFloat = 0, pushAt = Date.distantPast, pushFrom = Date.distantPast
    private var asking = false
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var entryY: CGFloat = 0.5
    private var screen: NSScreen?
    /// The phone's screen as shown now, in pixels; the pointer, in the same.
    private var w: CGFloat = 1080, h: CGFloat = 2376
    private var px: CGFloat = 0, py: CGFloat = 0
    private var leftPush: CGFloat = 0
    private var engagedAt = Date.distantPast
    private var down = false
    /// Two-finger scrolling's finger on the phone, in phone pixels; see ScrollFinger (LinkCore/PointerFeel.swift).
    private var scrollFinger = ScrollFinger(start: .init(minX: 0, minY: 0, maxX: 0, maxY: 0), travel: .init(minX: 0, minY: 0, maxX: 0, maxY: 0))
    private var scrollEnd: Timer?
    private var pending = false
    /// On the cable: a USB mouse plugged into the phone, so Android shows its own pointer and takes real clicks.
    /// Otherwise (Wi-Fi, or a phone that refuses it) Ferry draws the pointer and taps for you.
    var hid: UsbHid? { didSet { hid?.onMouseLost = { [weak self] in self?.mouseLost() } } }
    private(set) var usbMouse = false
    private var wheelAcc: CGFloat = 0
    /// Mac motion (pixels wanted on the phone) → USB mouse units with Android's own speed-up undone, remainder kept.
    private var comp = PointerCompensator(speedScale: 1)
    private var pointerSentAt: CFTimeInterval = 0
    private var oldX: CGFloat = 0, oldY: CGFloat = 0
    /// 12-13: undoing Android's speed-up is a model fitted to two phones (CMF, realme); a phone with other mouse
    /// ballistics can go back to the old mapping with this switch.
    static var androidCurveOff: Bool { UserDefaults.standard.bool(forKey: "ucAndroidCurveOff") }
    /// Getting ready during the push: the phone asked, the USB mouse plugged in.
    private var armed = false, phoneReady = false, want = false
    private enum MouseState { case none, starting, ready, failed }
    private var mouseState = MouseState.none
    private var disarmTimer: Timer?
    /// Whether a phone is on the cable at all (only then is a USB mouse tried).
    var cablePhone: () -> Bool = { true }
    /// The phone's edge sensor never answered: don't hold the pointer waiting for it next time.
    private var sensorSilent = false
    /// The phone's edge sensor (cable): whether Android's own pointer is at the phone's left edge, and at what height.
    private var edgeSeen = false, edgeIn = false, edgeY: CGFloat = 0.5
    /// Placing Android's pointer at the height the Mac's left from: pixels per mouse unit, learned as it goes.
    private var calibrating = false, calIter = 0, calSent = 0, calY0: CGFloat = 0, calAt = Date.distantPast
    /// Remembered between runs: the first crossing teaches it, later ones land in one step.
    private var gain: CGFloat = 8 { didSet { comp.speedScale = AndroidPointerCurve.speedScale(gain: Double(gain)) } }
    private var calWork: DispatchWorkItem?
    /// Android's speed-up has been measured on this Mac: the pointer is handed back as soon as the move ends, and the
    /// sensor's next report only checks it.
    private var gainTrusted = false
    /// 12-12 (owner, CMF next to the realme): Android's pointer speed-up differs per phone (CMF 2.3, realme ~8 px per
    /// unit), and one value for the Mac made every switch of phone land wrong at first. Learned and kept per phone.
    var phoneKey = "" {
        didSet {
            guard phoneKey != oldValue else { return }
            let g = UserDefaults.standard.double(forKey: gainKey)
            gain = g > 0.3 && g < 20 ? CGFloat(g) : 8
            gainTrusted = UserDefaults.standard.bool(forKey: trustKey)
        }
    }
    private var gainKey: String { "ucGain." + phoneKey }
    private var trustKey: String { "ucGainTrusted." + phoneKey }
    private var verifyUntil = Date.distantPast
    private var verifyWork: DispatchWorkItem?
    private var heldDx: CGFloat = 0, heldDy: CGFloat = 0
    /// Whether this phone scrolls with the USB mouse wheel (it says so when something scrolled); if not, drag instead.
    private var wheelWorks = false, wheelFails = 0, dragScroll = false, wheelProbe = 0
    private var wheelCheck: DispatchWorkItem?
    /// This session's scrolling, for the log: events seen, raw distance, wheel notches sent.
    private var wheelEvents = 0, wheelRaw: CGFloat = 0, wheelSent = 0

    var canStartNow: Bool { canStart() }
    /// Where the mouse and keyboard are, shown at the Mac's right edge.
    private let glow = EdgeGlow()
    var nameNow: () -> String = { "" }
    /// Back on the Mac a moment ago: a hand still moving right doesn't bounce straight back onto the phone.
    private var returnedAt = Date.distantPast
    /// The USB mouse stays plugged into the phone for a while after coming back, so Android's pointer waits at the
    /// edge where it left and the next crossing starts there: no flight across the phone from its middle, no replug.
    private var linger: DispatchWorkItem?

    static var enabled: Bool {
        get { !UserDefaults.standard.bool(forKey: "universalControlOff") }
        set { UserDefaults.standard.set(!newValue, forKey: "universalControlOff") }
    }

    init(send: @escaping ([String: Any]) -> Void, canStart: @escaping () -> Bool) {
        self.send = send; self.canStart = canStart
        let watch: (NSEvent) -> Void = { [weak self] e in self?.watchEdge(e) }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved], handler: watch) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved], handler: { e in watch(e); return e }) { monitors.append(l) }
    }

    deinit {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors.removeAll()
    }

    /// The phone answered: its screen size as shown now (rotation included).
    func phoneState(_ m: [String: Any]) {
        let wasAsking = asking; asking = false
        if m["ok"] as? Bool == false {
            linkLog("universal control: phone control service is off")
            if active { stop() } else { disarm() }
            return
        }
        if let a = m["w"] as? Int, let b = m["h"] as? Int, a > 0, b > 0 {
            let fx = px / w, fy = py / h
            w = CGFloat(a); h = CGFloat(b); px = fx * w; py = fy * h
        }
        if wasAsking && armed { phoneReady = true; tryEngage() }
    }

    /// The phone's edge sensor: Android's pointer arrived at (or left) the left edge, at height y (0...1).
    func phoneEdge(_ m: [String: Any]) {
        guard active, usbMouse else { return }
        let inside = m["in"] as? Bool ?? false
        if !edgeSeen { linkLog("universal control: the phone feels its pointer at the edge") }
        sensorSilent = false
        edgeSeen = true; edgeIn = inside
        guard inside, let y = (m["y"] as? Double).map({ CGFloat($0) }) else { return }
        edgeY = max(0, min(1, y)); px = 0; py = edgeY * h
        if !calibrating && calIter == 1 && Date() < verifyUntil {
            // The check after a handed-back move, on the last report once they stop: keep the speed-up up to date.
            verifyWork?.cancel()
            let w = DispatchWorkItem { [weak self] in
                guard let self, self.calIter == 1 else { return }
                self.calIter = 2
                let g = (self.edgeY - self.calY0) * self.h / CGFloat(self.calSent)
                if abs(self.calSent) >= 40 && self.edgeY > 0.005 && self.edgeY < 0.995 && g > 0.3 && g < 20 {
                    self.gain = g; UserDefaults.standard.set(Double(g), forKey: self.gainKey)
                } else if self.edgeY <= 0.005 || self.edgeY >= 0.995 {
                    self.gainTrusted = false; UserDefaults.standard.set(false, forKey: self.trustKey)
                }
                linkLog(String(format: "universal control: landed at %.3f (Mac %.3f), %.2f px per unit", self.edgeY, self.entryY, self.gain))
            }
            verifyWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06, execute: w)
        }
        if calibrating {
            // Act once the pointer has come to rest: no newer report for 40 ms, and 80 ms after the last step.
            calWork?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.calibrate() }
            calWork = w
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0.04, 0.08 - Date().timeIntervalSince(calAt)), execute: w)
        }
    }

    /// Something on the phone scrolled while the Mac's mouse was there: the wheel works on this phone.
    func phoneScrolled() {
        guard usbMouse, !wheelWorks else { return }
        wheelWorks = true; wheelFails = 0
        linkLog("universal control: the phone scrolls with the mouse wheel")
    }

    // MARK: entering

    private func watchEdge(_ e: NSEvent) {
        guard !active, Self.enabled, e.deltaX > 0 else { return }
        let p = NSEvent.mouseLocation
        guard let s = NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) || (p.x >= $0.frame.maxX - 1 && p.x <= $0.frame.maxX && p.y >= $0.frame.minY && p.y <= $0.frame.maxY) }),
              p.x >= s.frame.maxX - 1.5 else { push = 0; return }
        // Only an outer edge: no other screen continues to the right at this height.
        if NSScreen.screens.contains(where: { $0 != s && $0.frame.minX >= s.frame.maxX - 1 && p.y >= $0.frame.minY && p.y <= $0.frame.maxY }) { return }
        let now = Date()
        if now.timeIntervalSince(returnedAt) < 0.7 { return }
        if now.timeIntervalSince(pushAt) > 0.2 { push = 0; pushFrom = now }   // the push must be continuous
        pushAt = now; push += e.deltaX
        glow.pushing(push / 130, on: s)
        // Get ready while the push goes on (ask the phone, plug in the USB mouse), so the crossing itself doesn't wait.
        if push > 40 && !armed && now > blockedUntil { arm(screen: s) }
        if push > 90 { startMouse() }
        // A deliberate push, not a pointer that just reached the edge or a quick flick past it.
        guard push > 130, now.timeIntervalSince(pushFrom) > 0.25 else { return }
        push = 0
        if !armed { glow.off() }
        guard armed else { return }
        start(screen: s, y: (s.frame.maxY - p.y) / s.frame.height)
    }
    private var blockedUntil = Date.distantPast

    /// Asks the phone (its screen size as shown now) and, on the cable, plugs in the USB mouse; nothing is taken yet.
    private func arm(screen s: NSScreen) {
        guard !active, !armed else { return }
        guard canStart() else { blockedUntil = Date().addingTimeInterval(3); return }
        armed = true; phoneReady = false; screen = s
        linger?.cancel(); linger = nil
        asking = true
        send(["t": "uc", "on": 2])
        mouseState = .none
        disarmTimer?.invalidate()
        disarmTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.armed, !self.active, !self.want else { return }
            if Date().timeIntervalSince(self.pushAt) > 0.3 { self.glow.off() }      // the push stopped short: the strip goes out
            guard Date().timeIntervalSince(self.pushAt) > 1.5 else { return }
            self.disarm()        // the push stopped short: unplug the mouse again
        }
    }

    /// On the cable: plug in the USB mouse (off the main thread). Never holds up the drawn pointer for long.
    private func startMouse() {
        guard armed, mouseState == .none else { return }
        guard let hid, cablePhone() else { mouseState = .failed; return }
        mouseState = .starting
        hid.mouseStartAsync { [weak self] ok in
            guard let self else { return }
            // Given up meanwhile, or the handoff went ahead with the drawn pointer: unplug it again.
            guard self.armed, !(self.active && !self.usbMouse) else { if ok { hid.mouseStop() }; if !self.active { self.mouseState = .none }; return }
            self.mouseState = ok ? .ready : .failed
            self.tryEngage()
        }
    }

    private func disarm() {
        disarmTimer?.invalidate(); disarmTimer = nil
        guard armed else { return }
        armed = false; asking = false; phoneReady = false; want = false
        glow.off()
        if mouseState == .ready && !active { lingerMouse() }       // unplugged later, not now: the next push may come soon
        mouseState = .none
    }

    private func lingerMouse() {
        linger?.cancel()
        let l = DispatchWorkItem { [weak self] in
            guard let self, !self.active, !self.armed else { return }
            self.linger = nil; self.hid?.mouseStop()
        }
        linger = l
        DispatchQueue.main.asyncAfter(deadline: .now() + 120, execute: l)
    }

    /// Takes the pointer to the phone as soon as the phone has answered (and the USB mouse, if any, is in).
    func start(screen s: NSScreen? = NSScreen.main, y: CGFloat = 0.5) {
        guard !active, !want, let s else { return }
        if !armed { arm(screen: s) }
        guard armed else { return }
        want = true; entryY = y; screen = s
        startMouse()
        tryEngage()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            // The USB mouse is slow to come: go ahead with the drawn pointer rather than keep the pointer waiting.
            guard let self, self.want, !self.active, self.phoneReady, self.mouseState == .starting else { return }
            linkLog("universal control: USB mouse slow to start, drawing the pointer this time")
            self.engage(usb: false)
        }
        let t0 = Date(), isRetry = heldRetry
        heldRetry = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.want, !self.active else { return }
            linkLog("universal control: the phone did not answer, the pointer stays on the Mac")
            self.disarm()
            if isRetry { return }          // once: a second silence is the usual failure
            // 12-13 (P1.6): Android is holding Ferry back on the phone: once it answers again (within 3 min), and only
            // if the pointer is still pressed against that edge, cross again; otherwise the next push simply works.
            _ = self.heldBack?.whenReleased(startedAt: t0, what: "universal control") { [weak self] in
                guard let self, !self.active, !self.armed, self.pointerAtEdge(of: s) else { return }
                linkLog("universal control: the phone answers again and the pointer is still at the edge: crossing")
                self.heldRetry = true
                self.start(screen: s, y: y)
                self.heldRetry = false
            }
        }
    }

    /// 12-13: set by LinkController (HeldBackGate).
    var heldBack: HeldBackGate?
    private var heldRetry = false
    private func pointerAtEdge(of s: NSScreen) -> Bool {
        let p = NSEvent.mouseLocation
        return p.x >= s.frame.maxX - 2 && p.y >= s.frame.minY && p.y <= s.frame.maxY
    }

    private func tryEngage() {
        guard want, !active, phoneReady, mouseState != .starting else { return }
        engage(usb: mouseState == .ready)
    }

    private func engage(usb: Bool) {
        guard !active, screen != nil else { return }
        want = false; active = true
        disarmTimer?.invalidate(); disarmTimer = nil
        // Right at the phone's left edge, at the height it left the Mac: one screen carrying on into the next.
        px = 1; py = max(0, min(1, entryY)) * h; leftPush = 0; down = false; engagedAt = Date()
        usbMouse = usb
        guard startTap() else { active = false; disarm(); usbMouse = false; return }
        hideCursor(true)
        CGAssociateMouseAndMouseCursorPosition(0)
        wheelAcc = 0; heldDx = 0; heldDy = 0; oldX = 0; oldY = 0
        comp.reset(); comp.speedScale = AndroidPointerCurve.speedScale(gain: Double(gain))
        edgeSeen = false; edgeIn = false
        if usbMouse {
            // Android's pointer starts wherever it was: to the left edge first, where the phone's edge sensor says at what
            // height it is; then up or down to the Mac's height (calibrate()).
            send(["t": "uc", "on": 3])
            calibrating = !sensorSilent; calIter = 0; calSent = 0; calAt = Date()
            // To the left edge (10 full reports: more than any phone's width even without acceleration), and, when Ferry
            // knows where the pointer was left, to the right height in the same move.
            // To the left edge (Android stops it there, whatever its acceleration); the edge sensor then says at what
            // height, and Ferry moves it up or down at an even pace to the Mac's height. (The move waits for that first
            // report: Android still counts the fast push to the edge for a moment, and a move straight after it is sped
            // up far more.)
            hid?.mouse(dx: -127 * 10)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                // The sensor may have appeared after the pointer stopped at the edge: a nudge makes Android report it again.
                guard let self, self.calibrating, !self.edgeSeen else { return }
                self.hid?.mouse(dx: -8, dy: 1)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.calibrating, !self.edgeSeen else { return }
                if !self.edgeSeen {
                    self.sensorSilent = true
                    linkLog("universal control: no word from the phone's edge sensor, pointer left at its own height (not waiting for it again)")
                }
                self.endCalibration()
            }
            let at = engagedAt
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in    // never longer than this
                guard let self, self.engagedAt == at else { return }
                self.endCalibration()
            }
        } else {
            movePointer()
        }
        if let s = screen { glow.onPhone(nameNow(), on: s, at: entryY) }
        linkLog("universal control: on (\(usbMouse ? "Android's own pointer, USB mouse" : "drawn pointer"))")
    }

    /// One step towards the Mac's height, from where the edge sensor says the pointer is now.
    private func calibrate() {
        guard calibrating else { return }
        let now = Date()
        let err = (entryY - edgeY) * h
        // Learn how far Android really moved it (its own acceleration). A move that stopped against the top or bottom
        // only says "at least this much": aim higher next time.
        if calIter > 0 && abs(calSent) >= 40 {
            let g = (edgeY - calY0) * h / CGFloat(calSent)
            let clamped = edgeY <= 0.005 || edgeY >= 0.995
            if clamped { if g > gain { gain = min(20, g * 1.5) } }
            else if g > 0.3 && g < 20 { gain = g; gainTrusted = true; UserDefaults.standard.set(true, forKey: trustKey) }
            UserDefaults.standard.set(Double(gain), forKey: gainKey)
        }
        if abs(err) < h * 0.015 || calIter >= 4 { return endCalibration() }
        let units = Int((err / gain).rounded())
        guard units != 0 else { return endCalibration() }
        calSent = units; calY0 = edgeY; calIter += 1; calAt = now
        linkLog(String(format: "universal control: step %d from %.3f toward %.3f: %d units (%.2f px per unit)", calIter, edgeY, entryY, units, gain))
        hid?.mouseSteady(dy: units)
        if gainTrusted && calIter == 1 {
            // Hand the pointer back when the move is done (16 units every 8 ms); the next report checks the landing.
            let at = engagedAt
            verifyUntil = Date().addingTimeInterval(Double(abs(units)) / 16 * 0.008 + 0.35)
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(abs(units)) / 16 * 0.008 + 0.02) { [weak self] in
                guard let self, self.engagedAt == at else { return }
                self.endCalibration()
            }
        }
    }

    private func endCalibration() {
        guard calibrating else { return }
        calibrating = false; calWork?.cancel(); calWork = nil
        if edgeSeen { linkLog(String(format: "universal control: pointer at height %.2f (Mac %.2f) after %d steps, %.2f px per unit, %.0f ms", edgeY, entryY, calIter, gain, Date().timeIntervalSince(engagedAt) * 1000)) }
        // A step in off the edge sensor, so the first scroll or click lands on the app, not on the 2-pixel strip.
        if usbMouse { hid?.mouse(dx: 6); px += 6 * gain }
        if heldDx != 0 || heldDy != 0 { let x = heldDx, y = heldDy; heldDx = 0; heldDy = 0; move(x, y) }
    }

    func stop() {
        guard active else { return }
        active = false; calibrating = false
        if usbMouse {
            hid?.mouse(buttons: 0); usbMouse = false
            lingerMouse()
        } else if down { touch(2) }
        glow.off(); returnedAt = Date()
        armed = false; mouseState = .none; phoneReady = false; want = false
        down = false
        endScroll()
        if wheelEvents > 0 { linkLog("universal control: scrolling \(wheelEvents) events, \(Int(wheelRaw)) points, \(wheelSent) wheel notches sent"); wheelEvents = 0; wheelRaw = 0; wheelSent = 0 }
        send(["t": "uc", "on": 0])
        stopTap()
        if let s = screen {
            // Back on the Mac where it left, just inside the edge (CG coordinates start at the top of the main screen).
            let top = NSScreen.screens.first?.frame.maxY ?? s.frame.maxY
            let y = edgeSeen && edgeIn ? edgeY : py / h        // where Android's own pointer really is, when the phone says
            let nsY = s.frame.maxY - max(0, min(1, y)) * s.frame.height
            // 12-12 (owner: "the trackpad feels laggy"): after a warp macOS ignores the mouse for 0.25 s by default, so
            // every return from the phone stuck for a moment. No pause: the cursor moves on at once.
            CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0
            CGWarpMouseCursorPosition(CGPoint(x: s.frame.maxX - 8, y: top - nsY))
        }
        CGAssociateMouseAndMouseCursorPosition(1)
        hideCursor(false)
        linkLog("universal control: off")
    }

    // MARK: taking the mouse and keyboard (an event tap: needs Accessibility, which the phone-screen window already asks for)

    private func startTap() -> Bool {
        guard AXIsProcessTrusted() else {
            linkLog("universal control: needs Accessibility permission for Ferry")
            AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
            return false
        }
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
                                    .rightMouseDragged, .otherMouseDown, .otherMouseUp, .scrollWheel, .keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
                                        callback: { _, type, ev, info in
                                            guard let info else { return Unmanaged.passUnretained(ev) }
                                            let me = Unmanaged<UniversalControl>.fromOpaque(info).takeUnretainedValue()
                                            return me.handle(type, ev)
                                        }, userInfo: me) else {
            linkLog("universal control: could not take the mouse (event tap refused)")
            return false
        }
        tap = t
        tapSource = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    private func stopTap() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        if let src = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
        tap = nil; tapSource = nil
    }

    /// Every mouse and key event while on the phone: sent there, kept from the Mac.
    private func handle(_ type: CGEventType, _ ev: CGEvent) -> Unmanaged<CGEvent>? {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return Unmanaged.passUnretained(ev)
        default: break
        }
        guard active else { return Unmanaged.passUnretained(ev) }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged:
            // 12-13: the double field, in case macOS carries a fraction of a point there (a synthetic event stores whole
            // points, so this is not shown to matter); move() keeps what is below a whole mouse unit for the next move.
            move(CGFloat(ev.getDoubleValueField(.mouseEventDeltaX)), CGFloat(ev.getDoubleValueField(.mouseEventDeltaY)))
        case .leftMouseDown: mouseDown()
        case .leftMouseUp: mouseUp()
        case .rightMouseDown: rightClick()
        case .scrollWheel: scrolls += 1; if let e = NSEvent(cgEvent: ev) { scrolled(e) }
        case .keyDown:
            keys += 1
            let f = ev.flags
            // ⌃⌥F (Ferry's menu key) brings the pointer back to the Mac.
            if f.contains(.maskControl) && f.contains(.maskAlternate) && ev.getIntegerValueField(.keyboardEventKeycode) == 3 {
                DispatchQueue.main.async { [weak self] in self?.stop() }
            } else if let e = NSEvent(cgEvent: ev) { key(e) }
        default: break
        }
        return nil
    }

    /// Hides the Mac's pointer while Ferry is not the app in front (a long-standing window-server setting that apps such as
    /// Barrier use for the same job).
    private func hideCursor(_ hide: Bool) {
        typealias Conn = @convention(c) () -> Int32
        typealias SetProp = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        if let h = dlopen(nil, RTLD_NOW), let c = dlsym(h, "_CGSDefaultConnection"), let sp = dlsym(h, "CGSSetConnectionProperty") {
            let conn = unsafeBitCast(c, to: Conn.self)()
            _ = unsafeBitCast(sp, to: SetProp.self)(conn, conn, "SetsCursorInBackground" as CFString, hide ? kCFBooleanTrue : kCFBooleanFalse)
        }
        if hide { CGDisplayHideCursor(CGMainDisplayID()) } else { CGDisplayShowCursor(CGMainDisplayID()) }
    }

    // MARK: input while on the phone

    /// Mac points → phone pixels: about the phone's width for a comfortable sweep of the trackpad.
    private var scale: CGFloat { max(1.2, w / 480) }

    
    /// Also the test hook's way in: dx, dy in Mac points.
    func move(_ dx: CGFloat, _ dy: CGFloat) {
        moves += 1
        if calibrating { heldDx += dx; heldDy += dy; return }      // a moment while Android's pointer is put at the right height
        let nx = px + dx * scale
        let settled = Date().timeIntervalSince(engagedAt) > 0.6
        if usbMouse && edgeSeen {
            // The phone feels its pointer at the left edge: a short push on past it (about 45 Mac points) comes back.
            if edgeIn && dx < 0 && !down {
                leftPush += -dx
                if leftPush > 45 && settled { return stop() }
            } else if dx > 0.5 { leftPush = 0 }
        } else if nx < 0 && !down {
            // Back to the Mac: a short push past the phone's left edge (about 50 Mac points), not in the first moment.
            leftPush += -nx
            if leftPush > 110 && settled { return stop() }
        } else if nx > 2 { leftPush = 0 }
        if usbMouse && Self.androidCurveOff {
            // The mapping before 12-13 (defaults write … ucAndroidCurveOff -bool YES): 1.6 units a point, Android's speed-up on top.
            oldX += dx * 1.6; oldY += dy * 1.6
            let ix = Int(oldX.rounded(.towardZero)), iy = Int(oldY.rounded(.towardZero))
            oldX -= CGFloat(ix); oldY -= CGFloat(iy)
            if ix != 0 || iy != 0 { hid?.mouse(dx: ix, dy: iy) }
            px = max(0, min(w - 1, px + CGFloat(ix) * gain)); py = max(0, min(h - 1, py + CGFloat(iy) * gain))
            if nx < 0 && px > 0 { px = 0 }
            return
        }
        if usbMouse {
            // 12-13 (owner: the Android cursor "does not work the way our trackpad has been curated"): the Mac's motion was
            // sent as 1.6 units a point and Android sped it up again (2.3 to 8 px a unit, faster the faster you go), so
            // slow moves crept, fast ones flew, and Ferry's idea of where the pointer was drifted. Now the pointer goes the
            // same phone pixels per Mac point as the drawn one (the Mac's own curve only), and Ferry sends the units that
            // Android's curve turns into those pixels (AndroidPointerCurve), the remainder kept for the next move.
            let ddx = Double(dx * scale), ddy = Double(dy * scale)
            let u = comp.units(dx: ddx, dy: ddy, now: CACurrentMediaTime())
            if u.x != 0 || u.y != 0 { hid?.mouse(dx: u.x, dy: u.y) }
            // Ferry's own estimate of where the pointer is (the edge sensor corrects it at the left edge).
            px = max(0, min(w - 1, px + CGFloat(ddx))); py = max(0, min(h - 1, py + CGFloat(ddy)))
            if nx < 0 && px > 0 { px = 0 }
            return
        }
        px = max(0, min(w - 1, nx)); py = max(0, min(h - 1, py + dy * scale))
        movePointer()
        if down { touch(1) }
    }

    /// Test hook: wheel notches straight to the USB mouse.
    func testWheel(_ n: Int) {
        guard usbMouse else { return linkLog("test: no USB mouse") }
        wheelSent += abs(n); hid?.mouse(wheel: n)
        linkLog("test: \(n) wheel notches sent to the USB mouse")
    }

    /// The cable stopped taking mouse reports: carry on with the drawn pointer.
    private func mouseLost() {
        guard active, usbMouse else { return }
        usbMouse = false; down = false; calibrating = false
        linkLog("universal control: USB mouse lost, drawing the pointer instead")
        movePointer()
    }

    /// 12-13: the first move goes at once (it used to wait 12 ms every time, so the pointer always trailed the hand);
    /// moves within 8 ms of the last one sent are merged into the next (up to 120 a second, a ProMotion Mac's rate).
    private func movePointer() {
        guard !pending else { return }
        let wait = pointerSentAt + 0.008 - CACurrentMediaTime()
        if wait <= 0 { sendPointer(); return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.pending = false                      // always: a stop in between used to leave it set, and the phone never saw the pointer again
            guard self.active else { return }
            self.sendPointer()
        }
    }

    private func sendPointer() {
        pointerSentAt = CACurrentMediaTime()
        send(["t": "uc", "on": 1, "x": Double(px / w), "y": Double(py / h)])
    }

    private func touch(_ a: Int, at p: CGPoint? = nil) {
        let q = p ?? CGPoint(x: px, y: py)
        send(["t": "in_touch", "a": a, "x": Double(max(0, min(1, q.x / w))), "y": Double(max(0, min(1, q.y / h)))])
    }

    func mouseDown() { endScroll(); down = true; if usbMouse { hid?.mouse(buttons: 1) } else { touch(0) } }
    func mouseUp() { guard down else { return }; down = false; if usbMouse { hid?.mouse(buttons: 0) } else { touch(2) } }
    func rightClick() {
        if usbMouse { hid?.mouse(buttons: 2); hid?.mouse(buttons: 0); return }      // Android's own right click (Back, or a menu)
        send(["t": "in_key", "k": "back"])
    }

    /// Two fingers on the trackpad are one finger on the phone, as in the Phone Screen window: down where the pointer is,
    /// moving with your fingers in every direction. 12-12 (owner, CMF): it was a USB mouse wheel, so sideways swipes did
    /// nothing or turned home-screen pages the wrong way. 12-13 (owner: "it does not work the way our trackpad has been
    /// curated"): macOS's own scrolling now, as in the Phone Screen window (ScrollFinger): its direction setting, and its
    /// momentum carried by the finger, which stops when your fingers touch the trackpad again.
    /// A real mouse wheel (no phases) still turns the USB wheel on the cable, or makes short drags.
    func scrolled(_ e: NSEvent) {
        let trackpad = e.hasPreciseScrollingDeltas
        if !trackpad && usbMouse && !dragScroll {
            wheelAcc += e.scrollingDeltaY
            let n = Int(wheelAcc.rounded(.towardZero))
            wheelEvents += 1; wheelRaw += e.scrollingDeltaY
            if n != 0 { wheelAcc -= CGFloat(n); wheelSent += abs(n); hid?.mouse(wheel: n) }
            checkWheel(abs(e.scrollingDeltaY * 20))
            return
        }
        guard !down else { return }
        wheelEvents += 1; wheelRaw += e.scrollingDeltaY
        let k = Double(trackpad ? Self.dragScale(w: w, h: h) : 24)
        lastScroll = "precise=\(trackpad) dx=\(e.scrollingDeltaX) dy=\(e.scrollingDeltaY) momentum=\(e.momentumPhase.rawValue) at=\(Int(scrollFinger.finger?.y ?? -1))"
        // Put down well inside the screen: a drag from an edge would be Back or the notification shade (and on the cable
        // the pointer's place is only Ferry's estimate). It may travel almost to the edges.
        let W = Double(w), H = Double(h)
        scrollFinger.start = .init(minX: W * 0.15, minY: H * 0.2, maxX: W * 0.85, maxY: H * 0.8)
        scrollFinger.travel = .init(minX: 1, minY: 1, maxX: W - 2, maxY: H - 2)
        let acts = scrollFinger.event(phase: .init(e.phase), momentum: .init(e.momentumPhase),
                                      dx: Double(e.scrollingDeltaX) * k, dy: Double(e.scrollingDeltaY) * k, precise: trackpad,
                                      anchor: (Double(px), Double(py)), now: CACurrentMediaTime())
        play(acts)
    }

    private func play(_ acts: [ScrollFinger.Act]) {
        for a in acts {
            switch a {
            case let .down(x, y): touch(0, at: CGPoint(x: x, y: y))
            case let .move(x, y): touch(1, at: CGPoint(x: x, y: y))
            case let .up(x, y): touch(2, at: CGPoint(x: x, y: y))
            }
        }
        scrollEnd?.invalidate(); scrollEnd = nil
        if let d = scrollFinger.deadline {
            scrollEnd = Timer.scheduledTimer(withTimeInterval: max(0, d - CACurrentMediaTime()), repeats: false) { [weak self] _ in
                guard let self else { return }
                self.play(self.scrollFinger.tick(now: CACurrentMediaTime()))
            }
        }
    }

    /// Phone pixels per Mac scroll point: about the same distance on the phone's glass as the fingers moved, the way the
    /// Phone Screen window feels (a phone ~2.7 px per point there). Scales with the phone's short side, rotation included.
    static func dragScale(w: CGFloat, h: CGFloat) -> CGFloat { max(1.5, min(4, min(w, h) / 400)) }

    /// Some phones ignore a USB wheel. Two real scrolls (60+ points each) that move nothing on the phone: drag instead, from then on.
    private func checkWheel(_ points: CGFloat) {
        guard !wheelWorks else { return }
        wheelProbe += Int(points)
        guard wheelCheck == nil else { return }
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.wheelCheck = nil
            let notches = self.wheelProbe; self.wheelProbe = 0
            guard !self.wheelWorks, notches >= 60, self.active else { return }
            self.wheelFails += 1
            if self.wheelFails >= 2 {
                self.dragScroll = true
                linkLog("universal control: the phone did not scroll with the mouse wheel, scrolling by dragging instead")
            }
        }
        wheelCheck = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: w)
    }

    private func endScroll() { play(scrollFinger.cancel()) }

    func key(_ e: NSEvent) {
        let keys: [UInt16: String] = [
            51: "backspace", 117: "delete", 36: "enter", 76: "enter", 53: "back",
            48: "tab", 115: "home_key", 119: "end_key", 116: "pageup", 121: "pagedown",
            123: "left", 124: "right", 125: "down", 126: "up",
        ]
        if e.modifierFlags.contains(.command) {
            let c = e.charactersIgnoringModifiers ?? ""
            if let k = ["v": "paste", "c": "copy", "x": "cut", "a": "selectall", "h": "home", "[": "back"][c] { send(["t": "in_key", "k": k]) }
            return
        }
        if let k = keys[e.keyCode] { send(["t": "in_key", "k": k]); return }
        if let s = e.characters, !s.isEmpty, s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
            typed += 1
            send(["t": "in_text", "s": s])
        }
    }
}

