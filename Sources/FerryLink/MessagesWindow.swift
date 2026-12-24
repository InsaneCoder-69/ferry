import AppKit
import LinkCore

/// The phone's text message conversations: read and reply from the Mac. Everything is fetched while the window is
/// open and kept only in memory.
final class MessagesWindowController: NSWindowController, NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    struct Thread { let id: Int64; let addr: String; let name: String; let text: String; let date: Date; let unread: Int; var group = false }
    struct MmsPart { let id: Int64; let ct: String; let name: String }
    struct Text { let text: String; let date: Date; let out: Bool; let failed: Bool; let pending: Bool; var from = ""; var parts: [MmsPart] = [] }

    private let send: ([String: Any]) -> Void
    private let onClosed: () -> Void
    private var threads: [Thread] = []
    private var visibleThreads: [Thread] {
        let q = search.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return threads }
        return threads.filter { $0.name.lowercased().contains(q) || $0.addr.lowercased().contains(q) || $0.text.lowercased().contains(q) }
    }
    private var current: Thread?
    private let search = NSSearchField()
    private let list = NSTableView()
    private let talk = NSStackView()
    private let talkScroll = NSScrollView()
    private let header = NSTextField(labelWithString: "")
    private let field = NSTextField()
    private let sendButton = NSButton(title: "Send", target: nil, action: nil)
    private let status = NSTextField(labelWithString: "Loading…")
    private var newTo: String?          // "New Message" without a thread yet
    private var shownThread: Int64?     // the conversation the bubbles show now
    private let mmsThumbs = NSCache<NSNumber, NSImage>()
    private var requestedThumbs = Set<Int64>()
    private var pendingSaveNames: [Int64: String] = [:]

    init(phoneName: String, send: @escaping ([String: Any]) -> Void, onClosed: @escaping () -> Void) {
        self.send = send; self.onClosed = onClosed
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 560),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Messages"; w.subtitle = phoneName
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 560, height: 360)
        super.init(window: w)
        w.delegate = self

        // left: conversations
        search.placeholderString = "Search conversations"
        search.delegate = self
        search.setAccessibilityLabel("Search conversations")
        let searchWrap = NSStackView(views: [search]); searchWrap.orientation = .horizontal
        searchWrap.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 4, right: 8)
        let col = NSTableColumn(identifier: .init("t")); col.resizingMask = .autoresizingMask
        list.addTableColumn(col); list.headerView = nil; list.rowHeight = 50
        list.dataSource = self; list.delegate = self; list.style = .sourceList
        list.setAccessibilityLabel("Conversations")
        let listScroll = NSScrollView(); listScroll.documentView = list; listScroll.hasVerticalScroller = true
        let compose = NSButton(title: "New Message…", target: self, action: #selector(newMessage))
        compose.bezelStyle = .rounded
        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(refreshThreads))
        refreshBtn.bezelStyle = .rounded
        let rcsBtn = NSButton(title: "RCS…", target: self, action: #selector(openGoogleMessages))
        rcsBtn.bezelStyle = .rounded
        rcsBtn.toolTip = "Android keeps RCS chat messages private inside Google Messages (no public API)."
        let actionsRow = NSStackView(views: [compose, refreshBtn, rcsBtn]); actionsRow.orientation = .horizontal; actionsRow.spacing = 6
        actionsRow.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        let left = NSStackView(views: [searchWrap, listScroll, actionsRow, status]); left.orientation = .vertical; left.alignment = .leading
        left.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 10, right: 0); left.spacing = 6
        searchWrap.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true
        listScroll.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true
        actionsRow.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true
        status.textColor = .secondaryLabelColor; status.lineBreakMode = .byWordWrapping; status.maximumNumberOfLines = 3
        status.preferredMaxLayoutWidth = 250
        status.leadingAnchor.constraint(equalTo: left.leadingAnchor, constant: 10).isActive = true

        // right: one conversation
        header.font = .boldSystemFont(ofSize: 14)
        talk.orientation = .vertical; talk.alignment = .leading; talk.spacing = 6
        talk.edgeInsets = NSEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
        let doc = FlippedDoc(); doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(talk); talk.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([talk.topAnchor.constraint(equalTo: doc.topAnchor), talk.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                                     talk.trailingAnchor.constraint(equalTo: doc.trailingAnchor), talk.bottomAnchor.constraint(equalTo: doc.bottomAnchor)])
        talkScroll.documentView = doc; talkScroll.hasVerticalScroller = true; talkScroll.drawsBackground = false
        doc.widthAnchor.constraint(equalTo: talkScroll.contentView.widthAnchor).isActive = true
        field.placeholderString = "Text message"; field.delegate = self
        field.setAccessibilityLabel("Message")
        sendButton.target = self; sendButton.action = #selector(sendText); sendButton.keyEquivalent = "\r"
        let bar = NSStackView(views: [field, sendButton]); bar.orientation = .horizontal
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 12, right: 12)
        let right = NSStackView(views: [header, talkScroll, bar]); right.orientation = .vertical; right.spacing = 6
        right.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 0, right: 0)
        header.leadingAnchor.constraint(equalTo: right.leadingAnchor, constant: 12).isActive = true
        talkScroll.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true
        bar.widthAnchor.constraint(equalTo: right.widthAnchor).isActive = true

        let split = NSSplitView(); split.isVertical = true; split.dividerStyle = .thin
        split.addArrangedSubview(left); split.addArrangedSubview(right)
        left.widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
        left.widthAnchor.constraint(lessThanOrEqualToConstant: 340).isActive = true
        w.contentView = split
        split.setPosition(270, ofDividerAt: 0)
        showConversation(nil)
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func refreshThreads() { changed() }

    @objc private func openGoogleMessages() {
        if let u = URL(string: "https://messages.google.com/web/") {
            NSWorkspace.shared.open(u)
        }
    }

    func load() {
        status.stringValue = "Loading…"
        send(["t": "sms_threads", "n": 60])
    }

    /// The phone's answer to sms_threads.
    func gotThreads(_ m: [String: Any]) {
        if m["need"] as? Bool == true {
            status.stringValue = "Allow text messages on the phone (Ferry is asking there); your conversations then appear here by themselves."
            if !askedPhone { askedPhone = true; send(["t": "sms_ask"]) }
            return
        }
        threads = (m["items"] as? [[String: Any]] ?? []).compactMap { t in
            guard let id = (t["thread"] as? NSNumber)?.int64Value else { return nil }
            return Thread(id: id, addr: t["addr"] as? String ?? "", name: t["name"] as? String ?? "", text: t["text"] as? String ?? "",
                          date: Date(timeIntervalSince1970: (t["date"] as? NSNumber)?.doubleValue ?? 0), unread: t["unread"] as? Int ?? 0,
                          group: t["group"] as? Bool == true)
        }
        let keep = current?.id ?? newTo.flatMap { to in threads.first(where: { !$0.group && Self.same($0.addr, to) })?.id }
        list.reloadData()
        let shown = visibleThreads
        if let keep, let i = shown.firstIndex(where: { $0.id == keep }) {
            if current == nil { list.selectRowIndexes([i], byExtendingSelection: false) }     // a new message now has its thread
            else { list.selectRowIndexes([i], byExtendingSelection: false); current = shown[i] }
        }
        status.stringValue = threads.isEmpty ? "No text messages on the phone." : (shown.count == threads.count ? "\(threads.count) conversations" : "\(shown.count) of \(threads.count) conversations")
        if let n = pendingTo { pendingTo = nil; compose(to: n) }
        if let tid = pendingThreadId { pendingThreadId = nil; selectThread(id: tid) }
    }

    /// The phone's answer to sms_messages.
    func gotMessages(_ m: [String: Any]) {
        guard let id = (m["thread"] as? NSNumber)?.int64Value, id == current?.id else { return }
        let items: [Text] = (m["items"] as? [[String: Any]] ?? []).map { t in
            let parts: [MmsPart] = (t["parts"] as? [[String: Any]] ?? []).compactMap { p in
                guard let pid = (p["id"] as? NSNumber)?.int64Value, pid > 0 else { return nil }
                return MmsPart(id: pid, ct: p["ct"] as? String ?? "application/octet-stream", name: p["name"] as? String ?? "")
            }
            return Text(text: t["text"] as? String ?? "", date: Date(timeIntervalSince1970: (t["date"] as? NSNumber)?.doubleValue ?? 0),
                        out: t["out"] as? Bool == true, failed: t["failed"] as? Bool == true, pending: t["pending"] as? Bool == true,
                        from: current?.group == true ? t["from"] as? String ?? "" : "", parts: parts)
        }
        // A refresh (a new text, a send) keeps your place when you've scrolled up to read; a newly opened one starts at the end.
        let clip = talkScroll.contentView, docH = talkScroll.documentView?.bounds.height ?? 0
        let atEnd = shownThread != id || clip.bounds.maxY >= docH - 40
        let keepY = clip.bounds.origin.y
        shownThread = id
        talk.arrangedSubviews.forEach { $0.removeFromSuperview() }
        var lastDay = ""
        for t in items {
            let day = DateFormatter.localizedString(from: t.date, dateStyle: .medium, timeStyle: .none)
            if day != lastDay {
                lastDay = day
                let d = NSTextField(labelWithString: day); d.textColor = .tertiaryLabelColor; d.font = .systemFont(ofSize: 11)
                talk.addArrangedSubview(d); d.centerXAnchor.constraint(equalTo: talk.centerXAnchor).isActive = true
            }
            addBubble(t)
        }
        if items.isEmpty { talk.addArrangedSubview(NSTextField(labelWithString: "No messages yet.")) }
        DispatchQueue.main.async { [weak self] in        // newest at the bottom, in view
            guard let self, let doc = self.talkScroll.documentView else { return }
            doc.layoutSubtreeIfNeeded()
            doc.scroll(NSPoint(x: 0, y: atEnd ? max(0, doc.bounds.height - self.talkScroll.contentView.bounds.height) : keepY))
        }
    }

    /// A text arrived on the phone, or one was sent: read again what's showing.
    /** Asked the phone for the permission once while this window is open (an answer reloads it: perms_changed). */
    private var askedPhone = false
    func changed() {
        send(["t": "sms_threads", "n": 40])
        if let c = current { send(["t": "sms_messages", "thread": c.id, "n": 80]) }
    }

    /// The text waiting for its sms_result, and the 30 s give-up. A text given up on that is sent after all is reported
    /// as such and taken out of the field, so pressing Send again can't send it twice.
    private var pendingId: Int?, pendingText = "", pendingGiveUp: DispatchWorkItem?, nextMsgId = 1
    private var gaveUp: [Int: String] = [:]

    func sent(id: Int?, ok: Bool, error: String?) {
        if let id, id != pendingId, let text = gaveUp.removeValue(forKey: id) {
            guard ok else { return }          // still not sent: the "Not sent" already showing is true
            if field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) == text { field.stringValue = "" }
            status.stringValue = "The earlier text was sent after all"
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.changed() }
            return
        }
        if let id, let p = pendingId, id != p { return }      // not the text this window waits for
        pendingGiveUp?.cancel(); pendingGiveUp = nil; pendingId = nil
        sendButton.isEnabled = true
        if ok { field.stringValue = ""; status.stringValue = "Sent"; DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.changed() } }
        else { status.stringValue = "Not sent: \(error ?? "the phone couldn't send it")" }
    }

    private func addBubble(_ t: Text) {
        let label = NSTextField(wrappingLabelWithString: t.from.isEmpty ? t.text : "\(t.from): \(t.text)")
        label.isSelectable = true
        label.textColor = t.out ? .white : .labelColor
        label.preferredMaxLayoutWidth = 380
        let box = NSView(); box.wantsLayer = true
        box.layer?.cornerRadius = 12
        // P5.6: resolve the dynamic colour for the window's light or dark look (a bare .cgColor takes whatever is current).
        (window?.effectiveAppearance ?? NSApp.effectiveAppearance).performAsCurrentDrawingAppearance {
            box.layer?.backgroundColor = (t.failed ? NSColor.systemRed : t.out ? NSColor.systemGreen : NSColor.quaternaryLabelColor).cgColor
        }
        box.addSubview(label); label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([label.topAnchor.constraint(equalTo: box.topAnchor, constant: 6),
                                     label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
                                     label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
                                     label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10),
                                     label.widthAnchor.constraint(lessThanOrEqualToConstant: 380)])
        let time = DateFormatter.localizedString(from: t.date, dateStyle: .none, timeStyle: .short)
        box.toolTip = time + (t.failed ? " · not delivered" : t.pending ? " · sending" : "")
        let menu = NSMenu()
        let copyItem = NSMenuItem(title: "Copy Message", action: #selector(copyBubbleText(_:)), keyEquivalent: "")
        copyItem.target = self; copyItem.representedObject = t.text
        menu.addItem(copyItem)
        box.menu = menu; label.menu = menu
        box.setAccessibilityElement(true); box.setAccessibilityRole(.staticText)
        box.setAccessibilityLabel((t.out ? "You: " : "Them: ") + t.text + ", " + time)
        talk.addArrangedSubview(box)
        if t.out { box.trailingAnchor.constraint(equalTo: talk.trailingAnchor, constant: -12).isActive = true }
        for part in t.parts {
            if part.ct.hasPrefix("image/") {
                if let img = mmsThumbs.object(forKey: NSNumber(value: part.id)) {
                    let iv = NSImageView(image: img)
                    iv.imageScaling = .scaleProportionallyUpOrDown
                    iv.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
                    iv.heightAnchor.constraint(lessThanOrEqualToConstant: 180).isActive = true
                    talk.addArrangedSubview(iv)
                    if t.out { iv.trailingAnchor.constraint(equalTo: talk.trailingAnchor, constant: -12).isActive = true }
                } else if requestedThumbs.count < 64 && requestedThumbs.insert(part.id).inserted {
                    send(["t": "mms_part", "partId": part.id, "thumb": true])
                }
            }
            let saveBtn = NSButton(title: "Save \(part.name.isEmpty ? "attachment" : part.name)", target: self, action: #selector(saveMmsPart(_:)))
            saveBtn.bezelStyle = .inline; saveBtn.tag = Int(clamping: part.id)
            saveBtn.identifier = NSUserInterfaceItemIdentifier("\(part.id)|\(part.name)|\(part.ct)")
            talk.addArrangedSubview(saveBtn)
            if t.out { saveBtn.trailingAnchor.constraint(equalTo: talk.trailingAnchor, constant: -12).isActive = true }
        }
    }

    @objc private func saveMmsPart(_ sender: NSButton) {
        let pieces = (sender.identifier?.rawValue ?? "").split(separator: "|", omittingEmptySubsequences: false)
        guard let pid = Int64(pieces.first ?? "") , pid > 0 else { return }
        let rawName = pieces.count > 1 ? String(pieces[1]) : ""
        let ct = pieces.count > 2 ? String(pieces[2]) : ""
        let fallbackExt = ct.split(separator: "/").last.map { String($0) }.flatMap { ($0.count <= 5 && $0.allSatisfy(\.isLetter)) ? $0 : nil } ?? "bin"
        let candidate = rawName.isEmpty ? "" : URL(fileURLWithPath: rawName).lastPathComponent
        let clean = (candidate.isEmpty || candidate == "." || candidate == ".." || candidate.hasPrefix("."))
            ? "mms-\(pid).\(fallbackExt)" : candidate
        pendingSaveNames[pid] = clean
        status.stringValue = "Downloading attachment…"
        send(["t": "mms_part", "partId": pid, "thumb": false])
    }

    func gotMmsPart(_ m: [String: Any]) {
        guard let pid = (m["partId"] as? NSNumber)?.int64Value, pid > 0 else { return }
        if m["ok"] as? Bool != true {
            if pendingSaveNames.removeValue(forKey: pid) != nil {
                status.stringValue = m["reason"] as? String == "too_large"
                    ? "Attachment exceeds 2 MB quick limit — open it on the phone."
                    : "Could not read attachment from phone."
            }
            return
        }
        guard let b64 = m["data"] as? String, let data = Data(base64Encoded: b64) else { return }
        if m["thumb"] as? Bool == true {
            if data.count <= 64 * 1024, let img = NSImage(data: data) {
                mmsThumbs.countLimit = 24
                mmsThumbs.totalCostLimit = 2 * 1024 * 1024
                mmsThumbs.setObject(img, forKey: NSNumber(value: pid), cost: data.count)
                if let c = current { send(["t": "sms_messages", "thread": c.id, "n": 80]) }
            }
            return
        }
        let name = pendingSaveNames.removeValue(forKey: pid) ?? "mms-\(pid).bin"
        let dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        var dest = dl.appendingPathComponent(name)
        var n = 2
        while FileManager.default.fileExists(atPath: dest.path) && n < 1000 {
            let ns = name as NSString
            let base = ns.deletingPathExtension, ext = ns.pathExtension
            dest = dl.appendingPathComponent(ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)")
            n += 1
        }
        do {
            try data.write(to: dest, options: .atomic)
            status.stringValue = "Saved \(dest.lastPathComponent) to Downloads."
            NSWorkspace.shared.activateFileViewerSelecting([dest])
        } catch {
            status.stringValue = "Could not save attachment (check free disk space)."
        }
    }

    private func showConversation(_ t: Thread?) {
        current = t
        talk.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let t {
            newTo = nil
            header.stringValue = t.group ? t.name : t.name.isEmpty ? t.addr : "\(t.name)  ·  \(t.addr)"
            // A group reply would need a picture message (MMS), which only the phone's own messaging app can send.
            // Business senders (bank, shop, OTP names like "JM-IDFCFB-S") take no replies on any carrier.
            let business = t.addr.contains { $0.isLetter }
            field.isEnabled = !t.group && !business; sendButton.isEnabled = field.isEnabled
            field.placeholderString = t.group ? "Group conversation: reply on the phone"
                : business ? "This sender doesn't accept replies" : "Text message"
            talk.addArrangedSubview(NSTextField(labelWithString: "Loading…"))
            send(["t": "sms_messages", "thread": t.id, "n": 80])
            window?.makeFirstResponder(field)
        } else if let to = newTo {
            header.stringValue = "To: \(to)"
            field.isEnabled = true; sendButton.isEnabled = true; field.placeholderString = "Text message"
            window?.makeFirstResponder(field)
        } else {
            header.stringValue = "Pick a conversation"
            field.isEnabled = false; sendButton.isEnabled = false
        }
    }

    /// Opens a conversation with this number (from Contacts): the existing thread if there is one, else a new one.
    func compose(to n: String) {
        guard !n.isEmpty else { return }
        if let i = threads.firstIndex(where: { !$0.group && Self.same($0.addr, n) }) { list.selectRowIndexes([i], byExtendingSelection: false) }
        else if threads.isEmpty { pendingTo = n }
        else { list.deselectAll(nil); newTo = n; showConversation(nil) }
        window?.makeFirstResponder(field)
    }

    /// Opens an existing conversation directly by Android thread ID (used by Quick Search).
    func selectThread(id: Int64) {
        let vis = visibleThreads
        if let i = vis.firstIndex(where: { $0.id == id }) {
            list.selectRowIndexes([i], byExtendingSelection: false)
            list.scrollRowToVisible(i)
            return
        }
        pendingThreadId = id
    }
    private var pendingThreadId: Int64?
    private var pendingTo: String?

    @objc private func newMessage() {
        let a = NSAlert(); a.messageText = "New Message"; a.informativeText = "Phone number"
        let to = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24)); to.placeholderString = "+91 98765 43210"
        a.accessoryView = to; a.addButton(withTitle: "OK"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = to
        guard let w = window else { return }
        a.beginSheetModal(for: w) { [weak self] r in
            let n = to.stringValue.trimmingCharacters(in: .whitespaces)
            guard r == .alertFirstButtonReturn, !n.isEmpty, let self else { return }
            self.list.deselectAll(nil)
            if let idx = self.threads.firstIndex(where: { !$0.group && Self.same($0.addr, n) }) {
                self.list.selectRowIndexes([idx], byExtendingSelection: false)
            } else { self.newTo = n; self.showConversation(nil) }
        }
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let da = a.filter(\.isNumber), db = b.filter(\.isNumber)
        guard da.count >= 7, db.count >= 7 else { return a == b }
        return da.suffix(10) == db.suffix(10)
    }

    @objc private func sendText() {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let to = current?.addr ?? newTo, !to.isEmpty else { return }
        sendButton.isEnabled = false
        status.stringValue = "Sending…"
        let id = nextMsgId; nextMsgId += 1
        pendingGiveUp?.cancel()
        pendingId = id; pendingText = text
        let w = DispatchWorkItem { [weak self] in
            guard let self, self.pendingId == id else { return }
            self.pendingId = nil; self.pendingGiveUp = nil
            self.gaveUp[id] = self.pendingText
            self.status.stringValue = "Not sent: the phone didn't answer. Try again."
            self.sendButton.isEnabled = true
            linkLog("messages: no answer from the phone for 30 s about a text; Send is enabled again")
        }
        pendingGiveUp = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 30, execute: w)
        send(["t": "sms_send", "to": to, "text": text, "id": id, "thread": current?.id ?? 0])
    }

    @objc private func copyBubbleText(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString(text, forType: .string)
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSSearchField) === search else { return }
        let shown = visibleThreads
        list.reloadData()
        if let id = current?.id, let i = shown.firstIndex(where: { $0.id == id }) {
            list.selectRowIndexes([i], byExtendingSelection: false)
        }
        status.stringValue = threads.isEmpty ? "No text messages on the phone." : (shown.count == threads.count ? "\(threads.count) conversations" : "\(shown.count) of \(threads.count) conversations")
    }

    // MARK: table

    func numberOfRows(in tableView: NSTableView) -> Int { visibleThreads.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let t = visibleThreads[row]
        let who = NSTextField(labelWithString: t.name.isEmpty ? t.addr : t.name)
        who.font = t.unread > 0 ? .boldSystemFont(ofSize: 13) : .systemFont(ofSize: 13); who.lineBreakMode = .byTruncatingTail
        let when = NSTextField(labelWithString: Self.short(t.date)); when.textColor = .secondaryLabelColor; when.font = .systemFont(ofSize: 11)
        when.setContentCompressionResistancePriority(.required, for: .horizontal)
        let top = NSStackView(views: [who, when]); top.orientation = .horizontal
        let last = NSTextField(labelWithString: t.text.replacingOccurrences(of: "\n", with: " "))
        last.textColor = .secondaryLabelColor; last.lineBreakMode = .byTruncatingTail; last.font = .systemFont(ofSize: 12)
        last.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        who.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let v = NSStackView(views: [top, last]); v.orientation = .vertical; v.alignment = .leading; v.spacing = 2
        v.edgeInsets = NSEdgeInsets(top: 4, left: 4, bottom: 4, right: 8)
        v.setAccessibilityLabel("\(who.stringValue), \(t.unread > 0 ? "\(t.unread) unread, " : "")\(last.stringValue)")
        return v
    }

    func tableViewSelectionDidChange(_ n: Notification) {
        let shown = visibleThreads
        let r = list.selectedRow
        let t = r >= 0 && r < shown.count ? shown[r] : nil
        if let t, t.id == current?.id { current = t; return }      // same conversation after a refresh: already showing
        if t == nil && newTo != nil { return }
        showConversation(t)
    }

    static func short(_ d: Date) -> String {
        Calendar.current.isDateInToday(d) ? DateFormatter.localizedString(from: d, dateStyle: .none, timeStyle: .short)
                                         : DateFormatter.localizedString(from: d, dateStyle: .short, timeStyle: .none)
    }

    func windowWillClose(_ n: Notification) {
        mmsThumbs.removeAllObjects()
        requestedThumbs.removeAll(keepingCapacity: false)
        pendingSaveNames.removeAll(keepingCapacity: false)
        onClosed()
    }

    /// Test hooks: layout facts (the Mac may be locked, so no screenshot), and a row pick as a click would.
    func debugState() -> String {
        window?.contentView?.layoutSubtreeIfNeeded()
        let bubbles = talk.arrangedSubviews.filter { $0.layer?.cornerRadius == 12 }
        let outs = bubbles.filter { $0.frame.maxX > talk.frame.width - 20 }.count
        return "list=\(list.enclosingScrollView?.frame.integral ?? .zero) rows=\(list.numberOfRows) talk=\(talkScroll.frame.integral) bubbles=\(bubbles.count) rightAligned=\(outs) header=\"\(header.stringValue)\" field=\(field.isEnabled) status=\"\(status.stringValue)\""
    }
    func debugSelect(_ row: Int) { list.selectRowIndexes([row], byExtendingSelection: false) }
    func debugType(_ text: String) { field.stringValue = text; sendText() }
}

private final class FlippedDoc: NSView { override var isFlipped: Bool { true } }
