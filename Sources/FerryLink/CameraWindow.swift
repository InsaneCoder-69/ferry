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
    private(set) var framesShown = 0
    private var turn = 1                    // quarter turns clockwise applied to the picture
    private var flip = false
    var snapshotPath: String?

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
        for (sym, tip, sel) in [("arrow.triangle.2.circlepath.camera", "Switch camera", #selector(switchCamera)),
                                ("rotate.right", "Rotate", #selector(turnPicture)), ("arrow.left.and.right.righttriangle.left.righttriangle.right", "Mirror", #selector(toggleFlip))] {
            let b = NSButton(image: NSImage(systemSymbolName: sym, accessibilityDescription: tip)!, target: self, action: sel)
            b.bezelStyle = .texturedRounded; b.toolTip = tip; stack.addArrangedSubview(b)
        }
        let acc = NSTitlebarAccessoryViewController(); acc.view = stack; acc.layoutAttribute = .trailing
        win.addTitlebarAccessoryViewController(acc)
        win.subtitle = "Starting…"
    }
    required init?(coder: NSCoder) { fatalError() }

    func start(front: Bool) {
        self.front = front
        send(["t": "camera_start", "front": front])
        showWindow(nil); NSApp.activate(ignoringOtherApps: true)
    }

    @objc func switchCamera() {
        send(["t": "camera_stop"])
        box.display.flushAndRemoveImage(); needKey = true
        window?.subtitle = "Switching…"
        let next = !front
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.start(front: next) }
    }
    @objc func turnPicture() { turn = (turn + 1) % 4; layout() }
    @objc func toggleFlip() { flip.toggle(); layout() }

    func phoneState(_ m: [String: Any]) {
        switch m["state"] as? String {
        case "asking": window?.subtitle = "Allow the camera on your phone"
        case "on":
            front = m["front"] as? Bool ?? front
            // Sensor orientation (degrees clockwise) turns the picture upright for a phone held upright.
            turn = ((m["rot"] as? Int ?? 90) / 90) % 4
            if front { turn = (4 - turn) % 4 }
            flip = front
            window?.subtitle = (front ? "Front" : "Back") + " camera · live · capture this window in OBS to use it as a webcam"
            layout()
        case "off":
            window?.subtitle = "Off" + ((m["reason"] as? String).map { " (\($0))" } ?? "")
            box.display.flushAndRemoveImage(); needKey = true
        default: break
        }
    }

    func phoneGone() { window?.subtitle = "Phone disconnected" }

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
    }
}
