import AppKit
import LinkCore

/// Borderless Spotlight-style panel that can still become key for immediate typing and closes cleanly on Esc.
private final class SpotlightPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func cancelOperation(_ sender: Any?) { close() }
}

/// Spotlight-style Cross-Device Quick Search panel (zero background indexing RAM).
/// Lazily queries 5 live sources ONLY while open: Clipboard History, session-cached Phone Apps,
/// on-demand Contacts (never persisted), on-demand Messages threads, and debounced Phone Files (`Download/`),
/// plus matching quick Actions as secondary results. Purges every fetched list immediately on close.
final class QuickSearchWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate {
    struct Result {
        let kind: String      // "App", "Contact", "Message", "File", "Clip", "Action"
        let symbol: String
        let tint: NSColor
        let title: String
        let detail: String
        let action: () -> Void
    }

    struct ContactHit { let name: String; let number: String }
    struct ThreadHit { let id: Int64; let name: String; let addr: String; let text: String }
    struct FileHit { let path: String; let name: String; let size: UInt64 }

    struct Handlers {
        let isConnected: () -> Bool
        let clipEntries: () -> [ClipHistory.Entry]
        let cachedApps: () -> [AppStream.Entry]
        let requestSources: () -> Void
        let searchFiles: (String, @escaping ([FileHit]) -> Void) -> Void
        let copyClip: (String) -> Void
        let launchApp: (AppStream.Entry) -> Void
        let dialContact: (String) -> Void
        let openThread: (Int64) -> Void
        let openFile: (FileHit) -> Void
        let actions: () -> [(String, String, String, () -> Void)]
    }

    private let handlers: Handlers
    private let onClosed: () -> Void

    private var apps: [AppStream.Entry] = []
    private var contacts: [ContactHit] = []
    private var threads: [ThreadHit] = []
    private var files: [FileHit] = []
    private var lastFileQuery = ""
    private var fileTimer: Timer?
    private var results: [Result] = []
    private var loadedContacts = false
    private var loadedThreads = false
    private var isClosing = false

