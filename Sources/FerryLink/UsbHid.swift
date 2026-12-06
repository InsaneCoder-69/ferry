import Foundation
import IOKit
import IOUSBHost
import LinkCore

/// Drives the phone like a USB touchscreen and keyboard, through Android Open Accessory 2.0 HID
/// (vendor control requests on endpoint 0; no app on the phone, no ADB, and the phone stays in MTP mode).
/// Measured in Phase 0: about 4.6 ms per event, and Ferry's MTP file browsing keeps working alongside.
final class UsbHid {
    private let q = DispatchQueue(label: "ferry.hid")
    private var dev: IOUSBHostDevice?
    private var lastTry = Date.distantPast
    /// Main-thread view of whether the phone is controllable right now.
    private(set) var available = false
    var onAvailability: ((Bool) -> Void)?

    /// Fresh ids for every run of Ferry. Re-registering an id the phone still holds (Ferry was killed without
    /// unregistering) wedged this phone's USB accessory driver in testing: no more control requests, and adb went
    /// offline until the port was reset. A new id never collides; stale ones vanish when the cable is unplugged.
    private static let base = UInt16.random(in: 0x100...0x7F00) & 0xFFF0
    static let touchId = base | 1, keyboardId = base | 2, buttonsId = base | 3
    private var registered = false
    static let maxXY = 32767.0

    // Single-finger touchscreen (Windows 8 style). Android's hid-multitouch driver marks it INPUT_PROP_DIRECT,
    // so InputReader treats it as a touch screen on the built-in display (verified: viewport displayId=0).
    static let touchDesc: [UInt8] = [0x05,0x0D,0x09,0x04,0xA1,0x01, 0x09,0x22,0xA1,0x02,
        0x09,0x42,0x15,0x00,0x25,0x01,0x75,0x01,0x95,0x01,0x81,0x02, 0x75,0x07,0x95,0x01,0x81,0x03,
        0x09,0x51,0x25,0x0A,0x75,0x08,0x95,0x01,0x81,0x02,
        0x05,0x01,0x09,0x30,0x09,0x31,0x15,0x00,0x26,0xFF,0x7F,0x75,0x10,0x95,0x02,0x81,0x02, 0xC0,
        0x05,0x0D,0x09,0x54,0x15,0x00,0x25,0x0A,0x75,0x08,0x95,0x01,0x81,0x02, 0x09,0x55,0x25,0x0A,0xB1,0x02, 0xC0]
    // Boot keyboard: modifiers, reserved, six keys.
    static let keyboardDesc: [UInt8] = [0x05,0x01,0x09,0x06,0xA1,0x01,0x05,0x07,0x19,0xE0,0x29,0xE7,0x15,0x00,0x25,0x01,
        0x75,0x01,0x95,0x08,0x81,0x02,0x95,0x01,0x75,0x08,0x81,0x01,0x95,0x06,0x75,0x08,0x15,0x00,0x25,0x65,
        0x05,0x07,0x19,0x00,0x29,0x65,0x81,0x00,0xC0]
    // Consumer control, one 16-bit usage: AC Home 0x223, AC Back 0x224, app switch 0x1A2.
    static let buttonsDesc: [UInt8] = [0x05,0x0C,0x09,0x01,0xA1,0x01,0x15,0x00,0x26,0xFF,0x03,0x19,0x00,0x2A,0xFF,0x03,
        0x75,0x10,0x95,0x01,0x81,0x00,0xC0]

    // MARK: connection

    /// Finds the phone and registers the three HID devices. Cheap to call often: retries at most every 2 s.
    func ensure() {
        q.async { [self] in
            guard dev == nil, Date().timeIntervalSince(lastTry) > 2 else { return }
            lastTry = Date()
            guard let d = Self.findPhone() else { return }
            if !register(d) { d.destroy() }            // retried by the caller's 2 s timer
        }
    }

    private func register(_ d: IOUSBHostDevice) -> Bool {
            do {
                for (id, desc) in [(Self.touchId, Self.touchDesc), (Self.keyboardId, Self.keyboardDesc), (Self.buttonsId, Self.buttonsDesc)] {
                    _ = try req(d, 0x40, 54, id, UInt16(desc.count), nil)          // ACCESSORY_REGISTER_HID
                    _ = try req(d, 0x40, 56, id, 0, Data(desc))                    // ACCESSORY_SET_HID_REPORT_DESC
                }
                Thread.sleep(forTimeInterval: 0.3)          // Android needs a moment to create the input devices
                dev = d; registered = true
                linkLog("usb control: on")
                setAvailable(true)
                return true
            } catch {
                linkLog("usb control: register failed: \(error)")
                return false
            }
    }

    /// Synchronous variant for app quit.
    func stopNow() { stop(); q.sync { } }

    func stop() {
        q.async { [self] in
            guard let d = dev else { return }
            _ = try? req(d, 0x40, 57, Self.touchId, 0, Data([0, 0, 0, 0, 0, 0, 0]))
            _ = try? req(d, 0x40, 57, Self.keyboardId, 0, Data(count: 8))
            if registered { for id in [Self.touchId, Self.keyboardId, Self.buttonsId] { _ = try? req(d, 0x40, 55, id, 0, nil) } }
            registered = false
            d.destroy()
            dev = nil
            linkLog("usb control: off")
            setAvailable(false)
        }
    }

    private func setAvailable(_ v: Bool) {
        DispatchQueue.main.async { [self] in
            guard available != v else { return }
            available = v; onAvailability?(v)
        }
    }

