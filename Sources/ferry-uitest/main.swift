// Drives Ferry's real window (AppDelegate, MainWindowController, alerts, the Stop button, Quit) the way a
// person would, minus the physical mouse: drops go through the outline view's drop handlers, drag-out
// through the file-promise writer, menu commands through the responder chain, and alerts are answered by
// clicking their buttons.
//
//   ferry-uitest <work-dir>            simulated phone (never touches USB)
//   ferry-uitest <work-dir> --real     the connected phone, inside a new top-level test folder that the
//                                      app creates and deletes again on quit; nothing else is listed
//   ferry-uitest <work-dir> --drop     simulated phone: the app's own test run (FERRY_TEST_UPLOAD) loses the
//                                      phone mid-upload and must write its report and quit, not wait forever
import AppKit
import FakePhone
import FerryCore
import FerryUI
import MTPKit

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let real = args.contains("--real")
let work = URL(fileURLWithPath: args.count > 1 ? args[1] : "uitest", isDirectory: true)
let fm = FileManager.default
// Only ever delete a folder this tool made (it leaves a marker file).
let marker = work.appendingPathComponent(".ferry-uitest")
if let items = try? fm.contentsOfDirectory(atPath: work.path), !items.isEmpty, !fm.fileExists(atPath: marker.path) {
    print("refusing to use \(work.path): it exists and wasn't made by ferry-uitest"); exit(2)
}
try? fm.removeItem(at: work)
try! fm.createDirectory(at: work.appendingPathComponent("src/sub"), withIntermediateDirectories: true)
try! fm.createDirectory(at: work.appendingPathComponent("out"), withIntermediateDirectories: true)
fm.createFile(atPath: marker.path, contents: Data())

func makeFile(_ rel: String, _ size: Int, seed: UInt8) -> URL {
    let u = work.appendingPathComponent("src/" + rel)
    var d = Data(count: size)
    d.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in for i in 0..<size { b[i] = UInt8(truncatingIfNeeded: i &* 31 &+ Int(seed) &+ (i >> 9)) } }
    try! d.write(to: u)
    return u
}
let a = makeFile("a.bin", 2_000_000, seed: 1)
let b = makeFile("b.txt", 1_234, seed: 2)
_ = makeFile("sub/c.bin", 300_000, seed: 3)
let sub = work.appendingPathComponent("src/sub", isDirectory: true)
let big = makeFile("big.bin", real ? 300_000_000 : 12_000_000, seed: 4)

var failures = 0
func check(_ ok: Bool, _ what: String) {
    print((ok ? "ok   " : "FAIL ") + what)
    if !ok { failures += 1 }
}

// MARK: - The app under test

let fake = FakeProvider(FakePhone(transferSize: 65536))
fake.name = "Nova 7"
if !real { fake.phone.delayPerTransfer = 0.002 }       // ~30 MB/s, so Stop and Quit land mid-copy
let folderName = "ferry-uitest-\(Int(Date().timeIntervalSince1970))"
let dropMode = args.contains("--drop") && !real
let hoverMode = args.contains("--hover") && !real
let reportURL = work.appendingPathComponent("report.tsv")
var appEnv = ["FERRY_TEST_FOLDER": folderName]
if dropMode {
    appEnv["FERRY_TEST_UPLOAD"] = big.path
    appEnv["FERRY_TEST_DOWNLOAD_TO"] = work.appendingPathComponent("out").path
    appEnv["FERRY_TEST_REPORT"] = reportURL.path
}
let delegate = AppDelegate(provider: real ? nil : { fake }, env: appEnv)
let app = NSApplication.shared
app.delegate = delegate
app.setActivationPolicy(.regular)
app.mainMenu = makeMainMenu()

