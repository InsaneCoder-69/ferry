import AppKit

/// Ferry's main window: every phone feature one click away, with the phone's state on top.
final class HubWindowController: NSWindowController {
    private weak var link: LinkController?
    private let header = NSTextField(labelWithString: "")
    private let sub = NSTextField(labelWithString: "")
    private var phoneButtons: [NSButton] = []
    private var toggles: [(NSButton, () -> Bool)] = []

    init(link: LinkController) {
        self.link = link
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 470), styleMask: [.titled, .closable, .miniaturizable],
                           backing: .buffered, defer: false)
        win.title = "Ferry"
        win.isReleasedWhenClosed = false
        super.init(window: win)
        header.font = .systemFont(ofSize: 20, weight: .semibold)
        sub.textColor = .secondaryLabelColor
        let grid = NSGridView(numberOfColumns: 4, rows: 0)
        grid.rowSpacing = 10; grid.columnSpacing = 10
        let items: [(String, String, Selector, Bool)] = [
            ("Phone Screen", "iphone", #selector(LinkController.openMirror), true),
            ("Camera", "camera", #selector(LinkController.openCamera), true),
            ("Send Files", "doc.badge.arrow.up", #selector(LinkController.sendFiles), true),
            ("Send Clipboard", "doc.on.clipboard", #selector(LinkController.sendClipboard), true),
            ("Ring Phone", "bell.and.waves.left.and.right", #selector(LinkController.ring), true),
            ("Text Message", "message", #selector(LinkController.sendText), true),
            ("Call", "phone", #selector(LinkController.dialNumber), true),
            ("Quick Share", "dot.radiowaves.left.and.right", #selector(LinkController.quickShareSend), false),
            ("Hotspot", "personalhotspot", #selector(LinkController.joinHotspot), false),
            ("Wi-Fi Control", "wifi", #selector(LinkController.wifiControl), false),
            ("Phone Files (USB)", "cable.connector", #selector(LinkController.openFiles), false),
            ("Pair a Phone", "plus.circle", #selector(LinkController.pair), false),
        ]
        var row: [NSView] = []
        for (title, sym, sel, needsPhone) in items {
            let b = NSButton(title: title, image: NSImage(systemSymbolName: sym, accessibilityDescription: title) ?? NSImage(), target: link, action: sel)
            b.imagePosition = .imageAbove
            b.bezelStyle = .regularSquare
            b.symbolConfiguration = .init(pointSize: 22, weight: .regular)
            b.widthAnchor.constraint(equalToConstant: 122).isActive = true
            b.heightAnchor.constraint(equalToConstant: 76).isActive = true
            if needsPhone { phoneButtons.append(b) }
            row.append(b)
            if row.count == 4 { grid.addRow(with: row); row = [] }
        }
        if !row.isEmpty { grid.addRow(with: row) }
        let qs = NSButton(checkboxWithTitle: "Receive with Quick Share from any Android phone", target: link, action: #selector(LinkController.toggleQuickShare))
        let lock = NSButton(checkboxWithTitle: "Lock this Mac when my phone leaves", target: link, action: #selector(LinkController.toggleLock))
        toggles = [(qs, { [weak link] in link?.quickShareOn ?? false }), (lock, { [weak link] in link?.lockWhenAway ?? false })]
        let hint = NSTextField(wrappingLabelWithString: "Also in the menu bar (⌃⌥F). Notifications, clipboard and files arrive by themselves while the phone is connected.")
        hint.textColor = .secondaryLabelColor; hint.font = .systemFont(ofSize: 11)
        let stack = NSStackView(views: [header, sub, grid, qs, lock, hint])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.setCustomSpacing(18, after: sub); stack.setCustomSpacing(16, after: grid)
        win.contentView = stack
        win.center()
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    func refresh() {
        guard let link else { return }
        let on = link.isConnected
        header.stringValue = on ? link.phoneName : (link.hasPairedPhone ? "Phone not connected" : "No phone paired yet")
        sub.stringValue = on ? (link.battery.isEmpty ? "Connected" : "Connected · battery \(link.battery)")
                             : (link.hasPairedPhone ? "Open Ferry on the phone, on the same Wi-Fi." : "Click Pair a Phone, then open Ferry on your Android phone.")
        phoneButtons.forEach { $0.isEnabled = on }
        toggles.forEach { $0.0.state = $0.1() ? .on : .off }
    }

    func show() { refresh(); showWindow(nil); NSApp.activate(ignoringOtherApps: true) }
}