    private func send(_ id: UInt16, _ report: [UInt8]) {
        guard let d = dev else { return }
        do { _ = try req(d, 0x40, 57, id, 0, Data(report)) }        // ACCESSORY_SEND_HID_EVENT
        catch {
            linkLog("usb control: lost (\(error))")
            d.destroy(); dev = nil; lastTry = .distantPast
            setAvailable(false)
        }
    }

    // MARK: input

    private var pendingMove: (Double, Double)?
    private let lock = NSLock()

    /// x, y: 0...1 in the phone's natural (portrait) orientation. Moves are coalesced: only the newest queued one is sent.
    func touch(_ down: Bool, _ x: Double, _ y: Double, move: Bool = false) {
        if move {
            lock.lock(); let queued = pendingMove != nil; pendingMove = (x, y); lock.unlock()
            if queued { return }
            q.async { [self] in
                lock.lock(); let p = pendingMove; pendingMove = nil; lock.unlock()
                if let p { send(Self.touchId, Self.touchReport(true, p.0, p.1)) }
            }
            return
        }
        q.async { [self] in
            lock.lock(); pendingMove = nil; lock.unlock()
            send(Self.touchId, Self.touchReport(down, x, y))
        }
    }

    static func touchReport(_ down: Bool, _ x: Double, _ y: Double) -> [UInt8] {
        let xi = UInt16(max(0, min(1, x)) * maxXY), yi = UInt16(max(0, min(1, y)) * maxXY)
        return [down ? 1 : 0, 0, UInt8(xi & 0xFF), UInt8(xi >> 8), UInt8(yi & 0xFF), UInt8(yi >> 8), 1]
    }

    func keyboard(_ modifiers: UInt8, _ keys: [UInt8]) {
        let r = [modifiers, 0] + Array((keys + [0, 0, 0, 0, 0, 0]).prefix(6))
        q.async { [self] in send(Self.keyboardId, r) }
    }

    /// Presses and releases a consumer-page button (Home, Back, app switch).
    func button(_ usage: UInt16) {
        q.async { [self] in
            send(Self.buttonsId, [UInt8(usage & 0xFF), UInt8(usage >> 8)])
            Thread.sleep(forTimeInterval: 0.03)
            send(Self.buttonsId, [0, 0])
        }
    }

    // MARK: USB

    private func req(_ d: IOUSBHostDevice, _ type: UInt8, _ r: UInt8, _ value: UInt16, _ index: UInt16, _ data: Data?, inLen: Int = 0) throws -> Data {
        try Self.req(d, type, r, value, index, data, inLen: inLen)
    }

    static func req(_ d: IOUSBHostDevice, _ type: UInt8, _ r: UInt8, _ value: UInt16, _ index: UInt16, _ data: Data?, inLen: Int = 0) throws -> Data {
        let buf = NSMutableData(data: data ?? Data(count: inLen))
        let rq = IOUSBDeviceRequest(bmRequestType: type, bRequest: r, wValue: value, wIndex: index, wLength: UInt16(buf.length))
        var n = 0
        try d.__send(rq, data: buf, bytesTransferred: &n, completionTimeout: 1)
        return Data(buf.prefix(n))
    }

    /// The first non-Apple USB device that speaks AOA 2 (needed for HID). Opened shared: Ferry's MTP session keeps working.
    static func findPhone(serial: String? = nil) -> IOUSBHostDevice? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let vendor = (IORegistryEntryCreateCFProperty(s, "idVendor" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue ?? 0
            if vendor == 0x05ac { continue }
            if let serial, (IORegistryEntryCreateCFProperty(s, "USB Serial Number" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String) != serial { continue }
            guard let d = try? IOUSBHostDevice(__ioService: s, options: [], queue: nil, interestHandler: nil) else { continue }
            if let v = try? req(d, 0xC0, 51, 0, 0, nil, inLen: 2), v.count == 2, Int(v[0]) | Int(v[1]) << 8 >= 2 { return d }
            d.destroy()
        }
        return nil
    }
}

/// macOS virtual key code → USB HID keyboard usage (US layout positions; Android applies its own layout).
enum HidKeys {
    static let map: [UInt16: UInt8] = [
        0: 0x04, 11: 0x05, 8: 0x06, 2: 0x07, 14: 0x08, 3: 0x09, 5: 0x0A, 4: 0x0B, 34: 0x0C, 38: 0x0D, 40: 0x0E, 37: 0x0F, 46: 0x10,
        45: 0x11, 31: 0x12, 35: 0x13, 12: 0x14, 15: 0x15, 1: 0x16, 17: 0x17, 32: 0x18, 9: 0x19, 13: 0x1A, 7: 0x1B, 16: 0x1C, 6: 0x1D,
        18: 0x1E, 19: 0x1F, 20: 0x20, 21: 0x21, 23: 0x22, 22: 0x23, 26: 0x24, 28: 0x25, 25: 0x26, 29: 0x27,
        36: 0x28, 76: 0x28, 53: 0x29, 51: 0x2A, 48: 0x2B, 49: 0x2C, 27: 0x2D, 24: 0x2E, 33: 0x2F, 30: 0x30, 42: 0x31,
        41: 0x33, 39: 0x34, 50: 0x35, 43: 0x36, 47: 0x37, 44: 0x38, 10: 0x64,
        122: 0x3A, 120: 0x3B, 99: 0x3C, 118: 0x3D, 96: 0x3E, 97: 0x3F, 98: 0x40, 100: 0x41, 101: 0x42, 109: 0x43, 103: 0x44, 111: 0x45,
        117: 0x4C, 115: 0x4A, 119: 0x4D, 116: 0x4B, 121: 0x4E, 123: 0x50, 124: 0x4F, 125: 0x51, 126: 0x52,
    ]
}
