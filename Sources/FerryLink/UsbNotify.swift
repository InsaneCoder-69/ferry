import Foundation
import IOKit
import IOKit.usb

/// P1.14: USB devices appearing or leaving, as they happen (IOKit matching notifications on IOUSBHostDevice), so a
/// replugged phone is seen at once instead of at the next poll. The polls stay as a slow backstop.
final class UsbNotify {
    private var port: IONotificationPortRef?
    private var added: io_iterator_t = 0, removed: io_iterator_t = 0
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) { self.onChange = onChange }

    /// Main run loop. False if IOKit refused (then the polls alone carry on).
    @discardableResult
    func start() -> Bool {
        guard port == nil, let p = IONotificationPortCreate(kIOMainPortDefault) else { return false }
        port = p
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(p).takeUnretainedValue(), .defaultMode)
        let me = Unmanaged.passUnretained(self).toOpaque()
        let cb: IOServiceMatchingCallback = { ctx, it in
            guard let ctx else { return }
            let s = Unmanaged<UsbNotify>.fromOpaque(ctx).takeUnretainedValue()
            UsbNotify.drain(it); s.onChange()
        }
        // Each call consumes one reference of the matching dictionary.
        let a = IOServiceAddMatchingNotification(p, kIOFirstMatchNotification, IOServiceMatching("IOUSBHostDevice"), cb, me, &added)
        let r = IOServiceAddMatchingNotification(p, kIOTerminatedNotification, IOServiceMatching("IOUSBHostDevice"), cb, me, &removed)
        UsbNotify.drain(added); UsbNotify.drain(removed)          // arms both (the devices already there are not news)
        return a == KERN_SUCCESS && r == KERN_SUCCESS
    }

    func stop() {
        if added != 0 { IOObjectRelease(added); added = 0 }
        if removed != 0 { IOObjectRelease(removed); removed = 0 }
        if let p = port { IONotificationPortDestroy(p); port = nil }
    }

    private static func drain(_ it: io_iterator_t) { while case let o = IOIteratorNext(it), o != 0 { IOObjectRelease(o) } }
    deinit { stop() }
}
