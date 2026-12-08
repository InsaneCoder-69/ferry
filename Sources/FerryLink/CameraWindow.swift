import LinkCore
import AppKit
import AVFoundation
import CoreMedia

/// Shows the phone's camera (link video frames flagged 0x04). Without a paid Apple account a system camera extension
/// can't be installed, so this is a plain window: OBS's Window Capture + Virtual Camera turns it into a webcam for any app.
final class CameraWindowController: NSWindowController, NSWindowDelegate {
    private let feed = H264Feed()
    private let box = CameraView()
    private let send: ([String: Any]) -> Void
    private let onClosed: () -> Void
    private var needKey = true, lastKeyAsk = Date.distantPast
    private(set) var front = false
    /// The phone's cameras as it lists them: id, zoom (0 = normal), name, front.
    private var cameras: [[String: Any]] = []
    private let picker = NSPopUpButton(frame: .zero, pullsDown: false)
    /// The camera last chosen (id + zoom), remembered across launches.
    private var choice: (id: String, zoom: Double)? {
        get {
            guard let id = UserDefaults.standard.string(forKey: "cameraId") else { return nil }
            return (id, UserDefaults.standard.double(forKey: "cameraZoom"))
        }
        set {
            UserDefaults.standard.set(newValue?.id, forKey: "cameraId")
            UserDefaults.standard.set(newValue?.zoom ?? 0, forKey: "cameraZoom")
        }
    }
    private(set) var framesShown = 0
    private var turn = 1                    // quarter turns clockwise applied to the picture
    private var flip = false
    var snapshotPath: String?
    // Live camera controls (what the phone says this camera can do, and their values).
    private let bar = CameraControlBar()
    private var live = false, paused = false, camId = ""
    private var zoom = 1.0, zmin = 1.0, zmax = 1.0, ev = 0, evmin = 0, evmax = 0, evstep = 0.0
    private var torch = false, aeLock = false, fps = 30, height = 1080
    private var quality: (res: Int, fps: Int) {
        get { let d = UserDefaults.standard; return (d.integer(forKey: "cameraRes") == 720 ? 720 : 1080, d.integer(forKey: "cameraFps") == 60 ? 60 : 30) }
        set { UserDefaults.standard.set(newValue.res, forKey: "cameraRes"); UserDefaults.standard.set(newValue.fps, forKey: "cameraFps") }
    }

