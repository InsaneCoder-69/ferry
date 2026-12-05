// Transfer speed test. Touches ONLY objects it creates itself:
//   1. creates a folder "MTP-speed-test-<time>" at the root of the first storage
//   2. uploads a file of random bytes into it (SendObjectInfo + SendObject)
//   3. downloads it back (GetObject, then GetPartialObject64) and checks it byte-for-byte
//   4. uploads + downloads a batch of small random files (per-file overhead)
//   5. deletes everything it created, then confirms the handles are gone
// It never lists folders and never reads any object it did not create.
//
// Build: swiftc -O -framework IOUSBHost probes/Bench.swift -o bench
// Run:   ./bench [sizeMiB=256] [smallFiles=50] [chunkKiB=4096] [depth=4]
import Foundation
import IOKit
import IOUSBHost
setvbuf(stdout, nil, _IONBF, 0)

let args = CommandLine.arguments.dropFirst().compactMap { Int($0) }
let sizeMiB = args.count > 0 ? args[0] : 256
let smallCount = args.count > 1 ? args[1] : 50
let chunk = (args.count > 2 ? args[2] : 4096) * 1024
let depth = args.count > 3 ? args[3] : 4

func prop<T>(_ s: io_registry_entry_t, _ k: String) -> T? {
    IORegistryEntryCreateCFProperty(s, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
}
func children(_ s: io_registry_entry_t) -> [io_registry_entry_t] {
    var it: io_iterator_t = 0; var out: [io_registry_entry_t] = []
    IORegistryEntryGetChildIterator(s, kIOServicePlane, &it)
    while case let c = IOIteratorNext(it), c != 0 { out.append(c) }
    return out
}
func isMTP(_ s: io_registry_entry_t) -> Bool {
    guard IOObjectConformsTo(s, "IOUSBHostInterface") != 0 else { return false }
    let c: Int = prop(s, "bInterfaceClass") ?? -1, sc: Int = prop(s, "bInterfaceSubClass") ?? -1
    return (c == 6 && sc == 1) || ((prop(s, "kUSBString") as String?)?.uppercased() == "MTP")
}

// ---------- open ----------
var devIt: io_iterator_t = 0
IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &devIt)
var ifSvc: io_registry_entry_t = 0
while case let d = IOIteratorNext(devIt), d != 0, ifSvc == 0 { if let i = children(d).first(where: isMTP) { ifSvc = i } }
guard ifSvc != 0 else { print("no MTP phone found"); exit(1) }
guard let I = try? IOUSBHostInterface(__ioService: ifSvc, options: [.deviceSeize], queue: nil, interestHandler: nil) else {
    print("could not open the phone (another app such as Photos may hold it)"); exit(2)
}
var bulkIn = 0, bulkOut = 0, maxPacket = 512
var cur = UnsafeRawPointer(I.interfaceDescriptor).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
while let ep = IOUSBGetNextEndpointDescriptor(I.configurationDescriptor, I.interfaceDescriptor, cur) {
    if IOUSBGetEndpointType(ep) == 2 {
        if IOUSBGetEndpointDirection(ep) == 1 { bulkIn = Int(IOUSBGetEndpointAddress(ep)) | 0x80 } else { bulkOut = Int(IOUSBGetEndpointAddress(ep)) }
        maxPacket = Int(ep.pointee.wMaxPacketSize)
    }
    cur = UnsafeRawPointer(ep).assumingMemoryBound(to: IOUSBDescriptorHeader.self)
}
// DMA-friendly buffers from the USB stack (recommended by IOUSBHostPipe.h for performance)
func iobuf(_ n: Int) -> NSMutableData {
    (try? I.ioData(withCapacity: n)) ?? NSMutableData(length: n)!   // fixed length = capacity
}
let pin = try I.copyPipe(withAddress: bulkIn), pout = try I.copyPipe(withAddress: bulkOut)
// reusable buffer pools: no allocation per request
let firstRead = iobuf(chunk)
let readRing = (0..<depth).map { _ in iobuf(chunk) }
let writeRing = (0..<depth).map { _ in iobuf(chunk) }