    private let search = NSTextField()
    private let closeBtn = NSButton()
    private let table = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "↑↓ Move · ↵ Open · Esc Close")

    init(handlers: Handlers, onClosed: @escaping () -> Void) {
        self.handlers = handlers
        self.onClosed = onClosed
        self.apps = handlers.cachedApps()

        let panel = SpotlightPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 430),
            styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        panel.title = "Quick Search"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        super.init(window: panel)
        panel.delegate = self

        let blur = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 600, height: 430))
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 16
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 0.75
        blur.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor

        // Header row: magnifying glass · borderless text field (no double NSSearchField icon!) · crisp working close button.
        let headerRow = NSView()
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let lens = NSImageView(image: NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Search") ?? NSImage())
        lens.contentTintColor = .secondaryLabelColor
        lens.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)
        lens.translatesAutoresizingMaskIntoConstraints = false

        search.placeholderString = "Search apps, contacts, messages, files & clips…"
        search.delegate = self
        search.isEditable = true
        search.isSelectable = true
        search.usesSingleLineMode = true
        search.cell?.isScrollable = true
        search.font = .systemFont(ofSize: 18, weight: .regular)
        search.focusRingType = .none
        search.isBordered = false
        search.drawsBackground = false
        search.lineBreakMode = .byTruncatingTail
        search.translatesAutoresizingMaskIntoConstraints = false
        search.setAccessibilityLabel("Quick Search")

        closeBtn.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Close")
        closeBtn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 16, weight: .medium)
        closeBtn.contentTintColor = .secondaryLabelColor
        closeBtn.isBordered = false
        closeBtn.target = self
        closeBtn.action = #selector(closePanel)
        closeBtn.toolTip = "Close Quick Search (Esc)"
        closeBtn.setAccessibilityLabel("Close Quick Search")
        closeBtn.translatesAutoresizingMaskIntoConstraints = false

        headerRow.addSubview(lens)
        headerRow.addSubview(search)
        headerRow.addSubview(closeBtn)

        let div = NSBox()
        div.boxType = .separator
        div.translatesAutoresizingMaskIntoConstraints = false

        let col = NSTableColumn(identifier: .init("r"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.rowHeight = 48
        table.intercellSpacing = NSSize(width: 0, height: 2)
        table.backgroundColor = .clear
        table.dataSource = self
        table.delegate = self
        table.style = .plain
        table.doubleAction = #selector(openSelected)
        table.target = self
        table.setAccessibilityLabel("Quick Search results")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let footDiv = NSBox()
        footDiv.boxType = .separator
        footDiv.translatesAutoresizingMaskIntoConstraints = false

        let footer = NSView()
        footer.translatesAutoresizingMaskIntoConstraints = false

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 11)
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.alignment = .right
        hintLabel.translatesAutoresizingMaskIntoConstraints = false

        footer.addSubview(emptyLabel)
        footer.addSubview(hintLabel)

        blur.addSubview(headerRow)
        blur.addSubview(div)
        blur.addSubview(scroll)
        blur.addSubview(footDiv)
        blur.addSubview(footer)

        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: blur.topAnchor, constant: 6),
            headerRow.leadingAnchor.constraint(equalTo: blur.leadingAnchor, constant: 16),
            headerRow.trailingAnchor.constraint(equalTo: blur.trailingAnchor, constant: -14),
            headerRow.heightAnchor.constraint(equalToConstant: 48),

            lens.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            lens.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            lens.widthAnchor.constraint(equalToConstant: 22),
            lens.heightAnchor.constraint(equalToConstant: 22),

            search.leadingAnchor.constraint(equalTo: lens.trailingAnchor, constant: 10),
            search.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor, constant: -8),
            search.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),

            closeBtn.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor),
            closeBtn.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            closeBtn.widthAnchor.constraint(equalToConstant: 28),
            closeBtn.heightAnchor.constraint(equalToConstant: 28),

            div.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 2),
            div.leadingAnchor.constraint(equalTo: blur.leadingAnchor, constant: 14),
            div.trailingAnchor.constraint(equalTo: blur.trailingAnchor, constant: -14),

            scroll.topAnchor.constraint(equalTo: div.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: blur.leadingAnchor, constant: 10),
            scroll.trailingAnchor.constraint(equalTo: blur.trailingAnchor, constant: -10),
            scroll.bottomAnchor.constraint(equalTo: footDiv.topAnchor, constant: -6),

            footDiv.leadingAnchor.constraint(equalTo: blur.leadingAnchor, constant: 14),
            footDiv.trailingAnchor.constraint(equalTo: blur.trailingAnchor, constant: -14),
            footDiv.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -6),

            footer.leadingAnchor.constraint(equalTo: blur.leadingAnchor, constant: 16),
            footer.trailingAnchor.constraint(equalTo: blur.trailingAnchor, constant: -16),
            footer.bottomAnchor.constraint(equalTo: blur.bottomAnchor, constant: -10),
            footer.heightAnchor.constraint(equalToConstant: 18),

            emptyLabel.leadingAnchor.constraint(equalTo: footer.leadingAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor),
            hintLabel.trailingAnchor.constraint(equalTo: footer.trailingAnchor),
            hintLabel.centerYAnchor.constraint(equalTo: footer.centerYAnchor)
        ])

        panel.contentView = blur
        panel.initialFirstResponder = search

        if let screen = NSScreen.main?.visibleFrame {
            let x = screen.midX - panel.frame.width / 2
            let y = screen.maxY - panel.frame.height - max(80, screen.height * 0.16)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            panel.center()
        }

        if handlers.isConnected() {
            handlers.requestSources()
        }
        runQuery()
    }
    required init?(coder: NSCoder) { nil }

    @objc func closePanel() {
        guard !isClosing else { return }
        isClosing = true
        window?.close()
    }

    func windowDidResignKey(_ notification: Notification) {
        // Spotlight behavior: clicking outside dismisses cleanly.
        closePanel()
    }

    func gotApps(_ items: [AppStream.Entry]) {
        apps = items
        runQuery()
    }

    func gotContacts(_ m: [String: Any]) {
        guard m["need"] as? Bool != true else { return }
        let items = m["items"] as? [[String: Any]] ?? []
        var hits: [ContactHit] = []
        hits.reserveCapacity(items.count)
        for p in items {
            let name = p["name"] as? String ?? ""
            let num = (p["nums"] as? [[String: Any]])?.first?["n"] as? String ?? ""
            if !name.isEmpty && !num.isEmpty { hits.append(ContactHit(name: name, number: num)) }
        }
        contacts = hits
        loadedContacts = true
        runQuery()
    }

    func gotThreads(_ m: [String: Any]) {
        guard m["need"] as? Bool != true else { return }
        let items = m["items"] as? [[String: Any]] ?? []
        threads = items.prefix(60).compactMap { o in
            guard let id = (o["thread"] as? NSNumber)?.int64Value else { return nil }
            let name = (o["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (o["addr"] as? String ?? "")
            return ThreadHit(id: id, name: name, addr: o["addr"] as? String ?? "", text: o["text"] as? String ?? "")
        }
        loadedThreads = true
        runQuery()
    }

    func controlTextDidChange(_ obj: Notification) {
        let q = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        scheduleFileSearch(q)
        runQuery()
    }

    private func scheduleFileSearch(_ q: String) {
        fileTimer?.invalidate()
        fileTimer = nil
        guard handlers.isConnected(), q.count >= 2 else {
            if !files.isEmpty { files.removeAll(keepingCapacity: false); lastFileQuery = "" }
            return
        }
        if q.lowercased() == lastFileQuery { return }
        fileTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in
            guard let self, self.window != nil else { return }
            self.lastFileQuery = q.lowercased()
            self.handlers.searchFiles(q) { [weak self] hits in
                DispatchQueue.main.async {
                    guard let self, self.window != nil else { return }
                    let cur = self.search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard cur == self.lastFileQuery else { return }
                    self.files = hits
                    self.runQuery()
                }
            }
        }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.moveDown(_:)) {
            guard !results.isEmpty else { return true }
            let next = min(results.count - 1, max(0, table.selectedRow + 1))
            table.selectRowIndexes([next], byExtendingSelection: false)
            table.scrollRowToVisible(next)
            return true
        }
        if sel == #selector(NSResponder.moveUp(_:)) {
            guard !results.isEmpty else { return true }
            let prev = max(0, table.selectedRow - 1)
            table.selectRowIndexes([prev], byExtendingSelection: false)
            table.scrollRowToVisible(prev)
            return true
        }
        if sel == #selector(NSResponder.insertNewline(_:)) {
            openSelected()
            return true
        }
        if sel == #selector(NSResponder.cancelOperation(_:)) {
            closePanel()
            return true
        }
        return false
    }

    private func runQuery() {
        let q = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = q.lowercased()
        var out: [Result] = []

        if needle.isEmpty {
            for e in handlers.clipEntries().prefix(4) {
                out.append(.init(kind: "Clip", symbol: "doc.on.clipboard", tint: .systemGreen,
                                 title: e.preview, detail: e.fromPhone ? "From phone" : "From Mac") {
                    self.handlers.copyClip(e.text)
                })
            }
            for (sym, title, detail, fn) in handlers.actions() {
                out.append(.init(kind: "Action", symbol: sym, tint: .systemBlue, title: title, detail: detail, action: fn))
            }
        } else {
            for app in apps where app.label.lowercased().contains(needle) || app.package.lowercased().contains(needle) {
                out.append(.init(kind: "App", symbol: "square.grid.2x2.fill", tint: .systemIndigo,
                                 title: app.label, detail: "Open on Phone Screen") {
                    self.handlers.launchApp(app)
                })
                if out.count >= 8 { break }
            }
            let digits = needle.filter(\.isNumber)
            var cCount = 0
            for c in contacts {
                let match = c.name.lowercased().contains(needle) || (!digits.isEmpty && c.number.filter(\.isNumber).contains(digits))
                if match {
                    out.append(.init(kind: "Contact", symbol: "phone.fill", tint: .systemGreen,
                                     title: c.name, detail: "Call \(c.number)") {
                        self.handlers.dialContact(c.number)
                    })
                    cCount += 1; if cCount >= 6 { break }
                }
            }
            var mCount = 0
            for th in threads where th.name.lowercased().contains(needle) || th.addr.lowercased().contains(needle) || th.text.lowercased().contains(needle) {
                out.append(.init(kind: "Message", symbol: "message.fill", tint: .systemTeal,
                                 title: th.name, detail: th.text) {
                    self.handlers.openThread(th.id)
                })
                mCount += 1; if mCount >= 6 { break }
            }
            for f in files.prefix(6) {
                out.append(.init(kind: "File", symbol: "doc.fill", tint: .systemOrange,
                                 title: f.name, detail: "Phone · \(TransferBoard.mb(Int64(f.size))) · save to Downloads") {
                    self.handlers.openFile(f)
                })
            }
            var clipCount = 0
            for e in handlers.clipEntries() where e.text.lowercased().contains(needle) {
                out.append(.init(kind: "Clip", symbol: "doc.on.clipboard", tint: .systemPurple,
                                 title: e.preview, detail: e.fromPhone ? "Copied on phone" : "Copied on Mac") {
                    self.handlers.copyClip(e.text)
                })
                clipCount += 1; if clipCount >= 5 { break }
            }
            for (sym, title, detail, fn) in handlers.actions()
            where title.lowercased().contains(needle) || detail.lowercased().contains(needle) {
                out.append(.init(kind: "Action", symbol: sym, tint: .systemBlue, title: title, detail: detail, action: fn))
            }
        }

        results = out
        table.reloadData()
        if !results.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
        if !results.isEmpty {
            if !needle.isEmpty && handlers.isConnected() && (!loadedContacts || !loadedThreads) {
                emptyLabel.stringValue = "Loading contacts & messages…"
            } else {
                emptyLabel.stringValue = "\(results.count) result\(results.count == 1 ? "" : "s")"
            }
        } else {
            emptyLabel.stringValue = q.isEmpty
                ? "Type to search apps, contacts, messages, files & clips."
                : "No matches for “\(q)”."
        }
    }

    @objc private func openSelected() {
        let row = table.selectedRow
        guard row >= 0 && row < results.count else { return }
        let action = results[row].action
        closePanel()
        action()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = results[row]
        let cell = NSView()

        let iv = NSImageView(image: NSImage(systemSymbolName: r.symbol, accessibilityDescription: r.kind) ?? NSImage())
        iv.contentTintColor = r.tint
        iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .medium)
        iv.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: r.title)
        title.font = .systemFont(ofSize: 13.5, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let sub = NSTextField(labelWithString: r.detail)
        sub.font = .systemFont(ofSize: 11.5)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let text = NSStackView(views: [title, sub])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        text.translatesAutoresizingMaskIntoConstraints = false

        let badge = NSTextField(labelWithString: r.kind.uppercased())
        badge.font = .systemFont(ofSize: 10, weight: .semibold)
        badge.textColor = r.tint.withAlphaComponent(0.9)
        badge.alignment = .right
        badge.setContentHuggingPriority(.required, for: .horizontal)
        badge.setContentCompressionResistancePriority(.required, for: .horizontal)
        badge.translatesAutoresizingMaskIntoConstraints = false

        cell.addSubview(iv)
        cell.addSubview(text)
        cell.addSubview(badge)

        NSLayoutConstraint.activate([
            iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            iv.widthAnchor.constraint(equalToConstant: 24),
            iv.heightAnchor.constraint(equalToConstant: 24),

            text.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 10),
            text.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -12),
            text.centerYAnchor.constraint(equalTo: cell.centerYAnchor),

            badge.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -12),
            badge.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            badge.widthAnchor.constraint(equalToConstant: 64)
        ])
        return cell
    }

    func windowWillClose(_ notification: Notification) {
        isClosing = true
        fileTimer?.invalidate(); fileTimer = nil
        apps.removeAll(keepingCapacity: false)
        contacts.removeAll(keepingCapacity: false)
        threads.removeAll(keepingCapacity: false)
        files.removeAll(keepingCapacity: false)
        results.removeAll(keepingCapacity: false)
        onClosed()
    }
}
