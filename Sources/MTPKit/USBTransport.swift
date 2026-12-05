import Foundation
import IOKit
import IOUSBHost

/// MTP over USB using Apple's IOUSBHost framework (macOS 10.15+). No drivers, no entitlements, no root.
public final class USBTransport: MTPTransport {

    /// A phone found on the USB bus.
    public final class Device {
        public let name: String
        public let vendorID: Int
        public let productID: Int
        public let serial: String
        /// Process currently holding the MTP interface, or nil if free.
        public let owner: String?
        /// Stable identity of the USB interface while the phone stays plugged in.
        public let registryID: UInt64
        let interfaceService: io_registry_entry_t
        init(name: String, vendorID: Int, productID: Int, serial: String, owner: String?, interfaceService: io_registry_entry_t) {
            self.name = name; self.vendorID = vendorID; self.productID = productID; self.serial = serial; self.owner = owner
            self.interfaceService = interfaceService
            var id: UInt64 = 0
            IORegistryEntryGetRegistryEntryID(interfaceService, &id)
            registryID = id
        }
        deinit { IOObjectRelease(interfaceService) }
        /// False once the phone is unplugged (the registry entry leaves the service plane).
        public var isPresent: Bool { IORegistryEntryInPlane(interfaceService, kIOServicePlane) != 0 }
    }

    /// Lists every USB device exposing an MTP interface (class 6/1, or an interface named "MTP").
    public static func discover() -> [Device] {
        var out: [Device] = []
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let dev = IOIteratorNext(it), dev != 0 {
            defer { IOObjectRelease(dev) }
            let kids = children(dev)
            let iface = kids.first(where: isMTPInterface)
            for k in kids where k != iface { IOObjectRelease(k) }     // every entry we were handed must be released
            guard let iface else { continue }
            out.append(Device(name: prop(dev, "USB Product Name") ?? prop(dev, "kUSBProductString") ?? "Android device",
                              vendorID: prop(dev, "idVendor") ?? 0, productID: prop(dev, "idProduct") ?? 0,
                              serial: prop(dev, "USB Serial Number") ?? "",
                              owner: owner(of: iface), interfaceService: iface))
        }
        return out
    }

    public let maxPacketSize: Int
    public let transferSize: Int
    let iface: IOUSBHostInterface
    let pipeIn: IOUSBHostPipe
    let pipeOut: IOUSBHostPipe
    let interfaceNumber: UInt16
    let readBuffer: NSMutableData
    let device: Device
    let writeBuffer: NSMutableData

    /// Opens the phone exclusively. If macOS's camera service holds it, this fails with `.deviceBusy`:
    /// it ignores the seize request, and forcing it (re-configuring the device) would stop Android's MTP server.
    public init(_ device: Device, transferSize: Int = 1 << 20) throws {
        do {
            iface = try IOUSBHostInterface(__ioService: device.interfaceService, options: [.deviceSeize], queue: nil, interestHandler: nil)
        } catch {
            if let owner = USBTransport.owner(of: device.interfaceService) { throw MTPError.deviceBusy(owner: owner) }
            throw MTPError.openFailed("\(error.localizedDescription)")
        }
        var inAddr = 0, outAddr = 0, packet = 512
        var cur = UnsafeRawPointer(iface.interfaceDescriptor).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        while let ep = IOUSBGetNextEndpointDescriptor(iface.configurationDescriptor, iface.interfaceDescriptor, cur) {
            if IOUSBGetEndpointType(ep) == 2 {   // bulk
                if IOUSBGetEndpointDirection(ep) == 1 { inAddr = Int(IOUSBGetEndpointAddress(ep)) | 0x80 } else { outAddr = Int(IOUSBGetEndpointAddress(ep)) }
                packet = Int(ep.pointee.wMaxPacketSize & 0x7FF)
            }
            cur = UnsafeRawPointer(ep).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
        }
        self.device = device
        guard inAddr != 0, outAddr != 0 else { iface.destroy(); throw MTPError.openFailed("MTP interface has no bulk endpoints") }
        do {
            pipeIn = try iface.copyPipe(withAddress: inAddr)
            pipeOut = try iface.copyPipe(withAddress: outAddr)
        } catch { iface.destroy(); throw MTPError.openFailed("\(error.localizedDescription)") }
        maxPacketSize = max(packet, 64)
        self.transferSize = max(transferSize / maxPacketSize, 1) * maxPacketSize
        interfaceNumber = UInt16(iface.interfaceDescriptor.pointee.bInterfaceNumber)
        // Buffers mapped by the USB controller: no bounce copies, allocated once.
        readBuffer = (try? iface.ioData(withCapacity: self.transferSize)) ?? NSMutableData(length: self.transferSize)!
        writeBuffer = (try? iface.ioData(withCapacity: self.transferSize)) ?? NSMutableData(length: self.transferSize)!
    }

    deinit { close() }
    private var closed = false
    public func close() {
        if closed { return }
        closed = true
        iface.destroy()
    }