// ---------- MTP plumbing ----------
var txid: UInt32 = 0
func le32(_ v: UInt32) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
func le16(_ v: UInt16) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
func le64(_ v: UInt64) -> [UInt8] { withUnsafeBytes(of: v.littleEndian, Array.init) }
func u16(_ p: UnsafeRawPointer, _ o: Int) -> UInt16 { UInt16(p.load(fromByteOffset: o, as: UInt8.self)) | UInt16(p.load(fromByteOffset: o + 1, as: UInt8.self)) << 8 }
func u32(_ p: UnsafeRawPointer, _ o: Int) -> UInt32 { UInt32(u16(p, o)) | UInt32(u16(p, o + 2)) << 16 }
func u64(_ p: UnsafeRawPointer, _ o: Int) -> UInt64 { UInt64(u32(p, o)) | UInt64(u32(p, o + 4)) << 32 }
func ptpString(_ s: String) -> [UInt8] {
    let u = Array(s.utf16) + [0]; var out: [UInt8] = [UInt8(u.count)]
    u.forEach { out += le16($0) }; return out
}
struct MTPError: Error { let what: String }

func sendCommand(_ code: UInt16, _ params: [UInt32]) throws {
    txid += 1
    var c = le32(UInt32(12 + 4 * params.count)) + le16(1) + le16(code) + le32(txid)
    params.forEach { c += le32($0) }
    var n = 0
    try pout.__sendIORequest(with: NSMutableData(bytes: c, length: c.count), bytesTransferred: &n, completionTimeout: 5)
}
/// Reads one container. If it is data, streams the payload to `sink` and returns nil; if response, returns (code, params).
func readPhase(_ sink: ((UnsafeRawPointer, Int) -> Void)?) throws -> (UInt16, [UInt32])? {
    let buf = firstRead; var got = 0
    repeat { try pin.__sendIORequest(with: buf, bytesTransferred: &got, completionTimeout: 30) } while got == 0   // skip a zero-length packet
    let p = UnsafeRawPointer(buf.bytes)
    guard got >= 12 else { throw MTPError(what: "short container (\(got) bytes)") }
    let total = Int(u32(p, 0)), type = u16(p, 4)
    if type == 3 {
        var ps: [UInt32] = []; var o = 12
        while o + 4 <= min(total, got) { ps.append(u32(p, o)); o += 4 }
        return (u16(p, 6), ps)
    }
    guard type == 2 else { throw MTPError(what: "unexpected container type \(type)") }
    sink?(p + 12, got - 12)
    // 0xFFFFFFFF = length unknown (>4 GB): read until a short packet
    var remaining = total == 0xFFFF_FFFF ? Int.max : total - got
    var lastWasShort = got % maxPacket != 0
    while remaining > 0 && !(total == 0xFFFF_FFFF && lastWasShort) {
        // keep `depth` requests in flight so the bus never idles between them
        let n = depth
        var bufs: [NSMutableData] = []; var results = [Int](repeating: -1, count: n); var errs: [Error?] = Array(repeating: nil, count: n)
        let group = DispatchGroup()
        for k in 0..<n {
            let want = min(chunk, remaining == Int.max ? chunk : max(remaining - k * chunk, 0))
            if want <= 0 { break }
            let b = readRing[k]; bufs.append(b); group.enter()
            try pin.enqueueIORequest(with: b, completionTimeout: 30) { status, transferred in
                if status != kIOReturnSuccess { errs[k] = MTPError(what: String(format: "read status 0x%08x", status)) }
                results[k] = transferred; group.leave()
            }
        }
        group.wait()
        for (k, b) in bufs.enumerated() {
            if let e = errs[k] { throw e }
            let t = results[k]; sink?(b.bytes, t)
            if remaining != Int.max { remaining -= t }
            lastWasShort = t % maxPacket != 0 || t < min(b.length, chunk)
            if lastWasShort { remaining = remaining == Int.max ? 0 : remaining; break }
        }
        if total == 0xFFFF_FFFF && lastWasShort { break }
    }
    return nil
}
@discardableResult
func transact(_ code: UInt16, _ params: [UInt32] = [], dataIn sink: ((UnsafeRawPointer, Int) -> Void)? = nil,
              dataOut: Data? = nil) throws -> [UInt32] {
    try sendCommand(code, params)
    if let out = dataOut {   // host -> phone data phase: header + payload in large transfers
        let hdr = le32(UInt32(12 + out.count)) + le16(2) + le16(code) + le32(txid)
        var whole = Data(hdr); whole.append(out)
        try sendBulk(whole)
    }
    while true {
        if let (rc, ps) = try readPhase(sink) {
            guard rc == 0x2001 else { throw MTPError(what: String(format: "op 0x%04x -> 0x%04x", code, rc)) }
            return ps
        }
    }
}
func sendBulk(_ d: Data) throws {
    var off = 0
    while off < d.count {
        var pending: [NSMutableData] = []; var errs: [Error?] = Array(repeating: nil, count: depth)
        let group = DispatchGroup()
        for k in 0..<depth where off < d.count {
            let n = min(chunk, d.count - off)
            let b = n == chunk ? writeRing[k] : NSMutableData(length: n)!
            d.withUnsafeBytes { _ = memcpy(b.mutableBytes, $0.baseAddress! + off, n) }
            pending.append(b); off += n; group.enter()
            try pout.enqueueIORequest(with: b, completionTimeout: 30) { status, _ in
                if status != kIOReturnSuccess { errs[k] = MTPError(what: String(format: "write status 0x%08x", status)) }
                group.leave()
            }
        }
        group.wait()
        if let e = errs.compactMap({ $0 }).first { throw e }
    }
    if d.count % maxPacket == 0 {   // zero-length packet ends a transfer that is an exact multiple of the packet size
        var z = 0; try pout.__sendIORequest(with: NSMutableData(length: 0), bytesTransferred: &z, completionTimeout: 5)
    }
}
func objectInfo(storage: UInt32, parent: UInt32, name: String, format: UInt16, size: UInt32) -> Data {
    var d: [UInt8] = le32(storage) + le16(format) + le16(0) + le32(size)
    d += le16(0) + le32(0) + le32(0) + le32(0) + le32(0) + le32(0) + le32(0)   // thumb fmt/size/w/h, image w/h/depth
    d += le32(parent) + le16(format == 0x3001 ? 1 : 0) + le32(0) + le32(0)     // parent, association type/desc, seq
    d += ptpString(name) + [0] + [0] + [0]                                       // filename, capture date, mod date, keywords
    return Data(d)
}

