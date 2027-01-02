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

    // Relative mouse, three buttons and a wheel. Android treats it as a real mouse: its own pointer, real clicks.
    static let mouseDesc: [UInt8] = [0x05,0x01,0x09,0x02,0xA1,0x01,0x09,0x01,0xA1,0x00,
        0x05,0x09,0x19,0x01,0x29,0x03,0x15,0x00,0x25,0x01,0x95,0x03,0x75,0x01,0x81,0x02,0x95,0x01,0x75,0x05,0x81,0x03,
        0x05,0x01,0x09,0x30,0x09,0x31,0x09,0x38,0x15,0x81,0x25,0x7F,0x75,0x08,0x95,0x03,0x81,0x06,0xC0,0xC0]
    private var mouseId: UInt16 = 0, mouseSerial: UInt16 = 0
    /// Called on the main thread when the cable stops taking mouse reports mid-use.
    var onMouseLost: (() -> Void)?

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
            if mouseId != 0 {
                _ = try? req(d, 0x40, 57, mouseId, 0, Data([0, 0, 0, 0]))
                _ = try? req(d, 0x40, 55, mouseId, 0, nil)
                mouseId = 0
                DispatchQueue.main.async { self.onMouseLost?() }
            }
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
            if mouseId != 0 { mouseId = 0; DispatchQueue.main.async { self.onMouseLost?() } }
            setAvailable(false)
        }
    }

    // MARK: mouse (the right-edge handoff on the cable)

    /// Plugs a USB mouse into the phone, off the main thread: the 0.3 s Android needs happens while the user is still
    /// pushing at the edge. False when the cable can't do it (no data, or the phone maker turned AOA HID off): the
    /// caller draws its own pointer.
    func mouseStartAsync(_ done: @escaping (Bool) -> Void) {
        q.async { [self] in let ok = startMouse(); DispatchQueue.main.async { done(ok) } }
    }

    private func startMouse() -> Bool {
        do {
            if mouseId != 0 { return true }
            if dev == nil { guard let d = Self.findPhone() else { return false }; dev = d }
            guard let d = dev else { return false }
            mouseSerial = mouseSerial % 12 + 1                 // a fresh id every time (never one the phone may still hold)
            let id = Self.base | (3 + mouseSerial)
            do {
                _ = try req(d, 0x40, 54, id, UInt16(Self.mouseDesc.count), nil)     // ACCESSORY_REGISTER_HID
                _ = try req(d, 0x40, 56, id, 0, Data(Self.mouseDesc))               // ACCESSORY_SET_HID_REPORT_DESC
            } catch {
                linkLog("usb mouse: the phone refused it (\(error))")
                if !registered { d.destroy(); dev = nil }
                return false
            }
            Thread.sleep(forTimeInterval: 0.3)
            mouseId = id
            lock.lock(); mq.removeAll(); mButtons = 0; lock.unlock()
            linkLog("usb mouse: on")
            return true
        }
    }

    /// Unplugs it (buttons released first).
    func mouseStop() {
        lock.lock(); mq.removeAll(); mButtons = 0; lock.unlock()
        q.async { [self] in
            guard mouseId != 0, let d = dev else { mouseId = 0; return }
            _ = try? req(d, 0x40, 57, mouseId, 0, Data([0, 0, 0, 0]))
            _ = try? req(d, 0x40, 55, mouseId, 0, nil)                              // ACCESSORY_UNREGISTER_HID
            mouseId = 0
            linkLog("usb mouse: off")
            if !registered { d.destroy(); dev = nil }
        }
    }

    private var mq: [(dx: Int, dy: Int, wheel: Int, b: UInt8, keep: Bool)] = []
    private var mButtons: UInt8 = 0, mDraining = false

    /// Relative motion (phone pixels before Android's own pointer speed), wheel notches (+ up), buttons (1 left, 2 right).
    /// Motion is merged while the cable is busy; button changes keep their order.
    func mouse(dx: Int = 0, dy: Int = 0, wheel: Int = 0, buttons: UInt8? = nil) {
        lock.lock()
        let b = buttons ?? mButtons
        if let last = mq.last, last.b == b, !last.keep { mq[mq.count - 1] = (last.dx + dx, last.dy + dy, last.wheel + wheel, b, false) }
        else { mq.append((dx, dy, wheel, b, false)) }
        mButtons = b
        let start = !mDraining; mDraining = true
        lock.unlock()
        if start { q.async { [self] in drainMouse() } }
    }

    /// Vertical motion at an even, unhurried pace (16 units every 8 ms, about 2000 a second), so Android's pointer
    /// acceleration is the same every time and Ferry can learn it. Used to put the pointer at a given height.
    func mouseSteady(dy: Int) {
        guard dy != 0 else { return }
        lock.lock()
        var left = dy
        while left != 0 { let c = max(-16, min(16, left)); mq.append((0, c, 0, mButtons, true)); left -= c }
        let start = !mDraining; mDraining = true
        lock.unlock()
        if start { q.async { [self] in drainMouse() } }
    }

    private func drainMouse() {
        while true {
            lock.lock()
            guard !mq.isEmpty, mouseId != 0 else { mq.removeAll(); mDraining = false; lock.unlock(); return }
            var e = mq.removeFirst()
            lock.unlock()
            repeat {
                let x = max(-127, min(127, e.dx)), y = max(-127, min(127, e.dy)), w = max(-127, min(127, e.wheel))
                let t0 = Date()
                send(mouseId, [e.b, UInt8(bitPattern: Int8(x)), UInt8(bitPattern: Int8(y)), UInt8(bitPattern: Int8(w))])
                e.dx -= x; e.dy -= y; e.wheel -= w
                if e.keep { let left = 0.008 - Date().timeIntervalSince(t0); if left > 0 { Thread.sleep(forTimeInterval: left) } }
            } while (e.dx != 0 || e.dy != 0 || e.wheel != 0) && mouseId != 0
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
            // Skip clearly non-phone USB classes (hub, HID, storage, audio, printer, video, smartcard) before poking with AOA vendor request 51.
            let devClass = (IORegistryEntryCreateCFProperty(s, "bDeviceClass" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber)?.intValue ?? 0
            if [0x01, 0x03, 0x07, 0x08, 0x09, 0x0B, 0x0E].contains(devClass) { continue }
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
