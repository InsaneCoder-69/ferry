import AppKit
import LinkCore
import UniformTypeIdentifiers

/// The phone's newest photos in a Mac window: previews come over the link when the window opens (nothing is stored),
/// a click brings the full photo to Downloads and opens it, and dragging drops the full photo straight into any app.
final class RecentPhotosWindowController: NSWindowController, NSWindowDelegate {
    private let send: ([String: Any]) -> Void
    private let onClosed: () -> Void
    private let grid = NSStackView()
    private let status = NSTextField(labelWithString: "Loading…")
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let loadMoreButton = NSButton(title: "Load More", target: nil, action: nil)
    private let scroll = NSScrollView()
    private var row: NSStackView?
    private var count = 0
    private var nextOffset = 0
    private var hasMore = false
    private var loadingMore = false
    private static let perRow = 4, cell: CGFloat = 150
    /// Names asked for with a click: opened when they arrive.
    private(set) var wanted: Set<String> = []
    /// Names asked for via drag-out promise: written straight to the drop target (without launching Preview).
    private var dragWaiters: [String: (URL?, String?) -> Void] = [:]
    private let dragQ = OperationQueue()

    init(phoneName: String, send: @escaping ([String: Any]) -> Void, onClosed: @escaping () -> Void) {
        self.send = send; self.onClosed = onClosed
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(Self.perRow) * (Self.cell + 8) + 32, height: 560),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Recent Photos"
        w.subtitle = phoneName
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        dragQ.maxConcurrentOperationCount = 2
        grid.orientation = .vertical; grid.alignment = .leading; grid.spacing = 8
        grid.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let doc = FlippedView(); doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(grid); grid.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([grid.topAnchor.constraint(equalTo: doc.topAnchor), grid.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                                     grid.trailingAnchor.constraint(equalTo: doc.trailingAnchor), grid.bottomAnchor.constraint(equalTo: doc.bottomAnchor)])
        scroll.documentView = doc; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        status.textColor = .secondaryLabelColor
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        refreshButton.target = self; refreshButton.action = #selector(refresh); refreshButton.bezelStyle = .rounded
        refreshButton.keyEquivalent = "r"; refreshButton.keyEquivalentModifierMask = .command
        loadMoreButton.target = self; loadMoreButton.action = #selector(loadMore); loadMoreButton.bezelStyle = .rounded
        loadMoreButton.isHidden = true
        let bar = NSStackView(views: [status, loadMoreButton, refreshButton]); bar.orientation = .horizontal; bar.spacing = 8
        bar.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 10, right: 12)
        let root = NSStackView(views: [scroll, bar]); root.orientation = .vertical; root.spacing = 6
        scroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        bar.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        w.contentView = root
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func refresh() { load() }

    func load() {
        grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        row = nil; count = 0; nextOffset = 0; hasMore = false; loadingMore = false
        loadMoreButton.isHidden = true; loadMoreButton.isEnabled = false
        status.stringValue = "Loading…"
        send(["t": "photos_list", "n": 24, "offset": 0])
    }

    @objc private func loadMore() {
        guard hasMore, !loadingMore else { return }
        loadingMore = true
        loadMoreButton.isEnabled = false
        status.stringValue = "Loading more…"
        send(["t": "photos_list", "n": 24, "offset": nextOffset])
    }

    /// One preview from the phone.
    func add(_ m: [String: Any]) {
        guard let id = (m["id"] as? NSNumber)?.int64Value, let b64 = m["jpg"] as? String,
              let data = Data(base64Encoded: b64), let img = NSImage(data: data) else { return }
        let name = m["name"] as? String ?? "photo"
        if row == nil || count % Self.perRow == 0 {
            let r = NSStackView(); r.orientation = .horizontal; r.spacing = 8; grid.addArrangedSubview(r); row = r
        }
        let b = PhotoThumbButton(image: img, target: self, action: #selector(pick(_:)))
        b.photoId = Int(id); b.photoName = name; b.controller = self; b.dragQueue = dragQ
        b.isBordered = false; b.imageScaling = .scaleProportionallyUpOrDown
        b.widthAnchor.constraint(equalToConstant: Self.cell).isActive = true
        b.heightAnchor.constraint(equalToConstant: Self.cell).isActive = true
        b.tag = Int(id)
        b.identifier = NSUserInterfaceItemIdentifier(name)
        let when = (m["date"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        b.toolTip = name + (when.map { "\n" + DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .short) } ?? "")
        b.setAccessibilityLabel("Photo \(name)")
        row?.addArrangedSubview(b)
        count += 1
        status.stringValue = "\(count) photos · click to open or drag into any app"
    }

    private var askedPhone = false
    func reloadIfWaiting() { if askedPhone && count == 0 { load() } }
    func done(_ m: [String: Any]) {
        loadingMore = false
        if m["need"] as? Bool == true {
            hasMore = false; loadMoreButton.isHidden = true
            status.stringValue = "Allow photos on the phone (Ferry is asking there); they then appear here by themselves."
            if !askedPhone { askedPhone = true; send(["t": "photos_ask"]) }
        } else if count == 0 {
            hasMore = false; loadMoreButton.isHidden = true
            status.stringValue = "No photos on the phone."
        } else {
            let off = (m["offset"] as? NSNumber)?.intValue ?? nextOffset
            let n = (m["n"] as? NSNumber)?.intValue ?? 0
            nextOffset = max(nextOffset, off + n)
            hasMore = m["more"] as? Bool ?? false
            loadMoreButton.isHidden = !hasMore
            loadMoreButton.isEnabled = hasMore
            status.stringValue = "\(count) photos · click to open or drag into any app"
        }
    }

    @objc private func pick(_ b: NSButton) {
        let name = b.identifier?.rawValue ?? ""
        wanted.insert(name)
        status.stringValue = "Getting \(name)…"
        late.remove(name)
        send(["t": "photo_get", "id": b.tag])
        // The phone may skip a pick without a word (cancelled before it started, a phone that lost the photo, an old
        // phone app): don't say "Getting…" forever. If it still comes later, it is still taken as this pick.
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.wanted.remove(name) != nil else { return }
            self.late.insert(name)
            if self.status.stringValue == "Getting \(name)…" {
                self.status.stringValue = "\(name) hasn’t come from the phone. Click it to try again."
            }
        }
    }

    /// Requests a photo for a drag-and-drop promise; `done` fires on arrival, refusal, or 45 s timeout.
    fileprivate func fetchForDrag(id: Int, name: String, done: @escaping (URL?, String?) -> Void) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return done(nil, "window closed") }
            self.dragWaiters[name] = done
            self.late.remove(name)
            self.status.stringValue = "Getting \(name)…"
            self.send(["t": "photo_get", "id": id])
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { [weak self] in
                guard let self, let cb = self.dragWaiters.removeValue(forKey: name) else { return }
                cb(nil, "The phone didn’t send \(name) in time.")
            }
        }
    }

    /// P3.4: the phone kept a picked photo or video (over 20 MB while far apart): say why.
    func refused(name: String, note: String) {
        wanted.remove(name)
        if let cb = dragWaiters.removeValue(forKey: name) { cb(nil, note) }
        status.stringValue = note
    }

    /// A file is starting: true if it is one picked or dragged here.
    func claim(_ name: String) -> Bool {
        if dragWaiters[name] != nil { return true }
        return wanted.remove(name) != nil || late.remove(name) != nil
    }
    /// Picks the phone hadn't started within 20 s (still claimed if they come).
    private var late = Set<String>()

    /// A picked photo arrived: fulfill a drag promise if waiting, otherwise open it.
    func received(_ url: URL) {
        let name = url.lastPathComponent
        if let cb = dragWaiters.removeValue(forKey: name) {
            status.stringValue = "Sent \(name)"
            cb(url, nil)
            return
        }
        status.stringValue = "\(name) is in Downloads"
        NSWorkspace.shared.open(url)
    }

    func windowWillClose(_ n: Notification) {
        let pending = dragWaiters; dragWaiters.removeAll()
        for (_, cb) in pending { cb(nil, "Recent Photos closed") }
        onClosed()
    }

    /// Test hook: layout facts (the Mac may be locked, so no screenshot).
    func debugState() -> String {
        window?.contentView?.layoutSubtreeIfNeeded()
        let buttons = grid.arrangedSubviews.flatMap { ($0 as? NSStackView)?.arrangedSubviews ?? [] }.compactMap { $0 as? NSButton }
        return "scroll=\(scroll.frame.integral) rows=\(grid.arrangedSubviews.count) photos=\(buttons.count) first=\(buttons.first?.frame.integral ?? .zero) status=\"\(status.stringValue)\""
    }
    /// Test hook: press the first photo as a click would.
    func debugPickFirst() -> String? {
        let b = grid.arrangedSubviews.compactMap { ($0 as? NSStackView)?.arrangedSubviews.first as? NSButton }.first
        b?.performClick(nil)
        return b?.identifier?.rawValue
    }
}

