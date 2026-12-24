import AppKit
import LinkCore

/// Spotlight-style Cross-Device Quick Search panel (zero background indexing RAM).
/// Lazily queries 5 live sources ONLY while open: Clipboard History, session-cached Phone Apps,
/// on-demand Contacts (never persisted), on-demand Messages threads, and debounced Phone Files (`Download/`),
/// plus matching quick Actions as secondary results. Purges every fetched list immediately on close.
final class QuickSearchWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    struct Result {
        let kind: String      // "App", "Contact", "Message", "File", "Clipboard", "Action"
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

    private let search = NSSearchField()
    private let table = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let hintLabel = NSTextField(labelWithString: "↑↓ Move · ↵ Open · Esc Close")

    init(handlers: Handlers, onClosed: @escaping () -> Void) {
        self.handlers = handlers
        self.onClosed = onClosed
        self.apps = handlers.cachedApps()

        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 600, height: 420),
                            styleMask: [.titled, .closable, .fullSizeContentView, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "Quick Search"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        super.init(window: panel)
        panel.delegate = self

        let blur = NSVisualEffectView()
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 14
        blur.layer?.masksToBounds = true

        search.placeholderString = "Search apps, contacts, messages, files & clips…"
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.font = .systemFont(ofSize: 18, weight: .regular)
        search.focusRingType = .none
        search.isBordered = false
        search.drawsBackground = false

        let div = NSBox()
        div.boxType = .separator

        let col = NSTableColumn(identifier: .init("r"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col); table.headerView = nil; table.rowHeight = 46
        table.backgroundColor = .clear
        table.dataSource = self; table.delegate = self; table.style = .plain
        table.doubleAction = #selector(openSelected); table.target = self
        table.setAccessibilityLabel("Quick Search results")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false

        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 13)
        emptyLabel.alignment = .center

        hintLabel.textColor = .tertiaryLabelColor
        hintLabel.font = .systemFont(ofSize: 11)
        hintLabel.alignment = .right

        let footer = NSStackView(views: [emptyLabel, hintLabel])
        footer.orientation = .horizontal
        footer.distribution = .equalCentering

        let stack = NSStackView(views: [search, div, scroll, footer])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 12, right: 16)
        search.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        div.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true
        footer.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32).isActive = true

        stack.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: blur.topAnchor),
            stack.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: blur.trailingAnchor)
        ])
        panel.contentView = blur
        panel.initialFirstResponder = search

        // Position in upper-center third (Spotlight placement).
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
            window?.close()
            return true
        }
        return false
    }

    private func runQuery() {
        let q = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = q.lowercased()
        var out: [Result] = []

        if needle.isEmpty {
            // Empty state: surface recent clips + top quick actions (no giant dump).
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
            // 1. Phone Apps (launch straight into Phone Screen)
            for app in apps where app.label.lowercased().contains(needle) || app.package.lowercased().contains(needle) {
                out.append(.init(kind: "App", symbol: "square.grid.2x2.fill", tint: .systemIndigo,
                                 title: app.label, detail: "Open on Phone Screen") {
                    self.handlers.launchApp(app)
                })
                if out.count >= 8 { break }
            }
            // 2. Contacts (live, never stored)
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
            // 3. Messages threads
            var mCount = 0
            for th in threads where th.name.lowercased().contains(needle) || th.addr.lowercased().contains(needle) || th.text.lowercased().contains(needle) {
                out.append(.init(kind: "Message", symbol: "message.fill", tint: .systemTeal,
                                 title: th.name, detail: th.text) {
                    self.handlers.openThread(th.id)
                })
                mCount += 1; if mCount >= 6 { break }
            }
            // 4. Phone Files (Download/)
            for f in files.prefix(6) {
                out.append(.init(kind: "File", symbol: "doc.fill", tint: .systemOrange,
                                 title: f.name, detail: "Phone · \(TransferBoard.mb(Int64(f.size))) · save to Downloads") {
                    self.handlers.openFile(f)
                })
            }
            // 5. Clipboard history
            var clipCount = 0
            for e in handlers.clipEntries() where e.text.lowercased().contains(needle) {
                out.append(.init(kind: "Clip", symbol: "doc.on.clipboard", tint: .systemPurple,
                                 title: e.preview, detail: e.fromPhone ? "Copied on phone" : "Copied on Mac") {
                    self.handlers.copyClip(e.text)
                })
                clipCount += 1; if clipCount >= 5 { break }
            }
            // 6. Matching Actions (secondary)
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
        window?.close()
        action()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = results[row]
        let iv = NSImageView(image: NSImage(systemSymbolName: r.symbol, accessibilityDescription: r.kind) ?? NSImage())
        iv.contentTintColor = r.tint
        iv.widthAnchor.constraint(equalToConstant: 20).isActive = true
        iv.heightAnchor.constraint(equalToConstant: 20).isActive = true

        let title = NSTextField(labelWithString: r.title)
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        let sub = NSTextField(labelWithString: r.detail)
        sub.font = .systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        let text = NSStackView(views: [title, sub])
        text.orientation = .vertical; text.alignment = .leading; text.spacing = 1

        let badge = NSTextField(labelWithString: r.kind.uppercased())
        badge.font = .systemFont(ofSize: 9, weight: .semibold)
        badge.textColor = r.tint
        badge.alignment = .right
        badge.widthAnchor.constraint(equalToConstant: 58).isActive = true

        let h = NSStackView(views: [iv, text, badge])
        h.orientation = .horizontal; h.spacing = 10; h.alignment = .centerY
        h.edgeInsets = NSEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        return h
    }

    func windowWillClose(_ notification: Notification) {
        fileTimer?.invalidate(); fileTimer = nil
        apps.removeAll(keepingCapacity: false)
        contacts.removeAll(keepingCapacity: false)
        threads.removeAll(keepingCapacity: false)
        files.removeAll(keepingCapacity: false)
        results.removeAll(keepingCapacity: false)
        onClosed()
    }
}
