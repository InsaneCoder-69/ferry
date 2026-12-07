import AppKit
import Network
import LinkCore

/// Finds Android phones that are in Quick Share receive mode on this Wi-Fi (their mDNS advert), for sending from the Mac.
/// A phone advertises only while its Quick Share receive screen is open or it is set "visible to everyone": the Mac
/// cannot wake it over Bluetooth (macOS apps can't advertise the service data Quick Share listens for).
final class QuickShareBrowser {
    struct Device: Equatable { let name: String; let endpoint: NWEndpoint; let type: Int }
    private var browser: NWBrowser?
    private(set) var devices: [Device] = []
    var onChange: (([Device]) -> Void)?
    private let ownName: String

    init(ownServiceName: String) { ownName = ownServiceName }

    func start() {
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_FC9F5ED42C8A._tcp", domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            self.devices = results.compactMap { self.parse($0) }.sorted { $0.name < $1.name }
            self.onChange?(self.devices)
        }
        b.start(queue: .main)
        browser = b
    }

    func stop() { browser?.cancel(); browser = nil }

    private func parse(_ r: NWBrowser.Result) -> Device? {
        guard case .service(let name, _, _, _) = r.endpoint, name != ownName,
              let raw = Data(base64URL: name), raw.count >= 8, raw[0] == 0x23, raw[5] == 0xFC, raw[6] == 0x9F, raw[7] == 0x5E else { return nil }
        var shown = "Android device", type = 0
        if case .bonjour(let txt) = r.metadata, let n = txt["n"], let info = Data(base64URL: n), info.count > 17 {
            type = Int(info[0] >> 1) & 7
            if info[0] & 0x10 == 0 {
                let len = Int(info[17])
                if info.count >= 18 + len { shown = String(decoding: info[18..<(18 + len)], as: UTF8.self) }
            }
        }
        return Device(name: shown, endpoint: r.endpoint, type: type)
    }
}

/// "Send with Quick Share": pick a nearby phone, show the PIN, report the outcome.
final class QuickSharePicker {
    private let receiver: QuickShareReceiver
    private let browser: QuickShareBrowser
    private let post: (String, String) -> Void
    init(receiver: QuickShareReceiver, ownServiceName: String, post: @escaping (String, String) -> Void) {
        self.receiver = receiver; self.post = post
        browser = QuickShareBrowser(ownServiceName: ownServiceName)
    }

    /// Shows the picker. testDevice picks the first device found automatically (test hook).
    func run(files: [URL], text: String?, autoPick: Bool = false) {
        let a = NSAlert()
        a.messageText = "Send with Quick Share"
        let what = text != nil ? "this text" : (files.count == 1 ? files[0].lastPathComponent : "\(files.count) files")
        a.informativeText = "Sending \(what).\nOn the Android phone, open Quick Share and tap Receive (or set it visible to everyone), on the same Wi-Fi."
        let pop = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 26))
        pop.addItem(withTitle: "Looking for phones…"); pop.isEnabled = false
        a.accessoryView = pop
        a.addButton(withTitle: "Send"); a.addButton(withTitle: "Cancel")
        a.buttons[0].isEnabled = false
        var picked: QuickShareBrowser.Device?
        browser.onChange = { devs in
            pop.removeAllItems()
            if devs.isEmpty { pop.addItem(withTitle: "Looking for phones…"); pop.isEnabled = false; a.buttons[0].isEnabled = false; return }
            devs.forEach { pop.addItem(withTitle: $0.name) }
            pop.isEnabled = true; a.buttons[0].isEnabled = true
            if autoPick, picked == nil { picked = devs[0]; NSApp.stopModal(withCode: .alertFirstButtonReturn) }
        }
        browser.start()
        // Nothing after a while: say what usually fixes it, instead of searching silently forever.
        let hint = Timer(timeInterval: 15, repeats: false) { [browser] _ in
            guard browser.devices.isEmpty else { return }
            pop.removeAllItems(); pop.addItem(withTitle: "No phones found yet. Is Quick Share open on it?")
        }
        RunLoop.main.add(hint, forMode: .common)
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        hint.invalidate()
        if picked == nil, r == .alertFirstButtonReturn, pop.indexOfSelectedItem >= 0, pop.indexOfSelectedItem < browser.devices.count {
            picked = browser.devices[pop.indexOfSelectedItem]
        }
        a.window.orderOut(nil)
        browser.stop()
        guard r == .alertFirstButtonReturn, let dev = picked else { return }
        linkLog("quick share: sending \(what) to \(dev.name)")
        let tid = "qss:" + UUID().uuidString
        let total = files.reduce(Int64(0)) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? NSNumber)?.int64Value ?? 0) }
        if total > 0 { TransferBoard.shared.start(tid, name: files.count == 1 ? files[0].lastPathComponent : "\(files.count) files", size: total, toPhone: true) }
        receiver.send(to: dev.endpoint, files: files, text: text,
            onPin: { [post] pin in post("Sending to \(dev.name)", "PIN \(pin): check it matches the phone, then accept there.") },
            onProgress: { p in TransferBoard.shared.progress(tid, done: Int64(p * Double(total))) },
            onDone: { [post] err in
                TransferBoard.shared.end(tid, ok: err == nil)
                linkLog("quick share: send to \(dev.name) \(err ?? "done")")
                post(err == nil ? "Sent to \(dev.name)" : "Not sent to \(dev.name)", err ?? "\(what) arrived on the phone.")
            })
    }
}

extension Data {
    init?(base64URL s: String) {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        self.init(base64Encoded: b)
    }
}
