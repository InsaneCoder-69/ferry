// Milestone 0 feasibility probe: can a normal, unprivileged Mac app get an Android phone's
// MTP interface away from macOS's camera service and talk MTP to it?
//
// Reads ONLY the phone's identity (GetDeviceInfo) and storage IDs. No files, folders or photos.
// Always hands the phone back to macOS when it finishes, including on errors.
//
// Build: swiftc -O -framework IOUSBHost probes/Seize.swift -o seize      Run: ./seize [-v]
import Foundation
import IOKit
import IOUSBHost
setvbuf(stdout, nil, _IONBF, 0)
let verbose = CommandLine.arguments.contains("-v")

func prop<T>(_ s: io_registry_entry_t, _ key: String) -> T? {
    IORegistryEntryCreateCFProperty(s, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
}
func children(_ s: io_registry_entry_t) -> [io_registry_entry_t] {
    var it: io_iterator_t = 0; var out: [io_registry_entry_t] = []
    IORegistryEntryGetChildIterator(s, kIOServicePlane, &it)
    while case let c = IOIteratorNext(it), c != 0 { out.append(c) }
    return out
}
func owner(_ s: io_registry_entry_t) -> String {
    let who = children(s).compactMap { prop($0, "IOUserClientCreator") as String? }
    return who.isEmpty ? "nobody" : who.joined(separator: ", ")
}
func isMTP(_ s: io_registry_entry_t) -> Bool {
    guard IOObjectConformsTo(s, "IOUSBHostInterface") != 0 else { return false }
    let cls: Int = prop(s, "bInterfaceClass") ?? -1, sub: Int = prop(s, "bInterfaceSubClass") ?? -1
    let name: String = prop(s, "kUSBString") ?? prop(s, "USB Interface Name") ?? ""
    return (cls == 6 && sub == 1) || name.uppercased() == "MTP"
}
let t0 = Date()
func ms() -> Int { Int(Date().timeIntervalSince(t0) * 1000) }

// ---------- 1. find the phone (walk devices, so unannounced interfaces are found too) ----------
var devIt: io_iterator_t = 0
IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &devIt)
var found: (dev: io_registry_entry_t, iface: io_registry_entry_t)?
while case let d = IOIteratorNext(devIt), d != 0, found == nil {
    if let i = children(d).first(where: isMTP) { found = (d, i) }
}
guard let (devSvc, firstIface) = found else {
    print("No MTP interface found. Unlock the phone and choose \"File transfer\" in its USB notification.")
    exit(1)
}
let product: String = prop(devSvc, "USB Product Name") ?? "?"
let vid: Int = prop(devSvc, "idVendor") ?? 0, pid: Int = prop(devSvc, "idProduct") ?? 0
print(String(format: "phone: %@ (%04x:%04x)", product, vid, pid))
print("interface owner before: \(owner(firstIface))")

// ---------- 2. get exclusive access ----------
var heldDevice: IOUSBHostDevice?
var iface: IOUSBHostInterface?
func handBack() {
    iface?.destroy(); iface = nil
    if let d = heldDevice {   // re-select the configuration WITH matching, so macOS sees the phone normally again
        try? d.__configure(withValue: 0, matchInterfaces: false)
        try? d.__configure(withValue: 1, matchInterfaces: true)
        d.destroy(); heldDevice = nil
    }
}
func fail(_ msg: String, _ code: Int32) -> Never { print(msg); handBack(); print("phone handed back to macOS."); exit(code) }

// Strategy A: if nobody owns it, or the owner honours the seize request, just open it.
iface = try? IOUSBHostInterface(__ioService: firstIface, options: [.deviceSeize], queue: nil, interestHandler: nil)
if iface != nil { print("A) interface opened directly at \(ms()) ms") }

