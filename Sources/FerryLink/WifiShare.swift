import AppKit
import CoreImage
import CoreLocation
import CoreWLAN
import LinkCore

/// Wi-Fi password sharing, Mac → phone (Continuity's "Share password", the other way round). The Mac reads the
/// network it is on and that network's password from the System keychain (macOS asks the person itself, once per
/// share), and the phone saves it through Android's own "Save network?" screen. Phone → Mac isn't possible: Android
/// gives no app the passwords of saved networks; the phone's own hotspot covers that direction (Join Phone Hotspot).
final class WifiShare: NSObject, CLLocationManagerDelegate {
    private let location = CLLocationManager()
    private var afterLocation: (() -> Void)?

    struct Network { let ssid: String; let password: String; let security: String }

    /// The Wi-Fi network this Mac is on. macOS 14+ hides its name from apps without Location access, so the first
    /// share asks for that (once); if it's refused, the person types the name.
    func current(_ done: @escaping (String?, String) -> Void) {
        let i = CWWiFiClient.shared().interface()
        let sec = Self.security(i?.security() ?? .unknown)
        if let s = i?.ssid(), !s.isEmpty { return done(s, sec) }
        guard i?.powerOn() == true, i?.wlanChannel() != nil else { return done(nil, sec) }       // not on Wi-Fi at all
        if location.authorizationStatus == .notDetermined {
            location.delegate = self
            afterLocation = { done(CWWiFiClient.shared().interface()?.ssid(), sec) }
            location.requestWhenInUseAuthorization()
            return
        }
        done(nil, sec)
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        guard m.authorizationStatus != .notDetermined, let f = afterLocation else { return }
        afterLocation = nil
        f()
    }

    static func security(_ s: CWSecurity) -> String {
        switch s {
        case .none, .OWE, .oweTransition: return "open"
        case .wpa3Personal, .wpa3Transition: return "wpa3"
        default: return "wpa2"
        }
    }

    /// The saved password for `ssid` (macOS shows its own keychain prompt; nil if refused or not saved).
    static func password(for ssid: String) -> String? {
        var pw: NSString?
        let st = CWKeychainFindWiFiPassword(.system, Data(ssid.utf8), &pw)
        if st == errSecSuccess, let p = pw as String?, !p.isEmpty { return p }
        let st2 = CWKeychainFindWiFiPassword(.user, Data(ssid.utf8), &pw)
        if st2 == errSecSuccess, let p = pw as String?, !p.isEmpty { return p }
        return nil
    }

    /// Asks for whatever the Mac couldn't read itself. Runs a modal: call from the run loop, never a main-queue block.
    static func ask(ssid: String?, phone: String) -> (String, String)? {
        let a = NSAlert()
        a.messageText = "Share Wi-Fi with \(phone)"
        a.informativeText = ssid == nil
            ? "Type the name and password of the Wi-Fi network to save on your phone."
            : "Ferry couldn't read the password of “\(ssid!)” from this Mac. Type it to save the network on your phone."
        a.addButton(withTitle: "Share"); a.addButton(withTitle: "Cancel")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 56))
        let name = NSTextField(frame: NSRect(x: 0, y: 34, width: 300, height: 22)); name.placeholderString = "Network name"
        name.stringValue = ssid ?? ""
        let pass = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 22)); pass.placeholderString = "Password (empty for an open network)"
        box.addSubview(name); box.addSubview(pass); a.accessoryView = box
        a.window.initialFirstResponder = ssid == nil ? name : pass
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let n = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? nil : (n, pass.stringValue)
    }

    /// Generates a razor-sharp guest Wi-Fi QR code image using macOS's built-in `CIQRCodeGenerator` (zero dependencies).
    static func qrImage(ssid: String, password: String, security: String = "WPA", size: CGFloat = 240) -> NSImage? {
        let payload = QrCode.wifiPayload(ssid: ssid, password: password, security: security)
        guard let data = payload.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ci = filter.outputImage else { return nil }
        let px = Int(max(120, ceil(size * 2)))  // 2x Retina backing
        let ctx = CIContext(options: [.useSoftwareRenderer: false])
        guard let cg = ctx.createCGImage(ci, from: ci.extent) else { return nil }
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let bmp = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bmp.setFillColor(NSColor.white.cgColor)
        bmp.fill(CGRect(x: 0, y: 0, width: px, height: px))
        bmp.interpolationQuality = .none
        let quiet = floor(CGFloat(px) * 0.06)
        bmp.draw(cg, in: CGRect(x: quiet, y: quiet, width: CGFloat(px) - quiet * 2, height: CGFloat(px) - quiet * 2))
        guard let outCG = bmp.makeImage() else { return nil }
        return NSImage(cgImage: outCG, size: NSSize(width: size, height: size))
    }
}