private final class PhotoThumbButton: NSButton, NSDraggingSource, NSFilePromiseProviderDelegate {
    var photoId = 0
    var photoName = "photo.jpg"
    weak var controller: RecentPhotosWindowController?
    weak var dragQueue: OperationQueue?
    private var downAt: NSPoint?

    override func mouseDown(with event: NSEvent) {
        downAt = convert(event.locationInWindow, from: nil)
        guard let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: .distantFuture, inMode: .eventTracking, dequeue: true) else { return }
        if next.type == .leftMouseUp {
            downAt = nil
            sendAction(action, to: target)
            return
        }
        let p = convert(next.locationInWindow, from: nil)
        let start = downAt ?? p
        if hypot(p.x - start.x, p.y - start.y) < 3 {
            super.mouseDown(with: event)
            return
        }
        let ext = (photoName as NSString).pathExtension
        let ut = (ext.isEmpty ? nil : UTType(filenameExtension: ext)) ?? .jpeg
        let promise = NSFilePromiseProvider(fileType: ut.identifier, delegate: self)
        let item = NSDraggingItem(pasteboardWriter: promise)
        item.setDraggingFrame(bounds, contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String { photoName }
    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { dragQueue ?? OperationQueue.main }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        guard let c = controller else {
            return completionHandler(NSError(domain: "Ferry", code: -1, userInfo: [NSLocalizedDescriptionKey: "Window closed"]))
        }
        c.fetchForDrag(id: photoId, name: photoName) { localURL, err in
            guard let localURL else {
                return completionHandler(NSError(domain: "Ferry", code: -2, userInfo: [NSLocalizedDescriptionKey: err ?? "Failed"]))
            }
            do {
                if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
                try FileManager.default.copyItem(at: localURL, to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}

private final class FlippedView: NSView { override var isFlipped: Bool { true } }