// Strategy B: own the device, then re-select its configuration without announcing the new interface.
// The old interface (and ptpcamerad's hold on it) is torn down; the new one is invisible to ptpcamerad.
if iface == nil && !CommandLine.arguments.contains("-b") { fail("A) open refused (owner: \(owner(firstIface))). Strategy B is opt-in (-b): it stops AOSP's MTP server.", 2) }
if iface == nil {
    print("A) seize refused (owner: \(owner(firstIface))); trying B")
    do {
        heldDevice = try IOUSBHostDevice(__ioService: devSvc, options: [.deviceSeize], queue: nil, interestHandler: nil)
        try heldDevice!.__configure(withValue: 0, matchInterfaces: false)
        try heldDevice!.__configure(withValue: 1, matchInterfaces: false)
    } catch { fail("B) device seize/configure failed: \(error)", 2) }
    for _ in 0..<40 where iface == nil {
        if let c = children(devSvc).first(where: isMTP) {
            iface = try? IOUSBHostInterface(__ioService: c, options: [], queue: nil, interestHandler: nil)
        }
        if iface == nil { Thread.sleep(forTimeInterval: 0.1) }
    }
    guard iface != nil else { fail("B) new interface never became available", 2) }
    print("B) fresh interface opened at \(ms()) ms; other owners: none")
}
let I = iface!

// ---------- 3. endpoints ----------
var bulkIn = 0, bulkOut = 0
var cur = UnsafeRawPointer(I.interfaceDescriptor).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
while let ep = IOUSBGetNextEndpointDescriptor(I.configurationDescriptor, I.interfaceDescriptor, cur) {
    if IOUSBGetEndpointType(ep) == 2 {
        if IOUSBGetEndpointDirection(ep) == 1 { bulkIn = Int(IOUSBGetEndpointAddress(ep)) | 0x80 } else { bulkOut = Int(IOUSBGetEndpointAddress(ep)) }
    }
    cur = UnsafeRawPointer(ep).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
}
guard let pin = try? I.copyPipe(withAddress: bulkIn), let pout = try? I.copyPipe(withAddress: bulkOut) else { fail("could not open pipes", 3) }

// ---------- 4. wait until the phone's MTP service is ready (it restarts after a re-configure) ----------
let ifnum = UInt16(I.interfaceDescriptor.pointee.bInterfaceNumber)
func deviceStatus() -> UInt16? {   // PTP-over-USB class request GetDeviceStatus (0x67)
    let r = IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 0x67, wValue: 0, wIndex: ifnum, wLength: 64)
    let buf = NSMutableData(length: 64)!; var n = 0
    guard (try? I.__send(r, data: buf, bytesTransferred: &n, completionTimeout: 1)) != nil, n >= 4 else { return nil }
    let b = buf.bytes.assumingMemoryBound(to: UInt8.self)
    return UInt16(b[2]) | UInt16(b[3]) << 8
}
func rawStatus() -> String {
    let r = IOUSBDeviceRequest(bmRequestType: 0xA1, bRequest: 0x67, wValue: 0, wIndex: ifnum, wLength: 64)
    let buf = NSMutableData(length: 64)!; var n = 0
    do { try I.__send(r, data: buf, bytesTransferred: &n, completionTimeout: 1) } catch { return "error \((error as NSError).code)" }
    return (0..<n).map { String(format: "%02x", buf.bytes.load(fromByteOffset: $0, as: UInt8.self)) }.joined(separator: " ")
}
print("GetDeviceStatus raw: \(rawStatus())")
// drain anything the phone already queued on bulk-IN (e.g. a response from an earlier, aborted run)
do { let b = NSMutableData(length: 1 << 16)!; var g = 0
     try pin.__sendIORequest(with: b, bytesTransferred: &g, completionTimeout: 0.5)
     print("drained \(g) stale bytes from bulk-IN") } catch { print("bulk-IN empty (\((error as NSError).code))") }
if CommandLine.arguments.contains("-reset") {
    let rr = IOUSBDeviceRequest(bmRequestType: 0x21, bRequest: 0x66, wValue: 0, wIndex: ifnum, wLength: 0); var n0 = 0
    do { try I.__send(rr, data: nil, bytesTransferred: &n0, completionTimeout: 2); print("Device Reset (0x66) sent") } catch { print("Device Reset failed: \(error)") }
    print("GetDeviceStatus raw after reset: \(rawStatus())")
}
var ready = false
for _ in 0..<40 where !ready {
    if deviceStatus() == 0x2001 { ready = true } else { Thread.sleep(forTimeInterval: 0.5) }
}
print(ready ? "phone MTP service ready at \(ms()) ms" : "phone did not report ready within 20 s; trying anyway")