/// Sleek floating Guest Wi-Fi QR panel: auto-reads the Mac's connected Wi-Fi SSID & security immediately,
/// fetches the Keychain password off the main thread (open networks show QR with zero prompt), and falls back
/// smoothly inline if the user cancels the macOS Keychain prompt or wants a different network.
/// Zero disk persistence — password is held only in memory while this panel is open.
final class GuestWifiQRWindowController: NSWindowController, NSWindowDelegate {
    private let wifiShare = WifiShare()
    private let isConnected: () -> Bool
    private let sendToPhone: ([String: Any]) -> Void
    private let onClosed: () -> Void

    private var currentSSID = ""
    private var currentPass = ""
    private var currentSec = "wpa2"
    private var showPassword = false

    private let titleLabel = NSTextField(labelWithString: "Checking this Mac's Wi-Fi…")
    private let secBadge = NSTextField(labelWithString: "")
    private let qrView = NSImageView()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let passReveal = NSTextField(labelWithString: "")
    private let formStack = NSStackView()
    private let ssidField = NSTextField()
    private let passField = NSSecureTextField()
    private let secPopup = NSPopUpButton()
    private let qrActions = NSStackView()
    private let pushBtn = NSButton(title: "Push to Phone", target: nil, action: nil)
    private let copyBtn = NSButton(title: "Copy Password", target: nil, action: nil)
    private let revealBtn = NSButton(title: "Show Password", target: nil, action: nil)
    private let otherBtn = NSButton(title: "Other Network…", target: nil, action: nil)
    private let retryBtn = NSButton(title: "Use This Mac's Wi-Fi", target: nil, action: nil)

    init(isConnected: @escaping () -> Bool,
         sendToPhone: @escaping ([String: Any]) -> Void,
         onClosed: @escaping () -> Void) {
        self.isConnected = isConnected
        self.sendToPhone = sendToPhone
        self.onClosed = onClosed
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 420),
                            styleMask: [.titled, .closable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "Guest Wi-Fi QR"
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .centerX
        root.spacing = 10
        root.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)

        titleLabel.font = .systemFont(ofSize: 16, weight: .semibold)
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingTail
        secBadge.font = .systemFont(ofSize: 11, weight: .medium)
        secBadge.textColor = .secondaryLabelColor
        secBadge.alignment = .center

        qrView.wantsLayer = true
        qrView.layer?.cornerRadius = 12
        qrView.layer?.backgroundColor = NSColor.white.cgColor
        qrView.layer?.masksToBounds = true
        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.widthAnchor.constraint(equalToConstant: 224).isActive = true
        qrView.heightAnchor.constraint(equalToConstant: 224).isActive = true
        qrView.isHidden = true

        passReveal.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        passReveal.alignment = .center
        passReveal.isSelectable = true
        passReveal.textColor = .secondaryLabelColor
        passReveal.isHidden = true

        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .center
        statusLabel.maximumNumberOfLines = 3
        statusLabel.preferredMaxLayoutWidth = 290

