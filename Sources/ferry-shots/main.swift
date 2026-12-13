// Renders Ferry's window against the simulated phone and writes PNGs for visual review.
// Never touches USB: every controller here uses FakeProvider.
import AppKit
import FakePhone
import FerryCore
import FerryUI
import FerryLink
import LinkCore
import MTPKit

let args = CommandLine.arguments

// `ferry-shots --menu <dir>`: the menu bar icon in each state (PNG, 8× and 1×) and the menu's items per state (text).
// Offscreen only: no window, no NSApplication run loop.
if args.count > 1, args[1] == "--menu" {
    let dir = URL(fileURLWithPath: args.count > 2 ? args[2] : "menu-shots", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for (name, st) in [("linked", MenuIconState.linked), ("not-linked", .notLinked), ("wired", .wired)] {
        for scale in [1, 8] {
            let px = 18 * scale
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                       hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSColor.white.setFill(); NSRect(x: 0, y: 0, width: px, height: px).fill()
            MenuIcon.image(state: st).draw(in: NSRect(x: 0, y: 0, width: px, height: px))
            NSGraphicsContext.restoreGraphicsState()
            try! rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("icon-\(name)@\(scale)x.png"))
        }
    }
    var text = ""
    let states: [(String, MenuModel.State)] = [
        ("unpaired", .init(paired: false, linked: false)),
        ("not connected", .init(paired: true, linked: false, lockOn: true)),
        ("cable, needs you", .init(paired: true, linked: true, phoneName: "Pixel", battery: "82%", kind: "usb",
                                   needs: ["Turn on “Ferry: use from Mac” on the phone."], browserName: "Safari", loginOn: true, lockOn: true)),
        ("far apart", .init(paired: true, linked: true, phoneName: "Pixel", battery: "40%", kind: "relay", relaySet: true)),
    ]
    for (name, st) in states {
        text += "== \(name)\n"
        for e in MenuModel.entries(st) {
            switch e.kind {
            case .separator: text += "  ----\n"
            case .toggle(let on): text += "  [\(on ? "x" : " ")] \(e.title)\(e.enabled ? "" : "  (grey)")\n"
            case .more: text += "  \(e.title) ▸\n"
            default: text += "  \(e.title)\(e.enabled || e.kind == .info ? "" : "  (grey)")\n"
            }
        }
    }
    try! text.write(to: dir.appendingPathComponent("menu.txt"), atomically: true, encoding: .utf8)
    print("menu shots in \(dir.path)")
    exit(0)
}
let outDir = URL(fileURLWithPath: args.count > 1 ? args[1] : "shots", isDirectory: true)
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

