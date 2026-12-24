import AppKit
import AVFoundation
import LinkCore

/// Resizable floating Mac window streaming a single Android app via `VirtualDisplay` + H.264.
/// Reuses `VideoFeed` (`VideoNal`) + `AVSampleBufferDisplayLayer`, keeps a bounded drop-oldest queue,
/// and explicitly flushes and notifies the phone on close.
final class AppMirrorWindowController: NSWindowController, NSWindowDelegate {
    let entry: AppStream.Entry
    private let send: ([String: Any]) -> Void
    private let onFallbackMirror: (() -> Void)?
    private let onClosed: (String) -> Void
    private let feed = H264Feed()
    private let display = AVSampleBufferDisplayLayer()
    private let statusLabel = NSTextField(wrappingLabelWithString: "Starting app window…")
    private let fallbackButton = NSButton(title: "Open Phone Screen", target: nil, action: nil)
    private var frameQueue = AppStream.BoundedFrameQueue<Data>()
    private var needKey = true
    private var closedByPhone = false

    /// Captures clicks/drags and forwards normalized coordinates (`app_input`) back to the Android VirtualDisplay.
    private final class InputSurfaceView: NSView {
        var onInput: ((Int, Double, Double) -> Void)?
        private func sendPoint(_ event: NSEvent, action: Int) {
            let p = convert(event.locationInWindow, from: nil)
            guard bounds.width > 0, bounds.height > 0 else { return }
            let nx = max(0, min(1, p.x / bounds.width))
            // AppKit Y=0 is bottom; Android Y=0 is top.
            let ny = max(0, min(1, 1.0 - (p.y / bounds.height)))
            onInput?(action, nx, ny)
        }
        override func mouseDown(with event: NSEvent) { sendPoint(event, action: 0) }
        override func mouseDragged(with event: NSEvent) { sendPoint(event, action: 1) }
        override func mouseUp(with event: NSEvent) { sendPoint(event, action: 2) }
    }

    init(entry: AppStream.Entry, send: @escaping ([String: Any]) -> Void,
         onFallbackMirror: (() -> Void)? = nil, onClosed: @escaping (String) -> Void) {
        self.entry = entry
        self.send = send
        self.onFallbackMirror = onFallbackMirror
        self.onClosed = onClosed
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 740),
                         styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = entry.label
        w.subtitle = "Android App Window"
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: 280, height: 420)
        super.init(window: w)
        w.delegate = self

        let root = InputSurfaceView(frame: w.contentLayoutRect)
        root.onInput = { [weak self] action, nx, ny in
            guard let self else { return }
            self.send(["t": "app_input", "pkg": self.entry.package, "a": action, "x": nx, "y": ny])
        }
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
        fallbackButton.bezelStyle = .rounded
        fallbackButton.target = self
        fallbackButton.action = #selector(openPhoneScreenFallback)
        fallbackButton.isHidden = true
        fallbackButton.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(statusLabel)
        root.addSubview(fallbackButton)
        NSLayoutConstraint.activate([
            statusLabel.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            statusLabel.centerYAnchor.constraint(equalTo: root.centerYAnchor, constant: -16),
            statusLabel.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -36),
            fallbackButton.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            fallbackButton.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 12)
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
            fallbackButton.isHidden = true
            window?.subtitle = "Live · VirtualDisplay"
        case "fallback":
            let why = m["reason"] as? String ?? "os_blocked"
            statusLabel.isHidden = false
            if why == "limit_reached" {
                statusLabel.stringValue = "Maximum of \(AppStream.maxConcurrentWindows) app windows are already open. Close one first."
                fallbackButton.isHidden = true
            } else {
                statusLabel.stringValue = "This Android version blocks launching apps in a separate window without system/Shizuku privileges. Use Phone Screen instead."
                fallbackButton.isHidden = onFallbackMirror == nil
            }
            window?.subtitle = "Unavailable"
        case "closed":
            closedByPhone = true
            window?.close()
        default:
            break
        }
    }

    @objc private func openPhoneScreenFallback() {
        let cb = onFallbackMirror
        window?.close()
        cb?()
    }

    func video(flags: UInt8, data: Data) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.video(flags: flags, data: data) }
            return
        }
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
        if !closedByPhone { send(["t": "app_close", "pkg": entry.package]) }
        linkLog("appstream: window closed")
        onClosed(entry.package)
    }
}