        // Inline manual / fallback form (zero stacked NSAlerts)
        formStack.orientation = .vertical
        formStack.alignment = .leading
        formStack.spacing = 8
        ssidField.placeholderString = "Wi-Fi name (SSID)"
        ssidField.widthAnchor.constraint(equalToConstant: 280).isActive = true
        passField.placeholderString = "Password (blank for open)"
        passField.widthAnchor.constraint(equalToConstant: 280).isActive = true
        secPopup.addItems(withTitles: ["WPA2 / WPA3", "Open"])
        let genBtn = NSButton(title: "Generate QR", target: self, action: #selector(generateFromForm))
        genBtn.bezelStyle = .rounded
        genBtn.keyEquivalent = "\r"
        let formBtns = NSStackView(views: [secPopup, genBtn])
        formBtns.orientation = .horizontal
        formBtns.spacing = 8
        formStack.addArrangedSubview(ssidField)
        formStack.addArrangedSubview(passField)
        formStack.addArrangedSubview(formBtns)
        formStack.isHidden = true

        pushBtn.bezelStyle = .rounded
        pushBtn.target = self; pushBtn.action = #selector(pushQR)
        copyBtn.bezelStyle = .rounded
        copyBtn.target = self; copyBtn.action = #selector(copyPassword)
        revealBtn.bezelStyle = .inline
        revealBtn.target = self; revealBtn.action = #selector(toggleReveal)
        otherBtn.bezelStyle = .inline
        otherBtn.target = self; otherBtn.action = #selector(showForm)
        retryBtn.bezelStyle = .inline
        retryBtn.target = self; retryBtn.action = #selector(detectCurrent)

        qrActions.orientation = .horizontal
        qrActions.spacing = 8
        qrActions.addArrangedSubview(pushBtn)
        qrActions.addArrangedSubview(copyBtn)
        qrActions.isHidden = true

        let links = NSStackView(views: [revealBtn, otherBtn, retryBtn])
        links.orientation = .horizontal
        links.spacing = 12

        [titleLabel, secBadge, qrView, passReveal, formStack, statusLabel, qrActions, links].forEach {
            root.addArrangedSubview($0)
        }
        panel.contentView = root
        panel.center()
    }
    required init?(coder: NSCoder) { nil }

    func loadCurrentWifi() { detectCurrent() }