    init(send: @escaping ([String: Any]) -> Void, onClosed: @escaping () -> Void) {
        self.send = send; self.onClosed = onClosed
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 405, height: 720), styleMask: [.titled, .closable, .resizable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "Phone Camera"
        win.contentView = box
        win.center()
        win.setFrameAutosaveName("FerryCamera")
        super.init(window: win)
        win.delegate = self
        let stack = NSStackView()
        picker.controlSize = .small; picker.target = self; picker.action = #selector(pickFromMenu)
        picker.toolTip = "Which camera of the phone to use"
        stack.addArrangedSubview(picker)
        for (sym, tip, sel) in [("rotate.right", "Rotate", #selector(turnPicture)), ("arrow.left.and.right.righttriangle.left.righttriangle.right", "Mirror", #selector(toggleFlip))] {
            let b = NSButton(image: NSImage(systemSymbolName: sym, accessibilityDescription: tip)!, target: self, action: sel)
            b.bezelStyle = .texturedRounded; b.toolTip = tip; stack.addArrangedSubview(b)
        }
        let acc = NSTitlebarAccessoryViewController(); acc.view = stack; acc.layoutAttribute = .trailing
        win.addTitlebarAccessoryViewController(acc)
        win.subtitle = "Starting…"
        box.addSubview(bar)
        bar.isHidden = true
        bar.onZoom = { [weak self] z in self?.setZoom(z, fromBar: true) }
        bar.onEV = { [weak self] v in self?.ev = v; self?.ctl(["ev": v]) }
        bar.onAELock = { [weak self] on in self?.aeLock = on; self?.ctl(["aelock": on]) }
        bar.onTorch = { [weak self] on in self?.torch = on; self?.ctl(["torch": on]) }
        bar.onLens = { [weak self] i in self?.pick(index: i) }
        bar.onFlip = { [weak self] in self?.flipSide() }
        bar.onQuality = { [weak self] res, fps in
            guard let self else { return }
            self.quality = (res, fps)
            self.window?.subtitle = "Switching quality…"
            self.ctl(["res": res, "fps": fps])
        }
        box.onFocus = { [weak self] u, v in self?.ctl(["focus": ["x": u, "y": v]]) }
        box.onFocusAuto = { [weak self] in self?.ctl(["focus": "auto"]) }
        box.onZoomBy = { [weak self] f in guard let self else { return }; self.setZoom(self.zoom * f, fromBar: false) }
    }

    private func ctl(_ m: [String: Any]) {
        guard live || paused else { return }
        var o = m; o["t"] = "camera_ctl"; send(o)
    }

    private func setZoom(_ z: Double, fromBar: Bool) {
        let nz = min(max(z, zmin), zmax)
        guard live, abs(nz - zoom) > 0.001 else { return }
        zoom = nz
        if !fromBar { bar.setZoom(nz) }
        ctl(["zoom": nz])
        syncPicker()
    }

    /// Keeps the camera menu honest while zooming: 0.6× and 2× pick their entries, anything else is the plain lens.
    private func syncPicker() {
        let same = cameras.enumerated().filter { ($0.element["id"] as? String) == camId }
        if let hit = same.first(where: { abs(($0.element["zoom"] as? Double ?? 0) - zoom) < 0.05 }) ?? same.first(where: { ($0.element["zoom"] as? Double ?? 0) == 0 }) {
            picker.selectItem(at: hit.offset)
        }
        refreshLenses()
    }

    /// The lens chips for the side in use, labelled the way a phone camera app labels them.
    private func refreshLenses() {
        let sel = picker.indexOfSelectedItem
        var side = cameras.enumerated().filter { ($0.element["front"] as? Bool ?? false) == front }
        // A lens the main camera already reaches by zoom (0.6×, 2×) is shown once; odd extra sensors stay in the title-bar menu.
        let zooms = side.compactMap { $0.element["zoom"] as? Double }.filter { $0 > 0 }
        side = side.filter { e in
            let n = (e.element["name"] as? String ?? "").lowercased(), z = e.element["zoom"] as? Double ?? 0
            if z > 0 || e.offset == side.first?.offset { return true }
            if n.contains("ultra") { return !zooms.contains { $0 < 1 } }
            if n.contains("tele") { return !zooms.contains { $0 >= 2 } }
            return false
        }
        let items: [(String, Int)] = side.map { e in
            let z = e.element["zoom"] as? Double ?? 0, n = (e.element["name"] as? String ?? "").lowercased()
            let t: String
            if z > 0 { t = z < 1 ? String(format: "%.1f", z) : String(format: z == z.rounded() ? "%.0f×" : "%.1f×", z) }
            else if n.contains("ultra") { t = "0.5" } else if n.contains("tele") { t = "Tele" }
            else { t = "1×" }
            return (t, e.offset)
        }.sorted { a, b in
            func v(_ t: String) -> Double { t == "Tele" ? 5 : Double(t.replacingOccurrences(of: "×", with: "")) ?? 1 }
            return v(a.0) < v(b.0)
        }
        let canFlip = cameras.contains { ($0["front"] as? Bool ?? false) != front } || cameras.isEmpty
        bar.setLenses(items, selected: sel, canFlip: canFlip)
    }

    /// Front ↔ back: the first camera of the other side (or the remembered one).
    @objc func flipSide() {
        if cameras.isEmpty { pick(index: front ? 0 : 1); return }
        let want = !front
        guard let i = cameras.firstIndex(where: { ($0["front"] as? Bool ?? false) == want && ($0["zoom"] as? Double ?? 0) == 0 }) else { return }
        pick(index: i)
    }

    /// Test hooks.
    func control(_ m: [String: Any]) {
        if let z = m["zoom"] as? Double { setZoom(z, fromBar: false); return }
        if m["flip"] != nil { flipSide(); return }
        if let i = m["lens"] as? Int { pick(index: i); return }
        ctl(m)
    }
    func clickForTest(x: Double, y: Double) { box.clickAt(CGPoint(x: x * box.bounds.width, y: y * box.bounds.height)) }
    var debugState: String {
        "live=\(live) cam=\(camId) zoom=\(String(format: "%.2f", zoom)) [\(zmin)–\(zmax)] ev=\(ev) [\(evmin)…\(evmax)] torch=\(torch) aelock=\(aeLock) \(height)p\(fps) frames=\(framesShown) bar=\(bar.debug) lenses=\(bar.lensDebug)"
    }
    required init?(coder: NSCoder) { fatalError() }

    func start() {
        send(startMessage)
        showWindow(nil); NSApp.activate(ignoringOtherApps: true)
    }

    /// What to send to (re)start the camera: the chosen one, or the back camera.
    var startMessage: [String: Any] {
        guard let c = choice else { return ["t": "camera_start", "front": false, "res": quality.res, "fps": quality.fps] }
        return ["t": "camera_start", "cam": c.id, "zoom": c.zoom, "front": front, "res": quality.res, "fps": quality.fps]
    }

    func setCameras(_ list: [[String: Any]]) {
        cameras = list
        picker.removeAllItems()
        for c in list { picker.addItem(withTitle: c["name"] as? String ?? "Camera") }
        if list.isEmpty { picker.addItem(withTitle: "Back camera"); picker.addItem(withTitle: "Front camera") }
        selectCurrent()
        refreshLenses()
    }

    private func selectCurrent() {
        guard let c = choice, let i = cameras.firstIndex(where: { ($0["id"] as? String) == c.id && abs(($0["zoom"] as? Double ?? 0) - c.zoom) < 0.01 })
        else { picker.selectItem(at: cameras.isEmpty ? (front ? 1 : 0) : 0); return }
        picker.selectItem(at: i)
        front = cameras[i]["front"] as? Bool ?? front
    }

    /// Test hook: choose the i-th camera in the list.
    func pick(index i: Int) { guard i < picker.numberOfItems else { return }; picker.selectItem(at: i); pickFromMenu() }

    @objc private func pickFromMenu() {
        let i = picker.indexOfSelectedItem
        if cameras.isEmpty {
            front = i == 1; choice = nil
            send(["t": "camera_stop"]); restart(["t": "camera_start", "front": front]); return
        }
        guard i >= 0, i < cameras.count, let id = cameras[i]["id"] as? String else { return }
        let z = cameras[i]["zoom"] as? Double ?? 0
        choice = (id, z)
        front = cameras[i]["front"] as? Bool ?? false; refreshLenses()
        if live || paused {
            if live, id == camId { setZoom(z > 0 ? z : 1, fromBar: false); return }       // same lens: just zoom
            window?.subtitle = "Switching…"; needKey = true
            ctl(["cam": id, "zoom": z])                                              // the phone swaps lenses in place
            return
        }
        send(["t": "camera_stop"])
        restart(startMessage)
    }

    private func restart(_ m: [String: Any]) {
        box.display.flushAndRemoveImage(); needKey = true
        window?.subtitle = "Switching…"
        // The phone needs a moment to release the old camera.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.send(m) }
    }
    @objc func turnPicture() { turn = (turn + 1) % 4; layout() }
    @objc func toggleFlip() { flip.toggle(); layout() }

    func phoneState(_ m: [String: Any]) {
        switch m["state"] as? String {
        case "asking": window?.subtitle = "Allow the camera on your phone"
        case "on":
            let lensChanged = (m["cam"] as? String ?? camId) != camId || !live
            live = true; paused = false
            camId = m["cam"] as? String ?? camId
            if let f = m["front"] as? Bool { front = f }
            zoom = m["zoom"] as? Double ?? 1; zmin = m["zmin"] as? Double ?? 1; zmax = m["zmax"] as? Double ?? 1
            ev = m["ev"] as? Int ?? 0; evmin = m["evmin"] as? Int ?? 0; evmax = m["evmax"] as? Int ?? 0; evstep = m["evstep"] as? Double ?? 0
            torch = m["torch"] as? Bool ?? false; aeLock = m["aelock"] as? Bool ?? false
            fps = m["fps"] as? Int ?? 30; height = m["h"] as? Int ?? 1080
            bar.configure(zoom: zoom, zmin: zmin, zmax: zmax, ev: ev, evmin: evmin, evmax: evmax, evstep: evstep,
                          torch: torch, hasTorch: m["hasTorch"] as? Bool ?? false, aeLock: aeLock,
                          res: height >= 1080 ? 1080 : 720, fps: fps, can60: m["can60"] as? Bool ?? false)
            bar.isHidden = false; box.poke()
            box.canFocus = m["focus"] as? Bool ?? false
            syncPicker()
            guard lensChanged || window?.subtitle.hasPrefix("Switching") == true || window?.subtitle.hasPrefix("Starting") == true else { return }
            front = m["front"] as? Bool ?? front
            // Sensor orientation (degrees clockwise) turns the picture upright for a phone held upright.
            turn = ((m["rot"] as? Int ?? 90) / 90) % 4
            if front { turn = (4 - turn) % 4 }
            flip = front
            let name = picker.titleOfSelectedItem ?? (front ? "Front camera" : "Back camera")
            let size = (m["w"] as? Int).map { w in " · \(w)×\(m["h"] as? Int ?? 0)" } ?? ""
            window?.subtitle = name + size + (fps == 60 ? " · 60 fps" : "") + " · live"
            layout()
        case "blocked":
            window?.subtitle = "Blocked on the phone: its camera privacy switch is on. Unblock it there (Quick Settings → Camera access)."
            linkLog("camera: blocked by the phone's privacy switch")
        case "paused":
            live = false; paused = true; bar.isHidden = true
            window?.subtitle = "Paused: " + (m["reason"] as? String ?? "the camera is busy") + ". It comes back by itself."
            box.display.flushAndRemoveImage(); needKey = true
        case "off":
            live = false; paused = false; bar.isHidden = true
            window?.subtitle = "Off" + ((m["reason"] as? String).map { " (\($0))" } ?? "")
            box.display.flushAndRemoveImage(); needKey = true
        default: break
        }
    }

    func phoneGone() { live = false; paused = false; bar.isHidden = true; window?.subtitle = "Phone disconnected" }

    func video(flags: UInt8, data: Data) {
        if flags & 1 != 0 {
            if feed.header(data) { box.display.flush(); needKey = true; layout() }
            return
        }
        if needKey && flags & 2 == 0 { askKey(); return }
        if box.display.status == .failed { box.display.flush(); needKey = true; askKey(); return }
        guard let sb = feed.sample(data) else { askKey(); return }
        needKey = false
        if let p = snapshotPath, flags & 2 != 0, let f = feed.format { snapshotPath = nil; MirrorSnapshot.write(sb, format: f, to: p) }
        box.display.enqueue(sb)
        framesShown += 1
    }

    var streamSize: CGSize { feed.size }

    private func askKey() {
        guard Date().timeIntervalSince(lastKeyAsk) > 1 else { return }
        lastKeyAsk = Date(); send(["t": "camera_key"])
    }

    private func layout() {
        var s = feed.size
        if s == .zero { s = CGSize(width: 1280, height: 720) }
        box.turn = turn; box.flip = flip; box.source = s
        let shown = turn % 2 == 1 ? CGSize(width: s.height, height: s.width) : s
        guard let win = window else { return }
        win.contentAspectRatio = shown
        let cur = win.contentRect(forFrameRect: win.frame)
        let area = cur.width * cur.height
        let w = (area * shown.width / shown.height).squareRoot(), h = w * shown.height / shown.width
        if abs(w - cur.width) > 2 || abs(h - cur.height) > 2 {
            win.setFrame(win.frameRect(forContentRect: NSRect(x: cur.minX, y: cur.maxY - h, width: w, height: h)), display: true)
        }
        box.needsLayout = true
    }

    func windowWillClose(_ n: Notification) { send(["t": "camera_stop"]); onClosed() }
}

final class CameraView: NSView {
    let display = AVSampleBufferDisplayLayer()
    var turn = 1, flip = false, source = CGSize(width: 1280, height: 720)
    var canFocus = true
    var onFocus: ((Double, Double) -> Void)?
    var onFocusAuto: (() -> Void)?
    var onZoomBy: ((Double) -> Void)?
    private var hideTimer: Timer?
    private var downAt: CGPoint?

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) { poke() }
    override func mouseEntered(with e: NSEvent) { poke() }
    override func mouseExited(with e: NSEvent) { hideSoon(0.6) }

