import Foundation
import IOKit
import IOUSBHost
import LinkCore

/// The USB cable channel: switches the phone into Android Open Accessory mode (Ferry's app answers it) and opens
/// the accessory's bulk pipes. No USB debugging needed.
final class UsbAoa {
    static let accessoryPIDs = 0x2D00...0x2D05

    private static func prop<T>(_ s: io_registry_entry_t, _ k: String) -> T? {
        IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
    }
    private static func children(_ s: io_registry_entry_t) -> [io_registry_entry_t] {
        var it: io_iterator_t = 0, out: [io_registry_entry_t] = []
        guard IORegistryEntryGetChildIterator(s, kIOServicePlane, &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let c = IOIteratorNext(it), c != 0 { out.append(c) }
        return out
    }

    /// The phone already in accessory mode: its accessory interface (class FF/FF/00), retained.
    static func findAccessoryInterface() -> io_registry_entry_t? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        while case let d = IOIteratorNext(it), d != 0 {
            defer { IOObjectRelease(d) }
            let v: Int = prop(d, "idVendor") ?? 0, p: Int = prop(d, "idProduct") ?? 0
            guard v == 0x18D1, accessoryPIDs.contains(p) else { continue }
            var found: io_registry_entry_t?
            for k in children(d) {
                let c: Int = prop(k, "bInterfaceClass") ?? -1, sc: Int = prop(k, "bInterfaceSubClass") ?? -1, pr: Int = prop(k, "bInterfaceProtocol") ?? -1
                if found == nil, IOObjectConformsTo(k, "IOUSBHostInterface") != 0, c == 0xFF, sc == 0xFF, pr == 0 { found = k } else { IOObjectRelease(k) }
            }
            if let f = found { return f }
        }
        return nil
    }

    /// Puts the phone back in its normal USB mode (files over MTP) by re-enumerating it: used when Ferry quits.
    /// The cable interface Ferry holds open (closed before a reset, which needs the device free).
    private static let activeLock = NSLock()
    private static weak var active: UsbAoa?

