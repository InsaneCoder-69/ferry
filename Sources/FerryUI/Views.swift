import AppKit
import FerryCore
import MTPKit
import UniformTypeIdentifiers

// MARK: - Helpers

func symbol(_ name: String, size: CGFloat = 0, weight: NSFont.Weight = .regular) -> NSImage? {
    let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)
    guard size > 0 else { return img }
    return img?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
}

func label(_ text: String = "", size: CGFloat = NSFont.systemFontSize, weight: NSFont.Weight = .regular,
           color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingMiddle
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

let byteFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.countStyle = .file
    return f
}()

func bytes(_ n: UInt64) -> String { byteFormatter.string(fromByteCount: Int64(clamping: n)) }

/// Saves a PNG of the whole window, titlebar and toolbar included.
public func snapshotPNG(of window: NSWindow, to url: URL) {
    guard let view = window.contentView?.superview ?? window.contentView else { return }
    view.layoutSubtreeIfNeeded()
    view.displayIfNeeded()
    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
    view.cacheDisplay(in: view.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: url)
}

// MARK: - Motion (Core Animation; nothing runs when Reduce Motion is on)

enum Motion {
    static var allowed: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Fades a view in or out. `isHidden` is set only once a fade-out has finished, and only if no fade-in
    /// started meanwhile, so hit-testing and tests see the final state.
    static func fade(_ v: NSView, visible: Bool, duration: Double = 0.25) {
        v.wantsLayer = true
        if visible {
            if !v.isHidden && v.alphaValue >= 1 { return }
            v.isHidden = false
            guard allowed else { v.alphaValue = 1; return }
            if v.alphaValue >= 1 { v.alphaValue = 0 }
            NSAnimationContext.runAnimationGroup { c in
                c.duration = duration
                c.timingFunction = CAMediaTimingFunction(name: .easeOut)
                v.animator().alphaValue = 1
            }
        } else {
            guard !v.isHidden else { return }
            guard allowed else { v.isHidden = true; v.alphaValue = 1; return }
            NSAnimationContext.runAnimationGroup({ c in
                c.duration = duration
                c.timingFunction = CAMediaTimingFunction(name: .easeIn)
                v.animator().alphaValue = 0
            }, completionHandler: {
                if v.alphaValue == 0 { v.isHidden = true; v.alphaValue = 1 }
            })
        }
    }

    /// A slow, endless "breathing" pulse (scale and opacity), for waiting states.
    static func breathe(_ layer: CALayer?) {
        guard let layer, allowed else { return }
        let a = CAAnimationGroup()
        let s = CABasicAnimation(keyPath: "transform.scale"); s.fromValue = 1.0; s.toValue = 1.06
        let o = CABasicAnimation(keyPath: "opacity"); o.fromValue = 1.0; o.toValue = 0.55
        a.animations = [s, o]
        a.duration = 1.4
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(a, forKey: "breathe")
    }

    /// A springy pop, for a moment that just happened (copy finished, error appeared).
    static func pop(_ layer: CALayer?, ratio: CGFloat? = nil) {
        guard let layer, allowed else { return }
        let a = CASpringAnimation(keyPath: "transform.scale")
        a.fromValue = 0.6
        a.toValue = 1.0
        a.damping = 9
        a.stiffness = 220
        a.initialVelocity = 6
        if let ratio { spring(a, duration: 0.35, bounce: 1 - ratio); a.initialVelocity = 0 }
        a.duration = a.settlingDuration
        layer.add(a, forKey: "pop")
    }

    /// Apple's spring model (WWDC23 "Animate with springs"): a perceived duration and a bounce from 0 (no
    /// overshoot) up; Apple calls anything past about 0.4 exaggerated for UI. Mass 1,
    /// stiffness (2π/duration)², damping 4π(1 − bounce)/duration, so the damping ratio is 1 − bounce.
    static func spring(_ a: CASpringAnimation, duration: CGFloat, bounce: CGFloat) {
        a.mass = 1
        a.stiffness = pow(2 * .pi / duration, 2)
        a.damping = 4 * .pi * (1 - bounce) / duration
        a.duration = a.settlingDuration
    }

