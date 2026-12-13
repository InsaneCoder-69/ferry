import AppKit

/// A live copy indicator that grows out of the MacBook notch while Ferry's window is out of sight, laid out
/// the way Apple lays out a Live Activity in the iPhone's Dynamic Island (HIG, "Live Activities"):
///
/// - Compact: black, flush with the notch, one piece of information split across it: a progress ring on
///   the leading side, the percentage on the trailing side, both in one tint, snug against the notch.
/// - Expanded (hover): the same ring and percentage slide outward with the shape (existing elements move,
///   nothing is removed and re-added); below them appear the file, the numbers, a progress bar and one
///   action, Stop.
///
/// On Macs without a notch (or on an external display) it is a pill at the top centre, under the menu bar.
///
/// One borderless, non-activating panel that never takes focus. While collapsed it ignores the mouse
/// completely, so the menu bar beside the notch keeps working. It is not shown on full-screen spaces.
/// Everything moves with Core Animation springs, so it runs at the display's refresh rate.
final class NotchIsland: NSObject {
    /// Called when the Stop button is clicked.
    var onStop: (() -> Void)?
    /// Asked ~10 times a second: should the island be on screen (copying, and the main window out of sight)?
    var shouldShow: () -> Bool = { false }

    private var panel: NSPanel?
    private let view = IslandView()
    private var timer: Timer?
    private var expanded = false
    private var pendingHover: DispatchWorkItem?
    private var mouseMonitors: [Any] = []
    /// An invisible window exactly over the closed island. macOS tells its tracking area the moment the pointer
    /// enters or leaves, whichever app is in front, so the island answers on the next frame instead of waiting
    /// for a poll. (A system-wide pointer monitor is not enough: it gets no events while another app is active
    /// unless Ferry is granted Input Monitoring, which it never asks for.)
    private var tracker: NSPanel?
    private(set) var trackerHits = 0
    private var finishing: DispatchWorkItem?
    private var copying = false

    // Geometry, recomputed whenever the island appears (screens can change).
    private var notch = NSRect.zero         // the notch, in screen coordinates (zero width if none)
    private var hasNotch: Bool { notch.width > 0 }

    // MARK: Public

    /// New progress while copying. `fraction` is 0...1.
    func update(fraction: Double, title: String, detail: String, toPhone: Bool) {
        finishing?.cancel()
        finishing = nil
        copying = true
        view.setProgress(fraction, title: title, detail: detail, toPhone: toPhone)
        startWatching()
    }

