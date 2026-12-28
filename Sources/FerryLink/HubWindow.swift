import AppKit
import LinkCore

/// A card-style button: icon in a tinted badge, title and a one-line explanation. On macOS 26+ the card is Liquid Glass
/// (interactive on 27+, so it answers a press the way system controls do); older macOS gets a plain rounded card.
/// Hover tints the card with the tile's colour; unavailable tiles dim.
final class HubTile: NSControl {
    private let icon = NSImageView(), title = NSTextField(labelWithString: ""), detail = NSTextField(labelWithString: "")
    private let badge = NSView(), card: NSView
    private let tint: NSColor
    private var isGlass = false

    /// Liquid Glass (NSGlassEffectView) when the running macOS has it, looked up at run time: Ferry then still builds
    /// with older SDKs (GitHub's macOS 15 runners) and gets the plain card on macOS 13–15. Interactive where offered (27+).
    private static func glass() -> NSView? {
        guard let cls = NSClassFromString("NSGlassEffectView") as? NSObject.Type, let g = cls.init() as? NSView else { return nil }
        g.setValue(18.0, forKey: "cornerRadius")
        if g.responds(to: NSSelectorFromString("setEffectIsInteractive:")) { g.setValue(true, forKey: "effectIsInteractive") }
        return g
    }
    private var hovering = false { didSet { updateLook() } }
    override var isEnabled: Bool { didSet { updateLook() } }

    init(_ t: String, _ d: String, symbol: String, tint: NSColor, target: AnyObject?, action: Selector) {
        self.tint = tint
        if let g = HubTile.glass() {
            card = g; isGlass = true
        } else {
            card = NSView(); card.wantsLayer = true; card.layer?.cornerRadius = 14; card.layer?.borderWidth = 1
        }
        super.init(frame: .zero)
        self.target = target; self.action = action
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: t)
        icon.symbolConfiguration = .init(pointSize: 16, weight: .semibold)
        icon.contentTintColor = tint
        badge.wantsLayer = true; badge.layer?.cornerRadius = 9
        icon.translatesAutoresizingMaskIntoConstraints = false; badge.addSubview(icon)
        NSLayoutConstraint.activate([badge.widthAnchor.constraint(equalToConstant: 32), badge.heightAnchor.constraint(equalToConstant: 32),
                                     icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor), icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor)])
        title.stringValue = t; title.font = .systemFont(ofSize: 13, weight: .semibold)
        detail.stringValue = d; detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor
        detail.maximumNumberOfLines = 3; detail.lineBreakMode = .byWordWrapping
        detail.preferredMaxLayoutWidth = 120
        let text = NSStackView(views: [title, detail]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 2
        let s = NSStackView(views: [badge, text]); s.orientation = .vertical; s.alignment = .leading; s.spacing = 9
        s.edgeInsets = NSEdgeInsets(top: 13, left: 13, bottom: 12, right: 10)
        s.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView(); content.addSubview(s)
        NSLayoutConstraint.activate([s.leadingAnchor.constraint(equalTo: content.leadingAnchor), s.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                                     s.topAnchor.constraint(equalTo: content.topAnchor), s.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor)])
        if isGlass { card.setValue(content, forKey: "contentView") }
        else { content.translatesAutoresizingMaskIntoConstraints = false; card.addSubview(content)
            NSLayoutConstraint.activate([content.leadingAnchor.constraint(equalTo: card.leadingAnchor), content.trailingAnchor.constraint(equalTo: card.trailingAnchor),
                                         content.topAnchor.constraint(equalTo: card.topAnchor), content.bottomAnchor.constraint(equalTo: card.bottomAnchor)]) }
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        NSLayoutConstraint.activate([card.leadingAnchor.constraint(equalTo: leadingAnchor), card.trailingAnchor.constraint(equalTo: trailingAnchor),
                                     card.topAnchor.constraint(equalTo: topAnchor), card.bottomAnchor.constraint(equalTo: bottomAnchor),
                                     widthAnchor.constraint(equalToConstant: 142), heightAnchor.constraint(equalToConstant: 112)])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        setAccessibilityElement(true); setAccessibilityRole(.button); setAccessibilityLabel(t); setAccessibilityHelp(d)
        // P5.6: VoiceOver reads the tile as one button ("Phone Screen, button, Mirror it; …"), not its three parts.
        [icon, title, detail].forEach { $0.setAccessibilityElement(false) }
        updateLook()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// The whole card is one button: clicks on the glass, badge or text all land here.
    override func hitTest(_ p: NSPoint) -> NSView? {
        guard !isHidden, let sv = superview else { return nil }
        return bounds.contains(convert(p, from: sv)) ? self : nil
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); updateLook() }
    private func updateLook() {
        let on = hovering && isEnabled
        effectiveAppearance.performAsCurrentDrawingAppearance {
            badge.layer?.backgroundColor = tint.withAlphaComponent(on ? 0.26 : 0.16).cgColor
            if isGlass {
                card.setValue(on ? tint.withAlphaComponent(0.14) : nil, forKey: "tintColor")
            } else {
                let base = NSColor.controlBackgroundColor.blended(withFraction: on ? 0.10 : 0, of: tint) ?? .controlBackgroundColor
                card.layer?.backgroundColor = base.cgColor
                card.layer?.borderColor = (on ? tint.withAlphaComponent(0.5) : NSColor.separatorColor).cgColor
            }
        }
        alphaValue = isEnabled ? 1 : 0.45
    }
    /// 12-15: a tile that is also a switch shows what it is doing (Wired Internet: on and its speed, switching, off).
    func show(detail d: String, on: Bool) {
        if detail.stringValue != d { detail.stringValue = d; setAccessibilityHelp(d) }
        detail.textColor = on ? .systemGreen : .secondaryLabelColor
        icon.symbolConfiguration = .init(pointSize: 16, weight: on ? .bold : .semibold)
    }
    override func mouseEntered(with e: NSEvent) { hovering = true }
    override func mouseExited(with e: NSEvent) { hovering = false }
    override func mouseDown(with e: NSEvent) {
        guard isEnabled else { return }
        NSAnimationContext.runAnimationGroup { $0.duration = 0.08; card.animator().alphaValue = 0.78 }
    }
    override func mouseUp(with e: NSEvent) {
        NSAnimationContext.runAnimationGroup { $0.duration = 0.18; card.animator().alphaValue = 1 }
        guard isEnabled, bounds.contains(convert(e.locationInWindow, from: nil)) else { return }
        sendAction(action, to: target)
    }
    override func acceptsFirstMouse(for e: NSEvent?) -> Bool { true }
    /// VoiceOver says "dimmed" for a tile that needs the phone connected.
    override func isAccessibilityEnabled() -> Bool { isEnabled }
    override func accessibilityPerformPress() -> Bool { guard isEnabled else { return false }; sendAction(action, to: target); return true }
}

