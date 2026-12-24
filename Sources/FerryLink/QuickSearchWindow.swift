import AppKit
import LinkCore

/// Cross-Device Quick Search panel (zero background indexing RAM).
/// Lazily queries in-memory Clipboard History, cached/on-demand Contacts, SMS threads, Recent Photos metadata,
/// Android Apps, and Phone Files only when opened and typed into.
final class QuickSearchWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    struct Result {
        let kind: String      // "Clipboard", "App", "Contact", "Message", "Photo", "File"
        let title: String
        let detail: String
        let action: () -> Void
    }

    private let queryProvider: (String) -> [Result]
    private let onClosed: () -> Void
    private var results: [Result] = []
    private let search = NSSearchField()
    private let table = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "Type to search clipboard, apps, contacts, messages, photos & files.")

    init(queryProvider: @escaping (String) -> [Result], onClosed: @escaping () -> Void) {
        self.queryProvider = queryProvider
        self.onClosed = onClosed
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow],
                            backing: .buffered, defer: false)
        panel.title = "Ferry Quick Search"
        panel.isFloatingPanel = true
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 400, height: 240)
        super.init(window: panel)
        panel.delegate = self

        search.placeholderString = "Search across Mac & Phone…"
        search.delegate = self; search.sendsSearchStringImmediately = true
        search.font = .systemFont(ofSize: 15)

        let col = NSTableColumn(identifier: .init("r"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col); table.headerView = nil; table.rowHeight = 42
        table.dataSource = self; table.delegate = self; table.style = .inset
        table.doubleAction = #selector(openSelected); table.target = self
        table.setAccessibilityLabel("Quick Search results")

        let scroll = NSScrollView(); scroll.documentView = table; scroll.hasVerticalScroller = true
        emptyLabel.textColor = .secondaryLabelColor; emptyLabel.font = .systemFont(ofSize: 12)

        let stack = NSStackView(views: [search, scroll, emptyLabel])
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        search.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        panel.contentView = stack
        panel.initialFirstResponder = search
        panel.center()
        runQuery()
    }
    required init?(coder: NSCoder) { nil }

    func controlTextDidChange(_ obj: Notification) { runQuery() }

    private func runQuery() {
        let q = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        results = queryProvider(q)
        table.reloadData()
        if !results.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false) }
        emptyLabel.isHidden = !results.isEmpty
        emptyLabel.stringValue = q.isEmpty
            ? "Type to search clipboard, apps, contacts, messages, photos & files."
            : "No matches for “\(q)”."
    }

    @objc private func openSelected() {
        let row = table.selectedRow
        guard row >= 0 && row < results.count else { return }
        results[row].action()
        window?.close()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let r = results[row]
        let badge = NSTextField(labelWithString: r.kind.uppercased())
        badge.font = .systemFont(ofSize: 9, weight: .semibold); badge.textColor = .secondaryLabelColor
        badge.widthAnchor.constraint(equalToConstant: 68).isActive = true
        let title = NSTextField(labelWithString: r.title); title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        let sub = NSTextField(labelWithString: r.detail); sub.font = .systemFont(ofSize: 11)
        sub.textColor = .secondaryLabelColor; sub.lineBreakMode = .byTruncatingTail
        let text = NSStackView(views: [title, sub]); text.orientation = .vertical; text.alignment = .leading; text.spacing = 1
        let h = NSStackView(views: [badge, text]); h.orientation = .horizontal; h.spacing = 8; h.alignment = .centerY
        return h
    }

    func windowWillClose(_ notification: Notification) {
        results.removeAll(keepingCapacity: false)
        onClosed()
    }
}