    /// The batch ended: show the result for a moment, then tuck back into the notch.
    /// cancelled: stopped by the person (Stop here or Cancel on the phone): "Cancelled", not a failure.
    func finish(ok: Bool, title: String, cancelled: Bool = false) {
        copying = false
        guard panel?.isVisible == true else { stopWatching(); return }
        view.setDone(ok: ok, title: title, cancelled: cancelled)
        let work = DispatchWorkItem { [weak self] in self?.dismiss() }
        finishing = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: work)
    }

    /// Removes it at once (window closed, app quitting).
    func close() {
        finishing?.cancel()
        copying = false
        stopWatching()
        panel?.orderOut(nil)
    }

    // MARK: Showing and hiding

    /// Pointer moves anywhere on screen, delivered as they happen (watching the pointer needs no permission;
    /// only keystrokes would). Installed only while the island is on screen.
    private func startTrackingMouse() {
        placeTracker()
        guard mouseMonitors.isEmpty else { return }
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: kinds, handler: { [weak self] _ in self?.globalHits += 1; self?.hover() }) { mouseMonitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: kinds, handler: { [weak self] e in self?.localHits += 1; self?.hover(); return e }) { mouseMonitors.append(l) }
    }

    private func stopTrackingMouse() {
        tracker?.orderOut(nil)
        mouseMonitors.forEach(NSEvent.removeMonitor)
        mouseMonitors.removeAll()
        pendingHover?.cancel()
        pendingHover = nil
    }

    private func startWatching() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in self?.watch() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        watch()
    }

    private func stopWatching() {
        timer?.invalidate()
        timer = nil
        stopTrackingMouse()
    }

    private func watch() {
        let want = copying && shouldShow()
        if want, panel?.isVisible != true { appear() }
        if !want, copying, panel?.isVisible == true {
            panel?.orderOut(nil)
            stopTrackingMouse()
            setExpanded(false, animated: false)
        }
        if panel?.isVisible == true, !expanded { placeTracker() }   // follows the island when its wings resize
        hover()      // also catches a pointer that was already resting there when the island appeared
    }

    /// Puts the tracking window over the closed island (or takes it away while the island is open: then the
    /// island's own tracking area, and its Stop button, take the pointer).
    private func placeTracker() {
        guard let panel, panel.isVisible, !expanded else { tracker?.orderOut(nil); return }
        var r = view.islandFrame.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY).insetBy(dx: -2, dy: 0)
        r.origin.y -= 1
        r.size.height += 1
        let t = tracker ?? makeTracker()
        tracker = t
        if t.frame != r { t.setFrame(r, display: false) }
        if !t.isVisible { t.orderFrontRegardless() }
    }

    private func makeTracker() -> NSPanel {
        let t = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        t.isOpaque = false
        t.backgroundColor = NSColor(white: 0, alpha: 0.01)   // not fully clear: the window server skips windows it sees as empty
        t.hasShadow = false
        t.level = .statusBar
        t.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        t.isReleasedWhenClosed = false
        t.hidesOnDeactivate = false
        t.ignoresMouseEvents = false
        t.animationBehavior = .none
        let v = TrackerView()
        v.onPointer = { [weak self] in self?.trackerHits += 1; self?.hover() }
        t.contentView = v
        return t
    }

    /// Opens when the pointer reaches the island, closes shortly after it leaves.
    private func hover() {
        guard let panel, panel.isVisible else { return }
        let mouse = NSEvent.mouseLocation
        // While collapsed the target is the pill itself, stretched up past the top of the screen (a pointer
        // pushed against the top edge sits exactly on it); while open, a little larger, so its edge doesn't flicker.
        var hot = view.islandFrame.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
        hot = expanded ? hot.insetBy(dx: -10, dy: -10) : hot.insetBy(dx: -2, dy: 0)
        hot.size.height += 20
        let inside = hot.contains(mouse)
        guard inside != expanded else { pendingHover?.cancel(); pendingHover = nil; return }
        // Arriving opens it at once, in the same frame. Leaving waits a moment, so a slip off its edge doesn't
        // snap it shut.
        if inside { pendingHover?.cancel(); pendingHover = nil; setExpanded(true, animated: true); return }
        guard pendingHover == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingHover = nil
            let m = NSEvent.mouseLocation
            var h = self.view.islandFrame.offsetBy(dx: panel.frame.minX, dy: panel.frame.minY)
            h = self.expanded ? h.insetBy(dx: -10, dy: -10) : h.insetBy(dx: -2, dy: 0)
            h.size.height += 20
            if h.contains(m) != self.expanded { self.setExpanded(!self.expanded, animated: true) }
        }
        pendingHover = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
    }

    private func appear() {
        let screen = NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        if screen.safeAreaInsets.top > 0, let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea {
            notch = NSRect(x: l.maxX, y: screen.frame.maxY - screen.safeAreaInsets.top,
                           width: r.minX - l.maxX, height: screen.safeAreaInsets.top)
        } else {
            notch = NSRect(x: screen.frame.midX, y: screen.visibleFrame.maxY, width: 0, height: 0)
        }
        let size = NSSize(width: 480, height: max(notch.height, 30) + 100)
        // With a notch the panel's top edge is the screen's top edge; without one it hangs under the menu bar.
        let top = hasNotch ? screen.frame.maxY : screen.visibleFrame.maxY - 6
        let frame = NSRect(x: (hasNotch ? notch.midX : screen.frame.midX) - size.width / 2, y: top - size.height,
                           width: size.width, height: size.height)
        let p = panel ?? makePanel()
        panel = p
        p.setFrame(frame, display: false)
        view.frame = NSRect(origin: .zero, size: size)
        view.reset()
        view.configure(notchWidth: notch.width, notchHeight: notch.height, attached: hasNotch)
        expanded = false
        view.layout(expanded: false, animated: false)
        p.ignoresMouseEvents = true
        p.orderFrontRegardless()
        view.emerge()
        startTrackingMouse()
    }

    private func setExpanded(_ e: Bool, animated: Bool) {
        expanded = e
        panel?.ignoresMouseEvents = !e       // collapsed: clicks go straight through to the menu bar
        view.layout(expanded: e, animated: animated)
        placeTracker()
    }

    private func dismiss() {
        finishing = nil
        guard !copying else { return }
        stopWatching()
        setExpanded(false, animated: true)
        view.retreat { [weak self] in
            guard let self, !self.copying else { return }
            self.panel?.orderOut(nil)
            self.stopTrackingMouse()
        }
    }

    private func makePanel() -> NSPanel {
        let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        p.hidesOnDeactivate = false
        p.becomesKeyOnlyIfNeeded = true
        p.animationBehavior = .none
        p.contentView = view
        view.onPointer = { [weak self] in self?.hover() }
        view.stop.target = self
        view.stop.action = #selector(stopClicked)
        return p
    }

    @objc private func stopClicked() { onStop?() }

    // MARK: Test hooks (screenshots)

    /// Shows the island as it would look, for the screenshot tool.
    func showForSnapshot(expanded e: Bool) {
        copying = true
        appear()
        setExpanded(e, animated: false)
    }
    var snapshotWindow: NSWindow? { panel }
    var isOpen: Bool { expanded }
    private(set) var globalHits = 0, localHits = 0
}