func ui<T>(_ f: () -> T) -> T { Thread.isMainThread ? f() : DispatchQueue.main.sync(execute: f) }
/// Waits for a condition on UI state (evaluated on the main thread).
func waitFor(_ seconds: Double = 30, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if ui(cond) { return true }; Thread.sleep(forTimeInterval: 0.05) }
    return ui(cond)
}
/// Waits for a condition that asks the phone (evaluated here, so the listing's reply can reach the main thread).
func waitPhone(_ seconds: Double = 15, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if cond() { return true }; Thread.sleep(forTimeInterval: 0.2) }
    return cond()
}

var c: PhoneController { delegate.controller }
var wc: MainWindowController { delegate.wc }
var window: NSWindow { wc.window! }

func views<T: NSView>(_ type: T.Type, in v: NSView) -> [T] {
    (v as? T).map { [$0] } ?? [] + v.subviews.flatMap { views(type, in: $0) }
}
var outline: NSOutlineView { views(NSOutlineView.self, in: window.contentView!).first! }

func name(ofItem item: Any) -> String? {
    (Mirror(reflecting: item).children.first { $0.label == "obj" }?.value as? MTPObject)?.name
}
func row(named n: String) -> Int? {
    let o = outline
    return (0..<o.numberOfRows).first { o.item(atRow: $0).flatMap(name(ofItem:)) == n }
}

/// Lists the test folder (or a folder inside it) through the controller.
func listing(_ folder: FolderRef? = nil) -> [MTPObject] {
    var r: Result<[MTPObject], Error>?
    ui { c.list(folder ?? c.confinedFolder!) { r = $0 } }
    _ = waitFor(20) { r != nil }
    return (try? r?.get()) ?? []
}
func names(_ folder: FolderRef? = nil) -> [String] { listing(folder).map(\.name).sorted() }
func idle() -> Bool { waitFor(real ? 120 : 30) { !c.hasActiveTransfers } }
func reloaded(_ expect: @escaping ([String]) -> Bool) -> Bool {
    waitFor(10) { expect((0..<outline.numberOfRows).compactMap { outline.item(atRow: $0).flatMap(name(ofItem:)) }) }
}

/// Clicks `button` in the next alert (modal or sheet), ticking "Apply to all" first if asked.
func answerNextAlert(_ button: String, applyToAll: Bool = false) {
    ui {
        let t = Timer(timeInterval: 0.1, repeats: true) { t in
            for w in NSApp.windows where w.isVisible && w !== window {
                let buttons = views(NSButton.self, in: w.contentView ?? NSView())
                guard let target = buttons.first(where: { $0.title == button }) else { continue }
                if applyToAll { buttons.first { $0.title == "Apply to all" }?.state = .on }
                t.invalidate()
                target.performClick(nil)
                return
            }
        }
        RunLoop.main.add(t, forMode: .common)
    }
}

/// A drop as Finder would deliver it.
final class FinderDrop: NSObject, NSDraggingInfo {
    let pb = NSPasteboard(name: .drag)      // what a real drag uses; a custom-named one reads back empty here
    init(_ urls: [URL]) {
        super.init(); pb.clearContents(); pb.writeObjects(urls as [NSURL])
        // Some sandboxes hand this process a pasteboard that reads back empty; then every drop below fails for that reason alone.
        if pb.types?.isEmpty != false { print("NOTE drag pasteboard reads back empty in this environment: drop checks can't pass here") }
    }
    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pb }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}

/// Drops `urls` on a row (a folder) or on the list background (row nil). Returns validate/accept results.
func drop(_ urls: [URL], onRow r: Int? = nil) -> (NSDragOperation, Bool) {
    ui {
        let o = outline, info = FinderDrop(urls)
        let item = r.flatMap { o.item(atRow: $0) }
        let idx = item == nil ? -1 : NSOutlineViewDropOnItemIndex
        let op = o.dataSource!.outlineView!(o, validateDrop: info, proposedItem: item, proposedChildIndex: idx)
        let ok = o.dataSource!.outlineView!(o, acceptDrop: info, item: item, childIndex: idx)
        return (op, ok)
    }
}

