import AppKit
import FerryLink
import FerryCore
import MTPKit
import LinkCore

/// The app's entry point.
public enum FerryApp {
    public static func main() {
        // One Ferry at a time: a second copy would fight the first for the phone link's port and the cable.
        if let id = Bundle.main.bundleIdentifier, ProcessInfo.processInfo.environment["FERRY_ALLOW_SECOND"] == nil,
           let other = NSRunningApplication.runningApplications(withBundleIdentifier: id).first(where: { $0 != NSRunningApplication.current && !$0.isTerminated }) {
            // Give a copy that is quitting a moment to finish, then hand over to the one still running.
            let until = Date().addingTimeInterval(4)
            while !other.isTerminated && Date() < until { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }
            if !other.isTerminated {
                DistributedNotificationCenter.default().postNotificationName(.init("io.github.ferry-mtp.show"), object: nil, userInfo: nil, deliverImmediately: true)
                other.activate()
                exit(0)
            }
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.mainMenu = makeMainMenu()
        // `kill` (and logout scripts) send SIGTERM: quit the normal way, so the phone session is closed
        // cleanly and a test folder is deleted, instead of dying mid-transaction.
        signal(SIGTERM, SIG_IGN)
        // Caught on a background queue and handed to the run loop, so a quit still works while a dialog is open.
        let term = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
        term.setEventHandler { RunLoop.main.perform(inModes: [.common]) { NSApp.abortModal(); delegate.quitWithoutAsking() }; CFRunLoopWakeUp(CFRunLoopGetMain()) }
        term.resume()
        withExtendedLifetime((delegate, term)) { app.run() }
    }
}

/// The standard menu bar. Browser actions go to the first responder (the window controller).
public func makeMainMenu() -> NSMenu {
    let name = AppInfo.name
    let main = NSMenu()
    func sub(_ title: String, _ build: (NSMenu) -> Void) -> NSMenu {
        let m = NSMenu(title: title)
        build(m)
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = m
        main.addItem(item)
        return m
    }
    func add(_ m: NSMenu, _ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command) {
        let i = m.addItem(withTitle: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
    }
    _ = sub(name) { m in
        add(m, "About \(name)", #selector(AppDelegate.showAbout(_:)))
        m.addItem(.separator())
        add(m, "Hide \(name)", #selector(NSApplication.hide(_:)), "h")
        add(m, "Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", [.command, .option])
        add(m, "Show All", #selector(NSApplication.unhideAllApplications(_:)))
        m.addItem(.separator())
        add(m, "Quit \(name)", #selector(NSApplication.terminate(_:)), "q")
    }
    _ = sub("File") { m in
        add(m, "New Folder", #selector(MainWindowController.newFolder(_:)), "n", [.command, .shift])
        add(m, "Copy to Phone…", #selector(MainWindowController.copyToPhoneChoosing(_:)), "o")
        m.addItem(.separator())
        add(m, "Download to Downloads", #selector(MainWindowController.downloadToDownloads(_:)), "d", [.command, .option])
        add(m, "Download To…", #selector(MainWindowController.downloadTo(_:)), "d", [.command, .shift])
        m.addItem(.separator())
        add(m, "Rename", #selector(MainWindowController.renameSelection(_:)))
        add(m, "Delete…", #selector(MainWindowController.deleteSelection(_:)), "\u{8}")
        m.addItem(.separator())
        add(m, "Close Window", #selector(NSWindow.performClose(_:)), "w")
    }
    _ = sub("Edit") { m in
        add(m, "Undo", Selector(("undo:")), "z")
        add(m, "Redo", Selector(("redo:")), "z", [.command, .shift])
        m.addItem(.separator())
        add(m, "Cut", #selector(NSText.cut(_:)), "x")
        add(m, "Copy", #selector(NSText.copy(_:)), "c")
        add(m, "Paste", #selector(NSText.paste(_:)), "v")
        add(m, "Select All", #selector(NSText.selectAll(_:)), "a")
    }
    _ = sub("View") { m in
        add(m, "Reload", #selector(MainWindowController.reload(_:)), "r")
        m.addItem(.separator())
        add(m, "Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", [.command, .control])
    }
    _ = sub("Go") { m in
        add(m, "Back", #selector(MainWindowController.goBack(_:)), "[")
        add(m, "Forward", #selector(MainWindowController.goForward(_:)), "]")
        add(m, "Enclosing Folder", #selector(MainWindowController.enclosingFolder(_:)), String(UnicodeScalar(NSUpArrowFunctionKey)!))
    }
    let window = sub("Window") { m in
        add(m, "Minimize", #selector(NSWindow.performMiniaturize(_:)), "m")
        add(m, "Zoom", #selector(NSWindow.performZoom(_:)))
        m.addItem(.separator())
        add(m, "Bring All to Front", #selector(NSApplication.arrangeInFront(_:)))
    }
    NSApplication.shared.windowsMenu = window
    return main
}

/// The app delegate. Tests can pass their own phone source; the app uses USB.
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public private(set) var controller: PhoneController!
    private var fastLane: FastLane?
    public private(set) var wc: MainWindowController!
    private let makeProvider: () -> PhoneProvider
    private let env: [String: String]

    public init(provider: (() -> PhoneProvider)? = nil, env: [String: String] = ProcessInfo.processInfo.environment) {
        self.makeProvider = provider ?? { USBPhoneProvider() }
        self.env = env
    }
    private var automation: Automation?
    /// The phone link (menu-bar item). Off in test modes and when not running from the app bundle.
    private var link: LinkController?
    private let linkIsland = NotchIsland()
    private var terminating = false
    private var skipQuitQuestion = false

    /// Quits without the "Stop copying?" question (used for SIGTERM).
    public func quitWithoutAsking() {
        skipQuitQuestion = true
        NSApp.terminate(nil)
    }

    /// ferry:// links (Shortcuts automations): ferry://focus/on, ferry://focus/off.
    public func application(_ application: NSApplication, open urls: [URL]) {
        for u in urls { link?.open(url: u) }
    }

    public func applicationDidFinishLaunching(_ n: Notification) {
        // Test modes: FERRY_TEST_FOLDER=<name> creates a fresh top-level folder, stays inside it and deletes it
        // again when the app quits; FERRY_CONFINE=@<handle> stays inside an existing folder.
        let newFolder = env["FERRY_TEST_FOLDER"].flatMap { $0.isEmpty || $0.contains("/") ? nil : $0 }
        let confined = newFolder == nil ? env["FERRY_CONFINE"].flatMap(Automation.parseHandle) : nil
        let combined = CombinedProvider(usb: makeProvider())
        controller = PhoneController(provider: combined, confinedHandle: confined, confineToNewFolder: newFolder)
        wc = MainWindowController(controller: controller)
        // The scripted run needs something to do; FERRY_TEST_FOLDER alone is an interactive test session.
        let scripted = ["FERRY_TEST_UPLOAD", "FERRY_TEST_DOWNLOAD_TO", "FERRY_TEST_REPORT", "FERRY_TEST_SNAPSHOT_DIR"].contains { env[$0] != nil }
        if controller.isConfined, scripted {
            automation = Automation(env: env, window: wc)
        }
        let linkOn = automation == nil && Bundle.main.bundleIdentifier != nil && env["FERRY_NO_LINK"] == nil
        // With the link, the hub greets every launch; the file browser opens only from Phone Files.
        if !linkOn { wc.showWindow(nil) }
        NSApp.activate(ignoringOtherApps: true)
        controller.start()
        if linkOn {
            link = LinkController(openFerryWindow: { [weak self] in self?.showFilesWindow() })
            link?.start()
            // Phone Files over the link (cable or Wi-Fi) whenever the phone isn't plugged in in its normal file mode.
            if let l = link {
                var askedAt = Date.distantPast      // the phone's notification lasts 10 min: ask again after that
                combined.linkPhone = { [weak l] in
                    guard let l, l.fs.isAlive, l.phoneFiles != nil else { return nil }
                    return PhoneDescriptor(id: 0xF3A7, name: l.linkPhoneName, owner: nil, open: {
                        LinkPhone(fs: l.fs, name: l.linkPhoneName, onNeedsPermission: { [weak self] in
                            // Only when needed (owner, 12-12): the browser reads the phone in the background on every
                            // link; the phone is asked for "All files access" only while the person has Phone Files open.
                            DispatchQueue.main.async {
                                guard self?.wc.window?.isVisible == true else { return }
                                if Date().timeIntervalSince(askedAt) > 600 { askedAt = Date(); l.askFilesPermission() }
                            }
                        })
                    }, isPresent: { l.fs.isAlive })
                }
                l.onFilesChanged = { [weak self] in combined.notify(); self?.controller.devicesChanged() }
                // P3.4: Phone Files copies over 20 MB far apart fail at once with the reason (no bytes moved).
                controller.transferGuard = { [weak l] t, id in
                    guard id == 0xF3A7, let w = l?.fs.farCopyWhy(bytes: Int64(clamping: t.size)) else { return nil }
                    return FarGuard.copyNote(w)
                }
                l.filesTestHook = { [weak self] arg in self?.filesTest(arg) }
                fastLane = FastLane(link: l, controller: controller, combined: combined)
                l.fastLaneSend = { [weak self] url in self?.fastLane?.send(url) ?? false }
                // P1.14: File transfer picked by the person (A) and the faster lane without Wi-Fi (D).
                l.fileModeSend = { [weak self] url in self?.fastLane?.sendInFileMode(url) ?? false }
                l.fasterLaneRun = { [weak self] urls in self?.fastLane?.sendWithoutWifi(urls) }
                l.lanePull = { [weak self] p in self?.fastLane?.pull(p) ?? false }       // 12-13: the phone's big sends
                l.fileModeCopying = { [weak self] in (self?.fastLane?.busy ?? false) || (self?.controller.hasActiveTransfers ?? false) }
                l.fileModeOutside = { [weak self] in if case .busy? = self?.controller.state { return true }; return false }
            }
            // Phone transfers (Ferry link and Quick Share) in the notch, like USB copies, whenever Ferry isn't in front.
            linkIsland.shouldShow = { !NSApp.isActive }
            TransferBoard.shared.onChange = { [weak self] f, t, d, toPhone in self?.linkIsland.update(fraction: f, title: t, detail: d, toPhone: toPhone) }
            TransferBoard.shared.onFinish = { [weak self] sum in self?.linkIsland.finish(ok: sum.ok, title: sum.title, cancelled: sum.cancelledOnly) }
            // The island's Stop: every phone transfer on the link stops, on both devices (the USB island has its own Stop).
            linkIsland.onStop = { TransferBoard.shared.cancelAll() }
            // With the link running, Ferry is a Dock app only while one of its windows is open.
            // 12-15 owner: the menu bar button "works only on the home screen". The log showed the menu opening and
            // "open" for under a second, three clicks in a row, with a full-screen app in front, while Ferry ran as a
            // regular Dock app with no window all day (it went Dock-less only when the file browser's window closed,
            // which with the link on never opens). Suspected (not yet confirmed by a click): macOS 27 doesn't show a
            // regular app's status-item menu over another app's full-screen space; Dock-less apps such as Docker
            // work. So: Dock-less whenever no Ferry
            // window is on screen, from launch on; a Dock app again the moment a window shows.
            let nc = NotificationCenter.default
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.didMiniaturizeNotification,
                         NSApplication.didResignActiveNotification] {
                nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.syncDockPresence() }
            }
            nc.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { self?.syncDockPresence() }     // after it is gone
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.syncDockPresence() }
        }
    }

    /// Dock app (menu bar, Dock icon) while a Ferry window is open or minimised; Dock-less otherwise (link mode only).
    func syncDockPresence() {
        guard link != nil, !NSApp.isHidden else { return }       // hidden with ⌘H: its windows keep their Dock icon
        let shown = NSApp.windows.contains { w in
            !(w is NSPanel) && w.styleMask.contains(.titled) && w.level == .normal && (w.isVisible || w.isMiniaturized)
        }
        let want: NSApplication.ActivationPolicy = shown ? .regular : .accessory
        guard NSApp.activationPolicy() != want else { return }
        NSApp.setActivationPolicy(want)
        linkLog("app: " + (shown ? "a window is open: in the Dock" : "no window open: menu bar only (no Dock icon)"))
    }

    func showFilesWindow() {
        NSApp.setActivationPolicy(.regular)
        wc.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Opening Ferry again (Dock, Spotlight, Launchpad, Finder) brings up the main screen with every feature;
    /// the file browser opens only from its Phone Files tile. Without the link there is only the file browser.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let link { link.showHub() } else if !flag { showFilesWindow() }
        return true
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { link == nil }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let controller else { return .terminateNow }
        if terminating { return .terminateLater }
        if (controller.hasActiveTransfers || TransferBoard.shared.isBusy), automation == nil, !skipQuitQuestion {
            let a = NSAlert()
            a.messageText = "Stop copying and quit?"
            a.informativeText = "Files that haven’t finished copying won’t be complete."
            a.addButton(withTitle: "Stop and Quit")
            a.addButton(withTitle: "Cancel")
            if a.runModal() != .alertFirstButtonReturn {
                wc.showWindow(nil)      // the window may already be closed (last-window-close path)
                return .terminateCancel
            }
        }
        terminating = true
        // Always close the phone session cleanly before exiting.
        controller.shutdown { NSApp.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    @objc func showAbout(_ sender: Any?) {
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: AppInfo.name,
            .applicationVersion: AppInfo.version,
            .version: "",
        ])
    }
}

/// End-to-end test hooks, active only with FERRY_CONFINE. Drives the same functions the UI uses.
final class Automation {
    private let wc: MainWindowController
    private let uploads: [URL]
    private let downloadDir: URL?
    private let snapDir: URL?
    private let report: URL?
    private var phase = 0          // 0 waiting for first listing, 1 uploading, 2 downloading, 3 done
    private var lines: [String] = []

    static func parseHandle(_ s: String) -> UInt32? {
        var t = s.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix("@") { t.removeFirst() }
        if t.lowercased().hasPrefix("0x") { t.removeFirst(2) }
        return UInt32(t, radix: 16)
    }

    private let env: [String: String]

    init(env: [String: String], window: MainWindowController) {
        self.env = env
        wc = window
        uploads = (env["FERRY_TEST_UPLOAD"] ?? "").split(separator: "\n").map { URL(fileURLWithPath: String($0)) }
        downloadDir = env["FERRY_TEST_DOWNLOAD_TO"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        snapDir = env["FERRY_TEST_SNAPSHOT_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        report = env["FERRY_TEST_REPORT"].map { URL(fileURLWithPath: $0) }
        if let snapDir { try? FileManager.default.createDirectory(at: snapDir, withIntermediateDirectories: true) }
        wc.automationMode = true
        wc.onListingShown = { [weak self] in self?.firstListing() }
        wc.onBatchFinished = { [weak self] _, files in self?.batchFinished(files) }
        wc.onStateShown = { [weak self] s in self?.stateShown(s) }
    }

    private func snap(_ name: String) {
        guard let snapDir, let w = wc.window else { return }
        snapshotPNG(of: w, to: snapDir.appendingPathComponent(name))
    }

    private func snapLater(_ name: String, during expected: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.phase == expected else { return }
            self.snap(name)
        }
    }

    private func firstListing() {
        guard phase == 0 else { return }
        phase = 1
        snap("ready.png")
        if !uploads.isEmpty, let folder = wc.controller.confinedFolder {
            snapLater("uploading.png", during: 1)
            wc.copyToPhone(uploads, into: folder)
        } else {
            startDownload()
        }
    }

    private func record(_ files: [Transfer]) {
        for t in files {
            let dir = t.direction == .toPhone ? "toPhone" : "toMac"
            let secs = t.started.flatMap { s in t.finished.map { $0.timeIntervalSince(s) } } ?? 0
            let status: String
            switch t.status {
            case .done: status = "done"
            case .failed(let m): status = "failed: \(m)"
            case .cancelled: status = "cancelled"
            case .skipped: status = "skipped"
            case .waiting: status = "waiting"
            case .running: status = "running"
            }
            lines.append("\(dir)\t\(t.name)\t\(t.size)\t\(String(format: "%.3f", secs))\t\(status)")
        }
    }

    /// The connection dropped mid-test: there is nothing more to do, so write what happened and quit
    /// (instead of waiting forever for a listing that never comes).
    private func stateShown(_ s: PhoneState) {
        guard phase == 1 || phase == 2 else { return }
        switch s {
        case .failed(_, let m): abort("connection failed: \(m)")
        case .searching: abort("phone gone from USB")
        default: break
        }
    }

    private func abort(_ why: String) {
        guard phase != 3 else { return }
        phase = 3
        lines.append("error\t\(wc.controller.confinedName ?? "")\t0\t0\t\(why)")
        if wc.controller.isConfined, env["FERRY_TEST_FOLDER"] != nil {
            lines.append("cleanup\t\(wc.controller.confinedName ?? "")\t0\t0\tNOT DELETED: delete it on the phone")
        }
        // Transfers cancelled by the drop finish a moment later; record what they got to.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
            if lines.allSatisfy({ !$0.hasPrefix("to") }) { record(wc.controller.transfers.filter { !$0.isFolder }) }
            snap("done.png")
            writeReport()
        }
    }

    private func batchFinished(_ files: [Transfer]) {
        guard phase != 3 else { return }
        record(files)
        switch phase {
        case 1:
            snap("uploaded.png")
            startDownload()
        case 2:
            finish()
        default: break
        }
    }

    private func startDownload() {
        guard let dir = downloadDir else { finish(); return }
        phase = 2
        wc.reloadCurrent { [weak self] in
            guard let self, self.phase == 2 else { return }
            let files = self.wc.currentObjects.filter { !$0.isFolder }
            guard !files.isEmpty else { self.finish(); return }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.wc.select(files)
            self.snapLater("downloading.png", during: 2)
            self.wc.copyToMac(files, into: dir)
        }
    }

    private func finish() {
        guard phase != 3 else { return }
        phase = 3
        // Let the end-of-batch message render before the final snapshot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
            snap("done.png")
            guard self.wc.controller.isConfined, env["FERRY_TEST_FOLDER"] != nil else { return self.writeReport() }
            // Delete the test folder in this same session (its handle would mean nothing to another program).
            self.wc.controller.removeCreatedTestFolder { [self] err in
                lines.append("cleanup\t\(wc.controller.confinedName ?? "")\t0\t0\t" + (err.map { "failed: \($0)" } ?? "deleted, verified gone"))
                writeReport()
            }
        }
    }

    private func writeReport() {
        guard let report else { return }
        try? (lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")).write(to: report, atomically: true, encoding: .utf8)
        NSApp.terminate(nil)
    }
}

// MARK: - Phone Files test (test hook only; touches nothing but its own "FerryLinkTest" folder)
extension AppDelegate {
    func filesTest(_ arg: String) {
        let c = controller!
        func say(_ m: String) { linkLog("files test: " + m) }
        guard case .ready(let name) = c.state else { say("not ready: \(c.state)"); return }
        guard let st = c.storages.first else { say("no storage"); return }
        let root = FolderRef(storage: st.id, handle: MTPSession.root)
        say("ready: \(name), free \(st.info.freeSpace / 1_000_000) MB")
        let src = URL(fileURLWithPath: arg)
        var isDir: ObjCBool = false
        // Only a single regular file is ever uploaded; anything else just lists and removes the test folder.
        let cleanOnly = arg.isEmpty || !FileManager.default.fileExists(atPath: src.path, isDirectory: &isDir) || isDir.boolValue
        var t0 = Date()
        c.list(root) { r in
            guard case .success(let top) = r else { say("list root failed: \(r)"); return }
            say(String(format: "root listed: %d items in %.0f ms", top.count, Date().timeIntervalSince(t0) * 1000))
            if cleanOnly {
                if let old = top.first(where: { $0.name == "FerryLinkTest" }) { c.delete([old]) { e in say("cleanup: \(e.map { "\($0)" } ?? "test folder removed")") } }
                else { say("cleanup: no test folder") }
                return
            }
            let finish: (MTPObject) -> Void = { folder in
                let f = FolderRef(storage: st.id, handle: folder.handle)
                t0 = Date()
                let up = c.upload([src], to: f)
                func waitUp() {
                    guard let t = up.first else { return }
                    if !t.isFinished { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: waitUp); return }
                    let dt = Date().timeIntervalSince(t0)
                    say(String(format: "upload: %@ in %.2f s (%.1f MB/s)", "\(t.status)", dt, Double(t.size) / dt / 1e6))
                    c.list(f) { r in
                        guard case .success(let items) = r, let obj = items.first(where: { $0.name == src.lastPathComponent }) else { say("listing after upload failed"); return }
                        say("listed: size \(obj.size)")
                        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-dl-\(UUID().uuidString)")
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        t0 = Date()
                        let dl = c.download([obj], into: dir)
                        func waitDl() {
                            guard let t = dl.first else { return }
                            if !t.isFinished { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: waitDl); return }
                            let dt = Date().timeIntervalSince(t0)
                            let got = dir.appendingPathComponent(obj.name)
                            let same = FileManager.default.contentsEqual(atPath: got.path, andPath: src.path)
                            say(String(format: "download: %@ in %.2f s (%.1f MB/s), identical=%@", "\(t.status)", dt, Double(t.size) / dt / 1e6, same ? "yes" : "NO"))
                            try? FileManager.default.removeItem(at: dir)
                            c.rename(obj, to: "renamed.bin") { e in
                                say("rename: \(e.map { "\($0)" } ?? "ok")")
                                c.delete([folder]) { e in say("delete folder: \(e.map { "\($0)" } ?? "ok")") }
                            }
                        }
                        waitDl()
                    }
                }
                waitUp()
            }
            if let old = top.first(where: { $0.name == "FerryLinkTest" }) { c.delete([old]) { _ in c.makeFolder(named: "FerryLinkTest", in: root) { r in if case .success(let f) = r { finish(f) } else { say("mkdir failed: \(r)") } } } }
            else { c.makeFolder(named: "FerryLinkTest", in: root) { r in if case .success(let f) = r { finish(f) } else { say("mkdir failed: \(r)") } } }
        }
    }
}