    @discardableResult static func leaveAccessoryMode() -> Bool {
        activeLock.lock(); let a = active; activeLock.unlock()
        if let a { a.close(); Thread.sleep(forTimeInterval: 0.15) }
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(it) }
        var did = false
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let v: Int = prop(s, "idVendor") ?? 0, p: Int = prop(s, "idProduct") ?? 0
            guard v == 0x18D1, accessoryPIDs.contains(p) else { continue }
            do {
                let d = try IOUSBHostDevice(__ioService: s, options: [], queue: nil, interestHandler: nil)
                try d.reset(); d.destroy(); did = true
                linkLog("usb: phone re-enumerated out of accessory mode")
            } catch { linkLog("usb: reset failed: \(error)") }
        }
        return did
    }

    /// Non-Apple USB devices that speak AOA, with their serial numbers (phones in normal mode, not yet switched).
    /// Every USB device as "vid:pid serial [interface classes]" (diagnostics).
    /// A USB-C port with a cable in (power/CC still up) whose USB data link has gone. After the phone re-connects in a
    /// new USB mode, the Mac's controller sometimes shuts the port on a bus error (EOF2 violation) and doesn't bring it
    /// back until the cable is re-plugged. Returns the port's name.
    static func dataLostWithCableIn() -> String? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPortTransportStateUSB2"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        while case let t = IOIteratorNext(it), t != 0 {
            defer { IOObjectRelease(t) }
            if (prop(t, "Active") as Bool?) == true { continue }
            var port: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(t, kIOServicePlane, &port) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(port) }
            if (prop(port, "ConnectionActive") as Bool?) == true { return prop(port, "Description") ?? "USB-C" }
        }
        return nil
    }

    static func describeAll() -> [String] {
        var it: io_iterator_t = 0, out: [String] = []
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let v: Int = prop(s, "idVendor") ?? 0, p: Int = prop(s, "idProduct") ?? 0
            var cls: [String] = []
            for k in children(s) { let c: Int = prop(k, "bInterfaceClass") ?? -1, sc: Int = prop(k, "bInterfaceSubClass") ?? -1; if c >= 0 { cls.append(String(format: "%02x/%02x", c, sc)) }; IOObjectRelease(k) }
            out.append(String(format: "%04x:%04x ", v, p) + ((prop(s, "USB Serial Number") as String?) ?? "-") + " [" + cls.joined(separator: ",") + "]")
        }
        return out
    }

    /// 12-13: a phone is plugged into this Mac (in Ferry's cable mode or as a normal phone): it is next to the Mac.
    static func phoneOnCable() -> Bool {
        if let i = findAccessoryInterface() { IOObjectRelease(i); return true }
        return !candidates().isEmpty
    }

    static func candidates() -> [String] {
        var it: io_iterator_t = 0, out: [String] = []
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let s = IOIteratorNext(it), s != 0 {
            defer { IOObjectRelease(s) }
            let v: Int = prop(s, "idVendor") ?? 0, p: Int = prop(s, "idProduct") ?? 0
            if v == 0x05ac || (v == 0x18D1 && accessoryPIDs.contains(p)) { continue }
            // Only phones: an MTP/PTP or ADB interface (class 6, or vendor FF/42), never keyboards, disks, hubs.
            // A phone sharing its internet over USB (RNDIS or NCM) is Wired Internet's: switching it to the accessory
            // would turn its tethering off.
            var phone = false, sharing = false
            for k in children(s) {
                let c: Int = prop(k, "bInterfaceClass") ?? -1, sc: Int = prop(k, "bInterfaceSubClass") ?? -1
                if c == 6 || (c == 0xFF && sc == 0x42) { phone = true }
                if c == 0xE0 || (c == 2 && (sc == 2 || sc == 0x0D)) { sharing = true }
                IOObjectRelease(k)
            }
            if phone, !sharing, let ser: String = prop(s, "USB Serial Number") { out.append(ser) }
        }
        return out
    }

    /// Asks an AOA-capable phone to re-enumerate as Ferry's accessory. Returns false if no phone answered.
    static func switchPhone(serial: String) -> Bool {
        guard let d = UsbHid.findPhone(serial: serial) else { return false }
        defer { d.destroy() }
        let strings = ["Ferry", "FerryLink", "Ferry Mac link", "1", "https://github.com/ferry-mtp", "ferry"]
        do {
            for (i, s) in strings.enumerated() { _ = try UsbHid.req(d, 0x40, 52, 0, UInt16(i), (s + "\0").data(using: .utf8)) }
            _ = try UsbHid.req(d, 0x40, 53, 0, 0, nil)     // ACCESSORY_START
            return true
        } catch { linkLog("usb: switch failed: \(error)"); return false }
    }

    let iface: IOUSBHostInterface
    let pipeIn: IOUSBHostPipe
    let pipeOut: IOUSBHostPipe
    private let readBuf: NSMutableData
    private(set) var packet = 512
    /// The phone's USB serial number (stays the same in accessory mode): how Ferry recognises the paired phone.
    let serial: String

    init(_ service: io_registry_entry_t) throws {
        defer { IOObjectRelease(service) }
        var parent: io_registry_entry_t = 0
        IORegistryEntryGetParentEntry(service, kIOServicePlane, &parent)
        serial = Self.prop(parent, "USB Serial Number") ?? ""
        if parent != 0 { IOObjectRelease(parent) }
        iface = try IOUSBHostInterface(__ioService: service, options: [], queue: nil, interestHandler: nil)
        var inAddr = 0, outAddr = 0
        var cur = UnsafeRawPointer(iface.interfaceDescriptor).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        while let ep = IOUSBGetNextEndpointDescriptor(iface.configurationDescriptor, iface.interfaceDescriptor, cur) {
            if IOUSBGetEndpointType(ep) == 2 {
                if IOUSBGetEndpointDirection(ep) == 1 { inAddr = Int(IOUSBGetEndpointAddress(ep)) | 0x80 } else { outAddr = Int(IOUSBGetEndpointAddress(ep)); packet = max(Int(ep.pointee.wMaxPacketSize & 0x7FF), 64) }
            }
            cur = UnsafeRawPointer(ep).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        }
        guard inAddr != 0, outAddr != 0 else { iface.destroy(); throw NSError(domain: "usb", code: 1, userInfo: [NSLocalizedDescriptionKey: "no bulk endpoints"]) }
        pipeIn = try iface.copyPipe(withAddress: inAddr)
        pipeOut = try iface.copyPipe(withAddress: outAddr)
        // Big enough for the largest frame (2 MiB + header): the phone ends every frame with a short packet, so one read
        // returns one whole frame instead of 64 KB pieces with a gap between each.
        let cap = (2 << 20) + (1 << 16)
        readBuf = (try? iface.ioData(withCapacity: cap)) ?? NSMutableData(length: cap)!
        Self.activeLock.lock(); Self.active = self; Self.activeLock.unlock()
    }

    private var closed = false
    func close() {
        Self.activeLock.lock(); defer { Self.activeLock.unlock() }
        guard !closed else { return }
        closed = true
        iface.destroy()
    }

    func write(_ d: Data, timeout: TimeInterval = 5) throws {
        let buf = NSMutableData(data: d); var n = 0
        try pipeOut.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: timeout)
    }
    /// One bulk read (up to 64 KB). timeout 0 = wait forever.
    func read(timeout: TimeInterval) throws -> Data {
        var n = 0
        try pipeIn.__sendIORequest(with: readBuf, bytesTransferred: &n, completionTimeout: timeout)
        return Data(bytes: readBuf.bytes, count: n)
    }

    /// Test: switch if needed, open, echo 1 MB, report speed.
    static func spike() {
        var svc = findAccessoryInterface()
        if svc == nil {
            linkLog("usb spike: switching phone to accessory mode: \(switchPhone(serial: candidates().first ?? ""))")
            for _ in 0..<40 where svc == nil { Thread.sleep(forTimeInterval: 0.25); svc = findAccessoryInterface() }
        }
        guard let s = svc else { linkLog("usb spike: no accessory interface"); return }
        do {
            let u = try UsbAoa(s)
            defer { u.close() }
            let hello = "ferry-hello".data(using: .utf8)!
            try u.write(hello)
            let back = try u.read(timeout: 5)
            linkLog("usb spike: echo \(String(data: back, encoding: .utf8) ?? "?")")
            let chunk = Data((0..<65536).map { UInt8($0 & 0xFF) })
            let t0 = Date(); var got = 0
            let total = 16 * chunk.count
            let rd = DispatchQueue(label: "usb.rd")
            let done = DispatchSemaphore(value: 0)
            rd.async { while got < total { if let d = try? u.read(timeout: 5) { got += d.count } else { break } }; done.signal() }
            for _ in 0..<16 { try u.write(chunk) }
            _ = done.wait(timeout: .now() + 20)
            let dt = Date().timeIntervalSince(t0)
            linkLog(String(format: "usb spike: echoed %d of %d bytes in %.3f s (%.1f MB/s each way)", got, total, dt, Double(got) / dt / 1e6))
            let t1 = Date(); try u.write(hello); _ = try u.read(timeout: 5)
            linkLog(String(format: "usb spike: round trip %.2f ms", Date().timeIntervalSince(t1) * 1000))
        } catch { linkLog("usb spike: \(error)") }
    }
}