// ---------- 5. minimal MTP: OpenSession, GetDeviceInfo, GetStorageIDs, CloseSession ----------
var txid: UInt32 = 0
func le(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
func le(_ v: UInt16) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
func u16(_ d: Data, _ o: Int) -> UInt16 { UInt16(d[d.startIndex + o]) | UInt16(d[d.startIndex + o + 1]) << 8 }
func u32(_ d: Data, _ o: Int) -> UInt32 { UInt32(u16(d, o)) | UInt32(u16(d, o + 2)) << 16 }

func transact(_ code: UInt16, _ params: [UInt32] = []) throws -> (data: Data, rc: UInt16) {
    txid += 1
    var cmd = le(UInt32(12 + 4 * params.count)) + le(UInt16(1)) + le(code) + le(txid)
    params.forEach { cmd += le($0) }
    if verbose { print(String(format: "  -> 0x%04x", code)) }
    var n = 0
    try pout.__sendIORequest(with: NSMutableData(bytes: cmd, length: cmd.count), bytesTransferred: &n, completionTimeout: 5)
    var payload = Data()
    while true {
        let buf = NSMutableData(length: 1 << 20)!; var got = 0
        try pin.__sendIORequest(with: buf, bytesTransferred: &got, completionTimeout: 10)
        var d = Data(bytes: buf.bytes, count: got)
        guard d.count >= 12 else { continue }
        let total = Int(u32(d, 0))
        switch u16(d, 4) {
        case 2:
            while d.count < total {
                let b2 = NSMutableData(length: 1 << 20)!; var g2 = 0
                try pin.__sendIORequest(with: b2, bytesTransferred: &g2, completionTimeout: 10)
                d.append(Data(bytes: b2.bytes, count: g2))
            }
            payload = d.subdata(in: 12..<total)
        case 3: return (payload, u16(d, 6))
        default: continue
        }
    }
}
func str(_ d: Data, _ o: inout Int) -> String {
    let n = Int(d[d.startIndex + o]); o += 1
    var u: [UInt16] = []; for _ in 0..<n { u.append(u16(d, o)); o += 2 }
    return String(decoding: u.filter { $0 != 0 }, as: UTF16.self)
}
func arr(_ d: Data, _ o: inout Int) -> [UInt16] {
    let n = Int(u32(d, o)); o += 4; var a: [UInt16] = []
    for _ in 0..<n { a.append(u16(d, o)); o += 2 }; return a
}

do {
    let ts = Date()
    let open = try transact(0x1002, [1])
    print(String(format: "OpenSession -> 0x%04x%@ (%d ms)", open.rc, open.rc == 0x2001 ? " OK" : "", Int(Date().timeIntervalSince(ts) * 1000)))
    let t2 = Date()
    let (info, rc) = try transact(0x1001)
    guard rc == 0x2001 else { fail(String(format: "GetDeviceInfo -> 0x%04x", rc), 4) }
    var o = 8
    let ext = str(info, &o); o += 2
    let ops = arr(info, &o); for _ in 0..<4 { _ = arr(info, &o) }
    let maker = str(info, &o), model = str(info, &o), version = str(info, &o)
    print("GetDeviceInfo OK (\(info.count) bytes, \(Int(Date().timeIntervalSince(t2) * 1000)) ms)")
    print("  device:     \(maker) \(model), MTP version \(version)")
    print("  extensions: \(ext)")
    print("  operations: \(ops.count) supported")
    let names: [(UInt16, String)] = [(0x9805, "GetObjectPropList (fast folder listing)"), (0x95C1, "GetPartialObject64 (>4 GB, resume)"),
        (0x95C2, "SendPartialObject (resumable upload)"), (0x95C3, "TruncateObject"), (0x95C4, "BeginEditObject"),
        (0x95C5, "EndEditObject"), (0x101B, "GetPartialObject"), (0x1019, "MoveObject"), (0x101A, "CopyObject")]
    for (k, v) in names { print(String(format: "    %@ 0x%04x %@", ops.contains(k) ? "yes" : " no", k, v)) }
    let (sid, _) = try transact(0x1004)
    let count = Int(u32(sid, 0))
    print("  storages:   \(count)\(count == 0 ? "  (none: phone locked?)" : "")")
    _ = try? transact(0x1003)
    print("CloseSession sent")
} catch {
    fail("MTP transaction failed at \(ms()) ms: \(error)", 5)
}
handBack()
print("done at \(ms()) ms; phone handed back to macOS.")