final class Shots: NSObject, NSApplicationDelegate {
    var steps: [() -> Void] = []
    var current: (provider: FakeProvider, controller: PhoneController, wc: MainWindowController)?
    var keep: [Any] = []

    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.appearance = NSAppearance(named: .aqua)
        steps = [searching, busy, locked, browser, empty, confined, transferring]
        next()
    }

    func next() {
        if let c = current {
            c.wc.window?.orderOut(nil)
            keep.append(c)            // transfers may still be running on its worker; keep it alive
            current = nil
        }
        guard !steps.isEmpty else { print("done"); exit(0) }
        steps.removeFirst()()
    }

    func make(_ setup: (FakeProvider) -> Void, confined: ((FakeProvider) -> UInt32)? = nil) -> (FakeProvider, PhoneController, MainWindowController) {
        let p = FakeProvider(FakePhone(transferSize: 65536))
        p.name = "Nova 7"
        setup(p)
        let c = PhoneController(provider: p, confinedHandle: confined?(p))
        let wc = MainWindowController(controller: c)
        wc.window?.setFrame(NSRect(x: 120, y: 120, width: 900, height: 560), display: true)
        wc.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        wc.window?.makeKeyAndOrderFront(nil)
        current = (p, c, wc)
        c.start()
        return (p, c, wc)
    }

    /// Polls until `cond` holds (or times out), then waits `settle` seconds and runs `then`.
    func when(_ cond: @escaping () -> Bool, timeout: Double = 15, settle: Double = 0.4, _ then: @escaping () -> Void) {
        let start = Date()
        func poll() {
            if cond() || Date().timeIntervalSince(start) > timeout {
                if !cond() { print("warning: timed out waiting") }
                DispatchQueue.main.asyncAfter(deadline: .now() + settle, execute: then)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: poll)
            }
        }
        poll()
    }

    func shot(_ name: String) {
        guard let w = current?.wc.window else { return }
        w.displayIfNeeded()
        snapshotPNG(of: w, to: outDir.appendingPathComponent(name))
        print("wrote \(name)")
    }

    func isState(_ c: PhoneController, _ f: (PhoneState) -> Bool) -> Bool { f(c.state) }

    // MARK: states

    func searching() {
        let (_, c, _) = make { $0.pluggedIn = false }
        when({ c.state == .searching }, settle: 0.6) { self.shot("searching.png"); self.next() }
    }

    func busy() {
        let (_, c, _) = make { $0.busyOwner = "ptpcamerad" }
        when({ if case .busy = c.state { return true }; return false }) { self.shot("busy.png"); self.next() }
    }

    func locked() {
        let (_, c, _) = make { $0.phone.locked = true }
        when({ if case .locked = c.state { return true }; return false }) { self.shot("locked.png"); self.next() }
    }

    static func sampleTree(_ p: FakeProvider) {
        let mb = 1_000_000
        for f in ["Alarms", "Documents", "Download", "Movies", "Music", "Pictures"] { p.add(f, folder: true, modified: "20261120T091500") }
        let dcim = p.add("DCIM", folder: true, modified: "20261204T101200")
        let cam = p.add("Camera", folder: true, parent: dcim, modified: "20261204T101200")
        p.add("Screenshots", folder: true, parent: dcim, modified: "20261130T221000")
        p.add("PXL_20261203_154211.jpg", parent: dcim, size: 3 * mb + 412_000, modified: "20261203T154211")
        p.add("PXL_20261204_101155.mp4", parent: dcim, size: 48 * mb, modified: "20261204T101155")
        p.add("IMG_0001.jpg", parent: cam, size: 2 * mb, modified: "20261201T080000")
        p.add("Holiday plan.pdf", size: 2 * mb, modified: "20261128T140500")
        p.add("notes.txt", size: 3_000, modified: "20261204T183000")
        p.add("song.mp3", size: 7 * mb, modified: "20261015T201000")
        p.add("Budget 2027.xlsx", size: 84_000, modified: "20261202T110000")
    }

    func browser() {
        let (_, c, wc) = make { Shots.sampleTree($0) }
        when({ c.state == .ready("Nova 7") && wc.currentObjects.count == 11 }) {
            wc.expandFolder(named: "DCIM")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                self.shot("browser.png")
                NSApp.appearance = NSAppearance(named: .darkAqua)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.shot("browser-dark.png")
                    NSApp.appearance = NSAppearance(named: .aqua)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.next() }
                }
            }
        }
    }

    func empty() {
        let (_, c, wc) = make { Shots.sampleTree($0) }
        when({ c.state == .ready("Nova 7") && wc.currentObjects.count == 11 }) {
            wc.openFolder(named: "Alarms")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { self.shot("empty.png"); self.next() }
        }
    }

    func confined() {
        var docs: UInt32 = 0
        let (_, c, wc) = make({ p in
            Shots.sampleTree(p)
            docs = p.add("Ferry test", folder: true, modified: "20261205T090000")
            p.add("Receipts", folder: true, parent: docs, modified: "20261205T090000")
            p.add("report.pdf", parent: docs, size: 1_200_000, modified: "20261205T091000")
            p.add("photo.heic", parent: docs, size: 2_600_000, modified: "20261205T091200")
        }, confined: { _ in docs })
        when({ if case .ready = c.state { return wc.currentObjects.count == 3 }; return false }) {
            self.shot("confined.png"); self.next()
        }
    }

    func transferring() {
        let (p, c, wc) = make { Shots.sampleTree($0) }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-shots-\(getpid())")
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        var urls: [URL] = []
        for (name, mb) in [("Vacation video.mov", 24), ("Slides.key", 6), ("Archive.zip", 9)] {
            let u = tmp.appendingPathComponent(name)
            FileManager.default.createFile(atPath: u.path, contents: Data(count: mb * 1_000_000))
            urls.append(u)
        }
        when({ c.state == .ready("Nova 7") && wc.currentObjects.count == 11 }) {
            p.phone.delayPerTransfer = 0.02
            wc.copyToPhone(urls, into: wc.currentFolder!)
            self.when({ let s = c.summary(); return s.bytesDone > 5_000_000 }, timeout: 30, settle: 0.3) {
                self.shot("transferring.png")
                // The notch island, as it looks with the window out of sight. Snapshots on a dark backdrop,
                // since on screen it sits on the menu bar.
                for (expanded, name) in [(false, "island.png"), (true, "island-open.png")] {
                    guard let w = wc.showIslandForSnapshot(expanded: expanded), let v = w.contentView else { continue }
                    v.layoutSubtreeIfNeeded()
                    if let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        let img = NSImage(size: v.bounds.size)
                        img.lockFocus()
                        NSColor(white: 0.35, alpha: 1).setFill()
                        v.bounds.fill()
                        rep.draw(in: v.bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                        img.unlockFocus()
                        if let tiff = img.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                            try? png.write(to: outDir.appendingPathComponent(name))
                            print("wrote \(name)")
                        }
                    }
                    w.orderOut(nil)
                }
                try? FileManager.default.removeItem(at: tmp)
                self.next()
            }
        }
    }
}

let app = NSApplication.shared
let delegate = Shots()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