    private var bar: CameraControlBar? { subviews.compactMap { $0 as? CameraControlBar }.first }

    /// Shows the controls; they fade away after a few quiet seconds, like a video player.
    func poke() {
        guard let b = bar, !b.isHidden else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; b.animator().alphaValue = 1 }
        hideSoon(2.8)
    }
    private func hideSoon(_ t: TimeInterval) {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: t, repeats: false) { [weak self] _ in
            guard let b = self?.bar, !b.isBusy else { self?.hideSoon(1.5); return }
            NSAnimationContext.runAnimationGroup { $0.duration = 0.4; b.animator().alphaValue = 0 }
        }
    }

    override func mouseDown(with e: NSEvent) { downAt = convert(e.locationInWindow, from: nil) }
    override func mouseUp(with e: NSEvent) {
        let p = convert(e.locationInWindow, from: nil)
        defer { downAt = nil }
        guard let d = downAt, hypot(p.x - d.x, p.y - d.y) < 6 else { return }
        if e.clickCount == 2 { onFocusAuto?(); ring(at: p, auto: true); return }
        clickAt(p)
    }
    override func magnify(with e: NSEvent) { onZoomBy?(1 + e.magnification); poke() }
    override func scrollWheel(with e: NSEvent) {
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 200 : e.scrollingDeltaY / 20
        guard dy != 0 else { return }
        onZoomBy?(exp(dy)); poke()
    }

    /// A click on the picture → the same point of the phone's streamed frame (0…1, top-left), through rotation and mirroring.
    func clickAt(_ p: CGPoint) {
        guard canFocus, let root = layer else { return }
        let q = display.convert(p, from: root)
        let b = display.bounds.size
        let k = min(b.width / source.width, b.height / source.height)
        let vw = source.width * k, vh = source.height * k
        let u = (q.x - (b.width - vw) / 2) / vw
        let vUp = (q.y - (b.height - vh) / 2) / vh
        guard (0...1).contains(u), (0...1).contains(vUp) else { return }
        let v = display.contentsAreFlipped() ? vUp : 1 - vUp
        onFocus?(Double(u), Double(v))
        ring(at: p, auto: false)
    }

    /// The yellow focus square (or a brief "AF" ring for back-to-auto).
    private func ring(at p: CGPoint, auto: Bool) {
        guard let root = layer else { return }
        let s: CGFloat = auto ? 90 : 64
        let l = CAShapeLayer()
        l.path = auto ? CGPath(ellipseIn: CGRect(x: 0, y: 0, width: s, height: s), transform: nil)
                      : CGPath(roundedRect: CGRect(x: 0, y: 0, width: s, height: s), cornerWidth: 4, cornerHeight: 4, transform: nil)
        l.bounds = CGRect(x: 0, y: 0, width: s, height: s); l.position = auto ? CGPoint(x: bounds.midX, y: bounds.midY) : p
        l.fillColor = nil; l.strokeColor = NSColor.systemYellow.cgColor; l.lineWidth = 1.5
        root.addSublayer(l)
        let grow = CABasicAnimation(keyPath: "transform.scale"); grow.fromValue = 1.4; grow.toValue = 1; grow.duration = 0.2
        l.add(grow, forKey: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            CATransaction.begin(); CATransaction.setAnimationDuration(0.4); l.opacity = 0; CATransaction.commit()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { l.removeFromSuperlayer() }
        }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        display.videoGravity = .resizeAspect
        layer?.addSublayer(display)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let b = bounds, sideways = turn % 2 == 1
        display.setAffineTransform(.identity)
        display.bounds = CGRect(x: 0, y: 0, width: sideways ? b.height : b.width, height: sideways ? b.width : b.height)
        display.position = CGPoint(x: b.midX, y: b.midY)
        // Layer rotation is counter-clockwise for positive angles in AppKit's flipped-less coordinates.
        var t = CGAffineTransform(rotationAngle: -CGFloat(turn) * .pi / 2)
        if flip { t = t.scaledBy(x: -1, y: 1) }
        display.setAffineTransform(t)
        CATransaction.commit()
        if let b = bar {
            let w = min(bounds.width - 16, b.fittingSize.width)
            b.frame = NSRect(x: (bounds.width - w) / 2, y: 10, width: w, height: b.preferredHeight)
        }
    }
}