// ---------- run ----------
var created: [UInt32] = []     // everything we make, deleted at the end no matter what
func cleanup() {
    for h in created.reversed() {
        do { try transact(0x100B, [h, 0]); print(String(format: "  deleted our object 0x%08x", h)) }
        catch { print(String(format: "  delete 0x%08x failed: %@", h, "\(error)")) }
    }
    // confirm: GetObjectInfo on each handle must now fail
    for h in created {
        if (try? transact(0x1008, [h])) != nil { print(String(format: "  WARNING: object 0x%08x still exists", h)) }
    }
    print(created.isEmpty ? "  nothing to clean up" : "  confirmed: all \(created.count) test objects are gone")
    _ = try? transact(0x1003); I.destroy()
}
func mbps(_ bytes: Int, _ t: TimeInterval) -> String { String(format: "%.1f MB/s", Double(bytes) / t / 1_000_000) }

// drain a reply an earlier, interrupted run left on bulk-IN; until it is read the phone will not accept commands
for _ in 0..<8 {
    var g = 0
    guard (try? pin.__sendIORequest(with: firstRead, bytesTransferred: &g, completionTimeout: 0.3)) != nil else { break }
    print("drained \(g) stale bytes left by an earlier run")
}
do {
    do { try transact(0x1002, [1]) }
    catch let e as MTPError where e.what.hasSuffix("0x201e") { print("session was already open; continuing") }
    var sidData = Data()
    try transact(0x1004, dataIn: { p, n in sidData.append(Data(bytes: p, count: n)) })
    let sids = sidData.withUnsafeBytes { b in (0..<Int(u32(b.baseAddress!, 0))).map { u32(b.baseAddress!, 4 + 4 * $0) } }
    guard let storage = sids.first else { print("no storage visible: unlock the phone"); cleanup(); exit(3) }
    var si = Data()
    try transact(0x1005, [storage], dataIn: { p, n in si.append(Data(bytes: p, count: n)) })
    let free = si.withUnsafeBytes { u64($0.baseAddress!, 14) }
    print(String(format: "storage 0x%08x: %.1f GB free", storage, Double(free) / 1e9))
    guard free > UInt64(sizeMiB + 64) << 20 else { print("not enough free space for the test"); cleanup(); exit(4) }

    // 1. our own folder at the storage root
    let stamp = Int(Date().timeIntervalSince1970)
    let folderName = "MTP-speed-test-\(stamp)"
    let fps = try transact(0x100C, [storage, 0xFFFF_FFFF], dataOut: objectInfo(storage: storage, parent: 0xFFFF_FFFF, name: folderName, format: 0x3001, size: 0))
    let folder = fps[2]; created.append(folder)
    print(String(format: "created folder %@ (0x%08x)", folderName, folder))

    // 2. upload one big random file
    let size = sizeMiB << 20 + 12345   // odd size so the final packet is short
    var payload = Data(count: size)
    payload.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, size, $0.baseAddress!) }
    var t = Date()
    let ops = try transact(0x100C, [storage, folder], dataOut: objectInfo(storage: storage, parent: folder, name: "random-\(sizeMiB)MiB.bin", format: 0x3000, size: UInt32(size)))
    let fileH = ops[2]; created.insert(fileH, at: created.count)
    try transact(0x100D, dataOut: payload)
    let up = Date().timeIntervalSince(t)
    print("UPLOAD   \(sizeMiB) MiB in \(String(format: "%.2f", up)) s = \(mbps(size, up))")

    // 3a. download with GetObject (one data phase, pipelined reads)
    var back = Data(capacity: size)
    t = Date()
    try transact(0x1009, [fileH], dataIn: { p, n in back.append(Data(bytes: p, count: n)) })
    let down = Date().timeIntervalSince(t)
    print("DOWNLOAD \(sizeMiB) MiB in \(String(format: "%.2f", down)) s = \(mbps(back.count, down))  (GetObject)  verify: \(back == payload ? "identical" : "MISMATCH \(back.count) vs \(size)")")

    // 3b. download with GetPartialObject64 in 32 MiB segments (the resumable path)
    back = Data(capacity: size); t = Date()
    let seg = 32 << 20; var off = 0
    while off < size {
        let len = min(seg, size - off)
        try transact(0x95C1, [fileH, UInt32(off & 0xFFFF_FFFF), UInt32(off >> 32), UInt32(len)], dataIn: { p, n in back.append(Data(bytes: p, count: n)) })
        off += len
    }
    let down2 = Date().timeIntervalSince(t)
    print("DOWNLOAD \(sizeMiB) MiB in \(String(format: "%.2f", down2)) s = \(mbps(back.count, down2))  (GetPartialObject64, 32 MiB segments)  verify: \(back == payload ? "identical" : "MISMATCH")")
    payload = Data(); back = Data()

    // 4. many small files: per-file overhead
    if smallCount > 0 {
        let small = 100 * 1024
        var smallHandles: [UInt32] = []; var blobs: [Data] = []
        t = Date()
        for i in 0..<smallCount {
            var b = Data(count: small + i)
            b.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, small + i, $0.baseAddress!) }
            let r = try transact(0x100C, [storage, folder], dataOut: objectInfo(storage: storage, parent: folder, name: "small-\(i).bin", format: 0x3000, size: UInt32(b.count)))
            created.append(r[2]); smallHandles.append(r[2]); blobs.append(b)
            try transact(0x100D, dataOut: b)
        }
        let su = Date().timeIntervalSince(t)
        t = Date(); var ok = 0
        for (h, b) in zip(smallHandles, blobs) {
            var got = Data(); try transact(0x1009, [h], dataIn: { p, n in got.append(Data(bytes: p, count: n)) })
            if got == b { ok += 1 }
        }
        let sd = Date().timeIntervalSince(t)
        print(String(format: "SMALL    %d × ~100 KB: upload %.2f s (%.0f files/s, %.1f ms/file), download %.2f s (%.0f files/s), verified %d/%d",
                     smallCount, su, Double(smallCount) / su, su * 1000 / Double(smallCount), sd, Double(smallCount) / sd, ok, smallCount))
    }
} catch {
    print("TEST ERROR: \(error)")
}
print("cleanup:")
cleanup()
