import AppKit
import AVFoundation
import CoreMedia
import LinkCore

/// H.264 Annex B (what Android's MediaCodec emits) → CMSampleBuffers for AVSampleBufferDisplayLayer, which decodes in hardware.
final class H264Feed {
    private(set) var format: CMVideoFormatDescription?
    var size: CGSize {
        guard let f = format else { return .zero }
        let d = CMVideoFormatDescriptionGetDimensions(f); return CGSize(width: Int(d.width), height: Int(d.height))
    }

    static func nals(_ d: Data) -> [Data] {
        var out: [Data] = []
        let b = [UInt8](d)
        var i = 0, start = -1
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 { out.append(trim(b, start, i)) }
                i += 3; start = i
            } else { i += 1 }
        }
        if start >= 0, start < b.count { out.append(trim(b, start, b.count)) }
        return out.filter { !$0.isEmpty }
    }

    private static func trim(_ b: [UInt8], _ s: Int, _ e: Int) -> Data {
        var e = e
        while e > s, b[e - 1] == 0 { e -= 1 }      // the zero of a following 4-byte start code
        return Data(b[s..<e])
    }

    /// Returns true when the frame carried a new stream header (SPS + PPS).
    @discardableResult
    func header(_ d: Data) -> Bool {
        let units = Self.nals(d)
        guard let sps = units.first(where: { ($0.first ?? 0) & 0x1F == 7 }),
              let pps = units.first(where: { ($0.first ?? 0) & 0x1F == 8 }) else { return false }
        var fmt: CMFormatDescription?
        let st = sps.withUnsafeBytes { s in pps.withUnsafeBytes { p -> OSStatus in
            let ptrs = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
            let sizes = [sps.count, pps.count]
            return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: ptrs,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
        } }
        guard st == noErr, let fmt else { linkLog("mirror: bad stream header (\(st))"); return false }
        format = fmt
        return true
    }

    func sample(_ d: Data) -> CMSampleBuffer? {
        guard let format else { return nil }
        var avcc = Data()
        for n in Self.nals(d) {
            let t = (n.first ?? 0) & 0x1F
            if t == 7 || t == 8 || t == 9 { continue }      // headers live in the format; AUDs are not needed
            var len = UInt32(n.count).bigEndian
            avcc.append(Data(bytes: &len, count: 4)); avcc.append(n)
        }
        guard !avcc.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil,
                customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr, let block,
              avcc.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }) == noErr
        else { return nil }
        var sb: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
                sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr,
              let sb else { return nil }
        if let a = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true), CFArrayGetCount(a) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(a, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sb
    }
}

/// The phone's screen in a Mac window. Click, drag, scroll and type to use the phone (over USB, see UsbHid).
final class MirrorWindowController: NSWindowController, NSWindowDelegate {
    let view = MirrorView()
    let feed = H264Feed()
    let hid: UsbHid
    private let send: ([String: Any]) -> Void
    private let onClosed: () -> Void
    private var rotation = 0              // Android Surface.ROTATION_* of the frames being shown
    private var needKey = true
    private var lastKeyAsk = Date.distantPast
    private var phoneState = "Connecting…"
    private var touching = false
    private var scrollPoint: CGPoint?
    private var scrollStart: CGPoint = .zero
    private var scrollEnd: Timer?
    private var keysDown: [UInt8] = []
    private var hidTimer: Timer?
    private(set) var framesShown = 0
    var snapshotPath: String?
    private(set) var framesDropped = 0

    init(phoneName: String, hid: UsbHid, send: @escaping ([String: Any]) -> Void, onClosed: @escaping () -> Void) {
        self.hid = hid; self.send = send; self.onClosed = onClosed
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let h = (screen.height * 0.8).rounded(), w = (h * 1080 / 2376).rounded()
        let win = NSWindow(contentRect: NSRect(x: screen.midX - w / 2, y: screen.midY - h / 2, width: w, height: h),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        win.title = phoneName
        win.contentView = view
        win.backgroundColor = .black
        win.contentAspectRatio = NSSize(width: w, height: h)
        win.isReleasedWhenClosed = false
        win.setFrameAutosaveName("FerryMirror")
        super.init(window: win)
        win.delegate = self
        view.ctl = self
        addButtons(win)
        hid.onAvailability = { [weak self] _ in self?.updateSubtitle() }
        hidTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            if !self.usbHidAllowed() { if self.hid.available { self.hid.stop() }; return }
            if !self.hid.available { self.hid.ensure() }
        }
        if usbHidAllowed() { hid.ensure() }
        updateSubtitle()
    }
    required init?(coder: NSCoder) { nil }