/// The tracking window's content: reports the pointer entering and leaving.
private final class TrackerView: NSView {
    var onPointer: (() -> Void)?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { onPointer?() }
    override func mouseMoved(with event: NSEvent) { onPointer?() }
    override func mouseExited(with event: NSEvent) { onPointer?() }
}

/// A button that works in a panel that never becomes key.
private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The black island and everything on it. Every part is a Core Animation layer (except the Stop button), so
/// the shape and the parts riding on it move together on one spring, on the GPU, at the display's rate.
final class IslandView: NSView {
    // The island itself: one path, so its edges can flare into the menu bar like the notch's own corners.
    private let shape = CAShapeLayer()
    // Compact parts: they stay on screen in both states and slide with the island's edges.
    private let ringTrack = CAShapeLayer()
    private let ring = CAShapeLayer()
    private let glyph = CALayer()                 // the direction arrow, or the finish mark
    private let percent = CATextLayer()
    // Expanded parts.
    private let title = CATextLayer()
    private let detail = CATextLayer()
    private let barTrack = CALayer()
    private let barFill = CALayer()
    fileprivate let stop: NSButton = FirstMouseButton()
    fileprivate var onPointer: (() -> Void)?

    private var notchW: CGFloat = 0
    private var notchH: CGFloat = 0
    private var attached = true
    private var fraction: Double = 0
    private var isExpanded = false
    private var done = false
    private var toPhone = true
    private var target = NSSize.zero

    // Geometry, in points.
    private var wing: CGFloat = 44               // each side of the notch, compact: sized to its content (see fitWings)
    private let gap: CGFloat = 9                 // between the content and the notch
    private let outer: CGFloat = 11              // between the content and the island's outer edge
    private let shoulder: CGFloat = 6            // the concave flare where the island meets the screen's top edge
    private let margin: CGFloat = 18             // content inset, expanded (concentric with the outer corner)
    private var strip: CGFloat { attached ? notchH : 30 }   // height of the row beside the notch

    private var tint: NSColor { .controlAccentColor }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        shape.fillColor = NSColor.black.cgColor
        layer?.addSublayer(shape)

