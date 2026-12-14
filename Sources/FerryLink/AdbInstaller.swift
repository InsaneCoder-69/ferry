import AppKit
import LinkCore

/// First install of the phone app over the cable, with an adb that is already on this Mac (AdbInstall.swift has the
/// decisions and the plain-words messages). Ferry doesn't download or bundle adb; with none it says how to get it.
/// While this runs, Ferry's own cable link leaves the phone alone (LinkController.usbTick checks `busy`), because
/// switching the phone to Ferry's accessory mode would drop adb's connection mid-install.
/// Not compiled or run in this change's sandbox: needs a real Mac and phone (see the test script).
final class AdbInstaller {
    private(set) var busy = false
    private let q = DispatchQueue(label: "ferry.adb")

    /// The first adb found on this Mac, or nil.
    static func findAdb() -> String? {
        AdbInstall.candidates(home: NSHomeDirectory(), env: ProcessInfo.processInfo.environment)
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Runs adb with a time limit; returns exit code and stdout+stderr.
    private static func run(_ adb: String, _ args: [String], timeout: TimeInterval) -> (Int32, String) {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = args
        p.standardOutput = pipe; p.standardError = pipe
        var data = Data()
        let reader = DispatchQueue(label: "ferry.adb.read")
        let done = DispatchSemaphore(value: 0)
        reader.async { data = pipe.fileHandleForReading.readDataToEndOfFile(); done.signal() }
        do { try p.run() } catch { return (-1, "couldn't start adb: \(error.localizedDescription)") }
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        p.waitUntilExit(); killer.cancel()
        done.wait()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The menu's "Install Phone App over Cable…": every step the person can see, nothing done without their click.
    func start(apk: URL?) {
        guard !busy else { return }
        guard let apk, FileManager.default.fileExists(atPath: apk.path) else {
            return Self.tell("Ferry.apk isn't in this copy of Ferry", "Download Ferry.apk from the latest release on GitHub and open it on the phone instead.")
        }
        guard let adb = Self.findAdb() else {
            return Self.tell("This Mac doesn't have adb yet", AdbInstall.getAdb + "\n\nThen choose Install Phone App over Cable again.")
        }
        busy = true
        q.async { [weak self] in
            let (_, out) = Self.run(adb, ["devices", "-l"], timeout: 20)
            let pick = AdbInstall.pick(AdbInstall.devices(out))
            DispatchQueue.main.async { self?.picked(pick, adb: adb, apk: apk) }
        }
    }

    private func picked(_ p: AdbInstall.Pick, adb: String, apk: URL) {
        if let why = AdbInstall.message(p) { busy = false; return Self.tell("No phone ready on the cable", why) }
        var phones: [AdbInstall.Device] = []
        if case .one(let d) = p { phones = [d] }
        if case .several(let ds) = p { phones = ds }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = phones.count == 1 ? "Install Ferry on \(phones[0].name)?" : "Install Ferry on which phone?"
        a.informativeText = "Ferry puts its phone app on the phone over the cable, using USB debugging for this one step. Android still asks for each permission when you open Ferry on the phone."
        let menu = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 260, height: 26))
        if phones.count > 1 { phones.forEach { menu.addItem(withTitle: "\($0.name) (\($0.serial))") }; a.accessoryView = menu }
        a.addButton(withTitle: "Install")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { busy = false; return }
        let d = phones[phones.count > 1 ? max(0, menu.indexOfSelectedItem) : 0]
        linkLog("adb: installing the phone app on \(d.name)")
        q.async { [weak self] in
            let (code, out) = Self.run(adb, AdbInstall.installArgs(serial: d.serial, apk: apk.path), timeout: 180)
            let o = AdbInstall.outcome(exit: code, output: out)
            linkLog("adb: install on \(d.name): \(o)")
            DispatchQueue.main.async {
                self?.busy = false
                Self.tell(o == .installed ? "Ferry is on \(d.name)" : "Ferry isn't on \(d.name) yet", AdbInstall.message(o, phone: d.name))
            }
        }
    }

    private static func tell(_ title: String, _ body: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert(); a.messageText = title; a.informativeText = body; a.runModal()
    }
}
