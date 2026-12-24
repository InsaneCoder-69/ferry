import AppKit
import LinkCore

/// Searchable quick launcher panel for Android apps. Strictly lazy: shows the session-cached list instantly on
/// reopen, refreshes silently in the background, keeps at most 32 × 48×48 PNG icons in `AppStream.IconCache`,
/// and purges the icon cache on close.
final class AppLauncherWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let send: ([String: Any]) -> Void
    private let onLaunch: (AppStream.Entry, Bool) -> Void
    private let onClosed: () -> Void
    private var all: [AppStream.Entry] = []
    private var shown: [AppStream.Entry] = []
    private var icons = AppStream.IconCache()
    private var requestedIcons = Set<String>()   // prevents scroll re-request storms when > 32 apps are listed

    private let search = NSSearchField()
    private let list = NSTableView()
    private let status = NSTextField(labelWithString: "Loading apps from phone…")
    private let openButton = NSButton(title: "Open on Phone Screen", target: nil, action: nil)

    init(phoneName: String, initialApps: [AppStream.Entry] = [],
         send: @escaping ([String: Any]) -> Void,
         onLaunch: @escaping (AppStream.Entry, Bool) -> Void,
         onClosed: @escaping () -> Void) {
        self.send = send; self.onLaunch = onLaunch; self.onClosed = onClosed
        self.all = initialApps
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 540),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Android Apps"; w.subtitle = phoneName
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 340, height: 320)
        super.init(window: w)
        w.delegate = self

        search.placeholderString = "Search \(phoneName) apps…"
        search.delegate = self; search.sendsSearchStringImmediately = true
        search.target = self; search.action = #selector(filter)

        let col = NSTableColumn(identifier: .init("app"))
        col.resizingMask = .autoresizingMask
        list.addTableColumn(col); list.headerView = nil; list.rowHeight = 44
        list.dataSource = self; list.delegate = self; list.style = .inset
        list.doubleAction = #selector(launchSelected); list.target = self
        list.setAccessibilityLabel("Phone apps")

        let scroll = NSScrollView(); scroll.documentView = list; scroll.hasVerticalScroller = true
        openButton.target = self; openButton.action = #selector(launchSelected); openButton.keyEquivalent = "\r"
        openButton.bezelStyle = .rounded; openButton.isEnabled = false

        status.textColor = .secondaryLabelColor; status.lineBreakMode = .byTruncatingTail
        let note = NSTextField(wrappingLabelWithString: "Launches straight into Phone Screen in one click — no extra Android permissions or Shizuku required.")
        note.font = .systemFont(ofSize: 11); note.textColor = .tertiaryLabelColor

        let bar = NSStackView(views: [openButton, status]); bar.orientation = .horizontal; bar.spacing = 8
        let stack = NSStackView(views: [search, scroll, bar, note])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        search.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        note.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        w.contentView = stack
        w.initialFirstResponder = search
        w.center()
        if !all.isEmpty { filter() }
    }
    required init?(coder: NSCoder) { nil }

    func load() { send(["t": "app_list"]) }

    func gotList(_ items: [AppStream.Entry]) {
        all = items
        filter()
    }

    func gotIcon(_ m: [String: Any]) {
        guard let pkg = m["pkg"] as? String,
              let b64 = m["png"] as? String,
              let data = Data(base64Encoded: b64) else { return }
        if icons.put(pkg, png: data) {
            if let idx = shown.firstIndex(where: { $0.package == pkg }) {
                list.reloadData(forRowIndexes: [idx], columnIndexes: [0])
            }
        }
    }

    @objc private func filter() {
        let q = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        shown = q.isEmpty ? all : all.filter { $0.label.lowercased().contains(q) || $0.package.lowercased().contains(q) }
        list.reloadData()
        if !shown.isEmpty { list.selectRowIndexes([0], byExtendingSelection: false) }
        status.stringValue = all.isEmpty ? "No apps reported by phone." : "\(shown.count) of \(all.count) apps"
        openButton.isEnabled = list.selectedRow >= 0
    }

    func controlTextDidChange(_ obj: Notification) { filter() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.moveDown(_:)) {
            guard !shown.isEmpty else { return true }
            let next = min(shown.count - 1, max(0, list.selectedRow + 1))
            list.selectRowIndexes([next], byExtendingSelection: false)
            list.scrollRowToVisible(next)
            return true
        }
        if sel == #selector(NSResponder.moveUp(_:)) {
            guard !shown.isEmpty else { return true }
            let prev = max(0, list.selectedRow - 1)
            list.selectRowIndexes([prev], byExtendingSelection: false)
            list.scrollRowToVisible(prev)
            return true
        }
        if sel == #selector(NSResponder.insertNewline(_:)) {
            launchSelected()
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            window?.close()
            return true
        }
        return false
    }

    func tableViewSelectionDidChange(_ notification: Notification) { openButton.isEnabled = list.selectedRow >= 0 }

    @objc private func launchSelected() {
        let row = list.selectedRow
        guard row >= 0 && row < shown.count else { return }
        let experimentalWindow = NSEvent.modifierFlags.contains(.option)
        onLaunch(shown[row], experimentalWindow)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let e = shown[row]
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.wantsLayer = true; iv.layer?.cornerRadius = 6; iv.layer?.masksToBounds = true
        if let png = icons.get(e.package), let img = NSImage(data: png) {
            iv.image = img
        } else {
            iv.image = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil)
            if requestedIcons.count < 250 && requestedIcons.insert(e.package).inserted {
                send(["t": "app_icon", "pkg": e.package])
            }
        }
        iv.widthAnchor.constraint(equalToConstant: 28).isActive = true
        iv.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let title = NSTextField(labelWithString: e.label)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        let sub = NSTextField(labelWithString: e.package)
        sub.font = .systemFont(ofSize: 10); sub.textColor = .tertiaryLabelColor; sub.lineBreakMode = .byTruncatingTail
        let text = NSStackView(views: [title, sub]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        let h = NSStackView(views: [iv, text]); h.orientation = .horizontal; h.spacing = 10; h.alignment = .centerY
        return h
    }

    func windowWillClose(_ notification: Notification) {
        all.removeAll(keepingCapacity: false)
        shown.removeAll(keepingCapacity: false)
        icons.clear()
        requestedIcons.removeAll(keepingCapacity: false)
        onClosed()
    }
}