        for l in [ringTrack, ring] {
            l.fillColor = nil
            l.lineWidth = 2.5
            l.lineCap = .round
            // Mirror (so it runs clockwise), then turn so it starts at 12 o'clock.
            l.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 2).scaledBy(x: -1, y: 1))
            layer?.addSublayer(l)
        }
        ringTrack.strokeColor = NSColor(white: 1, alpha: 0.16).cgColor
        ring.strokeEnd = 0
        glyph.contentsGravity = .center
        layer?.addSublayer(glyph)
        layer?.addSublayer(percent)

        let rounded = { (size: CGFloat, weight: NSFont.Weight) -> NSFont in
            let f = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
            return f.fontDescriptor.withDesign(.rounded).flatMap { NSFont(descriptor: $0, size: size) } ?? f
        }
        setText(percent, font: rounded(13, .semibold), color: tint, align: .center)
        setText(title, font: .systemFont(ofSize: 13, weight: .semibold), color: .white, align: .left)
        title.truncationMode = .middle
        setText(detail, font: rounded(11, .medium), color: NSColor(white: 1, alpha: 0.6), align: .left)
        detail.truncationMode = .end
        barTrack.backgroundColor = NSColor(white: 1, alpha: 0.16).cgColor
        barTrack.cornerRadius = 2.5
        barTrack.masksToBounds = true
        barFill.anchorPoint = CGPoint(x: 0, y: 0.5)
        barFill.cornerRadius = 2.5
        barTrack.addSublayer(barFill)
        for l in [title, detail, barTrack] as [CALayer] {
            l.opacity = 0
            layer?.addSublayer(l)
        }

        stop.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Stop copying")?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .bold))
        stop.isBordered = false
        stop.wantsLayer = true
        stop.layer?.backgroundColor = NSColor(white: 1, alpha: 0.16).cgColor
        stop.layer?.cornerRadius = 14
        stop.contentTintColor = .white
        stop.toolTip = "Stop copying"
        stop.setAccessibilityLabel("Stop copying")
        stop.alphaValue = 0
        // P5.6: the island is drawn with layers, which VoiceOver can't read; the view speaks for them.
        setAccessibilityElement(true); setAccessibilityRole(.progressIndicator)
        addSubview(stop)
        applyTint()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }

    // While open the island's own window takes the pointer: report it leaving (and coming back).
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        guard target != .zero else { return }
        addTrackingArea(NSTrackingArea(rect: islandFrame.insetBy(dx: -10, dy: -10),
                                       options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways], owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { onPointer?() }
    override func mouseMoved(with event: NSEvent) { onPointer?() }
    override func mouseExited(with event: NSEvent) { onPointer?() }

    private func setText(_ l: CATextLayer, font: NSFont, color: NSColor, align: CATextLayerAlignmentMode) {
        l.font = font
        l.fontSize = font.pointSize
        l.foregroundColor = color.cgColor
        l.alignmentMode = align
        l.contentsScale = 2
        l.actions = ["contents": NSNull(), "bounds": NSNull()]   // text swaps instantly; only moves animate
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        for l in [percent, title, detail, glyph] as [CALayer] { l.contentsScale = scale }
        setGlyph()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTint()
    }

    /// The key colour (the person's accent colour), on everything that shows progress.
    private func applyTint() {
        let c = done ? NSColor.systemGreen : tint
        ring.strokeColor = tint.cgColor
        barFill.backgroundColor = c.cgColor
        percent.foregroundColor = c.cgColor
    }

    /// The island's current rectangle, in this view's coordinates (used for hover).
    var islandFrame: NSRect {
        return NSRect(x: bounds.midX - target.width / 2, y: bounds.maxY - target.height, width: target.width, height: target.height)
    }

    func configure(notchWidth: CGFloat, notchHeight: CGFloat, attached a: Bool) {
        notchW = notchWidth
        notchH = a ? notchHeight : 0
        attached = a
    }

    // MARK: Content

    func setProgress(_ f: Double, title t: String, detail d: String, toPhone up: Bool) {
        let wasDone = done
        fraction = min(1, max(0, f))
        done = false
        if wasDone || up != toPhone || glyph.contents == nil { toPhone = up; setGlyph() }
        if wasDone {
            ring.isHidden = false
            ringTrack.isHidden = false
            applyTint()
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        percent.string = "\(Int((fraction * 100).rounded(.down)))%"
        fitWings()
        title.string = t
        detail.string = d
        CATransaction.commit()
        CATransaction.begin()
        CATransaction.setAnimationDuration(Motion.allowed ? 0.25 : 0)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        ring.strokeEnd = fraction
        barFill.bounds.size.width = barTrack.bounds.width * fraction
        CATransaction.commit()
        if isExpanded { stop.isHidden = false }
        setAccessibilityLabel((up ? "Copying to the phone: " : "Copying to the Mac: ") + t + (d.isEmpty ? "" : ", " + d))
        setAccessibilityValue("\(Int((fraction * 100).rounded(.down))) percent")
    }

    func setDone(ok: Bool, title t: String, cancelled: Bool = false) {
        done = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.isHidden = true
        ringTrack.isHidden = true
        setGlyph(finished: ok, cancelled: cancelled)
        percent.string = cancelled ? "Stopped" : "Done"
        fitWings()
        let tint: NSColor = cancelled ? .systemGray : ok ? .systemGreen : .systemOrange
        percent.foregroundColor = tint.cgColor
        barFill.backgroundColor = tint.cgColor
        title.string = t
        detail.string = cancelled ? "Cancelled" : ok ? "Finished" : "Not everything was copied: open Ferry for details"
        CATransaction.commit()
        stop.isHidden = true
        setAccessibilityLabel(t + ", " + (detail.string as? String ?? ""))
        setAccessibilityValue(cancelled ? "Cancelled" : ok ? "Done" : "Not everything was copied")
        Motion.pop(glyph, ratio: 0.75)
    }

    /// Width of the percentage as drawn.
    private var percentWidth: CGFloat {
        guard let t = percent.string as? String, let f = percent.font as? NSFont else { return 0 }
        return ceil((t as NSString).size(withAttributes: [.font: f]).width)
    }

    /// Both wings are as wide as the wider of their two contents needs, the same on each side (so the island
    /// stays centred on the notch), and nothing ever slides under the camera. When the text grows
    /// ("9%" → "10%" → "100%" → "Done") the island widens on its spring.
    private func fitWings() {
        let need = max(ringD, percentWidth, 20) + gap + outer
        guard abs(need - wing) > 0.5 else { return }
        wing = need
        if !isExpanded, target != .zero { DispatchQueue.main.async { [weak self] in
            guard let self, !self.isExpanded else { return }
            self.layout(expanded: false, animated: true)
        } }
    }

    private func setGlyph(finished: Bool? = nil, cancelled: Bool = false) {
        let scale = window?.backingScaleFactor ?? 2
        let image: NSImage?
        if let ok = finished {
            let c: NSColor = cancelled ? .systemGray : ok ? .systemGreen : .systemOrange
            image = NSImage(systemSymbolName: cancelled ? "xmark.circle.fill" : ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: ringD + 2, weight: .semibold)
                    .applying(.init(paletteColors: [.black, c])))
        } else {
            image = NSImage(systemSymbolName: toPhone ? "arrow.up" : "arrow.down", accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 8, weight: .heavy)
                    .applying(.init(paletteColors: [.white])))
        }
        glyph.contents = image?.layerContents(forContentsScale: scale)
        glyph.contentsScale = scale
    }

    // MARK: Layout and motion

    private var ringD: CGFloat { attached ? min(18, max(14, notchH - 14)) : 16 }

    private func size(expanded e: Bool) -> NSSize {
        if e { return NSSize(width: max(notchW + 2 * 92, 400), height: strip + 80) }
        return attached ? NSSize(width: notchW + 2 * wing, height: notchH) : NSSize(width: 92 + max(percentWidth, 20), height: 30)
    }

    /// Bottom corner radius. Expanded it is large, so content inset by `margin` sits concentric inside it.
    private func radius(expanded e: Bool, size s: NSSize) -> CGFloat {
        if e { return 32 }
        return attached ? min(12, max(8, notchH / 2.8)) : s.height / 2
    }

    /// The island's outline. Attached to the notch its top corners flare outward (concave), the way the
    /// notch itself meets the top of the screen; free-standing they are ordinary rounded corners. Every
    /// version has the same elements in the same order, so Core Animation can morph one into another.
    private func path(size s: NSSize, radius r: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let x0 = bounds.midX - s.width / 2, x1 = bounds.midX + s.width / 2
        let top = bounds.maxY, y0 = top - s.height
        let r = min(r, s.height / 2, s.width / 2)
        let k: CGFloat = 0.38                    // control-point inset: a smoother, squircle-like corner than a circle's 0.45
        if attached {
            let f = min(shoulder, s.height - r)
            p.move(to: CGPoint(x: x0 - f, y: top))
            p.addCurve(to: CGPoint(x: x0, y: top - f), control1: CGPoint(x: x0 - f * k, y: top), control2: CGPoint(x: x0, y: top - f * k))
        } else {
            p.move(to: CGPoint(x: x0 + r, y: top))
            p.addCurve(to: CGPoint(x: x0, y: top - r), control1: CGPoint(x: x0 + r * k, y: top), control2: CGPoint(x: x0, y: top - r * k))
        }
        p.addLine(to: CGPoint(x: x0, y: y0 + r))
        p.addCurve(to: CGPoint(x: x0 + r, y: y0), control1: CGPoint(x: x0, y: y0 + r * k), control2: CGPoint(x: x0 + r * k, y: y0))
        p.addLine(to: CGPoint(x: x1 - r, y: y0))
        p.addCurve(to: CGPoint(x: x1, y: y0 + r), control1: CGPoint(x: x1 - r * k, y: y0), control2: CGPoint(x: x1, y: y0 + r * k))
        if attached {
            let f = min(shoulder, s.height - r)
            p.addLine(to: CGPoint(x: x1, y: top - f))
            p.addCurve(to: CGPoint(x: x1 + f, y: top), control1: CGPoint(x: x1, y: top - f * k), control2: CGPoint(x: x1 + f * k, y: top))
        } else {
            p.addLine(to: CGPoint(x: x1, y: top - r))
            p.addCurve(to: CGPoint(x: x1 - r, y: top), control1: CGPoint(x: x1, y: top - r * k), control2: CGPoint(x: x1 - r * k, y: top))
        }
        p.closeSubpath()
        return p
    }

    /// Sets `value` for `key` on `layer`; when animating, it travels there on the island's spring, starting
    /// from wherever it is on screen right now (so a hover in and out mid-motion never jumps).
    private func spring(_ l: CALayer, _ key: String, _ value: Any, expanding e: Bool, go: Bool) {
        if go {
            let a = CASpringAnimation(keyPath: key)
            a.fromValue = l.presentation()?.value(forKeyPath: key) ?? l.value(forKeyPath: key)
            a.toValue = value
            // Apple's spring model: opening settles with a small, quick give; closing has none.
            Motion.spring(a, duration: e ? 0.3 : 0.24, bounce: e ? 0.12 : 0)
            l.add(a, forKey: key)
        }
        l.setValue(value, forKeyPath: key)
    }

    func layout(expanded e: Bool, animated: Bool) {
        isExpanded = e
        let s = size(expanded: e)
        target = s
        let go = animated && Motion.allowed
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds

        spring(shape, "path", path(size: s, radius: radius(expanded: e, size: s)), expanding: e, go: go)

        // The strip beside the notch: ring leading, percentage trailing. Same parts in both states; they ride
        // the island's edges outward when it opens.
        let left = bounds.midX - s.width / 2, right = bounds.midX + s.width / 2
        let stripY = bounds.maxY - strip / 2
        // Compact: each part centred in its wing, between the outer padding and the gap before the notch.
        let ringX: CGFloat
        if e { ringX = left + margin + 2 + ringD / 2 }
        else if attached { ringX = left + outer + (wing - outer - gap) / 2 }
        else { ringX = left + 9 + ringD / 2 }
        let ringC = CGPoint(x: ringX, y: stripY)
        let circle = CGPath(ellipseIn: CGRect(x: -ringD / 2, y: -ringD / 2, width: ringD, height: ringD), transform: nil)
        for l in [ringTrack, ring] {
            l.path = circle
            l.bounds = .zero
            spring(l, "position", NSValue(point: ringC), expanding: e, go: go)
        }
        glyph.bounds = CGRect(x: 0, y: 0, width: ringD + 4, height: ringD + 4)
        spring(glyph, "position", NSValue(point: ringC), expanding: e, go: go)

        let pw = max(percentWidth, 20) + 4, ph: CGFloat = 17
        percent.bounds = CGRect(x: 0, y: 0, width: pw, height: ph)
        let px: CGFloat
        if e { px = right - margin - 2 - pw / 2 + 2 }
        else if attached { px = right - outer - (wing - outer - gap) / 2 }
        else { px = right - 10 - pw / 2 + 2 }
        spring(percent, "position", NSValue(point: CGPoint(x: px, y: stripY - 1)), expanding: e, go: go)

        // Below the strip (expanded only): file and numbers, Stop, and the bar along the bottom.
        let textX = left + margin + 2
        let stopD: CGFloat = 28
        let stopX = right - margin - stopD
        let textW = stopX - 10 - textX
        let bodyTop = bounds.maxY - strip - 10
        title.frame = CGRect(x: textX, y: bodyTop - 17, width: textW, height: 17)
        detail.frame = CGRect(x: textX, y: bodyTop - 17 - 16, width: textW, height: 15)
        let barY = bounds.maxY - s.height + margin
        let barW = s.width - 2 * (margin + 2)
        barTrack.frame = CGRect(x: textX, y: barY, width: barW, height: 5)
        barFill.position = CGPoint(x: 0, y: 2.5)
        barFill.bounds = CGRect(x: 0, y: 0, width: barW * fraction, height: 5)
        CATransaction.commit()
        stop.frame = NSRect(x: stopX, y: bodyTop - 17 - 16 + (32 - stopD) / 2, width: stopD, height: stopD)
        stop.isHidden = done

        updateTrackingAreas()
        reveal([title, detail, barTrack], visible: e, animated: go)
        NSAnimationContext.runAnimationGroup { c in
            c.duration = go ? (e ? 0.18 : 0.07) : 0
            c.timingFunction = CAMediaTimingFunction(name: e ? .easeOut : .easeIn)
            stop.animator().alphaValue = e ? 1 : 0
        }
    }

    /// The expanded parts come in a beat after the shape starts to open, settling down out of the notch;
    /// they leave quickly, before the shape has finished closing.
    private func reveal(_ layers: [CALayer], visible: Bool, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for l in layers {
            if animated {
                let o = CABasicAnimation(keyPath: "opacity")
                o.fromValue = l.presentation()?.opacity ?? l.opacity
                o.toValue = visible ? 1 : 0
                o.duration = visible ? 0.18 : 0.07
                o.beginTime = CACurrentMediaTime() + (visible ? 0.02 : 0)
                o.fillMode = .backwards
                o.timingFunction = CAMediaTimingFunction(name: visible ? .easeOut : .easeIn)
                l.add(o, forKey: "reveal")
                if visible {
                    let m = CABasicAnimation(keyPath: "transform.translation.y")
                    m.fromValue = 6
                    m.toValue = 0
                    m.duration = 0.24
                    m.beginTime = o.beginTime
                    m.fillMode = .backwards
                    m.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1)
                    l.add(m, forKey: "settle")
                }
            }
            l.opacity = visible ? 1 : 0
        }
        CATransaction.commit()
    }

    /// Grows out of the notch: starts exactly as the notch (black on black, so invisible) and springs out.
    func emerge() {
        guard Motion.allowed else { return }
        let from = attached ? path(size: NSSize(width: notchW, height: notchH), radius: radius(expanded: false, size: target))
                            : path(size: NSSize(width: 40, height: 12), radius: 6)
        let a = CASpringAnimation(keyPath: "path")
        a.fromValue = from
        a.toValue = shape.path
        Motion.spring(a, duration: 0.4, bounce: 0.1)
        shape.add(a, forKey: "emerge")
        let f = CABasicAnimation(keyPath: "opacity")
        f.fromValue = 0
        f.toValue = 1
        f.duration = 0.3
        f.beginTime = CACurrentMediaTime() + 0.1
        f.fillMode = .backwards
        for l in [ring, ringTrack, glyph, percent] as [CALayer] { l.add(f, forKey: "in") }
        if !attached { shape.add(f, forKey: "in") }
    }

    /// Shrinks back into the notch (or fades away without one), then calls `done`.
    func retreat(_ completion: @escaping () -> Void) {
        guard Motion.allowed else { completion(); return }
        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        let to = attached ? path(size: NSSize(width: notchW, height: notchH), radius: radius(expanded: false, size: target))
                          : path(size: NSSize(width: 40, height: 12), radius: 6)
        let a = CABasicAnimation(keyPath: "path")
        a.fromValue = shape.presentation()?.path ?? shape.path
        a.toValue = to
        a.duration = 0.38
        a.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.6, 1)
        a.fillMode = .forwards
        a.isRemovedOnCompletion = false
        shape.add(a, forKey: "retreat")
        let o = CABasicAnimation(keyPath: "opacity")
        o.toValue = 0
        o.duration = 0.18
        o.fillMode = .forwards
        o.isRemovedOnCompletion = false
        for l in [ring, ringTrack, glyph, percent, title, detail, barTrack] as [CALayer] { l.add(o, forKey: "out") }
        if !attached { shape.add(o, forKey: "out") }
        CATransaction.commit()
        NSAnimationContext.runAnimationGroup { c in c.duration = 0.15; stop.animator().alphaValue = 0 }
    }

    /// Clears what `retreat` left behind, before the next appearance.
    func reset() {
        for l in [shape, ring, ringTrack, glyph, percent, title, detail, barTrack] as [CALayer] { l.removeAllAnimations() }
        if done {
            done = false
            ring.isHidden = false
            ringTrack.isHidden = false
            setGlyph()
            applyTint()
        }
    }
}
