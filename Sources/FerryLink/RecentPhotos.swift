import AppKit
import LinkCore

/// The phone's newest photos in a Mac window: previews come over the link when the window opens (nothing is stored),
/// a click brings the full photo to Downloads and opens it.
final class RecentPhotosWindowController: NSWindowController, NSWindowDelegate {
    private let send: ([String: Any]) -> Void
    private let onClosed: () -> Void
    private let grid = NSStackView()
    private let status = NSTextField(labelWithString: "Loading…")
    private let scroll = NSScrollView()
    private var row: NSStackView?
    private var count = 0
    private static let perRow = 4, cell: CGFloat = 150
    /// Names asked for with a click: opened when they arrive.
    private(set) var wanted: Set<String> = []

    init(phoneName: String, send: @escaping ([String: Any]) -> Void, onClosed: @escaping () -> Void) {
        self.send = send; self.onClosed = onClosed
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: CGFloat(Self.perRow) * (Self.cell + 8) + 32, height: 560),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Recent Photos"
        w.subtitle = phoneName
        w.isReleasedWhenClosed = false
        super.init(window: w)
        w.delegate = self
        grid.orientation = .vertical; grid.alignment = .leading; grid.spacing = 8
        grid.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        let doc = FlippedView(); doc.translatesAutoresizingMaskIntoConstraints = false
        doc.addSubview(grid); grid.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([grid.topAnchor.constraint(equalTo: doc.topAnchor), grid.leadingAnchor.constraint(equalTo: doc.leadingAnchor),
                                     grid.trailingAnchor.constraint(equalTo: doc.trailingAnchor), grid.bottomAnchor.constraint(equalTo: doc.bottomAnchor)])
        scroll.documentView = doc; scroll.hasVerticalScroller = true; scroll.drawsBackground = false
        doc.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor).isActive = true
        status.textColor = .secondaryLabelColor
        let root = NSStackView(views: [scroll, status]); root.orientation = .vertical; root.spacing = 6
        scroll.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        root.edgeInsets = NSEdgeInsets(top: 0, left: 0, bottom: 10, right: 0)
        w.contentView = root
        w.center()
    }
    required init?(coder: NSCoder) { fatalError() }

    func load() {
        grid.arrangedSubviews.forEach { $0.removeFromSuperview() }
        row = nil; count = 0
        status.stringValue = "Loading…"
        send(["t": "photos_list", "n": 24])
    }

    /// One preview from the phone.
    func add(_ m: [String: Any]) {
        guard let id = (m["id"] as? NSNumber)?.int64Value, let b64 = m["jpg"] as? String,
              let data = Data(base64Encoded: b64), let img = NSImage(data: data) else { return }
        let name = m["name"] as? String ?? "photo"
        if row == nil || count % Self.perRow == 0 {
            let r = NSStackView(); r.orientation = .horizontal; r.spacing = 8; grid.addArrangedSubview(r); row = r
        }
        let b = NSButton(image: img, target: self, action: #selector(pick(_:)))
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
        status.stringValue = "\(count) photos · click one to bring it to this Mac"
    }

    private var askedPhone = false
    func reloadIfWaiting() { if askedPhone && count == 0 { load() } }
    func done(_ m: [String: Any]) {
        if m["need"] as? Bool == true {
            status.stringValue = "Allow photos on the phone (Ferry is asking there); they then appear here by themselves."
            if !askedPhone { askedPhone = true; send(["t": "photos_ask"]) }
        } else if count == 0 {
            status.stringValue = "No photos on the phone."
        } else {
            status.stringValue = "\(count) photos · click one to bring it to this Mac (it goes to Downloads)"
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

    /// P3.4: the phone kept a picked photo or video (over 20 MB while far apart): say why.
    func refused(name: String, note: String) {
        wanted.remove(name)
        status.stringValue = note
    }

    /// A file is starting: true if it is one picked here.
    func claim(_ name: String) -> Bool { wanted.remove(name) != nil || late.remove(name) != nil }
    /// Picks the phone hadn't started within 20 s (still claimed if they come).
    private var late = Set<String>()

    /// A picked photo arrived: open it.
    func received(_ url: URL) {
        status.stringValue = "\(url.lastPathComponent) is in Downloads"
        NSWorkspace.shared.open(url)
    }

    func windowWillClose(_ n: Notification) { onClosed() }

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

private final class FlippedView: NSView { override var isFlipped: Bool { true } }
