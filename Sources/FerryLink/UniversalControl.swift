import AppKit
import LinkCore

/// Universal Control: push the Mac's pointer past the right edge of the screen and it carries on, on the phone.
/// The Mac's own cursor is frozen and hidden, and an event tap takes the mouse
/// and keyboard: moves draw a pointer on the phone, clicks and drags touch there, scrolling drags, typing goes into
/// the focused field. Move back past the phone's left edge to come back. Works over Wi-Fi and the cable alike, through
/// the phone's control service (the same path the phone-screen window uses without USB control).
/// Ways back: past the phone's left edge, ⌃⌥F, or the link dropping.
/// It starts only on a deliberate push (held against the edge for 0.3 s and 160 points), and only after the phone answers:
/// the Mac's pointer is never frozen while waiting, and stays on the Mac if the phone is slow or busy.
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
    private var scrollAt: CGPoint?, scrollEnd: Timer?
    private var pending = false
    /// On the cable: a USB mouse plugged into the phone, so Android shows its own pointer and takes real clicks.
    /// Otherwise (Wi-Fi, or a phone that refuses it) Ferry draws the pointer and taps for you.
    var hid: UsbHid? { didSet { hid?.onMouseLost = { [weak self] in self?.mouseLost() } } }
    private(set) var usbMouse = false
    private var fx: CGFloat = 0, fy: CGFloat = 0, wheelAcc: CGFloat = 0

    var canStartNow: Bool { canStart() }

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

    /// The phone answered: its screen size as shown now (rotation included).
    func phoneState(_ m: [String: Any]) {
        let wasAsking = asking; asking = false
        if m["ok"] as? Bool == false {
            linkLog("universal control: phone control service is off")
            if active { stop() }
            return
        }
        if let a = m["w"] as? Int, let b = m["h"] as? Int, a > 0, b > 0 {
            let fx = px / w, fy = py / h
            w = CGFloat(a); h = CGFloat(b); px = fx * w; py = fy * h
        }
        if wasAsking { engage() }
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
        if now.timeIntervalSince(pushAt) > 0.2 { push = 0; pushFrom = now }   // the push must be continuous
        pushAt = now; push += e.deltaX
        // A deliberate push, not a pointer that just reached the edge or a quick flick past it.
        guard push > 160, now.timeIntervalSince(pushFrom) > 0.3 else { return }
        push = 0
        guard canStart() else { return }
        start(screen: s, y: (s.frame.maxY - p.y) / s.frame.height)
    }

    /// Asks the phone first (its screen size as shown now); the Mac's pointer is taken only once it answers.
    func start(screen s: NSScreen? = NSScreen.main, y: CGFloat = 0.5) {
        guard !active, !asking, let s else { return }
        asking = true; screen = s; entryY = y
        send(["t": "uc", "on": 2])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.asking else { return }
            self.asking = false
            linkLog("universal control: the phone did not answer, the pointer stays on the Mac")
        }
    }

    private func engage() {
        guard !active, screen != nil else { return }
        active = true
        // A little way in, so the pointer is plainly on the phone and a small wobble back doesn't end it.
        px = w * 0.08; py = max(0, min(1, entryY)) * h; leftPush = 0; down = false; engagedAt = Date()
        usbMouse = hid?.mouseStart() ?? false
        guard startTap() else { active = false; if usbMouse { hid?.mouseStop(); usbMouse = false }; return }
        hideCursor(true)
        CGAssociateMouseAndMouseCursorPosition(0)
        fx = 0; fy = 0; wheelAcc = 0
        if usbMouse {
            // Android's pointer starts wherever it was: push it to the left edge, then a little way in, so Ferry knows where it is.
            hid?.mouse(dx: -127 * 24)
            hid?.mouse(dx: Int(px))
        } else {
            movePointer()
        }
        linkLog("universal control: on (\(usbMouse ? "Android's own pointer, USB mouse" : "drawn pointer"))")
    }

    func stop() {
        guard active else { return }
        active = false
        if usbMouse {
            hid?.mouse(buttons: 0)
            hid?.mouseStop(); usbMouse = false
        } else if down { touch(2) }
        down = false
        endScroll()
        send(["t": "uc", "on": 0])
        stopTap()
        CGAssociateMouseAndMouseCursorPosition(1)
        if let s = screen {
            // Back on the Mac where it left, just inside the edge (CG coordinates start at the top of the main screen).
            let top = NSScreen.screens.first?.frame.maxY ?? s.frame.maxY
            let nsY = s.frame.maxY - max(0, min(1, py / h)) * s.frame.height
            CGWarpMouseCursorPosition(CGPoint(x: s.frame.maxX - 24, y: top - nsY))
        }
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
            move(CGFloat(ev.getIntegerValueField(.mouseEventDeltaX)), CGFloat(ev.getIntegerValueField(.mouseEventDeltaY)))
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
            _ = unsafeBitCast(sp, to: SetProp.self)(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        }
        if hide { CGDisplayHideCursor(CGMainDisplayID()) } else { CGDisplayShowCursor(CGMainDisplayID()) }
    }

    // MARK: input while on the phone

    /// Mac points → phone pixels: about the phone's width for a comfortable sweep of the trackpad.
    private var scale: CGFloat { max(1.2, w / 480) }

    
    /// Also the test hook's way in: dx, dy in Mac points.
    func move(_ dx: CGFloat, _ dy: CGFloat) {
        moves += 1
        let nx = px + dx * scale
        if nx < 0 && !down {
            // Back to the Mac: a real push past the phone's left edge (about 70 Mac points), not in the first moment.
            leftPush += -nx
            if leftPush > 160 && Date().timeIntervalSince(engagedAt) > 0.8 { return stop() }
        } else if nx > 2 { leftPush = 0 }
        if usbMouse {
            // Whole units to the phone, the remainder kept. Ferry's own estimate of where the pointer is decides the way back.
            fx += dx * usbScale; fy += dy * usbScale
            let ix = Int(fx.rounded(.towardZero)), iy = Int(fy.rounded(.towardZero))
            fx -= CGFloat(ix); fy -= CGFloat(iy)
            if ix != 0 || iy != 0 { hid?.mouse(dx: ix, dy: iy) }
            px = max(0, min(w - 1, px + CGFloat(ix))); py = max(0, min(h - 1, py + CGFloat(iy)))
            if nx < 0 && px > 0 { px = 0 }
            return
        }
        px = max(0, min(w - 1, nx)); py = max(0, min(h - 1, py + dy * scale))
        movePointer()
        if down { touch(1) }
    }

    /// Mac points → mouse units (Android then applies its own pointer speed and acceleration).
    private let usbScale: CGFloat = 1.6

    /// The cable stopped taking mouse reports: carry on with the drawn pointer.
    private func mouseLost() {
        guard active, usbMouse else { return }
        usbMouse = false; down = false
        linkLog("universal control: USB mouse lost, drawing the pointer instead")
        movePointer()
    }

    private func movePointer() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.012) { [weak self] in      // at most ~80 updates a second
            guard let self else { return }
            self.pending = false                      // always: a stop in between used to leave it set, and the phone never saw the pointer again
            guard self.active else { return }
            self.send(["t": "uc", "on": 1, "x": Double(self.px / self.w), "y": Double(self.py / self.h)])
        }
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

    /// Scrolling drags a finger from the pointer, the content following it (as on the trackpad).
    func scrolled(_ e: NSEvent) {
        if usbMouse {
            // The wheel: a notch per ~20 points of a trackpad swipe, or per line of a mouse wheel, in the direction the content moves.
            wheelAcc += e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 20 : e.scrollingDeltaY
            let n = Int(wheelAcc.rounded(.towardZero))
            if n != 0 { wheelAcc -= CGFloat(n); hid?.mouse(wheel: n) }
            return
        }
        guard !down else { return }
        let k: CGFloat = e.hasPreciseScrollingDeltas ? 2.2 : 24
        lastScroll = "precise=\(e.hasPreciseScrollingDeltas) dy=\(e.scrollingDeltaY) at=\(Int(scrollAt?.y ?? -1))"
        if scrollAt == nil { scrollAt = CGPoint(x: px, y: py); touch(0, at: scrollAt) }
        guard var p = scrollAt else { return }
        p.x = max(1, min(w - 2, p.x + e.scrollingDeltaX * k)); p.y = max(1, min(h - 2, p.y + e.scrollingDeltaY * k))
        scrollAt = p
        touch(1, at: p)
        scrollEnd?.invalidate()
        scrollEnd = Timer.scheduledTimer(withTimeInterval: e.hasPreciseScrollingDeltas ? 0.12 : 0.15, repeats: false) { [weak self] _ in self?.endScroll() }
    }
    private func endScroll() {
        scrollEnd?.invalidate(); scrollEnd = nil
        if let p = scrollAt { scrollAt = nil; touch(2, at: p) }
    }

    func key(_ e: NSEvent) {
        let keys: [UInt16: String] = [51: "backspace", 117: "delete", 36: "enter", 76: "enter", 53: "back", 123: "left", 124: "right"]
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

