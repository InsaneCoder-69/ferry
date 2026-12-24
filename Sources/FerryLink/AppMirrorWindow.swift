import AppKit
import AVFoundation
import LinkCore

/// Resizable floating Mac window streaming a single Android app via `VirtualDisplay` + H.264.
/// Reuses `VideoFeed` (`VideoNal`) + `AVSampleBufferDisplayLayer`, keeps a bounded drop-oldest queue,
/// and explicitly flushes and notifies the phone on close.
final class AppMirrorWindowController: NSWindowController, NSWindowDelegate {
    let entry: AppStream.Entry
    private let send: ([String: Any]) -> Void
    private let onClosed: (String) -> Void
    private let feed = H264Feed()
    private let display = AVSampleBufferDisplayLayer()
    private let statusLabel = NSTextField(labelWithString: "Starting app window…")
    private var frameQueue = AppStream.BoundedFrameQueue<Data>()
    private var needKey = true

    init(entry: AppStream.Entry, send: @escaping ([String: Any]) -> Void, onClosed: @escaping (String) -> Void) {
        self.entry = entry
        self.send = send
        self.onClosed = onClosed
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 740),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = entry.label
        w.subtitle = "Android App Window"
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 280, height: 420)
        super.init(window: w)
        w.delegate = self

        let root = NSView(frame: w.contentLayoutRect)
        root.wantsLayer = true
        root.layer = CALayer()
        root.layer?.backgroundColor = NSColor.black.cgColor
        display.videoGravity = .resizeAspect
        display.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        display.frame = root.bounds
        root.layer?.addSublayer(display)

        statusLabel.textColor = .white
        statusLabel.alignment = .center
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusLabel)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -32)
        ])
        w.contentView = root
        w.center()
    }
    required init?(coder: NSCoder) { nil }

    func start() {
        send(["t": "app_open", "pkg": entry.package, "act": entry.activity, "w": 720, "h": 1280, "dpi": 280])
    }

    func handleState(_ m: [String: Any]) {
        let state = m["state"] as? String ?? ""
        switch state {
        case "live":
            statusLabel.isHidden = true
            window?.subtitle = "Live · VirtualDisplay"
        case "fallback":
            let why = m["reason"] as? String ?? "os_blocked"
            statusLabel.isHidden = false
            statusLabel.stringValue = why == "limit_reached"
                ? "Maximum of \(AppStream.maxConcurrentWindows) app windows are already open. Close one first."
                : "This Android version or OEM blocked secondary display launch (\(why)). Use Phone Screen instead."
            window?.subtitle = "Unavailable"
        case "closed":
            window?.close()
        default:
            break
        }
    }

    func video(flags: UInt8, data: Data) {
        if flags & 1 != 0 {
            _ = feed.header(data)
            display.flush()
            needKey = true
            return
        }
        if feed.hasHeader(data) { _ = feed.header(data) }
        if needKey && (flags & 2) == 0 { return }
        frameQueue.push(data)
        while let next = frameQueue.pop() {
            guard let sb = feed.sample(next) else { needKey = true; return }
            needKey = false
            statusLabel.isHidden = true
            display.enqueue(sb)
        }
    }

    func windowWillClose(_ notification: Notification) {
        frameQueue.clear()
        display.flushAndRemoveImage()
        send(["t": "app_close", "pkg": entry.package])
        linkLog("appstream: window closed")
        onClosed(entry.package)
    }
}