/// The controls over the picture: zoom, exposure (with lock), torch and quality, only those this camera supports.
final class CameraControlBar: NSVisualEffectView {
    var onZoom: ((Double) -> Void)?
    var onEV: ((Int) -> Void)?
    var onAELock: ((Bool) -> Void)?
    var onTorch: ((Bool) -> Void)?
    var onQuality: ((Int, Int) -> Void)?
    var onLens: ((Int) -> Void)?
    var onFlip: (() -> Void)?
    private let flipButton = NSButton(image: NSImage(systemSymbolName: "arrow.triangle.2.circlepath.camera", accessibilityDescription: "Switch front / back camera")!, target: nil, action: nil)
    private let lensChips = NSSegmentedControl(labels: [], trackingMode: .selectOne, target: nil, action: nil)
    private var lensIndex: [Int] = []
    private var lensRow = NSStackView()
    /// Two rows when there are lenses to choose (lens chips above, the rest below).
    var preferredHeight: CGFloat { lensRow.isHidden ? 34 : 62 }
    private let zoomLabel = NSButton(title: "1×", target: nil, action: nil)
    private let zoomSlider = NSSlider(value: 0, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let evIcon = NSImageView(image: NSImage(systemSymbolName: "sun.max", accessibilityDescription: "Exposure")!)
    private let evSlider = NSSlider(value: 0, minValue: -1, maxValue: 1, target: nil, action: nil)
    private let lockButton = NSButton(image: NSImage(systemSymbolName: "lock.open", accessibilityDescription: "Lock exposure")!, target: nil, action: nil)
    private let torchButton = NSButton(image: NSImage(systemSymbolName: "flashlight.off.fill", accessibilityDescription: "Flashlight")!, target: nil, action: nil)
    private let qualityPop = NSPopUpButton(frame: .zero, pullsDown: false)
    private var zmin = 1.0, zmax = 1.0, evstep = 0.0, torchOn = false, locked = false
    private var qualities: [(Int, Int)] = []
    private(set) var isBusy = false

    init() {
        super.init(frame: .zero)
        material = .hudWindow; blendingMode = .withinWindow; state = .active
        wantsLayer = true; layer?.cornerRadius = 10; layer?.masksToBounds = true
        appearance = NSAppearance(named: .darkAqua)
        zoomLabel.bezelStyle = .inline; zoomLabel.target = self; zoomLabel.action = #selector(zoomReset)
        zoomLabel.toolTip = "Zoom (click for 1×; pinch or scroll on the picture to zoom)"
        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        zoomSlider.controlSize = .small; zoomSlider.target = self; zoomSlider.action = #selector(zoomMoved); zoomSlider.isContinuous = true
        evSlider.controlSize = .small; evSlider.target = self; evSlider.action = #selector(evMoved); evSlider.isContinuous = true
        evSlider.toolTip = "Exposure (double-click the picture to return to auto focus)"
        evIcon.contentTintColor = .white; evIcon.toolTip = "Exposure"
        for b in [lockButton, torchButton] { b.bezelStyle = .inline; b.isBordered = false; b.contentTintColor = .white; b.target = self }
        lockButton.action = #selector(lockTapped); lockButton.toolTip = "Lock exposure"
        torchButton.action = #selector(torchTapped); torchButton.toolTip = "Phone flashlight"
        qualityPop.controlSize = .small; qualityPop.target = self; qualityPop.action = #selector(qualityPicked); qualityPop.toolTip = "Picture quality"
        flipButton.bezelStyle = .inline; flipButton.isBordered = false; flipButton.contentTintColor = .white
        flipButton.target = self; flipButton.action = #selector(flipTapped); flipButton.toolTip = "Switch between the phone's front and back camera"
        lensChips.controlSize = .small; lensChips.segmentStyle = .capsule; lensChips.target = self; lensChips.action = #selector(lensPicked)
        lensChips.toolTip = "Which lens of the phone to use"
        lensRow = NSStackView(views: [flipButton, lensChips]); lensRow.spacing = 10
        let row = NSStackView(views: [zoomLabel, zoomSlider, evIcon, evSlider, lockButton, torchButton, qualityPop])
        row.spacing = 8
        let st = NSStackView(views: [lensRow, row]); st.orientation = .vertical; st.spacing = 4
        st.edgeInsets = NSEdgeInsets(top: 4, left: 10, bottom: 4, right: 10)
        row.setCustomSpacing(14, after: zoomSlider); row.setCustomSpacing(14, after: torchButton)
        zoomSlider.widthAnchor.constraint(equalToConstant: 96).isActive = true
        evSlider.widthAnchor.constraint(equalToConstant: 64).isActive = true
        zoomLabel.widthAnchor.constraint(equalToConstant: 38).isActive = true
        st.translatesAutoresizingMaskIntoConstraints = false
        addSubview(st)
        NSLayoutConstraint.activate([st.leadingAnchor.constraint(equalTo: leadingAnchor), st.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     st.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func mouseEntered(with e: NSEvent) { isBusy = true }
    override func mouseExited(with e: NSEvent) { isBusy = false }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    var debug: String { "zoom[\(zoomLabel.title)] ev[\(evSlider.isHidden ? "-" : String(Int(evSlider.doubleValue.rounded())))] torch[\(torchButton.isHidden ? "-" : (torchOn ? "on" : "off"))] q[\(qualityPop.titleOfSelectedItem ?? "-")] alpha=\(String(format: "%.1f", alphaValue))" }

    func configure(zoom: Double, zmin: Double, zmax: Double, ev: Int, evmin: Int, evmax: Int, evstep: Double,
                   torch: Bool, hasTorch: Bool, aeLock: Bool, res: Int, fps: Int, can60: Bool) {
        self.zmin = max(zmin, 0.1); self.zmax = max(zmax, self.zmin); self.evstep = evstep
        let canZoom = self.zmax > self.zmin + 0.01
        zoomSlider.isHidden = !canZoom; zoomLabel.isHidden = !canZoom
        setZoom(zoom)
        let canEV = evmax > evmin && evstep > 0
        evSlider.isHidden = !canEV; evIcon.isHidden = !canEV; lockButton.isHidden = !canEV
        evSlider.minValue = Double(evmin); evSlider.maxValue = Double(evmax); evSlider.doubleValue = Double(ev)
        evSlider.numberOfTickMarks = 0
        locked = aeLock; lockButton.image = NSImage(systemSymbolName: aeLock ? "lock.fill" : "lock.open", accessibilityDescription: "Lock exposure")
        torchOn = torch; torchButton.isHidden = !hasTorch; paintTorch()
        qualities = [(720, 30), (1080, 30)] + (can60 ? [(1080, 60)] : [])
        qualityPop.removeAllItems()
        for q in qualities { qualityPop.addItem(withTitle: "\(q.0)p" + (q.1 == 60 ? " 60" : "")) }
        qualityPop.selectItem(at: qualities.firstIndex { $0.0 == res && $0.1 == fps } ?? 1)
        needsLayout = true; superview?.needsLayout = true
    }

    /// Zoom slider is logarithmic: 0.6× → 1× gets as much room as 1× → 1.7×.
    func setZoom(_ z: Double) {
        let lo = log(zmin), hi = log(zmax)
        zoomSlider.doubleValue = hi > lo ? (log(max(z, zmin)) - lo) / (hi - lo) : 0
        zoomLabel.title = z < 0.95 || abs(z - z.rounded()) > 0.05 ? String(format: "%.1f×", z) : "\(Int(z.rounded()))×"
    }
    @objc private func zoomMoved() {
        let z = exp(log(zmin) + zoomSlider.doubleValue * (log(zmax) - log(zmin)))
        let snapped = abs(z - 1) < 0.04 ? 1 : z                 // a gentle detent at 1×
        setZoom(snapped); onZoom?(snapped)
    }
    /// Lens chips for the side in use (e.g. 0.6 · 1× · 2× · Tele); `items` are (title, index in the window's camera list).
    func setLenses(_ items: [(String, Int)], selected: Int?, canFlip: Bool) {
        flipButton.isHidden = !canFlip
        lensIndex = items.map { $0.1 }
        lensChips.segmentCount = items.count
        for (i, it) in items.enumerated() { lensChips.setLabel(it.0, forSegment: i); lensChips.setWidth(0, forSegment: i) }
        lensChips.isHidden = items.count < 2
        lensRow.isHidden = lensChips.isHidden && !canFlip
        if let sel = selected, let i = lensIndex.firstIndex(of: sel) { lensChips.selectedSegment = i } else { lensChips.selectedSegment = -1 }
        needsLayout = true; superview?.needsLayout = true
    }
    var lensDebug: String { (0..<lensChips.segmentCount).map { (lensChips.selectedSegment == $0 ? "*" : "") + (lensChips.label(forSegment: $0) ?? "") }.joined(separator: ",") + (flipButton.isHidden ? "" : " flip") }
    @objc private func lensPicked() { let i = lensChips.selectedSegment; if i >= 0, i < lensIndex.count { onLens?(lensIndex[i]) } }
    @objc private func flipTapped() { onFlip?() }
    @objc private func zoomReset() { setZoom(1); onZoom?(1) }
    @objc private func evMoved() {
        let v = Int(evSlider.doubleValue.rounded())
        evSlider.toolTip = String(format: "Exposure %+.1f EV", Double(v) * evstep)
        onEV?(v)
    }
    @objc private func lockTapped() {
        locked.toggle()
        lockButton.image = NSImage(systemSymbolName: locked ? "lock.fill" : "lock.open", accessibilityDescription: "Lock exposure")
        onAELock?(locked)
    }
    @objc private func torchTapped() { torchOn.toggle(); paintTorch(); onTorch?(torchOn) }
    private func paintTorch() {
        torchButton.image = NSImage(systemSymbolName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill", accessibilityDescription: "Flashlight")
        torchButton.contentTintColor = torchOn ? .systemYellow : .white
    }
    @objc private func qualityPicked() {
        let i = qualityPop.indexOfSelectedItem
        guard i >= 0, i < qualities.count else { return }
        onQuality?(qualities[i].0, qualities[i].1)
    }
}
