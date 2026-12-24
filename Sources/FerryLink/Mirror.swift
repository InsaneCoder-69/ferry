import AppKit
import AVFoundation
import CoreMedia
import LinkCore

/// H.264 or H.265 Annex B (what Android's MediaCodec emits) → CMSampleBuffers for AVSampleBufferDisplayLayer, which decodes
/// in hardware. 12-13: the codec comes from the stream header (VideoNal.codec), so an old phone (H.264 only) needs nothing.
final class H264Feed {
    private(set) var format: CMVideoFormatDescription?
    /// The codec of the current stream, from its last header; NAL types are read with it until the next header.
    private(set) var codec: VideoCodec = .avc
    var size: CGSize {
        guard let f = format else { return .zero }
        let d = CMVideoFormatDescriptionGetDimensions(f); return CGSize(width: Int(d.width), height: Int(d.height))
    }

    static func nals(_ d: Data) -> [Data] { VideoNal.split(d) }

    /// True when a frame carries an in-band stream header for the current codec (its SPS).
    func hasHeader(_ d: Data) -> Bool { Self.nals(d).contains { codec.type($0) == codec.spsType } }

    /// Returns true when the frame carried a new stream header (SPS + PPS; VPS + SPS + PPS for H.265).
    @discardableResult
    func header(_ d: Data) -> Bool {
        let units = Self.nals(d)
        guard let c = VideoNal.codec(ofHeader: units) else { return false }
        let (fmt, st) = VideoNal.format(c, units: units)
        guard let fmt else { linkLog("mirror: bad stream header (\(st))"); return false }
        if c != codec { linkLog("mirror: stream codec \(c == .hevc ? "H.265 (HEVC)" : "H.264 (AVC)")") }
        codec = c
        format = fmt
        return true
    }