    @objc private func detectCurrent() {
        formStack.isHidden = true
        qrView.isHidden = true
        qrActions.isHidden = true
        passReveal.isHidden = true
        revealBtn.isHidden = true
        retryBtn.isHidden = true
        titleLabel.stringValue = "Reading this Mac's Wi-Fi…"
        secBadge.stringValue = ""
        statusLabel.stringValue = "Everything stays on this Mac."

        wifiShare.current { [weak self] ssid, sec in
            DispatchQueue.main.async {
                guard let self else { return }
                self.currentSec = sec
                guard let ssid, !ssid.isEmpty else {
                    self.showManual(ssid: "", sec: sec,
                                    hint: "Enter a Wi-Fi name and password (macOS hides the current SSID without Location access).")
                    return
                }
                self.currentSSID = ssid
                self.titleLabel.stringValue = ssid
                self.secBadge.stringValue = sec == "open" ? "Open Network" : sec.uppercased()
                if sec == "open" {
                    self.displayQR(ssid: ssid, password: "", security: "nopass")
                    return
                }
                self.statusLabel.stringValue = "Approve macOS Keychain to read the saved password…"
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let pw = WifiShare.password(for: ssid)
                    DispatchQueue.main.async {
                        guard let self, self.window != nil else { return }
                        if let pw, !pw.isEmpty {
                            self.displayQR(ssid: ssid, password: pw, security: sec == "wpa3" ? "WPA" : "WPA")
                        } else {
                            self.showManual(ssid: ssid, sec: sec,
                                            hint: "Couldn't read the password from Keychain — type it once below to show the QR.")
                        }
                    }
                }
            }
        }
    }

    private func displayQR(ssid: String, password: String, security: String) {
        currentSSID = ssid
        currentPass = password
        currentSec = security == "nopass" ? "open" : "wpa2"
        showPassword = false
        guard let img = WifiShare.qrImage(ssid: ssid, password: password, security: security, size: 224) else {
            showManual(ssid: ssid, sec: currentSec, hint: "Could not encode QR code for this network.")
            return
        }
        titleLabel.stringValue = ssid
        secBadge.stringValue = currentSec == "open" ? "Open Network" : "Protected Wi-Fi"
        qrView.image = img
        qrView.isHidden = false
        formStack.isHidden = true
        qrActions.isHidden = false
        pushBtn.isEnabled = isConnected()
        copyBtn.isHidden = password.isEmpty
        revealBtn.isHidden = password.isEmpty
        revealBtn.title = "Show Password"
        passReveal.isHidden = true
        otherBtn.isHidden = false
        retryBtn.isHidden = true
        statusLabel.stringValue = "Point any Android or iPhone Camera at this code to join."
        fit()
    }

    private func showManual(ssid: String, sec: String, hint: String) {
        titleLabel.stringValue = ssid.isEmpty ? "Guest Wi-Fi QR" : ssid
        secBadge.stringValue = ""
        ssidField.stringValue = ssid
        passField.stringValue = ""
        secPopup.selectItem(at: sec == "open" ? 1 : 0)
        qrView.isHidden = true
        qrActions.isHidden = true
        passReveal.isHidden = true
        revealBtn.isHidden = true
        formStack.isHidden = false
        otherBtn.isHidden = true
        retryBtn.isHidden = false
        statusLabel.stringValue = hint
        window?.makeFirstResponder(ssid.isEmpty ? ssidField : passField)
        fit()
    }

    private func fit() {
        guard let w = window, let cv = w.contentView else { return }
        let sz = cv.fittingSize
        let frame = w.frameRect(forContentRect: NSRect(origin: .zero, size: NSSize(width: max(330, sz.width), height: sz.height)))
        let top = w.frame.maxY
        w.setFrame(NSRect(x: w.frame.origin.x, y: top - frame.height, width: frame.width, height: frame.height), display: true, animate: false)
    }

    @objc private func showForm() {
        showManual(ssid: currentSSID, sec: currentSec, hint: "Create a QR code for any Wi-Fi network (never leaves this Mac).")
    }

    @objc private func generateFromForm() {
        let name = ssidField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { statusLabel.stringValue = "Enter a Wi-Fi name first."; return }
        let isOpen = secPopup.indexOfSelectedItem == 1
        displayQR(ssid: name, password: isOpen ? "" : passField.stringValue, security: isOpen ? "nopass" : "WPA")
    }

    @objc private func toggleReveal() {
        showPassword.toggle()
        passReveal.stringValue = currentPass
        passReveal.isHidden = !showPassword
        revealBtn.title = showPassword ? "Hide Password" : "Show Password"
        fit()
    }

    @objc private func copyPassword() {
        guard !currentPass.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(currentPass, forType: .string)
        // Mark concealed so Ferry's clipboard history & sync managers handle it respectfully.
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        statusLabel.stringValue = "Password copied to clipboard."
    }

    @objc private func pushQR() {
        guard isConnected() else { statusLabel.stringValue = "Connect your phone first to push this QR."; return }
        sendToPhone(["t": "wifi_qr_show", "ssid": currentSSID, "pass": currentPass, "sec": currentSec])
        statusLabel.stringValue = "Sent Wi-Fi QR to your phone."
    }

    func windowWillClose(_ notification: Notification) {
        currentPass = ""
        passField.stringValue = ""
        passReveal.stringValue = ""
        qrView.image = nil
        onClosed()
    }
}