    private func addButtons(_ win: NSWindow) {
        let stack = NSStackView()
        stack.orientation = .horizontal; stack.spacing = 2
        for (symbol, tip, sel) in [("chevron.backward", "Back (or right-click, or Esc)", #selector(back)),
                                   ("circle", "Home", #selector(home)),
                                   ("square.on.square", "Previous app (Alt+Tab)", #selector(recents))] {
            let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: tip)!, target: self, action: sel)
            b.bezelStyle = .texturedRounded; b.isBordered = false; b.toolTip = tip
            b.widthAnchor.constraint(equalToConstant: 26).isActive = true
            stack.addArrangedSubview(b)
        }
        let acc = NSTitlebarAccessoryViewController()
        stack.frame = NSRect(x: 0, y: 0, width: 90, height: 28)
        acc.view = stack
        acc.layoutAttribute = .trailing
        win.addTitlebarAccessoryViewController(acc)
    }

    @objc func back() { if useAir { airKey("back"); return }; if useAdb { if let sc = fast { sc.back() } else { adb?.key(4) } } else { hid.button(0x224) } }
    @objc func home() { if useAir { airKey("home"); return }; if useAdb { adbPress(3) } else { hid.button(0x223) } }
    private func adbPress(_ code: Int) {
        if let sc = fast { sc.key(androidKeycode: code, down: true); sc.key(androidKeycode: code, down: false) } else { adb?.key(code) }
    }

    // MARK: Wi-Fi control (adb), used when no USB cable gives HID control

    /// Set by LinkController after "Control Phone over Wi-Fi" connects; adbSize is the display size in its natural orientation.
    var adb: AdbControl? { didSet { updateSubtitle() } }
    var adbSize: (Int, Int)?
    /// scrcpy's server over the same adb connection: real-time input instead of one \`input\` process per event.
    var scrcpy: ScrcpyControl? { didSet { updateSubtitle() } }
    /// Prompt-free mirror: scrcpy streams the screen and takes input. Touches are in picture coordinates.
    var direct: ScrcpyControl? {
        didSet {
            if let d = direct {
                hidTimer?.invalidate(); hidTimer = nil; hid.stop(); rotation = 0; phoneState = "Live"
                // Like iPhone Mirroring: the phone's own screen stays dark while you use it from the Mac.
                if UserDefaults.standard.object(forKey: "mirrorScreenOff") as? Bool ?? true { d.setDisplayPower(false) }
            }
            updateSubtitle()
        }
    }
    private var fast: ScrcpyControl? {
        if let d = direct, d.isRunning { return d }
        return scrcpy?.isRunning == true ? scrcpy : nil
    }
    private var lastAdbMove = Date.distantPast
    /// Wi-Fi control through the phone's accessibility service; used when there is no cable and no adb.
    var airControl = false { didSet { updateSubtitle() } }
    /// USB touch/keyboard (AOA2 HID) is only a fallback for when the phone's control service is off: registering it
    /// has wedged a phone's USB port (adb gone, cable link dropped), and the control service works on every Android.
    var usbHidAllowed: () -> Bool = { false }
    /// The phone runs a Ferry without Wi-Fi control: say so instead of silently ignoring clicks.
    var phoneAppOld = false { didSet { updateSubtitle() } }
    private var useAir: Bool { direct == nil && !hid.available && airControl && fast == nil }

    /// Natural-orientation point → 0...1 of the picture as shown now (the phone's current rotation).
    private func shownPoint(_ p: CGPoint) -> (Double, Double) {
        switch rotation {
        case 1: return (p.y, 1 - p.x)
        case 2: return (1 - p.x, 1 - p.y)
        case 3: return (1 - p.y, p.x)
        default: return (p.x, p.y)
        }
    }
    private func airKey(_ k: String) { send(["t": "in_key", "k": k]) }
    private var useAdb: Bool { direct != nil || (!hid.available && adb?.isConnected == true && adbSize != nil) }

    /// One touch API for both transports. p is in the phone's natural orientation (0...1).
    private func touch(_ down: Bool, _ p: CGPoint, move: Bool = false) {
        if let d = direct {
            let s = feed.size
            guard s.width > 0, s.height > 0 else { return }
            let w = Int(s.width), h = Int(s.height)
            return d.touch(action: !down ? .up : (move ? .move : .down), x: Int(p.x * Double(w - 1)), y: Int(p.y * Double(h - 1)), screenW: w, screenH: h)
        }
        if useAir {
            let (x, y) = shownPoint(p)
            send(["t": "in_touch", "a": !down ? 2 : (move ? 1 : 0), "x": x, "y": y])
            return
        }
        guard useAdb, let (w, h) = adbSize, let adb else { return hid.touch(down, p.x, p.y, move: move) }
        if move && down && fast == nil {                           // each adb input event costs a process on the phone: cap the rate
            guard Date().timeIntervalSince(lastAdbMove) > 0.04 else { return }
            lastAdbMove = Date()
        }
        // adb input takes pixels in the current orientation: undo the natural mapping.
        let (vx, vy): (Double, Double)
        switch rotation {
        case 1: (vx, vy) = (p.y, 1 - p.x)
        case 2: (vx, vy) = (1 - p.x, 1 - p.y)
        case 3: (vx, vy) = (1 - p.y, p.x)
        default: (vx, vy) = (p.x, p.y)
        }
        let (cw, ch) = rotation % 2 == 1 ? (h, w) : (w, h)
        let x = Int(vx * Double(cw - 1)), y = Int(vy * Double(ch - 1))
        if let sc = fast { return sc.touch(action: !down ? .up : (move ? .move : .down), x: x, y: y, screenW: cw, screenH: ch) }
        adb.touch(down: down, x: x, y: y, move: move && down)
    }

    /// Test hook: a tap at picture coordinates through the adb path.
    func testAdbTap(_ vx: Double, _ vy: Double) {
        guard let adb, let (w, h) = adbSize else { return linkLog("adb tap: not connected") }
        let (cw, ch) = rotation % 2 == 1 ? (h, w) : (w, h)
        let x = Int(vx * Double(cw - 1)), y = Int(vy * Double(ch - 1))
        if let sc = fast {
            sc.touch(action: .down, x: x, y: y, screenW: cw, screenH: ch)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { sc.touch(action: .up, x: x, y: y, screenW: cw, screenH: ch) }
        } else {
            adb.touch(down: true, x: x, y: y, move: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { adb.touch(down: false, x: x, y: y, move: false) }
        }
        linkLog("adb tap \(x),\(y) of \(cw)x\(ch) via \(fast != nil ? "scrcpy" : "input")")
    }

    /// Keyboard over adb: printable text goes as \`input text\`, a few editing keys as key events.
    private func adbKey(_ e: NSEvent) {
        guard adb != nil || direct != nil else { return }
        let codes: [UInt16: Int] = [51: 67, 117: 112, 36: 66, 76: 66, 53: 4, 48: 61, 123: 21, 124: 22, 125: 20, 126: 19]
        if e.modifierFlags.contains(.command) {
            if let c = ["v": 279, "c": 278, "x": 277][e.charactersIgnoringModifiers ?? ""] { adbPress(c) }
            return
        }
        if let k = codes[e.keyCode] { adbPress(k); return }
        if let s = e.characters, !s.isEmpty, s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
            if let sc = fast { sc.text(s) } else { adb?.text(s) }
        }
    }
    /// Typing over Wi-Fi: text goes into the focused field on the phone; editing keys and ⌘ shortcuts map to actions.
    private func airTyping(_ e: NSEvent) {
        let keys: [UInt16: String] = [51: "backspace", 117: "delete", 36: "enter", 76: "enter", 53: "back", 123: "left", 124: "right"]
        if e.modifierFlags.contains(.command) {
            if let k = ["v": "paste", "c": "copy", "x": "cut", "a": "selectall"][e.charactersIgnoringModifiers ?? ""] { airKey(k) }
            return
        }
        if let k = keys[e.keyCode] { airKey(k); return }
        if let s = e.characters, !s.isEmpty, s.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F }) {
            send(["t": "in_text", "s": s])
        }
    }
    /// realme's launcher ignores the HID app-switch key (KEY_APPSELECT reaches Android but does nothing), so send Alt+Tab.
    @objc func recents() {
        if useAir { airKey("recents"); return }
        if useAdb { adbPress(187); return }
        hid.keyboard(0x04, [0x2B])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.hid.keyboard(0, []) }
    }

    func show() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeFirstResponder(lockPanel != nil && phoneSecure ? pinField : view)
    }

    private func updateSubtitle() {
        let control = direct != nil || hid.available ? "Mouse and keyboard control the phone"
                    : airControl ? "Mouse and keyboard control the phone over Wi-Fi"
                    : adb?.isConnected == true ? (scrcpy?.isRunning == true ? "Controlling the phone over Wi-Fi" : "Controlling the phone over Wi-Fi (adb, slower)")
                    : phoneAppOld ? "Update Ferry on your phone to control it: open Ferry-0.3.0.apk in Files → Downloads"
                    : "To control it: on the phone turn on Accessibility → Ferry: use from Mac (one time)"
        window?.subtitle = phoneState + " · " + control
    }

    // MARK: locked phone

    /// Android shows the lock screen's keypad as black to any capture, so a locked phone gets a PIN box here instead:
    /// what you type goes (encrypted, over the link) to the phone, which presses those keys on its own keypad.
    private var lockPanel: NSVisualEffectView?
    var lockBoxShown: Bool { lockPanel != nil }
    private let pinField = NSSecureTextField()
    private let lockLabel = NSTextField(wrappingLabelWithString: "")
    private let lockButton = NSButton(title: "Unlock", target: nil, action: nil)
    private var phoneLocked = false, phoneSecure = true

    func lockState(_ m: [String: Any]) {
        phoneLocked = m["locked"] as? Bool ?? false
        phoneSecure = m["secure"] as? Bool ?? true
        showLockPanel(phoneLocked)
    }

    func unlockResult(_ m: [String: Any]) {
        pinField.isEnabled = true; lockButton.isEnabled = true
        if m["ok"] as? Bool == true { showLockPanel(false); return }
        lockLabel.stringValue = (m["why"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Still locked. Try again."
        window?.makeFirstResponder(pinField)
    }

    private func showLockPanel(_ show: Bool) {
        guard show else {
            lockPanel?.removeFromSuperview(); lockPanel = nil
            window?.makeFirstResponder(view)
            return
        }
        if lockPanel == nil {
            let p = NSVisualEffectView()
            p.material = .hudWindow; p.blendingMode = .withinWindow; p.state = .active
            p.wantsLayer = true; p.layer?.cornerRadius = 14
            p.translatesAutoresizingMaskIntoConstraints = false
            let icon = NSImageView(image: NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Locked")!)
            icon.symbolConfiguration = .init(pointSize: 26, weight: .regular)
            lockLabel.alignment = .center; lockLabel.textColor = .white
            pinField.placeholderString = "PIN or password"
            pinField.alignment = .center
            pinField.target = self; pinField.action = #selector(submitUnlock)
            pinField.widthAnchor.constraint(equalToConstant: 200).isActive = true
            lockButton.target = self; lockButton.action = #selector(submitUnlock)
            lockButton.keyEquivalent = "\r"; lockButton.bezelStyle = .rounded
            let st = NSStackView(views: [icon, lockLabel, pinField, lockButton])
            st.orientation = .vertical; st.spacing = 10; st.edgeInsets = NSEdgeInsets(top: 18, left: 18, bottom: 18, right: 18)
            st.translatesAutoresizingMaskIntoConstraints = false
            p.addSubview(st)
            NSLayoutConstraint.activate([st.leadingAnchor.constraint(equalTo: p.leadingAnchor), st.trailingAnchor.constraint(equalTo: p.trailingAnchor),
                                         st.topAnchor.constraint(equalTo: p.topAnchor), st.bottomAnchor.constraint(equalTo: p.bottomAnchor),
                                         lockLabel.widthAnchor.constraint(equalToConstant: 220)])
            view.addSubview(p)
            NSLayoutConstraint.activate([p.centerXAnchor.constraint(equalTo: view.centerXAnchor), p.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
            lockPanel = p
        }
        lockLabel.stringValue = phoneSecure ? "Your phone is locked. Type its PIN or password here." : "Your phone is locked."
        pinField.isHidden = !phoneSecure
        pinField.isEnabled = true; lockButton.isEnabled = true
        window?.makeFirstResponder(phoneSecure ? pinField : view)
    }

    @objc private func submitUnlock() {
        let code = pinField.stringValue
        guard !phoneSecure || !code.isEmpty else { return }
        pinField.stringValue = ""
        pinField.isEnabled = false; lockButton.isEnabled = false
        lockLabel.stringValue = "Unlocking…"
        send(["t": "unlock", "code": code])
    }

    // MARK: stream

    func phoneState(_ m: [String: Any]) {
        switch m["state"] as? String {
        case "needs_control": phoneState = "Turn on “Ferry: use from Mac” on the phone. Android switched it off; mirroring starts by itself after."
        case "asking": phoneState = airControl ? "Starting…" : "Allow sharing on your phone"
        case "on":
            phoneState = "Live"
            // Android stops sharing while the phone is locked, so a live picture means it is unlocked.
            if phoneLocked { phoneLocked = false; showLockPanel(false) }
            if let r = m["rot"] as? Int { rotation = r }
            if let c = m["ctl"] as? Bool { airControl = c }
        case "off":
            phoneState = m["reason"] as? String == "phone locked" ? "Phone locked: the picture comes back when it's unlocked"
                       : "Not sharing" + ((m["reason"] as? String).map { " (\($0))" } ?? "")
            view.display.flushAndRemoveImage()
            needKey = true
        default: break
        }
        updateSubtitle()
    }

    func phoneGone() { phoneState = "Phone disconnected"; updateSubtitle() }

    /// Latency probe: tap at picture point, log ms until the first big (changed-screen) frame arrives and is queued.
    private var latT0: Date?
    func latencyTest(_ vx: Double, _ vy: Double) {
        latT0 = Date()
        touch(true, naturalPoint(vx, vy))
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in self?.touch(false, self?.naturalPoint(vx, vy) ?? .zero) }
    }

    /// Smoothness probe: a 0.6 s finger swipe across the picture (x0 → x1 at height y), logging frame pacing.
    private var frameTimes: [CFAbsoluteTime]?
    func swipeTest(from x0: Double, to x1: Double, y: Double) {
        frameTimes = []
        let steps = 60
        touch(true, naturalPoint(x0, y))
        for i in 1...steps {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.01) { [weak self] in
                guard let self else { return }
                let x = x0 + (x1 - x0) * Double(i) / Double(steps)
                self.touch(true, self.naturalPoint(x, y), move: i < steps)
                if i == steps { self.touch(false, self.naturalPoint(x, y)) }
            }
        }
        let t0 = CFAbsoluteTimeGetCurrent()
        // Judge only frames that arrive while the finger moves (plus 60 ms of travel), not the idle repeats around it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.66) { [weak self] in
            guard let self, let all = self.frameTimes, let first = all.first else { self?.frameTimes = nil; return linkLog("swipe: no frames") }
            self.frameTimes = nil
            let t = all.filter { $0 >= first }
            let gaps = zip(t.dropFirst(), t).map { ($0 - $1) * 1000 }
            let span = max((t.last ?? first) - first, 0.001)
            linkLog(String(format: "swipe: first frame %.0f ms after touch; then %d frames in %.0f ms = %.0f fps, max gap %.0f ms, gaps>25ms: %d",
                           (first - t0) * 1000, t.count, span * 1000, Double(t.count - 1) / span,
                           gaps.max() ?? 0, gaps.filter { $0 > 25 }.count))
        }
    }

    func video(flags: UInt8, data: Data) {
        frameTimes?.append(CFAbsoluteTimeGetCurrent())
        if let t0 = latT0, data.count > 4000 {
            latT0 = nil
            linkLog("mirror latency: \(Int(Date().timeIntervalSince(t0) * 1000)) ms to first changed frame (\(data.count) B)")
        }
        if flags & 1 != 0 {
            if feed.header(data) {
                let s = feed.size
                linkLog("mirror: stream \(Int(s.width))x\(Int(s.height))")
                view.display.flush()
                needKey = true
                resizeFor(s)
            }
            if flags & 1 != 0 { return }
        }
        if H264Feed.nals(data).contains(where: { ($0.first ?? 0) & 0x1F == 7 }) { feed.header(data) }
        if needKey && flags & 2 == 0 { askKey(); framesDropped += 1; return }
        if view.display.status == .failed {
            linkLog("mirror: display layer failed (\(view.display.error.map { "\($0)" } ?? "?")), resyncing")
            view.display.flush(); needKey = true; askKey(); framesDropped += 1; return
        }
        guard let sb = feed.sample(data) else { askKey(); framesDropped += 1; return }
        needKey = false
        if let p = snapshotPath, flags & 2 != 0, let f = feed.format { snapshotPath = nil; MirrorSnapshot.write(sb, format: f, to: p) }
        view.display.enqueue(sb)
        framesShown += 1
    }

    private func askKey() {
        guard Date().timeIntervalSince(lastKeyAsk) > 1 else { return }
        lastKeyAsk = Date()
        send(["t": "mirror_key"])
    }

    private func resizeFor(_ s: CGSize) {
        guard let win = window, s.width > 0, s.height > 0 else { return }
        win.contentAspectRatio = s
        let cur = win.contentRect(forFrameRect: win.frame)
        let screen = win.screen?.visibleFrame ?? NSScreen.main!.visibleFrame
        // Keep the area about the same when the phone rotates; fit on screen.
        let area = cur.width * cur.height
        var w = (area * s.width / s.height).squareRoot(), h = w * s.height / s.width
        let fit = min(1, screen.width * 0.95 / w, screen.height * 0.95 / h)
        w *= fit; h *= fit
        if abs(w - cur.width) < 2 && abs(h - cur.height) < 2 { return }
        var r = win.frameRect(forContentRect: NSRect(x: cur.midX - w / 2, y: cur.midY - h / 2, width: w, height: h))
        r.origin.x = max(screen.minX, min(r.origin.x, screen.maxX - r.width))
        r.origin.y = max(screen.minY, min(r.origin.y, screen.maxY - r.height))
        win.setFrame(r, display: true, animate: false)
    }

    // MARK: input → phone

    /// View point → 0...1 within the video picture (top-left origin), then into the phone's natural orientation,
    /// which is what an orientation-aware touchscreen reports in.
    private func phonePoint(_ p: CGPoint) -> CGPoint {
        let b = view.bounds
        var vx = b.width > 0 ? p.x / b.width : 0, vy = b.height > 0 ? 1 - p.y / b.height : 0
        let s = feed.size
        if s.width > 0, s.height > 0 {     // letterboxing while a live resize is in progress
            let scale = min(b.width / s.width, b.height / s.height)
            let w = s.width * scale, h = s.height * scale
            vx = (p.x - (b.width - w) / 2) / w
            vy = 1 - (p.y - (b.height - h) / 2) / h
        }
        return naturalPoint(vx, vy)
    }

    /// 0...1 picture coordinates (top-left origin) → the phone's natural orientation.
    func naturalPoint(_ vx: Double, _ vy: Double) -> CGPoint {
        let vx = max(0, min(1, vx)), vy = max(0, min(1, vy))
        switch rotation {
        case 1: return CGPoint(x: 1 - vy, y: vx)       // ROTATION_90
        case 2: return CGPoint(x: 1 - vx, y: 1 - vy)   // ROTATION_180
        case 3: return CGPoint(x: vy, y: 1 - vx)       // ROTATION_270
        default: return CGPoint(x: vx, y: vy)
        }
    }

    func mouse(_ e: NSEvent, phase: Int) {        // 0 down, 1 drag, 2 up
        endScroll()
        let p = phonePoint(view.convert(e.locationInWindow, from: nil))
        switch phase {
        case 0: touching = true; touch(true, p)
        case 1: if touching { touch(true, p, move: true) }
        default: if touching { touching = false; touch(false, p) }
        }
    }

    /// Two fingers on the trackpad move one finger on the phone, 1:1, exactly like a real finger: it goes down where
    /// the gesture starts and lifts when your fingers leave the trackpad. macOS momentum is ignored, since Android
    /// flings by itself from the finger's speed at lift. Mouse wheels (no phases) make short drags.
    func scroll(_ e: NSEvent) {
        guard !touching else { return }
        if e.momentumPhase != [] { return }
        let b = view.bounds
        guard b.width > 0, b.height > 0 else { return }
        let wheel = !e.hasPreciseScrollingDeltas
        var dx = e.scrollingDeltaX, dy = e.scrollingDeltaY
        if wheel { dx *= b.height * 0.03; dy *= b.height * 0.03 }
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { endScroll(); return }
        if scrollPoint == nil || e.phase.contains(.began) {
            if scrollPoint != nil { endScroll() }
            let p = view.convert(e.locationInWindow, from: nil)
            scrollStart = p; scrollPoint = p
            touch(true, phonePoint(p))
        }
        guard var p = scrollPoint else { return }
        p.x = max(1, min(b.width - 1, p.x + dx))
        p.y = max(1, min(b.height - 1, p.y - dy))      // view y grows upwards; natural scrolling already matches the finger
        scrollPoint = p
        touch(true, phonePoint(p), move: true)
        scrollEnd?.invalidate()
        // Safety lift if the trackpad never reports the end (and the end of each mouse-wheel burst).
        scrollEnd = Timer.scheduledTimer(withTimeInterval: wheel ? 0.12 : 0.4, repeats: false) { [weak self] _ in self?.endScroll() }
    }

    private func endScroll() {
        scrollEnd?.invalidate(); scrollEnd = nil
        guard let p = scrollPoint else { return }
        scrollPoint = nil
        touch(false, phonePoint(p))
    }

    func key(_ e: NSEvent, down: Bool) {
        if e.type == .flagsChanged { if direct == nil { sendKeys(e.modifierFlags) }; return }
        if useAir { if down { airTyping(e) }; return }
        if useAdb { if down { adbKey(e) }; return }
        guard !e.isARepeat, let k = HidKeys.map[e.keyCode] else { return }   // Android repeats held keys itself
        if down { if !keysDown.contains(k) { keysDown.append(k) } } else { keysDown.removeAll { $0 == k } }
        sendKeys(e.modifierFlags)
    }

    /// ⌘ is sent as Ctrl, so ⌘C, ⌘V, ⌘A, ⌘Z do what they do on the Mac. ⌥ is Alt, ⇧ is Shift.
    private func sendKeys(_ f: NSEvent.ModifierFlags) {
        var m: UInt8 = 0
        if f.contains(.command) || f.contains(.control) { m |= 0x01 }
        if f.contains(.shift) { m |= 0x02 }
        if f.contains(.option) { m |= 0x04 }
        hid.keyboard(m, keysDown)
    }

    func releaseAll() {
        if !keysDown.isEmpty { keysDown = []; hid.keyboard(0, []) }
        endScroll()
        if touching { touching = false; touch(false, .zero) }
    }

    func windowDidResignKey(_ n: Notification) { releaseAll() }

    func windowWillClose(_ n: Notification) {
        releaseAll()
        hidTimer?.invalidate()
        hid.stop()
        direct?.onVideo = nil; direct?.stop(); direct = nil
        send(["t": "mirror_stop"])
        linkLog("mirror: window closed (shown \(framesShown), dropped \(framesDropped))")
        onClosed()
    }
}

final class MirrorView: NSView {
    let display = AVSampleBufferDisplayLayer()
    weak var ctl: MirrorWindowController?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer = CALayer()
        layer?.backgroundColor = NSColor.black.cgColor
        display.videoGravity = .resizeAspect
        display.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        display.frame = bounds
        layer?.addSublayer(display)
    }
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) { ctl?.mouse(e, phase: 0) }
    override func mouseDragged(with e: NSEvent) { ctl?.mouse(e, phase: 1) }
    override func mouseUp(with e: NSEvent) { ctl?.mouse(e, phase: 2) }
    override func rightMouseDown(with e: NSEvent) { ctl?.back() }
    override func otherMouseDown(with e: NSEvent) { ctl?.home() }
    override func scrollWheel(with e: NSEvent) { ctl?.scroll(e) }
    override func keyDown(with e: NSEvent) { ctl?.key(e, down: true) }
    override func keyUp(with e: NSEvent) { ctl?.key(e, down: false) }
    override func flagsChanged(with e: NSEvent) { ctl?.key(e, down: true) }

    /// ⌘-shortcuts go to the phone too, except the ones that manage this window and Ferry.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard e.type == .keyDown, e.modifierFlags.contains(.command) else { return super.performKeyEquivalent(with: e) }
        if let c = e.charactersIgnoringModifiers?.lowercased(), ["w", "q", "h", "m", "`"].contains(c) { return super.performKeyEquivalent(with: e) }
        ctl?.key(e, down: true)
        // AppKit delivers no keyUp for ⌘-combinations: release the key right away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.ctl?.key(e, down: false) }
        return true
    }
}