    /// A gentle up-and-down float, for the empty-folder arrow.
    static func float(_ layer: CALayer?) {
        guard let layer, allowed else { return }
        let a = CABasicAnimation(keyPath: "transform.translation.y")
        a.fromValue = 0
        a.toValue = 5
        a.duration = 1.1
        a.autoreverses = true
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(a, forKey: "float")
    }

    /// Scale animations need the layer to scale around its centre, not its corner.
    static func centreAnchor(_ v: NSView) {
        v.wantsLayer = true
        guard let l = v.layer else { return }
        let f = l.frame
        l.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        l.frame = f
    }
}

// MARK: - Overlay (non-ready states)

final class PlaceholderView: NSView {
    private let image = NSImageView()
    private let glowView = GlowView()
    private let title = label("", size: 20, weight: .semibold)
    private let message = label("", size: 13, color: .secondaryLabelColor)
    private let spinner = NSProgressIndicator()
    let button = NSButton(title: "Try Again", target: nil, action: nil)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        image.contentTintColor = .tertiaryLabelColor
        title.alignment = .center
        title.lineBreakMode = .byWordWrapping
        message.alignment = .center
        message.lineBreakMode = .byWordWrapping
        message.maximumNumberOfLines = 0
        message.preferredMaxLayoutWidth = 420
        message.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
        spinner.style = .spinning
        spinner.controlSize = .small
        button.bezelStyle = .rounded
        button.controlSize = .large
        let stack = NSStackView(views: [image, title, message, spinner, button])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.setCustomSpacing(18, after: image)
        stack.setCustomSpacing(18, after: message)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glowView)            // first, so it sits behind everything
        addSubview(stack)
        NSLayoutConstraint.activate([
            glowView.centerXAnchor.constraint(equalTo: image.centerXAnchor),
            glowView.centerYAnchor.constraint(equalTo: image.centerYAnchor),
            glowView.widthAnchor.constraint(equalToConstant: 280),
            glowView.heightAnchor.constraint(equalToConstant: 280),
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: -10),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 24),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }
    override var wantsUpdateLayer: Bool { true }
    override func layout() {
        super.layout()
        // Keep the icon's scale animations centred after the stack moves it.
        if let l = image.layer, l.anchorPoint != CGPoint(x: 0.5, y: 0.5) { Motion.centreAnchor(image) }
    }
    // Swallow clicks so the hidden browser underneath is inert.
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) ?? (isHidden ? nil : self) }

    func show(symbol name: String, title t: String, message m: String, button b: String? = nil, busy: Bool = false) {
        let changed = image.image?.name() != name || title.stringValue != t
        image.image = symbol(name, size: 56, weight: .light)
        image.image?.setName(name)
        title.stringValue = t
        message.stringValue = m
        message.isHidden = m.isEmpty
        button.title = b ?? ""
        button.isHidden = b == nil
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        guard changed else { return }
        // Waiting states breathe; a problem pops in once.
        layoutSubtreeIfNeeded()
        Motion.centreAnchor(image)
        image.layer?.removeAllAnimations()
        Motion.centreAnchor(glowView)
        glowView.layer?.removeAllAnimations()
        if b == nil { Motion.breathe(image.layer); Motion.breathe(glowView.layer) } else { Motion.pop(image.layer) }
    }
}

// MARK: - Progress capsule