/// The window's backdrop: the system's translucent window material with three soft colour washes (blue, green, purple,
/// Ferry's section colours), so the glass cards above have light to bend. Quieter in light mode.
private final class AuroraView: NSView {
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }
    override func draw(_ r: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let a: CGFloat = dark ? 0.24 : 0.15
        let w = bounds.width, h = bounds.height
        for (c, x, y, rad) in [(NSColor.systemBlue, 0.10, 0.92, 0.75), (NSColor.systemGreen, 0.95, 0.55, 0.65), (NSColor.systemPurple, 0.12, 0.06, 0.55)] {
            let g = NSGradient(colors: [c.withAlphaComponent(a), c.withAlphaComponent(0)])
            g?.draw(fromCenter: NSPoint(x: w * x, y: h * y), radius: 0, toCenter: NSPoint(x: w * x, y: h * y), radius: max(w, h) * rad, options: [])
        }
    }
}

/// Ferry's main window: the phone's state, every feature grouped by what it does, the automatic features, and recent activity.
final class HubWindowController: NSWindowController {
    private weak var link: LinkController?
    private let phoneIcon = NSImageView()
    private let header = NSTextField(labelWithString: "")
    private let statusLine = NSTextField(labelWithString: "")
    private var pageButton = NSButton()
    private var loginButton = NSButton()
    private let chips = NSStackView()
    private var phoneTiles: [HubTile] = []
    /// Ring also works with no link, over the Bluetooth side channel, while the Mac's beacon runs.
    private var bleTiles: [HubTile] = []
    private var clipTile: HubTile?
    private var wiredTile: HubTile?
    private let qsSwitch = NSSwitch(), lockSwitch = NSSwitch(), ucSwitch = NSSwitch(), dndSwitch = NSSwitch()
    private let otpSwitch = NSSwitch(), focusSyncSwitch = NSSwitch(), callPauseSwitch = NSSwitch()
    private var audioTile: HubTile?
    private let audioStrip = NSStackView()
    private let audioStripTitle = NSTextField(labelWithString: "")
    private let audioMeter = NSProgressIndicator()
    private let audioVolume = NSSlider()
    private let audioMuteBtn = NSButton(title: "Mute", target: nil, action: nil)
    private let audioBlackHoleBtn = NSButton(title: "Get BlackHole", target: nil, action: nil)
    private let audioStopBtn = NSButton(title: "Stop", target: nil, action: nil)
    private let needsBox = NSStackView()
    private let setupBox = NSStackView()
    private let lockDetail = NSTextField(labelWithString: "")
    private let activityStack = NSStackView()
    private var activity: [(Date, String)] = HubWindowController.loadActivity()

    private static func loadActivity() -> [(Date, String)] {
        let raw = UserDefaults.standard.array(forKey: "hubRecent") as? [[String: Any]] ?? []
        var seen = Set<String>()
        return raw.compactMap { d in
            guard let t = d["t"] as? Double, let s = d["s"] as? String, seen.insert(s).inserted else { return nil }
            return (Date(timeIntervalSince1970: t), s)
        }
    }

    init(link: LinkController) {
        self.link = link
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 700), styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        win.title = "Ferry"; win.titlebarAppearsTransparent = false      // the system title bar blurs tiles scrolled under it
        win.isReleasedWhenClosed = false
        super.init(window: win)