    func sample(_ d: Data) -> CMSampleBuffer? {
        guard let format else { return nil }
        // Headers live in the format; AUDs are not needed (H.264 7/8/9, H.265 32/33/34/35).
        let avcc = VideoNal.lengthPrefixed(codec, units: Self.nals(d))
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
    /// The phone aims its frame rate at the Mac's screen (60 Hz on most Macs, 120 on ProMotion ones): no point sending more.
    static func startMessage() -> [String: Any] {
        // 12-13: "codecs": what this Mac decodes in hardware, best first; the phone picks its encoder from it (an old
        // phone ignores it and sends H.264; an old Mac without it gets H.264).
        ["t": "mirror_start", "fps": NSScreen.screens.map(\.maximumFramesPerSecond).max() ?? 60, "codecs": VideoCodec.macDecodes()]
    }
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
    /// Two-finger scrolling's finger on the phone, in view points (y down); see ScrollFinger.
    private var scrollFinger = ScrollFinger(start: .init(minX: 0, minY: 0, maxX: 0, maxY: 0), travel: .init(minX: 0, minY: 0, maxX: 0, maxY: 0))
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
        // Only a real wait gets the note: a warm start shows the picture in ~0.3 s, and a flash would be noise.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.lockPanel == nil, !self.waitsForTap, !self.holding else { return }     // 12-12: it covered the far-apart note
            self.startNote("Starting your phone's screen…")
        }
    }
    required init?(coder: NSCoder) { nil }

    // MARK: before the first picture

    /// Until the first frame the window would be a plain black box for a second or more (Android starts a new screen
    /// share each time, and over the phone's own network the Mac first has to join it): say what is happening instead.
    private var startPanel: NSVisualEffectView?
    /// The phone is waiting for the person (a notification or Android's share box): keep that note, not "Starting…".
    private var waitsForTap = false
    private var startLabel: NSTextField?
    func startNote(_ title: String, detail: String = "Android starts a fresh screen share every time Phone Screen opens. Ferry accepts it for you; the picture appears in a moment.", force: Bool = false) {
        guard (framesShown == 0 && !holding) || force else { return }
        if let l = startLabel { l.attributedStringValue = Self.noteText(title, detail); return }
        let p = NSVisualEffectView()
        p.material = .hudWindow; p.blendingMode = .withinWindow; p.state = .active
        p.wantsLayer = true; p.layer?.cornerRadius = 14
        p.translatesAutoresizingMaskIntoConstraints = false
        let spin = NSProgressIndicator(); spin.style = .spinning; spin.controlSize = .small; spin.startAnimation(nil)
        let label = NSTextField(wrappingLabelWithString: "")
        label.isSelectable = false                  // 12-12 owner: a click selected it and dropped the centring
        label.attributedStringValue = Self.noteText(title, detail)
        let st = NSStackView(views: [spin, label])
        st.orientation = .vertical; st.spacing = 10; st.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        st.translatesAutoresizingMaskIntoConstraints = false
        p.addSubview(st)
        NSLayoutConstraint.activate([st.leadingAnchor.constraint(equalTo: p.leadingAnchor), st.trailingAnchor.constraint(equalTo: p.trailingAnchor),
                                     st.topAnchor.constraint(equalTo: p.topAnchor), st.bottomAnchor.constraint(equalTo: p.bottomAnchor),
                                     label.widthAnchor.constraint(equalToConstant: 230)])
        view.addSubview(p)
        NSLayoutConstraint.activate([p.centerXAnchor.constraint(equalTo: view.centerXAnchor), p.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        startPanel = p; startLabel = label; startSpin = spin; startStack = st
    }
    private var startSpin: NSProgressIndicator?, startStack: NSStackView?, holdButton: NSButton?, holdAction: (() -> Void)?
    @objc private func holdButtonClicked() { holdAction?() }
    /// P3.4: the stream is held while far apart: the last picture goes and the window says why (the next frame, on a
    /// link that allows it, removes the note).
    /// Far apart (P3.4): the window says why it waits; no other start note may cover that.
    private var holding = false
    /// action: a button under the words that does what they say (12-12 owner: "where is the option?").
    func holdNote(_ title: String, detail: String, action: (title: String, run: () -> Void)? = nil) {
        phoneState(["state": "off", "reason": "waits until you're near"])
        waitsForTap = false; holding = true
        startNote(title, detail: detail, force: true)
        startSpin?.isHidden = true                  // nothing is loading: it waits for a link
        holdButton?.removeFromSuperview(); holdButton = nil; holdAction = nil
        if let a = action, let st = startStack {
            let b = NSButton(title: a.title, target: self, action: #selector(holdButtonClicked))
            b.bezelStyle = .rounded; b.keyEquivalent = "\r"
            st.addArrangedSubview(b); holdButton = b; holdAction = a.run
        }
    }
    private func endStartNote() {
        startPanel?.removeFromSuperview(); startPanel = nil; startLabel = nil; holding = false
        startSpin = nil; startStack = nil; holdButton = nil; holdAction = nil
    }
    private static func noteText(_ title: String, _ detail: String) -> NSAttributedString {
        let c = NSMutableParagraphStyle(); c.alignment = .center
        let t = NSMutableAttributedString(string: title + "\n", attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: NSColor.white, .paragraphStyle: c])
        t.append(NSAttributedString(string: detail, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white.withAlphaComponent(0.75), .paragraphStyle: c]))
        return t
    }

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

    @objc func back() { if useAir { airKey("back"); return }; hid.button(0x224) }
    @objc func home() { if useAir { airKey("home"); return }; hid.button(0x223) }
    /// Test hook: which way input goes now, and one tap at the top edge (status bar; opens nothing).
    func testInput() { linkLog("mirror input: \(useAir ? "phone control (Wi-Fi or cable)" : hid.available ? "USB keyboard/touch" : "none")"); touch(true, CGPoint(x: 0.5, y: 0.005)); touch(false, CGPoint(x: 0.5, y: 0.005)) }

    /// Control through the phone's accessibility service (cable or Wi-Fi); the USB keyboard/touch path is the fallback.
    var airControl = false { didSet { updateSubtitle() } }
    /// USB touch/keyboard (AOA2 HID) is only a fallback for when the phone's control service is off: registering it
    /// has wedged a phone's USB port (cable link dropped), and the control service works on every Android.
    var usbHidAllowed: () -> Bool = { false }
    /// The phone runs a Ferry without Wi-Fi control: say so instead of silently ignoring clicks.
    var phoneAppOld = false { didSet { updateSubtitle() } }
    private var useAir: Bool { !hid.available && airControl }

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

    /// One touch API for both transports. p is in the phone's natural orientation (0...1).
    private func touch(_ down: Bool, _ p: CGPoint, move: Bool = false, probe: Int = 0) {
        if useAir {
            let (x, y) = shownPoint(p)
            var m: [String: Any] = ["t": "in_touch", "a": !down ? 2 : (move ? 1 : 0), "x": x, "y": y]
            if probe != 0 { m["probe"] = probe }          // test only: the phone reports when the finger lifted
            send(m)
            return
        }
        hid.touch(down, p.x, p.y, move: move)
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
        hid.keyboard(0x04, [0x2B])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.hid.keyboard(0, []) }
    }

    func show() {
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeFirstResponder(lockPanel != nil && phoneSecure ? pinField : view)
    }

    /// The Mac left its usual Wi-Fi for the phone's own network: say so where the person is looking, so it doesn't look
    /// stuck (12-11: the owner twice picked the usual Wi-Fi from the menu bar mid-session, thinking the Mac had lost it).
    var onPhoneNet = false { didSet { if onPhoneNet != oldValue { updateSubtitle() } } }

    private func updateSubtitle() {
        let control = hid.available ? "Mouse and keyboard control the phone"
                    : airControl ? "Mouse and keyboard control the phone over Wi-Fi"
                    : phoneAppOld ? "Update Ferry on your phone to control it (reconnect to auto-update, or install the latest Ferry.apk)"
                    : "To control it: on the phone turn on Accessibility → Ferry: use from Mac (one time)"
        window?.subtitle = (onPhoneNet ? "On the phone's own Wi-Fi until you close this" : phoneState) + " · " + control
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
    private var unlockSentAt: Date?

    func lockState(_ m: [String: Any]) {
        phoneLocked = m["locked"] as? Bool ?? false
        phoneSecure = m["secure"] as? Bool ?? true
        // P1.7 12-12 (owner): while the PIN is being typed the phone still reports "locked"; redrawing the box then
        // emptied it and read like "wrong PIN" for a second before the unlock. Wait for the phone's answer instead.
        if phoneLocked, let t = unlockSentAt, Date().timeIntervalSince(t) < 6 { return }
        showLockPanel(phoneLocked)
    }

    func unlockResult(_ m: [String: Any]) {
        unlockSentAt = nil
        pinField.isEnabled = true; lockButton.isEnabled = true
        if m["ok"] as? Bool == true {
            showLockPanel(false)
            // P1.7 12-12: the phone unlocked but its "share again after the unlock" never ran, so the window stayed
            // empty while touches worked. If no picture arrives within 3 s, ask for the screen again.
            let before = framesShown
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.window != nil, self.framesShown == before else { return }
                linkLog("mirror: no picture 3 s after the unlock; asking the phone again")
                self.send(MirrorWindowController.startMessage())
            }
            return
        }
        lockLabel.stringValue = (m["why"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Still locked. Try again."
        window?.makeFirstResponder(pinField)
    }

    private func showLockPanel(_ show: Bool) {
        guard show else {
            lockPanel?.removeFromSuperview(); lockPanel = nil
            window?.makeFirstResponder(view)
            return
        }
        endStartNote()                                   // the PIN box says what's going on instead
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
        unlockSentAt = Date()
        send(["t": "unlock", "code": code])
    }

    // MARK: Android's own panel

    /// Android leaves its notification panel and quick settings out of screen sharing: the phone says when one is open,
    /// and the black picture gets a note and a way to close it.
    private var coverPanel: NSVisualEffectView?
    func coverState(_ on: Bool) {
        guard on, lockPanel == nil else { coverPanel?.removeFromSuperview(); coverPanel = nil; return }
        guard coverPanel == nil else { return }
        let p = NSVisualEffectView()
        p.material = .hudWindow; p.blendingMode = .withinWindow; p.state = .active
        p.wantsLayer = true; p.layer?.cornerRadius = 14
        p.translatesAutoresizingMaskIntoConstraints = false
        let label = NSTextField(wrappingLabelWithString: "Your phone's notification panel is open. Android doesn't share it, so it shows black here.")
        label.alignment = .center; label.textColor = .white
        let close = NSButton(title: "Close It", target: self, action: #selector(closeCover))
        close.bezelStyle = .rounded
        let st = NSStackView(views: [label, close])
        st.orientation = .vertical; st.spacing = 10; st.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        st.translatesAutoresizingMaskIntoConstraints = false
        p.addSubview(st)
        NSLayoutConstraint.activate([st.leadingAnchor.constraint(equalTo: p.leadingAnchor), st.trailingAnchor.constraint(equalTo: p.trailingAnchor),
                                     st.topAnchor.constraint(equalTo: p.topAnchor), st.bottomAnchor.constraint(equalTo: p.bottomAnchor),
                                     label.widthAnchor.constraint(equalToConstant: 220)])
        view.addSubview(p)
        NSLayoutConstraint.activate([p.centerXAnchor.constraint(equalTo: view.centerXAnchor), p.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
        coverPanel = p
        linkLog("mirror: phone's own panel is open; note shown")
    }
    @objc private func closeCover() { airKey("closeshade") }

    // MARK: stream

    func phoneState(_ m: [String: Any]) {
        switch m["state"] as? String {
        case "needs_control": phoneState = "Turn on “Ferry: use from Mac” on the phone (the one switch); the screen then starts by itself"
        case "asking": phoneState = m["via"] as? String == "notification"
                ? "On the phone, tap Ferry's notification “… wants to show your screen”, then Start"
                : airControl ? "Starting…" : "Allow sharing on your phone"
            // CMF 12-12: the window said "Ferry accepts it for you" while the phone waited for a tap on a notification.
            if m["via"] as? String == "notification" {
                waitsForTap = true
                startNote("Tap Ferry's notification on your phone",
                          detail: "Android asks before every screen share. Pull down the phone's notifications, tap Ferry's, then Start. "
                                + "With “Ferry: use from Mac” turned on in the phone's Accessibility settings, Ferry taps Start for you.")
            } else if !airControl {
                waitsForTap = true
                startNote("Tap Start on your phone", detail: "Android asks before every screen share. With “Ferry: use from Mac” turned on, Ferry taps it for you.")
            }
        case "on":
            coverState(false)
            waitsForTap = false
            phoneState = "Live"
            // Android stops sharing while the phone is locked, so a live picture means it is unlocked.
            if phoneLocked { phoneLocked = false; showLockPanel(false) }
            if let r = m["rot"] as? Int { rotation = r }
            if let c = m["ctl"] as? Bool { airControl = c }
            if let c = m["codec"] as? String { linkLog("mirror: phone encodes \(c)" + ((m["enc"] as? String).map { " with \($0)" } ?? "")) }     // 12-13: for the log; the header decides
        case "off":
            phoneState = m["reason"] as? String == "phone locked" ? "Phone locked: the picture comes back when it's unlocked"
                       : "Not sharing" + ((m["reason"] as? String).map { " (\($0))" } ?? "")
            view.display.flushAndRemoveImage()
            coverState(false)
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
        probeSeq += 1; let id = probeSeq; probeSentAt = Date()
        touch(true, naturalPoint(vx, vy), probe: id)
        if !useAir { linkLog("mirror click timing: the click goes as a USB mouse; only the changed-frame time is measured") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in self?.touch(false, self?.naturalPoint(vx, vy) ?? .zero, probe: id) }
    }

    /// The phone's answer to a timed click (3.16): how long it held the finger and how soon it lifted after the "up"
    /// arrived. A click lands on time when the hold is close to the 40 ms the Mac sent and the lift follows within a frame.
    private var probeSeq = 0, probeSentAt = Date.distantPast
    func probeDone(_ m: [String: Any]) {
        guard (m["probe"] as? Int) == probeSeq else { return }
        let rt = Int(Date().timeIntervalSince(probeSentAt) * 1000)
        linkLog("mirror click timing: down and up sent 40 ms apart; the phone held the finger \(m["held"] as? Int ?? -1) ms and lifted it \(m["lift"] as? Int ?? -1) ms after the up arrived (down played \(m["downdone"] as? Int ?? -1) ms after it arrived; up dispatched \(m["upsent"] as? Int ?? -1) ms after it arrived); down sent → lift reported back \(rt) ms")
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

    // Delay, measured all the time (owner, 12-09: "way laggier than before"): how old each frame is when it reaches the
    // Mac (phone capture, encode, link), and how long it then waits for the Mac's main thread. Logged every 10 s.
    var viaCable: (() -> Bool)?
    var viaKind: (() -> String)?
    /// The direct stream's 10 s diagnostics (nil off direct), logged beside the frame ages.
    var directSummary: (() -> String?)?
    private var ages: [Double] = [], bigAges: [Double] = [], odd = 0, waits: [Double] = [], statT0 = CACurrentMediaTime(), statFrames = 0
    private func noteDelay(age: Double?, arrived: CFTimeInterval, size: Int) {
        let now = CACurrentMediaTime()
        statFrames += 1
        if let a = age {
            if a < -5 || a > 5000 { odd += 1 }          // clocks not matched yet (or the phone slept since): not a delay
            else { ages.append(a); if size > 4000 { bigAges.append(a) } }      // over 4 kB: the screen changed
        }
        waits.append((now - arrived) * 1000)
        guard now - statT0 >= 10 else { return }
        func pct(_ v: [Double], _ q: Double) -> Int { v.isEmpty ? -1 : Int(v.sorted()[min(v.count - 1, Int(Double(v.count) * q))]) }
        let agePart = ages.isEmpty ? (odd > 0 ? "clock not matched" : "not known (phone app older than 0.4.109 or no ping yet)")
            : "\(pct(ages, 0.5)) ms median, \(pct(ages, 0.95)) ms p95 (changed frames: \(bigAges.isEmpty ? "none" : "\(pct(bigAges, 0.5)) ms median, \(pct(bigAges, 0.95)) ms p95"))"
            + (odd > 0 ? ", \(odd) frames with an unmatched clock" : "")
        linkLog(String(format: "mirror: %.0f fps over %@; frame age on arrival %@; then waits for the Mac %d ms median, %d ms worst",
                       Double(statFrames) / (now - statT0), { switch viaKind?() ?? "" { case "usb": return "the cable"; case "direct": return "a direct path"; case "relay": return "the relay"
                         default: return (viaCable?() ?? false) ? "the cable" : "Wi-Fi" } }(), agePart,
                       pct(waits, 0.5), Int(waits.max() ?? 0)))
        if let d = directSummary?() { linkLog("mirror: direct (Mac side): " + d) }
        ages.removeAll(keepingCapacity: true); bigAges.removeAll(keepingCapacity: true); odd = 0
        waits.removeAll(keepingCapacity: true); statFrames = 0; statT0 = now
    }

    func video(flags: UInt8, data: Data, age: Double? = nil, arrived: CFTimeInterval = CACurrentMediaTime()) {
        noteDelay(age: age, arrived: arrived, size: data.count)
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
        if feed.hasHeader(data) { feed.header(data) }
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
        if startPanel != nil { endStartNote() }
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

    /// Two fingers on the trackpad move one finger on the phone, 1:1 in view points, the way macOS scrolls: its precise
    /// deltas, its scroll-direction setting and its momentum (ScrollFinger, LinkCore/PointerFeel.swift). 12-13 (owner: "it
    /// does not work the way our trackpad has been curated"): momentum was dropped for Android's own fling, the finger
    /// went the natural way whatever the Mac's setting, and a long scroll stopped at the window's edge. Mouse wheels (no
    /// phases) make short drags.
    func scroll(_ e: NSEvent) {
        guard !touching else { return }
        let b = view.bounds
        guard b.width > 0, b.height > 0 else { return }
        let precise = e.hasPreciseScrollingDeltas
        var dx = Double(e.scrollingDeltaX), dy = Double(e.scrollingDeltaY)
        if !precise { dx *= b.height * 0.03; dy *= b.height * 0.03 }
        // A finger is put down clear of the phone's edge gestures (Back from the sides, the shade, Home), and may travel
        // almost to the edges.
        scrollFinger.start = .init(minX: b.width * 0.04, minY: b.height * 0.06, maxX: b.width * 0.96, maxY: b.height * 0.94)
        scrollFinger.travel = .init(minX: 1, minY: 1, maxX: b.width - 1, maxY: b.height - 1)
        let p = view.convert(e.locationInWindow, from: nil)
        let acts = scrollFinger.event(phase: .init(e.phase), momentum: .init(e.momentumPhase), dx: dx, dy: dy, precise: precise,
                                      anchor: (Double(p.x), Double(b.height - p.y)), now: CACurrentMediaTime())
        play(acts)
    }

    /// The finger's moves onto the phone (view points, y down → the picture → the phone), and the next timer.
    private func play(_ acts: [ScrollFinger.Act]) {
        let hgt = Double(view.bounds.height)
        for a in acts {
            switch a {
            case let .down(x, y): touch(true, phonePoint(CGPoint(x: x, y: hgt - y)))
            case let .move(x, y): touch(true, phonePoint(CGPoint(x: x, y: hgt - y)), move: true)
            case let .up(x, y): touch(false, phonePoint(CGPoint(x: x, y: hgt - y)))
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

    private func endScroll() { play(scrollFinger.cancel()) }

    func key(_ e: NSEvent, down: Bool) {
        if e.type == .flagsChanged { sendKeys(e.modifierFlags); return }
        if useAir { if down { airTyping(e) }; return }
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
        send(["t": "mirror_stop"])
        linkLog("mirror: window closed (shown \(framesShown), dropped \(framesDropped))")
        onClosed()
    }
}

extension ScrollFinger.Phase {
    /// AppKit's gesture phase (a bit set) → the one phase it says.
    init(_ p: NSEvent.Phase) {
        if p.contains(.ended) { self = .ended } else if p.contains(.cancelled) { self = .cancelled }
        else if p.contains(.mayBegin) { self = .mayBegin } else if p.contains(.began) { self = .began }
        else if p.contains(.changed) { self = .changed } else if p.contains(.stationary) { self = .stationary } else { self = .none }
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