/// A rounded progress bar in the accent colour. The fill eases to each new value and a soft highlight sweeps
/// across it while copying. Pure layers: no drawing code, no images.
final class GlowProgress: NSView {
    private let track = CALayer()
    private let fill = CAGradientLayer()
    private let shine = CAGradientLayer()
    private var value: Double = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        track.masksToBounds = true
        fill.startPoint = CGPoint(x: 0, y: 0.5)
        fill.endPoint = CGPoint(x: 1, y: 0.5)
        fill.masksToBounds = true
        shine.startPoint = CGPoint(x: 0, y: 0.5)
        shine.endPoint = CGPoint(x: 1, y: 0.5)
        shine.colors = [NSColor(white: 1, alpha: 0).cgColor, NSColor(white: 1, alpha: 0.55).cgColor, NSColor(white: 1, alpha: 0).cgColor]
        shine.locations = [0, 0.5, 1]
        layer?.addSublayer(track)
        track.addSublayer(fill)
        fill.addSublayer(shine)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        let accent = NSColor.controlAccentColor
        track.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        fill.colors = [accent.blended(withFraction: 0.25, of: .white)?.cgColor ?? accent.cgColor, accent.cgColor]
    }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.frame = bounds
        track.cornerRadius = bounds.height / 2
        fill.cornerRadius = bounds.height / 2
        place()
        CATransaction.commit()
    }

    var doubleValue: Double {
        get { value }
        set {
            value = min(1, max(0, newValue))
            CATransaction.begin()
            CATransaction.setAnimationDuration(Motion.allowed ? 0.25 : 0)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
            place()
            CATransaction.commit()
        }
    }

    private func place() {
        fill.frame = CGRect(x: 0, y: 0, width: max(bounds.height, bounds.width * value), height: bounds.height)
        fill.isHidden = value <= 0
        shine.frame = CGRect(x: 0, y: 0, width: max(40, bounds.width * 0.35), height: bounds.height)
    }

    /// Starts or stops the moving highlight.
    func setActive(_ on: Bool) {
        shine.removeAllAnimations()
        shine.isHidden = !on
        guard on, Motion.allowed else { return }
        let a = CABasicAnimation(keyPath: "position.x")
        a.fromValue = -bounds.width * 0.2
        a.toValue = bounds.width * 1.2
        a.duration = 1.6
        a.repeatCount = .infinity
        a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        shine.add(a, forKey: "sweep")
    }
}

// MARK: - Soft glow