        phoneIcon.image = NSImage(systemSymbolName: "iphone.gen3", accessibilityDescription: nil)
        phoneIcon.symbolConfiguration = .init(pointSize: 34, weight: .light)
        phoneIcon.setAccessibilityElement(false)      // only colour; the header and status line say the same in words
        header.font = .systemFont(ofSize: 22, weight: .bold)
        statusLine.font = .systemFont(ofSize: 13); statusLine.textColor = .secondaryLabelColor
        statusLine.maximumNumberOfLines = 2; statusLine.lineBreakMode = .byWordWrapping; statusLine.preferredMaxLayoutWidth = 540
        chips.spacing = 6
        let names = NSStackView(views: [header, statusLine, chips]); names.orientation = .vertical; names.alignment = .leading; names.spacing = 4
        let top = NSStackView(views: [phoneIcon, names]); top.spacing = 14; top.alignment = .centerY

        func tile(_ t: String, _ d: String, _ sym: String, _ tint: NSColor, _ sel: Selector, phone: Bool) -> HubTile {
            let v = HubTile(t, d, symbol: sym, tint: tint, target: link, action: sel)
            if phone { phoneTiles.append(v) }
            if sel == #selector(LinkController.ring) { bleTiles.append(v) }
            return v
        }
        // Even rows of four; the two device tiles together at the end (12-14: "Pair a Phone" sat under Phone, "Your
        // Devices" under Internet).
        let see = section("See and control", [
            tile("Phone Screen", "Mirror it; mouse and keyboard work", "iphone.gen3", .systemBlue, #selector(LinkController.openMirror), phone: true),
            tile("Phone Files", "Browse and copy, cable or Wi-Fi", "folder.fill", .systemBlue, #selector(LinkController.openFiles), phone: false),
            tile("Photos", "The phone's newest photos", "photo.on.rectangle", .systemBlue, #selector(LinkController.openRecentPhotos), phone: true),
            tile("Phone's Page", "Open the phone's web page here", "safari.fill", .systemBlue, #selector(LinkController.openPhonePage), phone: true)])
        let send = section("Send and talk", [
            tile("Files", "Straight to the phone's Downloads", "doc.fill", .systemGreen, #selector(LinkController.sendFiles), phone: true),
            { let t = tile("Clipboard sync", "Automatic both ways", "doc.on.clipboard.fill", .systemGreen, #selector(LinkController.onClipTileClick), phone: true)
              clipTile = t; return t }(),
            tile("Messages", "Read and send the phone's texts", "message.fill", .systemGreen, #selector(LinkController.openMessages), phone: true),
            tile("Contacts", "Call or text from the Mac", "person.crop.circle.fill", .systemGreen, #selector(LinkController.openContacts), phone: true)])
        let phoneRow = section("Nearby", [
            tile("Quick Share", "To any Android phone nearby", "dot.radiowaves.left.and.right", .systemOrange, #selector(LinkController.quickShareSend), phone: false),
            tile("Ring", "Find your phone", "bell.and.waves.left.and.right.fill", .systemOrange, #selector(LinkController.ring), phone: true),
            tile("Hotspot", "Join the phone's hotspot in one click", "personalhotspot", .systemOrange, #selector(LinkController.joinHotspot), phone: false),
            { let t = tile("Wired Internet", "The phone's internet over the cable", "cable.connector", .systemOrange, #selector(LinkController.toggleWired), phone: false)
              wiredTile = t; return t }()])
        let netRow = section("Your devices", [
            tile("Pair a Phone", "Add or replace a phone", "plus.circle.fill", .systemPurple, #selector(LinkController.pair), phone: false),
            // 12-13 owner: "basic common sense to add pair and unpair": removing a phone was two menus deep.
            tile("Your Devices", "See or remove paired phones and Macs", "iphone.and.arrow.forward", .systemPurple, #selector(LinkController.showDevices), phone: false),
            tile("Guest Wi-Fi QR", "Show a scannable Wi-Fi QR code", "qrcode", .systemPurple, #selector(LinkController.showGuestWifiQR), phone: false),
            { let t = tile("Phone Audio", "Stream phone audio to this Mac", "waveform", .systemPurple, #selector(LinkController.togglePhoneAudioSink), phone: true)
              audioTile = t; return t }()])
        let continuityRow = section("Continuity", [
            tile("Android Apps", "Launch apps on Phone Screen", "square.grid.2x2.fill", .systemIndigo, #selector(LinkController.openAppLauncher), phone: true),
            tile("Quick Search", "Search apps, contacts & files", "magnifyingglass", .systemTeal, #selector(LinkController.openQuickSearch), phone: false),
            { let t = tile("Markup", "Circle Mac screen on phone", "pencil.tip.crop.circle", .systemPink, #selector(LinkController.openSketchOnPhone), phone: true)
              t.toolTip = "Drag a box around your Mac screen, draw or highlight with your finger on the phone, tap Send, then press ⌘V to paste anywhere."
              return t }(),
            { let t = tile("Folder Sync", "Keep a folder synced both ways", "arrow.triangle.2.circlepath.circle.fill", .systemCyan, #selector(LinkController.runFolderSync), phone: true)
              t.toolTip = "Private two-way synced folder between your Mac and Download/FerrySync on your phone — edits stay mirrored automatically without any cloud."
              return t }()])
        // "Share This Mac's Wi-Fi with Phone" stays in the menu only: reading a Wi-Fi password needs the Mac's administrator
        // password, and the phone is nearly always on this Wi-Fi already (Ferry links over it).

        qsSwitch.target = link; qsSwitch.action = #selector(LinkController.toggleQuickShare)
        lockSwitch.target = link; lockSwitch.action = #selector(LinkController.toggleLock)
        ucSwitch.target = link; ucSwitch.action = #selector(LinkController.toggleUniversal)
        dndSwitch.target = link; dndSwitch.action = #selector(LinkController.togglePhoneFocus)
        otpSwitch.target = link; otpSwitch.action = #selector(LinkController.toggleAutoCopyOtp)
        focusSyncSwitch.target = link; focusSyncSwitch.action = #selector(LinkController.toggleAutoSyncFocus)
        callPauseSwitch.target = link; callPauseSwitch.action = #selector(LinkController.toggleCallAutoPause)
        lockDetail.font = .systemFont(ofSize: 11); lockDetail.textColor = .secondaryLabelColor
        let auto = section("Automatic", [
            switchRow(qsSwitch, "Receive with Quick Share", NSTextField(labelWithString: "Any Android phone on this Wi-Fi can send here; you accept each one")),
            switchRow(lockSwitch, "Lock this Mac when the phone leaves", lockDetail),
            switchRow(ucSwitch, "Use the phone past the right edge", NSTextField(labelWithString: "Push the pointer off the right side of the screen to drive the phone (Universal Control)")),
            switchRow(dndSwitch, "Phone Do Not Disturb", NSTextField(labelWithString: "Mirrors both ways: the phone's Do Not Disturb quiets Ferry's banners here")),
            switchRow(otpSwitch, "Auto-copy OTP codes", NSTextField(labelWithString: "Copies incoming one-time codes everywhere (marked transient, skipped by history)")),
            switchRow(focusSyncSwitch, "Sync Mac Focus to phone", NSTextField(labelWithString: "Mirrors Control Center Focus state onto the phone's Do Not Disturb")),
            switchRow(callPauseSwitch, "Pause Mac media on call", NSTextField(labelWithString: "Uses CoreAudio output state + Accessibility; resumes only if Ferry paused")),
            switchRow(nil, "Always on while connected", NSTextField(labelWithString: "Notifications with reply · clipboard both ways · incoming calls · SMS codes"))],
            vertical: true)

        activityStack.orientation = .vertical; activityStack.alignment = .leading; activityStack.spacing = 3
        let recent = section("Recent", [activityStack], vertical: true)
        // P5.2: settings that were in the menu only (the Wi-Fi password share stays menu-only by the owner's trust rule).
        func more(_ t: String, _ help: String, _ sel: Selector) -> NSButton {
            let b = NSButton(title: t, target: link, action: sel); b.bezelStyle = .rounded; b.controlSize = .small
            b.setAccessibilityHelp(help); b.toolTip = help; return b
        }
        pageButton = more("Open Browser Page on Phone", "The page in the browser you used last opens on the phone", #selector(LinkController.openPageOnPhone))
        loginButton = more("Open Ferry at Login", "Ferry starts quietly in the menu bar when you log in", #selector(LinkController.toggleLoginItem))
        loginButton.setButtonType(.switch)
        let settings = section("More", [
            NSStackView(views: [
                more("Choose Sync Folder…", "Pick a local folder to sync recursively with Download/FerrySync on your phone", #selector(LinkController.chooseFolderSync)),
                more("Open Sync Folder", "Reveal your synced Mac folder in Finder", #selector(LinkController.openSyncFolder)),
                more("Phone Mic…", "Use your phone's mic at 48 kHz over the encrypted link (BlackHole optional)", #selector(LinkController.startPhoneMic)),
                more("Tablet Sidecar", "Extend this Mac's screen onto a paired Android tablet", #selector(LinkController.toggleSidecar))
            ]),
            NSStackView(views: [
                more("Far-Apart Relay…", "Where the phone and this Mac meet when they're far apart", #selector(LinkController.askRelay)),
                more("Save Log for a Bug Report…", "Ferry's recent log with personal fields removed; you choose where it goes", #selector(LinkController.saveLogForBugReport)),
                pageButton, loginButton
            ])], vertical: true)

        let hint = NSTextField(labelWithString: "Ferry is also in the menu bar: ⌃⌥F opens it from anywhere.")
        hint.font = .systemFont(ofSize: 11); hint.textColor = .tertiaryLabelColor
        transferBar.isIndeterminate = false; transferBar.minValue = 0; transferBar.maxValue = 1; transferBar.controlSize = .small
        transferBar.widthAnchor.constraint(equalToConstant: 520).isActive = true
        transferTitle.font = .systemFont(ofSize: 13, weight: .medium); transferTitle.lineBreakMode = .byTruncatingMiddle
        transferDetail.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular); transferDetail.textColor = .secondaryLabelColor
        transferRow.orientation = .vertical; transferRow.alignment = .leading; transferRow.spacing = 4
        transferCancel.bezelStyle = .rounded; transferCancel.controlSize = .small
        transferCancel.toolTip = "Stop every transfer with the phone, on both devices"
        transferCancel.setAccessibilityLabel("Cancel transfers")
        let barRow = NSStackView(views: [transferBar, transferCancel]); barRow.orientation = .horizontal; barRow.spacing = 10
        [transferTitle, barRow, transferDetail].forEach { transferRow.addArrangedSubview($0) }
        transferRow.isHidden = true
        TransferBoard.shared.hubChange = { [weak self] f, t, d, toPhone in
            guard let self else { return }
            if self.transferRow.isHidden { self.transferRow.isHidden = false; self.fitWindow() }
            self.transferTitle.stringValue = (toPhone ? "↑ " : "↓ ") + t
            self.transferCancel.isHidden = false
            self.transferBar.doubleValue = f
            self.transferDetail.stringValue = String(format: "%.0f%%  ", f * 100) + d
        }
        TransferBoard.shared.hubFinish = { [weak self] ok, t in
            guard let self else { return }
            self.transferBar.doubleValue = 1
            self.transferCancel.isHidden = true
            self.transferTitle.stringValue = (ok ? (t.hasPrefix("Cancelled") ? "✕ " : "✓ ") : "⚠︎ ") + (t.isEmpty ? "Done" : t)
            self.transferDetail.stringValue = ""
            if !t.isEmpty { self.note(t) }      // empty: Ferry's own phone app update (Recent already says "Updating Ferry")
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                if TransferBoard.shared.isBusy == false { self?.transferRow.isHidden = true; self?.fitWindow() }
            }
        }
        TransferBoard.shared.hubNotice = { [weak self] t in        // P3.4: a file that waits (nothing moved: empty bar)
            guard let self, TransferBoard.shared.isBusy == false else { return }
            if self.transferRow.isHidden { self.transferRow.isHidden = false; self.fitWindow() }
            self.transferBar.doubleValue = 0
            self.transferCancel.isHidden = true
            self.transferTitle.stringValue = "⚠︎ " + t
            self.transferDetail.stringValue = ""
            self.note(t)
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                if TransferBoard.shared.isBusy == false { self?.transferRow.isHidden = true; self?.fitWindow() }
            }
        }
        needsBox.orientation = .vertical; needsBox.alignment = .leading; needsBox.spacing = 8
        needsBox.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        needsBox.wantsLayer = true; needsBox.layer?.cornerRadius = 10
        needsBox.isHidden = true
        setupBox.orientation = .vertical; setupBox.alignment = .leading; setupBox.spacing = 8
        setupBox.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        setupBox.wantsLayer = true; setupBox.layer?.cornerRadius = 10
        setupBox.isHidden = true

        // Live Audio Bridge strip (hidden unless Phone Audio or Phone Mic is active — zero idle clutter).
        audioStripTitle.font = .systemFont(ofSize: 12, weight: .semibold)
        audioMeter.isIndeterminate = false; audioMeter.minValue = 0; audioMeter.maxValue = 1; audioMeter.controlSize = .small
        audioMeter.widthAnchor.constraint(equalToConstant: 120).isActive = true
        audioVolume.minValue = 0; audioVolume.maxValue = 1; audioVolume.doubleValue = 1.0; audioVolume.controlSize = .small
        audioVolume.widthAnchor.constraint(equalToConstant: 100).isActive = true
        audioVolume.target = self; audioVolume.action = #selector(audioVolumeChanged(_:))
        audioMuteBtn.bezelStyle = .rounded; audioMuteBtn.controlSize = .small
        audioMuteBtn.target = self; audioMuteBtn.action = #selector(audioMuteClicked)
        audioBlackHoleBtn.bezelStyle = .rounded; audioBlackHoleBtn.controlSize = .small
        audioBlackHoleBtn.target = self; audioBlackHoleBtn.action = #selector(openBlackHoleURL)
        audioStopBtn.bezelStyle = .rounded; audioStopBtn.controlSize = .small
        audioStopBtn.target = link; audioStopBtn.action = #selector(LinkController.stopAudioBridge)
        audioStrip.orientation = .horizontal; audioStrip.alignment = .centerY; audioStrip.spacing = 8
        audioStrip.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        audioStrip.wantsLayer = true; audioStrip.layer?.cornerRadius = 10
        [audioStripTitle, audioMeter, audioVolume, audioMuteBtn, audioBlackHoleBtn, audioStopBtn].forEach {
            audioStrip.addArrangedSubview($0)
        }
        audioStrip.isHidden = true

        let stack = NSStackView(views: [top, setupBox, needsBox, audioStrip, transferRow, see, send, continuityRow, phoneRow, netRow, auto, recent, settings, hint])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 16
        stack.edgeInsets = NSEdgeInsets(top: 38, left: 22, bottom: 18, right: 22)
        // Nothing in the window may be squeezed: when a row appears or the Recent list grows, the window grows instead.
        stack.setClippingResistancePriority(.required, for: .vertical)
        stack.setHuggingPriority(.required, for: .vertical)
        // In a scroll view: on a small screen the window stops at the screen's height and scrolls.
        let doc = FlippedView(); doc.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false; doc.addSubview(stack)
        scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true; scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false; scroll.contentInsets = NSEdgeInsetsZero     // the stack already leaves room for the title bar
        scroll.documentView = doc
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: doc.topAnchor), stack.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                                     stack.trailingAnchor.constraint(equalTo: doc.trailingAnchor), stack.bottomAnchor.constraint(equalTo: doc.bottomAnchor),
                                     doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor)])
        self.stack = stack
        // Backdrop: the window's own translucent material, colour washes, then the scrolling page with the glass cards.
        let backdrop = NSVisualEffectView(); backdrop.material = .underWindowBackground; backdrop.blendingMode = .behindWindow; backdrop.state = .followsWindowActiveState
        let aurora = AuroraView()
        let root = NSView()
        for v in [backdrop, aurora, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false; root.addSubview(v)
            NSLayoutConstraint.activate([v.leadingAnchor.constraint(equalTo: root.leadingAnchor), v.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                                         v.topAnchor.constraint(equalTo: root.topAnchor), v.bottomAnchor.constraint(equalTo: root.bottomAnchor)])
        }
        win.contentView = root
        refresh()
        fitWindow()
        win.center()
        // P5.6: layer colours are fixed when set; redo them when the Mac switches between light and dark.
        appearanceWatch = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in DispatchQueue.main.async { self?.refresh() } }
    }
    private var appearanceWatch: NSKeyValueObservation?

    /// Sizes the window to its content, keeping its top edge where it is.
    private let scroll = NSScrollView()
    private var stack: NSStackView?
    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    private func fitWindow() {
        guard let win = window, let v = stack else { return }
        v.layoutSubtreeIfNeeded()
        let screenH = (win.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let h = min(v.fittingSize.height, screenH - 60)
        guard h > 0 else { return }
        let old = win.frame
        var f = win.frameRect(forContentRect: NSRect(x: 0, y: 0, width: win.contentRect(forFrameRect: old).width, height: h))
        guard abs(f.height - old.height) > 0.5 else { return }
        f.origin = NSPoint(x: old.minX, y: old.maxY - f.height)
        win.setFrame(f, display: true, animate: win.isVisible)
    }
    required init?(coder: NSCoder) { fatalError() }

    private func section(_ title: String, _ views: [NSView], vertical: Bool = false) -> NSView {
        let l = NSTextField(labelWithString: title.uppercased())
        l.font = .systemFont(ofSize: 11, weight: .semibold); l.textColor = .secondaryLabelColor
        let row = NSStackView(views: views); row.spacing = vertical ? 8 : 10
        row.orientation = vertical ? .vertical : .horizontal; row.alignment = vertical ? .leading : .top
        let s = NSStackView(views: [l, row]); s.orientation = .vertical; s.alignment = .leading; s.spacing = 6
        return s
    }

    private func switchRow(_ sw: NSSwitch?, _ title: String, _ detail: NSTextField) -> NSView {
        let t = NSTextField(labelWithString: title); t.font = .systemFont(ofSize: 13)
        detail.font = .systemFont(ofSize: 11); detail.textColor = .secondaryLabelColor
        let text = NSStackView(views: [t, detail]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        var views: [NSView] = [text]
        if let sw {
            sw.controlSize = .small; sw.setAccessibilityLabel(title); views.insert(sw, at: 0)
            sw.setAccessibilityHelp(detail.stringValue)
            switchHelp.append((sw, detail))
        } else {
            let i = NSImageView(image: NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)!); i.contentTintColor = .systemGreen
            i.setAccessibilityElement(false); views.insert(i, at: 0)
        }
        let r = NSStackView(views: views); r.spacing = 10; r.alignment = .centerY
        return r
    }

    /// Switches whose explanation changes (the walk-away lock's Bluetooth state): VoiceOver help follows the text.
    private var switchHelp: [(NSSwitch, NSTextField)] = []

    private func chip(_ text: String, _ color: NSColor) -> NSView {
        let l = NSTextField(labelWithString: text); l.font = .systemFont(ofSize: 11, weight: .medium); l.textColor = color
        l.wantsLayer = true
        let box = NSView(); box.wantsLayer = true; box.layer?.cornerRadius = 8
        (window?.contentView?.effectiveAppearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance {
            box.layer?.backgroundColor = color.withAlphaComponent(0.15).cgColor
        }
        l.setAccessibilityLabel(text.replacingOccurrences(of: "● ", with: ""))      // not "black circle, Connected"
        l.translatesAutoresizingMaskIntoConstraints = false; box.addSubview(l)
        NSLayoutConstraint.activate([l.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 8), l.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -8),
                                     l.topAnchor.constraint(equalTo: box.topAnchor, constant: 2), l.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2)])
        return box
    }

    private let transferRow = NSStackView()
    private let transferBar = NSProgressIndicator()
    private let transferTitle = NSTextField(labelWithString: "")
    private let transferDetail = NSTextField(labelWithString: "")
    /// Stops every link transfer on both devices (TransferBoard.cancelAll).
    private let transferCancel = NSButton(title: "Cancel", target: TransferBoard.shared, action: #selector(TransferBoard.cancelAllClicked))

    /// Test: press a tile by its title, the way VoiceOver or a click does.
    func press(_ t: String) -> Bool {
        func find(_ v: NSView) -> HubTile? {
            if let h = v as? HubTile, h.accessibilityLabel() == t { return h }
            for s in v.subviews { if let f = find(s) { return f } }
            return nil
        }
        guard let v = window?.contentView, let h = find(v) else { return false }
        return h.accessibilityPerformPress()
    }

    func note(_ text: String) {
        activity.removeAll { $0.1 == text }        // the same event again moves to the top instead of piling up
        activity.insert((Date(), text), at: 0)
        if activity.count > 6 { activity.removeLast() }
        UserDefaults.standard.set(activity.map { ["t": $0.0.timeIntervalSince1970, "s": $0.1] }, forKey: "hubRecent")
        refresh()
    }

    /// The Wired Internet tile's live line (also every second while it runs, for the speed).
    func refreshWired() {
        guard let link, let t = wiredTile else { return }
        let p = link.wiredPhase
        t.show(detail: WiredStatus.tileDetail(p, down: link.wiredRate?.down), on: WiredStatus.isOn(p))
    }

    func refresh() {
        guard let link else { return }
        let on = link.isConnected
        header.stringValue = on ? link.phoneName : !link.hasPairedPhone ? "Welcome to Ferry"
            : link.cableDataOff ? MenuModel.cableDataOffLine : "Phone not connected"
        phoneIcon.contentTintColor = on ? .systemGreen : .tertiaryLabelColor
        // P5.3: name the link, and on the relay say what waits until the phone is near.
        let how = link.linkDescription
        pageButton.title = link.lastBrowserName.map { "Open \($0) Page on Phone" } ?? "Open Browser Page on Phone"
        pageButton.isEnabled = on && link.lastBrowserName != nil
        loginButton.state = link.loginItemOn ? .on : .off
        statusLine.stringValue = on ? how + (link.battery.isEmpty ? "" : " · battery \(link.battery)")
            // P5.3: with no link the Mac still reaches the phone over Bluetooth for Ring and Clipboard: say so.
            : LinkStatus.notLinked(paired: link.hasPairedPhone, bluetooth: link.macBeacon.state == "advertising")
        chips.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if on { chips.addArrangedSubview(chip("● Connected", .systemGreen)) }
        if link.hid.available { chips.addArrangedSubview(chip("USB control", .systemBlue)) }
        if link.quickShareOn { chips.addArrangedSubview(chip("Quick Share receiving", .systemPurple)) }
        if link.lockWhenAway { chips.addArrangedSubview(chip("Walk-away lock", .systemOrange)) }
        phoneTiles.forEach { $0.isEnabled = on }
        if !on && link.macBeacon.state == "advertising" { bleTiles.forEach { $0.isEnabled = true } }
        if on {
            if link.phoneInput {
                clipTile?.show(detail: "Automatic both ways", on: true)
            } else if link.phonePaused {
                clipTile?.show(detail: "Paused to pay · Click to fix", on: false)
            } else {
                clipTile?.show(detail: "Phone → Mac off · Click to fix", on: false)
            }
        } else {
            clipTile?.show(detail: link.macBeacon.state == "advertising" ? "Mac → phone ready via Bluetooth" : "Syncs automatically when linked", on: false)
        }
        qsSwitch.state = link.quickShareOn ? .on : .off
        lockSwitch.state = link.lockWhenAway ? .on : .off
        ucSwitch.state = UniversalControl.enabled ? .on : .off
        dndSwitch.state = link.phoneFocus ? .on : .off; dndSwitch.isEnabled = on
        otpSwitch.state = link.autoCopyOtp ? .on : .off
        focusSyncSwitch.state = link.autoSyncFocus ? .on : .off
        callPauseSwitch.state = link.callAutoPauseEnabled ? .on : .off
        let ab = link.v2.audioBridge
        let audioOn = ab?.running == true
        let audioBadge = audioOn ? "\(Int(ab?.activeSampleRate ?? 48000) / 1000) kHz \(ab?.activeCodec == AudioBridgeProto.codecPcm16Mono ? "Hi-Fi" : "ADPCM")" : ""
        audioTile?.show(detail: audioOn ? "\(audioBadge) · click to stop" : "Stream phone audio to this Mac", on: audioOn)
        let wasHidden = audioStrip.isHidden
        audioStrip.isHidden = !audioOn
        if audioOn, let ab {
            (window?.contentView?.effectiveAppearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance {
                audioStrip.layer?.backgroundColor = NSColor.systemPurple.withAlphaComponent(0.14).cgColor
            }
            audioStripTitle.stringValue = (ab.activeMode == "mic" ? "Phone Mic" : "Phone Audio") + " · " + audioBadge
            audioVolume.doubleValue = Double(ab.volume)
            audioMuteBtn.title = ab.muted ? "Unmute" : "Mute"
            audioBlackHoleBtn.isHidden = !(ab.activeMode == "mic" && AudioBridgeMac.detectLoopbackDevice() == nil)
        }
        if wasHidden != audioStrip.isHidden { fitWindow() }
        refreshWired()
        // P5.1: the Mac's own setup, one ordered list with a tick per step; hidden once every needed step is done.
        link.readMacNotifications()
        setupBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        (window?.contentView?.effectiveAppearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance {
            setupBox.layer?.backgroundColor = NSColor.systemBlue.withAlphaComponent(0.10).cgColor
        }
        let ms = link.macSetup
        if let head = MacSetup.header(ms) {
            setupBox.isHidden = false
            let title = NSTextField(labelWithString: head); title.font = .systemFont(ofSize: 11, weight: .semibold); title.textColor = .systemBlue
            setupBox.addArrangedSubview(title)
            for st in MacSetup.steps(ms) {
                let icon = NSImageView(image: NSImage(systemSymbolName: st.done ? "checkmark.circle.fill" : "circle", accessibilityDescription: nil)!)
                icon.contentTintColor = st.done ? .systemGreen : .tertiaryLabelColor; icon.setAccessibilityElement(false)
                let t = NSTextField(wrappingLabelWithString: st.text); t.font = .systemFont(ofSize: 13)
                t.textColor = st.done ? .secondaryLabelColor : .labelColor
                t.preferredMaxLayoutWidth = 420; t.widthAnchor.constraint(lessThanOrEqualToConstant: 420).isActive = true
                t.setAccessibilityLabel((st.done ? "Done: " : "To do: ") + st.text)
                var row: [NSView] = [icon, t]
                if !st.done {
                    if let why = MacSetup.blocked(st, ms) {
                        let l = NSTextField(labelWithString: why); l.font = .systemFont(ofSize: 12); l.textColor = .secondaryLabelColor; row.append(l)
                    } else {
                        let b = NSButton(title: st.button, target: link, action: #selector(LinkController.setupStep(_:)))
                        b.bezelStyle = .rounded; b.identifier = NSUserInterfaceItemIdentifier(st.id.rawValue); b.setAccessibilityHelp(st.text)
                        row.append(b)
                    }
                }
                let r = NSStackView(views: row); r.spacing = 10; r.alignment = .centerY
                setupBox.addArrangedSubview(r)
            }
        } else { setupBox.isHidden = true }
        // "Needs you": every step only the person can do, with why and a button where Ferry can start it.
        needsBox.arrangedSubviews.forEach { $0.removeFromSuperview() }
        (window?.contentView?.effectiveAppearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance {
            needsBox.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        }
        let asks = link.needsYou
        needsBox.isHidden = asks.isEmpty
        if !asks.isEmpty {
            let title = NSTextField(labelWithString: "NEEDS YOU"); title.font = .systemFont(ofSize: 11, weight: .semibold); title.textColor = .systemOrange
            needsBox.addArrangedSubview(title)
            for a in asks {
                let icon = NSImageView(image: NSImage(systemSymbolName: "hand.tap.fill", accessibilityDescription: nil)!); icon.contentTintColor = .systemOrange
                icon.setAccessibilityElement(false)
                let t = NSTextField(wrappingLabelWithString: a.text); t.font = .systemFont(ofSize: 13)
                t.preferredMaxLayoutWidth = 440; t.widthAnchor.constraint(lessThanOrEqualToConstant: 440).isActive = true
                var row: [NSView] = [icon, t]
                if let b = a.button, let sel = a.action {
                    let btn = NSButton(title: b, target: link, action: sel); btn.bezelStyle = .rounded; btn.setAccessibilityHelp(a.text); row.append(btn)
                }
                let r = NSStackView(views: row); r.spacing = 10; r.alignment = .centerY
                needsBox.addArrangedSubview(r)
            }
        }
        lockDetail.stringValue = !link.lockWhenAway ? "Uses Bluetooth distance, or the link dropping for 30 s"
            : "Bluetooth: " + ["poweredOn": "watching distance", "unauthorized": "not allowed (System Settings → Privacy → Bluetooth)",
                               "poweredOff": "off, using the Wi-Fi link"][link.ble.state, default: "starting"]
        switchHelp.forEach { $0.0.setAccessibilityHelp($0.1.stringValue) }
        activityStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .short; f.doesRelativeDateFormatting = true
        if activity.isEmpty {
            let l = NSTextField(labelWithString: "Nothing yet. Files, links and calls will show up here."); l.font = .systemFont(ofSize: 12); l.textColor = .tertiaryLabelColor
            activityStack.addArrangedSubview(l)
        }
        for (d, t) in activity {
            let l = NSTextField(labelWithString: "\(f.string(from: d))   \(t)"); l.font = .systemFont(ofSize: 12); l.lineBreakMode = .byTruncatingTail
            activityStack.addArrangedSubview(l)
        }
        fitWindow()
    }

    func updateAudioLevel(_ level: Float) {
        guard !audioStrip.isHidden else { return }
        audioMeter.doubleValue = Double(level)
    }

    @objc private func audioVolumeChanged(_ sender: NSSlider) {
        link?.v2.audioBridge?.volume = Float(sender.doubleValue)
    }

    @objc private func audioMuteClicked() {
        guard let ab = link?.v2.audioBridge else { return }
        ab.muted.toggle()
        audioMuteBtn.title = ab.muted ? "Unmute" : "Mute"
    }

    @objc private func openBlackHoleURL() {
        NSWorkspace.shared.open(AudioBridgeMac.blackHoleURL)
    }

    func show() { refresh(); showWindow(nil); NSApp.activate(ignoringOtherApps: true) }
}
