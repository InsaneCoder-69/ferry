import AppKit
import LinkCore

/// Searchable quick launcher panel for Android apps. Strictly lazy: fetches the app list on open, keeps at most
/// 32 × 48×48 PNG icons in `AppStream.IconCache`, and purges the icon cache on close.
final class AppLauncherWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private let send: ([String: Any]) -> Void
    private let onLaunch: (AppStream.Entry) -> Void
    private let onClosed: () -> Void
    private var all: [AppStream.Entry] = []
    private var shown: [AppStream.Entry] = []
    private var icons = AppStream.IconCache()
    private var requestedIcons = Set<String>()   // prevents scroll re-request storms when > 32 apps are listed

    private let search = NSSearchField()
    private let list = NSTableView()
    private let status = NSTextField(labelWithString: "Loading apps from phone…")
    private let openButton = NSButton(title: "Open in Window", target: nil, action: nil)

    init(phoneName: String, send: @escaping ([String: Any]) -> Void,
         onLaunch: @escaping (AppStream.Entry) -> Void, onClosed: @escaping () -> Void) {
        self.send = send; self.onLaunch = onLaunch; self.onClosed = onClosed
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 520),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Android Apps"; w.subtitle = phoneName
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 340, height: 300)
        super.init(window: w)
        w.delegate = self

        search.placeholderString = "Search phone apps"
        search.delegate = self; search.sendsSearchStringImmediately = true
        search.target = self; search.action = #selector(filter)

        let col = NSTableColumn(identifier: .init("app"))
        col.resizingMask = .autoresizingMask
        list.addTableColumn(col); list.headerView = nil; list.rowHeight = 40
        list.dataSource = self; list.delegate = self; list.style = .inset
        list.doubleAction = #selector(launchSelected); list.target = self
        list.setAccessibilityLabel("Phone apps")

        let scroll = NSScrollView(); scroll.documentView = list; scroll.hasVerticalScroller = true
        openButton.target = self; openButton.action = #selector(launchSelected); openButton.keyEquivalent = "\r"
        openButton.bezelStyle = .rounded; openButton.isEnabled = false

        status.textColor = .secondaryLabelColor; status.lineBreakMode = .byTruncatingTail
        let note = NSTextField(wrappingLabelWithString: "Opens up to 2 apps in floating windows using Android VirtualDisplay. Some OEMs block secondary displays and fall back to Phone Screen.")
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
    }
    required init?(coder: NSCoder) { nil }

    func load() { send(["t": "app_list"]) }

    func gotList(_ m: [String: Any]) {
        let items = m["items"] as? [[String: Any]] ?? []
        all = items.compactMap { o in
            guard let pkg = o["pkg"] as? String, !pkg.isEmpty else { return nil }
            let label = (o["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? pkg
            return AppStream.Entry(package: pkg, label: label, activity: o["act"] as? String ?? "")
        }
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
    func tableViewSelectionDidChange(_ notification: Notification) { openButton.isEnabled = list.selectedRow >= 0 }

    @objc private func launchSelected() {
        let row = list.selectedRow
        guard row >= 0 && row < shown.count else { return }
        onLaunch(shown[row])
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let e = shown[row]
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        if let png = icons.get(e.package), let img = NSImage(data: png) {
            iv.image = img
        } else {
            iv.image = NSImage(systemSymbolName: "app.fill", accessibilityDescription: nil)
            if requestedIcons.count < 250 && requestedIcons.insert(e.package).inserted {
                send(["t": "app_icon", "pkg": e.package])
            }
        }
        iv.widthAnchor.constraint(equalToConstant: 24).isActive = true
        iv.heightAnchor.constraint(equalToConstant: 24).isActive = true
        let title = NSTextField(labelWithString: e.label)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        let sub = NSTextField(labelWithString: e.package)
        sub.font = .systemFont(ofSize: 10); sub.textColor = .tertiaryLabelColor; sub.lineBreakMode = .byTruncatingTail
        let text = NSStackView(views: [title, sub]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        let h = NSStackView(views: [iv, text]); h.orientation = .horizontal; h.spacing = 8; h.alignment = .centerY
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