func send(_ action: String) { ui { _ = NSApp.sendAction(Selector(action), to: nil, from: nil) } }
func select(_ n: String) -> Bool {
    ui {
        guard let r = row(named: n) else { return false }
        window.makeFirstResponder(outline)
        outline.selectRowIndexes([r], byExtendingSelection: false)
        return true
    }
}
var fieldEditor: NSTextView? { window.firstResponder as? NSTextView }
/// Types into the name being edited, the way keystrokes arrive (select all, then insert).
func typeName(_ text: String) {
    guard let fe = fieldEditor else { return }
    fe.selectAll(nil)
    fe.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
}

// MARK: - The script

func script() {
    _ = waitFor(10) { delegate.controller != nil && delegate.wc != nil }     // app finished launching
    check(waitFor(real ? 30 : 10) { if case .ready = c.state { return wc.currentFolder != nil }; return false }, "app ready in its test folder")
    guard c.confinedFolder != nil else { return }


    // Drag in from Finder: two files and a folder, dropped on the list background.
    let (op, ok) = drop([a, b, sub])
    check(op == .copy && ok, "drop on the list is accepted as a copy (op \(op.rawValue), accepted \(ok), state \(c.state), folder \(wc.currentFolder.map { "\($0)" } ?? "nil"))")
    check(idle() && names() == ["a.bin", "b.txt", "sub"], "dropped files and folder arrive")
    check(reloaded { $0.contains("sub") && $0.contains("a.bin") }, "list shows them without a manual reload")
    let gauges = views(NSLevelIndicator.self, in: wc.window!.contentView!)
    if let g = gauges.first {
        // Press at the left end and drag right: the reading must not change.
        let before = g.doubleValue
        let at = { (x: CGFloat) in g.convert(NSPoint(x: x, y: g.bounds.midY), to: nil) }
        let ev = { (t: NSEvent.EventType, x: CGFloat) in
            NSEvent.mouseEvent(with: t, location: at(x), modifierFlags: [], timestamp: 0, windowNumber: wc.window!.windowNumber,
                               context: nil, eventNumber: 0, clickCount: 1, pressure: 1)! }
        NSApp.postEvent(ev(.leftMouseDragged, g.bounds.maxX - 1), atStart: false)
        NSApp.postEvent(ev(.leftMouseUp, g.bounds.maxX - 1), atStart: false)
        g.mouseDown(with: ev(.leftMouseDown, 1))
        check(g.doubleValue == before, "storage bar is a gauge: dragging it changes nothing")
    } else {
        check(false, "storage bar exists")
    }

    // Drop onto a folder row: goes into that folder.
    let subRow = ui { row(named: "sub") }
    let (op2, ok2) = drop([b], onRow: subRow)
    check(op2 == .copy && ok2, "drop on a folder row is accepted")
    let subRef = listing().first { $0.name == "sub" }.map { FolderRef(storage: $0.storageID, handle: $0.handle) }
    check(idle() && subRef.map { names($0) } == ["b.txt", "c.bin"], "file dropped on the folder lands inside it")

    // Drops that start in the list itself are refused (not a copy onto itself).
    // (Covered by validateDrop's source check; Finder drops above had no source.)

    // Conflict: same name again -> alert. Replace (apply to all), then Skip.
    answerNextAlert("Replace", applyToAll: true)
    _ = drop([a])
    check(idle(), "replace finished")
    let after = listing().filter { $0.name == "a.bin" }
    check(after.count == 1 && after.first?.size == 2_000_000, "replace keeps one a.bin, full size")
    check(!names().contains { $0.hasPrefix(".ferry-") }, "no temporary files left by the safe replace")
    check(ui { c.transfers.last?.status } == .done, "replace reported done")
    answerNextAlert("Skip")
    _ = drop([b])
    check(idle() && ui { c.transfers.last?.status } == .skipped, "skip leaves the file and reports skipped")

    // Drag out to Finder: the file promise writes exactly where Finder asks.
    _ = reloaded { $0.contains("a.bin") }
    let dest = work.appendingPathComponent("out/a.bin")
    var promiseErr: Error?? = .none
    ui {
        let o = outline
        guard let r = row(named: "a.bin"), let item = o.item(atRow: r) else { return check(false, "a.bin listed for drag-out") }
        let p = o.dataSource!.outlineView!(o, pasteboardWriterForItem: item) as! NSFilePromiseProvider
        check(p.delegate!.filePromiseProvider(p, fileNameForType: p.fileType) == "a.bin", "promise names the file a.bin")
        let q = p.delegate!.operationQueue!(for: p)
        q.addOperation { p.delegate!.filePromiseProvider(p, writePromiseTo: dest) { promiseErr = .some($0) } }
    }
    check(waitFor(60) { promiseErr != nil } && promiseErr! == nil, "drag-out completes without error")
    check(fm.contentsEqual(atPath: dest.path, andPath: a.path), "drag-out file is identical")

    // Inline rename (menu command -> field editor -> Return).
    check(select("b.txt"), "select b.txt")
    send("renameSelection:")
    check(waitFor(5) { fieldEditor != nil }, "rename opens the name for editing")
    ui { typeName("renamed.txt"); fieldEditor?.insertNewline(nil) }
    check(waitPhone { names().contains("renamed.txt") && !names().contains("b.txt") }, "Return renames on the phone")

    // Esc cancels a rename.
    _ = reloaded { $0.contains("renamed.txt") }
    check(select("renamed.txt"), "select renamed.txt")
    send("renameSelection:")
    check(waitFor(5) { fieldEditor != nil }, "rename opens again")
    ui { typeName("should-not-happen.txt"); fieldEditor?.doCommand(by: #selector(NSResponder.cancelOperation(_:))) }
    Thread.sleep(forTimeInterval: 1)
    check(names().contains("renamed.txt") && !names().contains("should-not-happen.txt"), "Esc keeps the old name")

    // New Folder starts a rename of "untitled folder".
    send("newFolder:")
    check(waitPhone { ui { fieldEditor != nil } && names().contains("untitled folder") }, "New Folder creates one and starts renaming")
    ui { typeName("made by test"); fieldEditor?.insertNewline(nil) }
    check(waitPhone { names().contains("made by test") }, "new folder gets the typed name")

    // Delete asks first; Cancel keeps, Delete removes.
    _ = reloaded { $0.contains("made by test") }
    check(select("made by test"), "select the new folder")
    answerNextAlert("Cancel")
    send("deleteSelection:")
    Thread.sleep(forTimeInterval: 1.5)
    check(names().contains("made by test"), "Cancel in the delete alert keeps it")
    check(select("made by test"), "select it again")
    answerNextAlert("Delete")
    send("deleteSelection:")
    check(waitPhone { !names().contains("made by test") }, "Delete in the alert removes it")

    // Stop button mid-copy: nothing partial left.
    _ = drop([big])
    check(waitFor(20) { (c.transfers.last?.bytesDone ?? 0) > 0 && c.hasActiveTransfers }, "big copy running")
    let stop = ui { views(NSButton.self, in: window.contentView!).first { $0.action == Selector(("stopTransfers:")) && !$0.isHiddenOrHasHiddenAncestor } }
    check(stop != nil, "Stop button visible during the copy")
    ui { stop?.performClick(nil) }
    check(idle() && ui { c.transfers.last?.status } == .cancelled, "Stop cancels the copy")
    check(!names().contains("big.bin") && !names().contains { $0.hasPrefix(".ferry-") }, "no partial file on the phone after Stop")

    // Quit mid-copy: "Stop copying and quit?" -> Stop and Quit; the folder is cleaned up and the app exits.
    _ = drop([big])
    check(waitFor(20) { (c.transfers.last?.bytesDone ?? 0) > 0 && c.hasActiveTransfers }, "big copy running again")
    answerNextAlert("Stop and Quit")
    print("quitting mid-copy…")
    quitStarted = Date()
    ui { NSApp.terminate(nil) }        // from a main-queue block, the case that used to hang
    Thread.sleep(forTimeInterval: 30)
    check(false, "app did not quit within 30 s")
    exit(1)
}

/// The cable comes out halfway through the app's own test upload, then goes back in.
func dropScript() {
    _ = waitFor(10) { delegate.controller != nil && delegate.wc != nil }     // app finished launching
    check(waitFor(20) { (c.transfers.first?.bytesDone ?? 0) > 1_000_000 }, "test upload under way")
    fake.pluggedIn = false; fake.phone.unplugged = true; fake.notify()
    Thread.sleep(forTimeInterval: 0.5)
    fake.pluggedIn = true; fake.notify()
    quitStarted = Date()
    print("cable pulled and put back; waiting for the app to report and quit…")
    Thread.sleep(forTimeInterval: 30)
    check(false, "app still running 30 s after the drop (the old hang)")
    exit(1)
}

var quitStarted = Date()
NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { _ in
    if dropMode {
        let rep = (try? String(contentsOf: reportURL, encoding: .utf8)) ?? ""
        print(rep.split(separator: "\n").map { "     report: " + $0.replacingOccurrences(of: "\t", with: " | ") }.joined(separator: "\n"))
        check(Date().timeIntervalSince(quitStarted) < 10, String(format: "app reported and quit %.1f s after the drop", Date().timeIntervalSince(quitStarted)))
        check(rep.contains("\nerror\t") || rep.hasPrefix("error\t"), "report says what went wrong")
        check(rep.contains("NOT DELETED"), "report says the test folder is still on the phone")
        check(rep.contains("toPhone\tbig.bin") && !rep.contains("\tdone"), "the interrupted upload is not reported as done")
        check(fake.phone.rootListings == 0, "never listed the top of the phone's storage")
        print("\(failures == 0 ? "all passed" : "\(failures) FAILED")")
        try? fm.removeItem(at: work)
        exit(failures == 0 ? 0 : 1)
    }
    check(Date().timeIntervalSince(quitStarted) < 10, String(format: "app quit %.1f s after Stop and Quit", Date().timeIntervalSince(quitStarted)))
    if !real {
        check(!fake.phone.sessionOpen, "MTP session closed on quit")
        check(fake.phone.objects.values.allSatisfy { $0.parent != 0 } && fake.phone.objects.isEmpty, "test folder and everything in it deleted on quit")
        check(fake.phone.rootListings == 0, "never listed the top of the phone's storage")
        check(fake.phone.violations.isEmpty, "no protocol violations: \(fake.phone.violations)")
    }
    print("\(failures == 0 ? "all passed" : "\(failures) FAILED")")
    try? fm.removeItem(at: work)
    exit(failures == 0 ? 0 : 1)
}

/// Times the notch island's response to the real pointer: posts pointer moves (no clicks) onto the island
/// and off it during a copy, and measures how long it takes to open and to close. Puts the pointer back.
func hoverScript() {
    _ = waitFor(10) { delegate.controller != nil && delegate.wc != nil }     // app finished launching
    check(waitFor(10) { if case .ready = c.state { return wc.currentFolder != nil }; return false }, "app ready")
    fake.phone.delayPerTransfer = 0.12                      // a slow copy (~20 s), so the island stays up
    _ = drop([big])
    check(waitFor(20) { c.hasActiveTransfers }, "copy running")
    ui { window.orderOut(nil); NSApp.deactivate() }          // Ferry's window out of sight, another app in front
    check(waitFor(5) { wc.islandForTest.window?.isVisible == true }, "island on screen")
    guard let panel = ui({ wc.islandForTest.window }), let screen = ui({ panel.screen ?? NSScreen.main }) else { exit(1) }
    let home = CGEvent(source: nil)?.location ?? .zero
    // Cocoa screen coordinates (origin bottom-left) -> event coordinates (origin top-left of the main display).
    let mainH = ui { NSScreen.screens[0].frame.height }
    func move(to p: NSPoint) {
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: CGPoint(x: p.x, y: mainH - p.y), mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    /// Glides the pointer from `a` to `b` over `ms` milliseconds, like a hand would.
    func glide(_ a: NSPoint, _ b: NSPoint, ms: Double = 120) {
        let steps = max(1, Int(ms / 8))
        for i in 1...steps {
            let t = Double(i) / Double(steps)
            move(to: NSPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
            Thread.sleep(forTimeInterval: 0.008)
        }
    }
    func timeUntil(_ open: Bool, limit: Double = 3) -> Double? {
        let t0 = Date()
        while Date().timeIntervalSince(t0) < limit {
            if ui({ wc.islandForTest.open }) == open { return Date().timeIntervalSince(t0) * 1000 }
            Thread.sleep(forTimeInterval: 0.002)
        }
        return nil
    }
    let f = ui { panel.frame }
    let top = screen.frame.maxY
    let away = NSPoint(x: f.midX, y: top - 300)
    let targets: [(String, NSPoint)] = [("onto the ring (left wing)", NSPoint(x: f.midX - 130, y: top - 14)),
                                        ("onto the percentage (right wing)", NSPoint(x: f.midX + 130, y: top - 14)),
                                        ("pushed against the top edge", NSPoint(x: f.midX + 120, y: top - 0.5)),
                                        ("into the notch itself", NSPoint(x: f.midX, y: top - 10))]
    for (what, p) in targets {
        move(to: away); Thread.sleep(forTimeInterval: 0.6)
        _ = timeUntil(false)
        glide(away, p)
        let tOpen = timeUntil(true)
        print(String(format: "     %@: opened %@", what, tOpen.map { String(format: "%.0f ms after arriving", $0) } ?? "NEVER"))
        check((tOpen ?? 9999) < 50, "island opens promptly when the pointer goes \(what)")
        Thread.sleep(forTimeInterval: 0.5)
        glide(p, away)
        let tClose = timeUntil(false)
        print(String(format: "     leaving: closed %@", tClose.map { String(format: "%.0f ms after leaving", $0) } ?? "NEVER"))
        check((tClose ?? 9999) < 250, "island closes promptly when the pointer leaves")
    }
    // Into the open island and around inside it (towards Stop): it must stay open.
    move(to: away); Thread.sleep(forTimeInterval: 0.4)
    let strip = NSPoint(x: f.midX - 60, y: top - 14)
    glide(away, strip)
    _ = timeUntil(true)
    let body = NSPoint(x: f.midX - 60, y: top - 60), stopArea = NSPoint(x: f.midX + 170, y: top - 60)
    glide(strip, body, ms: 150); Thread.sleep(forTimeInterval: 0.3)
    check(ui { wc.islandForTest.open }, "stays open as the pointer moves down into it")
    glide(body, stopArea, ms: 150); Thread.sleep(forTimeInterval: 0.3)
    check(ui { wc.islandForTest.open }, "stays open as the pointer moves across it to Stop")
    print("     pointer events seen by the island: " + ui { wc.islandForTest.hits })
    move(to: NSPoint(x: home.x, y: mainH - home.y))
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: home, mouseButton: .left)?.post(tap: .cghidEventTap)
    print("\(failures == 0 ? "all passed" : "\(failures) FAILED")")
    ui { c.cancelAllTransfers() }
    try? fm.removeItem(at: work)
    exit(failures == 0 ? 0 : 1)
}

Thread.detachNewThread { dropMode ? dropScript() : hoverMode ? hoverScript() : script() }
app.run()
