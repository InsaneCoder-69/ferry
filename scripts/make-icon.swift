// Draws Ferry's app icon into an .iconset folder: swift scripts/make-icon.swift <dir.iconset>
// Original artwork: a teal-to-blue rounded square with two white opposing arrows (copying both ways).
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset")
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1024, y: s / 1024)

    // Body on the macOS icon grid: 824x824, corner radius ~185, shifted up slightly for the shadow.
    let body = CGRect(x: 100, y: 112, width: 824, height: 824)
    let path = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 28, color: CGColor(gray: 0, alpha: 0.28))
    ctx.addPath(path)
    ctx.setFillColor(CGColor(srgbRed: 0.1, green: 0.5, blue: 0.7, alpha: 1))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let grad = CGGradient(colorsSpace: cs, colors: [
        CGColor(srgbRed: 0.13, green: 0.80, blue: 0.74, alpha: 1),   // teal (top)
        CGColor(srgbRed: 0.15, green: 0.42, blue: 0.93, alpha: 1),   // blue (bottom)
    ] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 512, y: 936), end: CGPoint(x: 512, y: 112), options: [])
    // Soft water line: a lighter wave across the lower third.
    let wave = CGMutablePath()
    wave.move(to: CGPoint(x: 100, y: 330))
    wave.addCurve(to: CGPoint(x: 512, y: 330), control1: CGPoint(x: 230, y: 400), control2: CGPoint(x: 380, y: 260))
    wave.addCurve(to: CGPoint(x: 924, y: 330), control1: CGPoint(x: 644, y: 400), control2: CGPoint(x: 794, y: 260))
    wave.addLine(to: CGPoint(x: 924, y: 112))
    wave.addLine(to: CGPoint(x: 100, y: 112))
    wave.closeSubpath()
    ctx.addPath(wave)
    ctx.setFillColor(CGColor(gray: 1, alpha: 0.12))
    ctx.fillPath()
    ctx.restoreGState()

    // Two opposing arrows: upper one points right, lower one points left.
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    func arrow(y: CGFloat, right: Bool) {
        let shaft: CGFloat = 64, head: CGFloat = 150, x0: CGFloat = 282, x1: CGFloat = 742
        let p = CGMutablePath()
        if right {
            p.addRoundedRect(in: CGRect(x: x0, y: y - shaft / 2, width: x1 - x0 - head + 30, height: shaft), cornerWidth: 32, cornerHeight: 32)
            p.move(to: CGPoint(x: x1, y: y))
            p.addLine(to: CGPoint(x: x1 - head, y: y + head * 0.72))
            p.addLine(to: CGPoint(x: x1 - head, y: y - head * 0.72))
        } else {
            p.addRoundedRect(in: CGRect(x: x0 + head - 30, y: y - shaft / 2, width: x1 - x0 - head + 30, height: shaft), cornerWidth: 32, cornerHeight: 32)
            p.move(to: CGPoint(x: x0, y: y))
            p.addLine(to: CGPoint(x: x0 + head, y: y + head * 0.72))
            p.addLine(to: CGPoint(x: x0 + head, y: y - head * 0.72))
        }
        p.closeSubpath()
        ctx.addPath(p)
        ctx.fillPath()
    }
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 14, color: CGColor(gray: 0, alpha: 0.18))
    arrow(y: 628, right: true)
    arrow(y: 420, right: false)
    ctx.restoreGState()

    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

for (pt, scales) in [(16, [1, 2]), (32, [1, 2]), (128, [1, 2]), (256, [1, 2]), (512, [1, 2])] {
    for sc in scales {
        let name = sc == 1 ? "icon_\(pt)x\(pt).png" : "icon_\(pt)x\(pt)@2x.png"
        try! render(pt * sc).write(to: out.appendingPathComponent(name))
    }
}
print("wrote \(out.path)")