/// The link session's byte pipe over the USB cable.
final class UsbTransport: LinkTransport {
    let usb: UsbAoa
    init(_ u: UsbAoa) { usb = u }
    var kind: String { "usb" }
    var host: String? { nil }
    private var queue: DispatchQueue!
    private var buf = Data()
    private var want: (n: Int, cb: (Data?, String?) -> Void)?
    private var failure: String?
    private var onFail: ((String) -> Void)?
    private let writer = DispatchQueue(label: "ferry.usb.write")
    private var cancelled = false

    func start(queue: DispatchQueue, onFail: @escaping (String) -> Void) {
        self.queue = queue; self.onFail = onFail
        // Tell a phone-side reader left over from an earlier opening to stop; a fresh one skips this.
        writer.async { [self] in try? usb.write(Data(count: 4), timeout: 2) }
        let t = Thread { [self] in
            while !cancelled {
                do {
                    let d = try usb.read(timeout: 0)
                    if d.isEmpty { continue }
                    queue.async { self.buf.append(d); self.serve() }
                } catch {
                    queue.async { self.fail("usb read: \(error.localizedDescription)") }
                    return
                }
            }
        }
        t.name = "ferry-usb-read"; t.qualityOfService = .userInteractive; t.start()
    }

    private func fail(_ why: String) {
        guard failure == nil else { return }
        failure = why; serve(); onFail?(why)
    }

    private func serve() {
        guard let w = want else { return }
        if buf.count >= w.n {
            want = nil
            let d = buf.prefix(w.n); buf = buf.count == w.n ? Data() : Data(buf.dropFirst(w.n))
            w.cb(Data(d), nil)
        } else if let f = failure { want = nil; w.cb(nil, f) }
    }

    func receive(exactly n: Int, _ cb: @escaping (Data?, String?) -> Void) {
        want = (n, cb); serve()
    }

    /// The phone's old session can be stuck halfway through a frame (the Mac app died mid-transfer), where it takes our
    /// zero-length "reopened" frame as part of that frame's body and waits forever. Zeros longer than the largest frame
    /// finish whatever it is reading; the result fails its authentication, so that session ends and the phone opens the
    /// cable afresh (a burst of zero frames to a fresh reader costs one repeated hello).
    func endStalePeer() {
        writer.async { [self] in
            let z = Data(count: 16384)
            for i in 0..<129 {
                do { try usb.write(z, timeout: 3) } catch { linkLog("usb: clearing stopped after \(i * 16) KB: \(error.localizedDescription)"); return }
            }
            linkLog("usb: clearing sent in full")
        }
    }

    func send(_ d: Data, done: @escaping (String?) -> Void) {
        writer.async { [self] in
            do {
                // A transfer that is a whole number of packets has no short packet to end it on the phone: split it.
                if d.count % usb.packet == 0 { try usb.write(d.prefix(d.count - 1), timeout: 15); try usb.write(d.suffix(1), timeout: 15) }
                else { try usb.write(d, timeout: 15) }
                done(nil)
            } catch { done("usb write: \(error.localizedDescription)") }
        }
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        usb.close()
    }
}
