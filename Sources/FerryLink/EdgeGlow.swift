import AppKit

/// 12-12 (owner: "it is not clear when it is in the Mac and when it is in Android"): the Mac's right edge shows where the
/// mouse and keyboard are. A strip there fills as you push against the edge, stays lit while they are on the phone (with
/// the phone's name for a moment), and goes out when they are back. It never takes a click: purely a sign.
final class EdgeGlow {
    private var strip: NSWindow?
    private var label: NSWindow?
    private var labelHide: DispatchWorkItem?
    private var screen: NSScreen?

    private func window(_ r: NSRect) -> NSWindow {
        let w = NSWindow(contentRect: r, styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false; w.backgroundColor = .clear; w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        return w
    }

    private func ensureStrip(on s: NSScreen) -> NSWindow {
        if let w = strip, screen == s { return w }
        strip?.orderOut(nil)
        let f = s.frame
        let w = window(NSRect(x: f.maxX - 5, y: f.minY, width: 5, height: f.height))
        let v = NSView(frame: NSRect(x: 0, y: 0, width: 5, height: f.height))
        v.wantsLayer = true
        let g = CAGradientLayer()
        g.frame = v.bounds
        g.colors = [NSColor.controlAccentColor.withAlphaComponent(0).cgColor, NSColor.controlAccentColor.cgColor]
        g.startPoint = CGPoint(x: 0, y: 0.5); g.endPoint = CGPoint(x: 1, y: 0.5)
        v.layer?.addSublayer(g)
        w.contentView = v
        strip = w; screen = s
        return w
    }

    /// Pushing against the edge: 0 (nothing yet) … 1 (about to cross).
    func pushing(_ progress: CGFloat, on s: NSScreen) {
        let w = ensureStrip(on: s)
        w.alphaValue = max(0, min(1, progress)) * 0.85
        if progress > 0 { w.orderFrontRegardless() } else { w.orderOut(nil) }
    }

    /// Mouse and keyboard are on the phone now.
    func onPhone(_ name: String, on s: NSScreen, at y: CGFloat) {
        let w = ensureStrip(on: s)
        w.alphaValue = 1; w.orderFrontRegardless()
        labelHide?.cancel(); label?.orderOut(nil)
        let text = NSTextField(labelWithString: "Mouse and keyboard on \(name.isEmpty ? "your phone" : name)  ·  move left to come back")
        text.font = .systemFont(ofSize: 12, weight: .medium); text.textColor = .white
        text.sizeToFit()
        let pad: CGFloat = 10, size = NSSize(width: text.frame.width + pad * 2, height: text.frame.height + 8)
        let f = s.frame
        let top = max(f.minY + 20, min(f.maxY - size.height - 30, f.maxY - y * f.height - size.height / 2))
        let lw = window(NSRect(x: f.maxX - size.width - 14, y: top, width: size.width, height: size.height))
        let bg = NSView(frame: NSRect(origin: .zero, size: size))
        bg.wantsLayer = true; bg.layer?.cornerRadius = size.height / 2
        bg.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
        text.frame.origin = NSPoint(x: pad, y: 4)
        bg.addSubview(text)
        lw.contentView = bg
        lw.orderFrontRegardless()
        label = lw
        let hide = DispatchWorkItem { [weak self] in
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; lw.animator().alphaValue = 0 }, completionHandler: { lw.orderOut(nil); if self?.label === lw { self?.label = nil } })
        }
        labelHide = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: hide)
    }

    /// Back on the Mac (or the push stopped short).
    func off() {
        labelHide?.cancel(); labelHide = nil
        label?.orderOut(nil); label = nil
        guard let w = strip else { return }
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; w.animator().alphaValue = 0 }, completionHandler: { [weak self] in
            if self?.strip?.alphaValue == 0 { w.orderOut(nil) }
        })
    }
}
