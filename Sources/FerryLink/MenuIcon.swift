import AppKit
import LinkCore

/// Ferry's menu bar icon: a monochrome template of the app icon (a rounded square with two opposing arrows, see
/// scripts/make-icon.swift), the same logo as the Mac and phone app icons. State shows only as a small badge.
public enum MenuIcon {
    public static func image(state: MenuIconState) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { _ in
            draw(state: state, in: NSRect(origin: .zero, size: size))
            return true
        }
        img.isTemplate = true
        return img
    }

    /// Drawn in an 18 pt box (the 1024 artwork scaled), black on clear: the menu bar tints it.
    static func draw(state: MenuIconState, in r: NSRect) {
        let s = r.width / 1024
        func p(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: r.minX + x * s, y: r.minY + y * s) }
        NSColor.black.set()
        // The body: an outline of the app icon's rounded square.
        let body = NSBezierPath(roundedRect: NSRect(x: r.minX + 100 * s, y: r.minY + 100 * s, width: 824 * s, height: 824 * s),
                                xRadius: 185 * s, yRadius: 185 * s)
        body.lineWidth = max(1.2, 70 * s)
        body.stroke()
        // The two arrows (upper → right, lower → left), as in the app icon.
        func arrow(y: CGFloat, right: Bool) {
            let shaft: CGFloat = 80, head: CGFloat = 170, x0: CGFloat = 250, x1: CGFloat = 774
            let a = NSBezierPath()
            if right {
                a.appendRect(NSRect(x: r.minX + x0 * s, y: r.minY + (y - shaft / 2) * s, width: (x1 - x0 - head + 30) * s, height: shaft * s))
                a.move(to: p(x1, y)); a.line(to: p(x1 - head, y + head * 0.72)); a.line(to: p(x1 - head, y - head * 0.72))
            } else {
                a.appendRect(NSRect(x: r.minX + (x0 + head - 30) * s, y: r.minY + (y - shaft / 2) * s, width: (x1 - x0 - head + 30) * s, height: shaft * s))
                a.move(to: p(x0, y)); a.line(to: p(x0 + head, y + head * 0.72)); a.line(to: p(x0 + head, y - head * 0.72))
            }
            a.close(); a.fill()
        }
        arrow(y: 640, right: true)
        arrow(y: 400, right: false)
        // The badge, bottom right, cut out of the body so it reads at 18 pt.
        guard state.badge != "none" else { return }
        let c = NSRect(x: r.minX + 640 * s, y: r.minY + 0 * s, width: 384 * s, height: 384 * s)
        NSGraphicsContext.current?.compositingOperation = .clear
        NSBezierPath(ovalIn: c.insetBy(dx: -50 * s, dy: -50 * s)).fill()
        NSGraphicsContext.current?.compositingOperation = .sourceOver
        if state.badge == "ring" {
            let ring = NSBezierPath(ovalIn: c.insetBy(dx: 50 * s, dy: 50 * s)); ring.lineWidth = max(1, 70 * s); ring.stroke()
        } else {
            NSBezierPath(ovalIn: c.insetBy(dx: 40 * s, dy: 40 * s)).fill()
        }
    }
}
