import AppKit
import LinkCore

/// The phone's contacts, live: asked from the phone when the window opens and dropped when it closes (nothing is kept
/// on the Mac). Search, then Call (the phone places it) or Text (opens Messages to that number). A number that isn't
/// a contact can be typed in the search field and called or texted the same way.
final class ContactsWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    struct Person { let cid: Int64; let name: String; let fav: Bool; let nums: [(n: String, l: String)] }

    private let send: ([String: Any]) -> Void
    private let onClosed: () -> Void
    private let onCall: (String) -> Void
    private let onText: (String) -> Void
    private var all: [Person] = []
    private var shown: [Person] = []
    private let avatars = NSCache<NSNumber, NSImage>()
    private var requestedAvatars = Set<Int64>()
    private let search = NSSearchField()
    private let list = NSTableView()
    private let status = NSTextField(labelWithString: "Loading the phone's contacts…")
    private let callButton = NSButton(title: "Call", target: nil, action: nil)
    private let textButton = NSButton(title: "Text", target: nil, action: nil)

    init(phoneName: String, send: @escaping ([String: Any]) -> Void, onCall: @escaping (String) -> Void,
         onText: @escaping (String) -> Void, onClosed: @escaping () -> Void) {
        self.send = send; self.onCall = onCall; self.onText = onText; self.onClosed = onClosed
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 560),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Contacts"; w.subtitle = phoneName
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 340, height: 320)
        super.init(window: w)
        w.delegate = self

        search.placeholderString = "Search, or type a number"
        search.delegate = self; search.sendsSearchStringImmediately = true
        search.target = self; search.action = #selector(filter)
        let col = NSTableColumn(identifier: .init("p")); col.resizingMask = .autoresizingMask
        list.addTableColumn(col); list.headerView = nil; list.rowHeight = 40
        list.dataSource = self; list.delegate = self; list.style = .inset
        list.doubleAction = #selector(call); list.target = self
        list.setAccessibilityLabel("Contacts")
        avatars.countLimit = 64
        avatars.totalCostLimit = 256 * 1024
        let scroll = NSScrollView(); scroll.documentView = list; scroll.hasVerticalScroller = true
        callButton.target = self; callButton.action = #selector(call); callButton.keyEquivalent = "\r"
        callButton.image = NSImage(systemSymbolName: "phone.fill", accessibilityDescription: nil); callButton.imagePosition = .imageLeading
        textButton.target = self; textButton.action = #selector(text)
        textButton.image = NSImage(systemSymbolName: "message.fill", accessibilityDescription: nil); textButton.imagePosition = .imageLeading
        status.textColor = .secondaryLabelColor; status.lineBreakMode = .byTruncatingTail
        let note = NSTextField(labelWithString: "Calls use the phone's SIM; talk on the phone or its speaker.")
        note.font = .systemFont(ofSize: 11); note.textColor = .tertiaryLabelColor
        let buttons = NSStackView(views: [callButton, textButton, status]); buttons.orientation = .horizontal
        let stack = NSStackView(views: [search, scroll, buttons, note]); stack.orientation = .vertical; stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12); stack.spacing = 8
        search.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -24).isActive = true
        w.contentView = stack
        w.initialFirstResponder = search
        updateButtons()
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    func load() { send(["t": "contacts_list"]) }
    func reloadIfWaiting() { if !loaded { load() } }

    func got(_ m: [String: Any]) {
        if m["need"] as? Bool == true {
            // One ask per window: the phone's answer (perms_changed) reloads it, so nothing polls the phone's prompt.
            status.stringValue = "Allow contacts on the phone (Ferry is asking there); they then appear here by themselves."
            return
        }
        all = (m["items"] as? [[String: Any]] ?? []).map { p in
            Person(cid: (p["cid"] as? NSNumber)?.int64Value ?? 0, name: p["name"] as? String ?? "", fav: p["fav"] as? Bool ?? false,
                   nums: (p["nums"] as? [[String: Any]] ?? []).map { ($0["n"] as? String ?? "", $0["l"] as? String ?? "") })
        }
        linkLog("contacts: \(self.all.count) shown (not kept)")
        loaded = true
        filter()
    }

    /// The phone answered with its list (possibly empty), as opposed to still loading or waiting for permission.
    private var loaded = false

    @objc private func filter() {
        let q = search.stringValue.trimmingCharacters(in: .whitespaces).lowercased()
        let digits = q.filter { $0.isNumber }
        shown = q.isEmpty ? all.sorted { $0.fav && !$1.fav } : all.filter { p in
            p.name.lowercased().contains(q) || (!digits.isEmpty && p.nums.contains { $0.n.filter { $0.isNumber }.contains(digits) })
        }
        list.reloadData()
        if !shown.isEmpty { list.selectRowIndexes([0], byExtendingSelection: false) }
        status.stringValue = !all.isEmpty ? "\(shown.count) of \(all.count)"
            : loaded ? "No contacts on the phone: type a number above" : status.stringValue
        updateButtons()
    }
    func controlTextDidChange(_ obj: Notification) { filter() }

    /// The number to use: the selected contact's (asking which when there are several), else a typed number.
    private func pickNumber(_ done: @escaping (String) -> Void) {
        let row = list.selectedRow
        if row < 0 || row >= shown.count {
            let typed = search.stringValue.trimmingCharacters(in: .whitespaces)
            if typed.filter(\.isNumber).count >= 3 && typed.range(of: "^[+0-9 ()-]{3,}$", options: .regularExpression) != nil { done(typed) }
            return
        }
        let p = shown[row]
        if p.nums.count <= 1 { if let n = p.nums.first?.n { done(n) }; return }
        let menu = NSMenu()
        for n in p.nums {
            let i = NSMenuItem(title: n.l.isEmpty ? n.n : "\(n.l): \(n.n)", action: #selector(chose(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = n.n; menu.addItem(i)
        }
        pending = done
        let r = list.rect(ofRow: row)
        menu.popUp(positioning: nil, at: NSPoint(x: r.minX + 20, y: r.maxY), in: list)
    }
    private var pending: ((String) -> Void)?
    @objc private func chose(_ i: NSMenuItem) { if let n = i.representedObject as? String { pending?(n) }; pending = nil }

    @objc private func call() { pickNumber { [weak self] n in self?.onCall(n); self?.status.stringValue = "Calling on the phone…" } }
    @objc private func text() { pickNumber { [weak self] n in self?.onText(n) } }

    private func updateButtons() {
        let trimmed = search.stringValue.trimmingCharacters(in: .whitespaces)
        let typed = trimmed.filter(\.isNumber).count >= 3 && trimmed.range(of: "^[+0-9 ()-]{3,}$", options: .regularExpression) != nil
        let ok = list.selectedRow >= 0 || typed
        callButton.isEnabled = ok; textButton.isEnabled = ok
    }

    func gotAvatar(_ m: [String: Any]) {
        guard let cid = (m["cid"] as? NSNumber)?.int64Value,
              let b64 = m["png"] as? String, !b64.isEmpty,
              let data = Data(base64Encoded: b64), data.count <= 16 * 1024,
              let img = NSImage(data: data) else { return }
        avatars.setObject(img, forKey: NSNumber(value: cid), cost: data.count)
        if let idx = shown.firstIndex(where: { $0.cid == cid }) {
            list.reloadData(forRowIndexes: [idx], columnIndexes: [0])
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { shown.count }
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let p = shown[row]
        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.wantsLayer = true; iv.layer?.cornerRadius = 14; iv.layer?.masksToBounds = true
        if p.cid > 0, let img = avatars.object(forKey: NSNumber(value: p.cid)) {
            iv.image = img
        } else {
            iv.image = NSImage(systemSymbolName: "person.circle.fill", accessibilityDescription: nil)
            if p.cid > 0 && requestedAvatars.count < 256 && requestedAvatars.insert(p.cid).inserted {
                send(["t": "contact_avatar", "cid": p.cid])
            }
        }
        iv.widthAnchor.constraint(equalToConstant: 28).isActive = true
        iv.heightAnchor.constraint(equalToConstant: 28).isActive = true
        let name = NSTextField(labelWithString: (p.fav ? "★ " : "") + p.name); name.font = .systemFont(ofSize: 13, weight: .medium)
        let sub = NSTextField(labelWithString: p.nums.map { $0.l.isEmpty ? $0.n : "\($0.l) \($0.n)" }.joined(separator: " · "))
        sub.font = .systemFont(ofSize: 11); sub.textColor = .secondaryLabelColor; sub.lineBreakMode = .byTruncatingTail
        let textCol = NSStackView(views: [name, sub]); textCol.orientation = .vertical; textCol.alignment = .leading; textCol.spacing = 1
        let rowStack = NSStackView(views: [iv, textCol]); rowStack.orientation = .horizontal; rowStack.spacing = 8; rowStack.alignment = .centerY
        return rowStack
    }
    func tableViewSelectionDidChange(_ n: Notification) { updateButtons() }
    func windowWillClose(_ n: Notification) { all = []; shown = []; avatars.removeAllObjects(); requestedAvatars.removeAll(keepingCapacity: false); onClosed() }

    func debugState() -> String { "contacts=\(all.count) shown=\(shown.count) selected=\(list.selectedRow)" }
}