    public func write(_ bytes: UnsafeRawBufferPointer, timeout: TimeInterval) throws {
        let buf: NSMutableData
        if bytes.count == transferSize {
            buf = writeBuffer
            buf.mutableBytes.copyMemory(from: bytes.baseAddress!, byteCount: bytes.count)
        } else if bytes.count == 0 {
            buf = NSMutableData()
        } else {
            buf = NSMutableData(bytes: bytes.baseAddress!, length: bytes.count)
        }
        var n = 0
        do { try pipeOut.__sendIORequest(with: buf, bytesTransferred: &n, completionTimeout: timeout) }
        catch { throw map(error, pipe: pipeOut) }
    }

    @discardableResult
    public func read(timeout: TimeInterval, _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> Int {
        var n = 0
        do { try pipeIn.__sendIORequest(with: readBuffer, bytesTransferred: &n, completionTimeout: timeout) }
        catch { throw map(error, pipe: pipeIn) }
        try body(UnsafeRawBufferPointer(start: readBuffer.bytes, count: n))
        return n
    }

    public func cancel(transaction txid: UInt32) {
        var w = ByteWriter()
        w.u16(0x4001); w.u32(txid)           // PTP-over-USB: Cancel Request data (cancellation code, transaction ID)
        let data = NSMutableData(data: w.data)
        let req = IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x64, wValue: 0, wIndex: interfaceNumber, wLength: UInt16(data.length))
        var n = 0
        try? iface.__send(req, data: data, bytesTransferred: &n, completionTimeout: 2)
    }

    /// PTP-over-USB class request GetDeviceStatus (0x67): the phone's status code plus the raw reply.
    /// After a cancel, AOSP answers 0x201F (transaction cancelled) followed by the endpoints it stalled.
    public func deviceStatus() -> (code: UInt16, raw: [UInt8])? {
        let buf = NSMutableData(length: 64)!
        let req = IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 0x67, wValue: 0, wIndex: interfaceNumber, wLength: 64)
        var n = 0
        guard (try? iface.__send(req, data: buf, bytesTransferred: &n, completionTimeout: 2)) != nil, n >= 4 else { return nil }
        let raw = Array(UnsafeRawBufferPointer(start: buf.bytes, count: n))
        return (UInt16(raw[2]) | UInt16(raw[3]) << 8, raw)
    }

    /// PTP-over-USB class request Device Reset (0x66): asks the phone to drop any open session and
    /// half-finished transaction and return to its idle state. Touches no files.
    @discardableResult
    public func resetDevice() -> Bool {
        let req = IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x66, wValue: 0, wIndex: interfaceNumber, wLength: 0)
        var n = 0
        return (try? iface.__send(req, data: nil, bytesTransferred: &n, completionTimeout: 2)) != nil
    }

    /// Clears a halt on both bulk endpoints (resets data toggles on host and phone).
    public func clearStalls() {
        try? pipeIn.clearStall()
        try? pipeOut.clearStall()
    }

    private func map(_ error: Error, pipe: IOUSBHostPipe) -> MTPError {
        let code = UInt32(truncatingIfNeeded: (error as NSError).code)
        if !device.isPresent { return .disconnected }
        switch code {
        case 0xE000_02D6, 0xE000_4051: return .timeout                      // kIOReturnTimeout, kIOUSBTransactionTimeout
        case 0xE000_02EB: return .usb("transfer aborted")                    // kIOReturnAborted (e.g. a signal hit the I/O thread)
        case 0xE000_404F: try? pipe.clearStall(); return .usb("endpoint stalled")  // kIOUSBPipeStalled
        case 0xE000_02C0: return .disconnected                               // kIOReturnNoDevice
        case 0xE000_02ED: return .usb("phone not responding")                // kIOReturnNotResponding
        default: return .usb(String(format: "0x%08X %@", code, (error as NSError).localizedDescription))
        }
    }

    // MARK: registry helpers
    static func prop<T>(_ s: io_registry_entry_t, _ key: String) -> T? {
        IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
    }
    static func children(_ s: io_registry_entry_t) -> [io_registry_entry_t] {
        var it: io_iterator_t = 0
        var out: [io_registry_entry_t] = []
        guard IORegistryEntryGetChildIterator(s, kIOServicePlane, &it) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(it) }
        while case let c = IOIteratorNext(it), c != 0 { out.append(c) }
        return out
    }
    /// Process holding the interface, or nil if it is free.
    static func owner(of iface: io_registry_entry_t) -> String? {
        let kids = children(iface)
        defer { kids.forEach { IOObjectRelease($0) } }
        let owners = kids.compactMap { prop($0, "IOUserClientCreator") as String? }
        return owners.isEmpty ? nil : owners.joined(separator: ", ")
    }
    static func isMTPInterface(_ s: io_registry_entry_t) -> Bool {
        guard IOObjectConformsTo(s, "IOUSBHostInterface") != 0 else { return false }
        let cls: Int = prop(s, "bInterfaceClass") ?? -1, sub: Int = prop(s, "bInterfaceSubClass") ?? -1
        let name: String = prop(s, "kUSBString") ?? prop(s, "USB Interface Name") ?? ""
        return (cls == 6 && sub == 1) || name.uppercased() == "MTP"
    }
}
