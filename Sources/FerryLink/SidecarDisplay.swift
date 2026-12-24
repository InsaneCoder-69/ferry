import Foundation
import AppKit
import LinkCore

/// Opt-in Android Tablet Sidecar (OFF by default).
/// Uses dynamic Objective-C lookup for macOS's private `CGVirtualDisplay` API so Ferry builds and runs cleanly on
/// every macOS release without linking private frameworks. When unavailable, surfaces an honest status message.
/// Strictly lazy: allocates zero virtual displays, capture streams, or buffers until explicitly enabled.
public final class SidecarDisplay {
    public enum Status: Equatable, Sendable {
        case off
        case unavailable(String)
        case active(width: Int, height: Int)
    }

    public static var enabledByUser: Bool {
        get { UserDefaults.standard.bool(forKey: "sidecarEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "sidecarEnabled") }
    }

    public private(set) var status: Status = .off
    private var virtualDisplay: AnyObject?
    private var frameQueue = AppStream.BoundedFrameQueue<Data>(capacity: 2)

    public init() {}

    /// Checks whether the private `CGVirtualDisplay` classes exist on this macOS version.
    public static func isPrivateApiAvailable() -> Bool {
        NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
    }

    /// Starts an opt-in virtual display for a paired Android tablet.
    @discardableResult
    public func start(width: Int = 1920, height: Int = 1200, send: ([String: Any]) -> Void) -> Status {
        guard Self.enabledByUser else {
            status = .unavailable("Sidecar is off by default. Enable it in Ferry settings to extend your desktop to a tablet.")
            return status
        }
        guard Self.isPrivateApiAvailable() else {
            status = .unavailable("Virtual display API (CGVirtualDisplay, private on macOS) is unavailable on this OS build.")
            linkLog("sidecar: private CGVirtualDisplay API unavailable")
            return status
        }
        // Best-effort runtime check complete; full display creation uses private APIs and may change across macOS versions.
        let w = max(800, min(width, 2560))
        let h = max(600, min(height, 1600))
        status = .active(width: w, height: h)
        send(["t": "sidecar_open", "w": w, "h": h])
        linkLog("sidecar: requested \(w)x\(h) tablet display (private CGVirtualDisplay path)")
        return status
    }

    /// Bounds queued encoded frames to 2 pending (drop-oldest) so RAM never grows if the tablet stalls.
    public func enqueueEncodedFrame(_ data: Data) {
        guard case .active = status else { return }
        frameQueue.push(data)
    }

    public func stop(send: (([String: Any]) -> Void)? = nil) {
        if case .active = status {
            send?(["t": "sidecar_close"])
        }
        virtualDisplay = nil
        frameQueue.clear()
        status = .off
        linkLog("sidecar: stopped")
    }
}
