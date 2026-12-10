import Foundation
import IOKit
import MTPKit

/// The app's name lives here only. "Ferry" is a placeholder until the project picks a final name.
public enum AppInfo {
    public static let name = "Ferry"
    public static let version = "0.1"
}

/// A phone that can be opened.
public struct PhoneDescriptor {
    public let id: UInt64
    public let name: String
    /// Process holding the phone, or nil if it is free.
    public let owner: String?
    public let open: () throws -> MTPTransport
    public let isPresent: () -> Bool
    public init(id: UInt64, name: String, owner: String?, open: @escaping () throws -> MTPTransport, isPresent: @escaping () -> Bool) {
        self.id = id; self.name = name; self.owner = owner; self.open = open; self.isPresent = isPresent
    }
}

/// Where phones come from: USB in the app, a simulated phone in tests.
public protocol PhoneProvider: AnyObject {
    /// Calls `changed` on the main thread whenever a phone may have been plugged in or out.
    func startWatching(_ changed: @escaping () -> Void)
    func phones() -> [PhoneDescriptor]
    /// The phone with this id never answered (its file mode is stuck): offer another route to it first, if there is one.
    func notAnswering(_ id: UInt64)
}
public extension PhoneProvider { func notAnswering(_ id: UInt64) {} }

/// Real phones over USB, with hot-plug notifications from IOKit (no polling).
public final class USBPhoneProvider: PhoneProvider {
    /// Bytes per USB request. On a USB 2.0 phone, 64 KB to 4 MB all ran at the bus limit, so the app uses
    /// 256 KB: three buffers of this size are the transfer engine's whole memory cost (mtpcli keeps 1 MB).
    public static let transferSize = 256 << 10
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var changed: (() -> Void)?
    private var pending = false

    public init() {}
    deinit {
        iterators.forEach { IOObjectRelease($0) }
        if let port { IONotificationPortDestroy(port) }
    }

    public func startWatching(_ changed: @escaping () -> Void) {
        self.changed = changed
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { ctx, iterator in
            USBPhoneProvider.drain(iterator)
            Unmanaged<USBPhoneProvider>.fromOpaque(ctx!).takeUnretainedValue().fire()
        }
        for kind in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            var it: io_iterator_t = 0
            if IOServiceAddMatchingNotification(port, kind, IOServiceMatching("IOUSBHostInterface"), callback, ctx, &it) == KERN_SUCCESS {
                USBPhoneProvider.drain(it)          // arms the notification
                iterators.append(it)
            }
        }
    }

    private static func drain(_ it: io_iterator_t) {
        while case let s = IOIteratorNext(it), s != 0 { IOObjectRelease(s) }
    }

    /// One USB device brings several interfaces at once: report them as a single change.
    private func fire() {
        if pending { return }
        pending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.pending = false
            self?.changed?()
        }
    }

    public func phones() -> [PhoneDescriptor] {
        USBTransport.discover().map { d in
            PhoneDescriptor(id: d.registryID, name: d.name, owner: d.owner, open: { try USBTransport(d, transferSize: USBPhoneProvider.transferSize) }, isPresent: { d.isPresent })
        }
    }
}