/// A radial accent-colour glow. Decoration only: it never takes clicks.
final class GlowView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func makeBackingLayer() -> CALayer {
        let g = CAGradientLayer()
        g.type = .radial
        g.startPoint = CGPoint(x: 0.5, y: 0.5)
        g.endPoint = CGPoint(x: 1, y: 1)
        GlowView.paint(g)
        return g
    }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { (layer as? CAGradientLayer).map(GlowView.paint) }   // follows accent / dark mode
    private static func paint(_ g: CAGradientLayer) {
        let accent = NSColor.controlAccentColor
        g.colors = [accent.withAlphaComponent(0.20).cgColor, accent.withAlphaComponent(0).cgColor]
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

// MARK: - Transfer bar

final class TransferBar: NSVisualEffectView {
    let icon = NSImageView()
    let line1 = label("", size: 13, weight: .medium)
    let line2 = label("", size: 11, color: .secondaryLabelColor)
    let progress = GlowProgress()
    let stop = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .titlebar
        blendingMode = .withinWindow
        translatesAutoresizingMaskIntoConstraints = false
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = .controlAccentColor
        line1.lineBreakMode = .byTruncatingMiddle
        line2.lineBreakMode = .byTruncatingTail
        [line1, line2].forEach { $0.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        stop.image = symbol("xmark.circle.fill", size: 16)
        stop.isBordered = false
        stop.contentTintColor = .secondaryLabelColor
        stop.toolTip = "Stop copying"
        stop.setAccessibilityLabel("Stop copying")      // P5.6: icon-only button
        icon.setAccessibilityElement(false)              // direction and result are in line1's text
        stop.translatesAutoresizingMaskIntoConstraints = false
        let text = NSStackView(views: [line1, line2])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 2
        text.translatesAutoresizingMaskIntoConstraints = false
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        [sep, icon, text, progress, stop].forEach(addSubview)
        NSLayoutConstraint.activate([
            sep.topAnchor.constraint(equalTo: topAnchor),
            sep.leadingAnchor.constraint(equalTo: leadingAnchor),
            sep.trailingAnchor.constraint(equalTo: trailingAnchor),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 26),
            icon.heightAnchor.constraint(equalToConstant: 26),
            text.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 12),
            text.centerYAnchor.constraint(equalTo: centerYAnchor),
            progress.leadingAnchor.constraint(equalTo: text.trailingAnchor, constant: 16),
            progress.centerYAnchor.constraint(equalTo: centerYAnchor),
            progress.widthAnchor.constraint(equalToConstant: 180),
            progress.heightAnchor.constraint(equalToConstant: 6),
            stop.leadingAnchor.constraint(equalTo: progress.trailingAnchor, constant: 12),
            stop.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stop.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    /// Hides the progress bar and Stop button for the end-of-batch message.
    func setFinished(_ finished: Bool) {
        progress.isHidden = finished
        stop.isHidden = finished
        layoutSubtreeIfNeeded()
        progress.setActive(!finished)
        if !finished { progress.doubleValue = 0 }
    }
}

// MARK: - Outline view

final class BrowserOutlineView: NSOutlineView {
    var onReturn: (() -> Void)?
    /// Files from Finder are over the list (true) or have left / been dropped (false).
    var onDragHover: ((Bool) -> Void)?
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let op = super.draggingEntered(sender)
        if sender.draggingSource == nil { onDragHover?(true); watchForDragEnd() }
        return op
    }
    // The highlight must go whatever way the drag ends. A drop that macOS's drag service fails to finish
    // (CoreDrag -1850 in the log, 12-13) sends neither "exited" nor "ended", and the blue box stayed until relaunch.
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        onDragHover?(false)
        return super.performDragOperation(sender)
    }
    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        super.concludeDragOperation(sender)
        onDragHover?(false)
    }
    /// Backstop: once no mouse button is down, no drag is in progress.
    private func watchForDragEnd() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            if NSEvent.pressedMouseButtons == 0 { self.onDragHover?(false) } else { self.watchForDragEnd() }
        }
    }
    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        onDragHover?(false)
    }
    override func draggingEnded(_ sender: NSDraggingInfo) {
        super.draggingEnded(sender)
        onDragHover?(false)
    }
    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]).isEmpty
        if plain, event.keyCode == 36 || event.keyCode == 76, let onReturn {
            onReturn()
            return
        }
        super.keyDown(with: event)
    }
    // Right-click selects the clicked row's context, Finder-style, without changing the selection.
    override func menu(for event: NSEvent) -> NSMenu? {
        let r = row(at: convert(event.locationInWindow, from: nil))
        if r < 0 { deselectAll(nil) }
        return super.menu(for: event)
    }
}

/// One row of the browser. A class so the outline view can track identity across reloads.
final class Node {
    var obj: MTPObject
    var children: [Node]?
    var loading = false
    init(_ obj: MTPObject) { self.obj = obj }
    var folder: FolderRef { FolderRef(storage: obj.storageID, handle: obj.handle) }
}

/// Icons and kind strings, cached per extension.
enum FileTypes {
    private static var icons: [String: NSImage] = [:]
    private static var kinds: [String: String] = [:]
    static let folderIcon: NSImage = NSWorkspace.shared.icon(for: .folder)

    static func type(for name: String) -> UTType? {
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? nil : UTType(filenameExtension: ext)
    }
    static func icon(_ o: MTPObject) -> NSImage {
        if o.isFolder { return folderIcon }
        let ext = (o.name as NSString).pathExtension.lowercased()
        if let i = icons[ext] { return i }
        let i = NSWorkspace.shared.icon(for: type(for: o.name) ?? .data)
        icons[ext] = i
        return i
    }
    static func kind(_ o: MTPObject) -> String {
        if o.isFolder { return "Folder" }
        let ext = (o.name as NSString).pathExtension.lowercased()
        if let k = kinds[ext] { return k }
        let k = type(for: o.name)?.localizedDescription ?? "Document"
        kinds[ext] = k
        return k
    }
}
