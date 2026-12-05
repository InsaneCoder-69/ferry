import Foundation
import MTPKit

/// An in-memory Android phone speaking MTP at the USB-transfer level, modelled on AOSP's MtpServer:
/// short-packet / zero-length-packet rules, 0xFFFFFFFF lengths for big objects, GetObjectPropList with
/// AOSP's depth semantics (the folder itself is included), and the Android 0x95Cx extensions.
/// Anything the host does wrong is recorded in `violations`.
public final class FakePhone: MTPTransport {
    public let maxPacketSize = 512
    public let transferSize: Int
    public var supportsPropList = true
    public var supportsPartial64 = true
    public var supportsEdit = true
    public var editing = Set<UInt32>()
    public var editsCommitted = 0
    /// Objects at least this large are reported with size 0xFFFFFFFF and sent with an unknown length.
    public var largeThreshold: UInt64 = 0xFFFF_FFFF
    public var violations: [String] = []
    public var cancels: [UInt32] = []

    public struct Obj {
        public var storage: UInt32; public var parent: UInt32; public var name: String; public var folder: Bool; public var data: Data; public var modified: String
        public init(storage: UInt32, parent: UInt32, name: String, folder: Bool, data: Data, modified: String) {
            self.storage = storage; self.parent = parent; self.name = name; self.folder = folder; self.data = data; self.modified = modified
        }
    }
    public var objects: [UInt32: Obj] = [:]
    public var nextHandle: UInt32 = 0x10
    public let storageID: UInt32 = 0x0001_0001
    public var sessionOpen = false
    /// How many times a client listed the top of a storage (the confined test mode must never do this).
    public var rootListings = 0
    /// Simulates a locked phone: no storages are exposed.
    public var locked = false
    /// Simulates pulling the cable: every transfer fails as it would on real hardware.
    public var unplugged = false
    /// Slows each bulk transfer down, so UI progress and cancel can be observed.
    public var delayPerTransfer: TimeInterval = 0

    // host -> phone state
    private var awaiting: (op: UInt16, tx: UInt32, params: [UInt32])?
    private var incoming = Data()
    private var declared: UInt32 = 0
    private var expectZLP = false
    private var pendingSend: (handle: UInt32, size: UInt32)?
    // phone -> host transfers (an empty Data is a zero-length packet)
    private var queue: [Data] = []

    public init(transferSize: Int = 4096) { self.transferSize = transferSize }

    /// Plugging back in after a pull: the phone re-enumerates, so its half-done transaction and session are gone.
    public func reenumerate() {
        unplugged = false
        awaiting = nil; incoming = Data(); declared = 0; expectZLP = false; pendingSend = nil
        queue = []
        sessionOpen = false
    }

    /// Leaves an unread response on bulk-IN, as an interrupted client would.
    public func leaveStaleReply() { queue.append(container(type: 3, code: 0x2001, tx: 77, params: [])) }

    // MARK: MTPTransport

    public func write(_ bytes: UnsafeRawBufferPointer, timeout: TimeInterval) throws {
        if unplugged { throw MTPError.disconnected }
        if delayPerTransfer > 0 { Thread.sleep(forTimeInterval: delayPerTransfer) }
        let d = Data(bytes)
        if expectZLP {
            expectZLP = false
            if !d.isEmpty { violations.append("expected a zero-length packet after a data phase ending on a packet boundary") }
            finishData()
            if d.isEmpty { return }
        }
        if let a = awaiting {
            if incoming.isEmpty && declared == 0 {
                guard d.count >= 12 else { violations.append("data phase too short"); return }
                let (len, type, code, tx) = header(d)
                if type != 2 || code != a.op || tx != a.tx { violations.append("bad data container header (type \(type), code \(code), tx \(tx))") }
                declared = len
                incoming.append(d.dropFirst(12))
            } else {
                incoming.append(d)
            }
            if declared != 0xFFFF_FFFF {
                let have = incoming.count + 12
                if have > Int(declared) { violations.append("host sent \(have) bytes, declared \(declared)") }
                if have >= Int(declared) {
                    if Int(declared) % maxPacketSize == 0 { expectZLP = true } else { finishData() }
                }
            } else if d.count % maxPacketSize != 0 || d.isEmpty {
                finishData()          // unknown length: a short transfer ends the data phase
            }
            return
        }
        guard d.count >= 12 else { violations.append("command shorter than 12 bytes"); return }
        let (len, type, op, tx) = header(d)
        if type != 1 || Int(len) != d.count { violations.append("bad command container") }
        var params: [UInt32] = []
        var o = 12
        while o + 4 <= d.count { params.append(u32(d, o)); o += 4 }
        if [OpCode.sendObjectInfo, OpCode.sendObject, OpCode.setObjectPropValue, OpCode.sendPartialObject].contains(op) {
            awaiting = (op, tx, params); incoming = Data(); declared = 0
        } else {
            handle(op, tx, params, nil)
        }
    }

    public func read(timeout: TimeInterval, _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> Int {
        if unplugged { throw MTPError.disconnected }
        guard !queue.isEmpty else { throw MTPError.timeout }
        let head = queue[0]
        let chunk: Data
        if head.count > transferSize {
            chunk = head.prefix(transferSize)
            queue[0] = Data(head.dropFirst(transferSize))
        } else {
            chunk = head
            queue.removeFirst()
            // A read whose buffer is not full is ended by the zero-length packet, consuming it.
            if head.count < transferSize, head.count % maxPacketSize == 0, queue.first?.isEmpty == true { queue.removeFirst() }
        }
        try chunk.withUnsafeBytes { try body($0) }
        return chunk.count
    }

    public func cancel(transaction txid: UInt32) { cancels.append(txid) }
    public func close() {}

    // MARK: protocol

    private func finishData() {
        guard let a = awaiting else { return }
        awaiting = nil
        let data = incoming
        incoming = Data(); declared = 0
        handle(a.op, a.tx, a.params, data)
    }

    private func handle(_ op: UInt16, _ tx: UInt32, _ p: [UInt32], _ data: Data?) {
        func ok(_ params: [UInt32] = []) { queue.append(container(type: 3, code: 0x2001, tx: tx, params: params)) }
        func err(_ code: UInt16) { queue.append(container(type: 3, code: code, tx: tx, params: [])) }
        func send(_ payload: Data, large: Bool = false) {
            var c = container(type: 2, code: op, tx: tx, params: [], payload: payload)
            if large { c.replaceSubrange(0..<4, with: le32(0xFFFF_FFFF)) }
            queue.append(c)
            if c.count % maxPacketSize == 0 { queue.append(Data()) }   // zero-length packet
            ok()
        }
        func param(_ i: Int) -> UInt32 { i < p.count ? p[i] : 0 }

        if op != OpCode.openSession && op != OpCode.getDeviceInfo && !sessionOpen { return err(0x2003) }
        switch op {
        case OpCode.openSession:
            if sessionOpen { return err(ResponseCode.sessionAlreadyOpen) }
            sessionOpen = true; ok()
        case OpCode.closeSession:
            sessionOpen = false; ok()
        case OpCode.getDeviceInfo:
            var d = DeviceInfo()
            d.vendorExtensionID = 6; d.extensions = "microsoft.com: 1.0; android.com: 1.0;"
            d.operations = [0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1007, 0x1008, 0x1009, 0x100B, 0x100C, 0x100D,
                            0x1019, 0x101A, 0x101B, 0x9801, 0x9802, 0x9803, 0x9804, 0x95C1, 0x95C2, 0x95C3, 0x95C4, 0x95C5]
            if supportsPropList { d.operations.append(0x9805) }
            if !supportsPartial64 { d.operations.removeAll { $0 == 0x95C1 } }
            if !supportsEdit { d.operations.removeAll { [0x95C2, 0x95C3, 0x95C4, 0x95C5].contains($0) } }
            d.manufacturer = "Fake"; d.model = "Pixel Fake"; d.deviceVersion = "1.0"; d.serialNumber = "0000"
            send(d.encoded())
        case OpCode.getStorageIDs:
            var w = ByteWriter(); w.u32(locked ? 0 : 1); if !locked { w.u32(storageID) }; send(w.data)
        case OpCode.getStorageInfo:
            guard param(0) == storageID else { return err(0x2008) }
            var s = StorageInfo(); s.description = "Internal shared storage"; s.maxCapacity = 2_000_000_000; s.freeSpace = 1_000_000_000
            send(s.encoded())
        case OpCode.getObjectHandles:
            let parent = param(2) == 0xFFFF_FFFF ? 0 : param(2)
            if parent == 0 { rootListings += 1 }
            let hs = objects.filter { $0.value.parent == parent && $0.value.storage == param(0) }.map(\.key).sorted()
            var w = ByteWriter(); w.u32(UInt32(hs.count)); hs.forEach { w.u32($0) }; send(w.data)
        case OpCode.getObjectInfo:
            guard let o = objects[param(0)] else { return err(0x2009) }
            var i = ObjectInfo()
            i.storageID = o.storage; i.format = o.folder ? ObjectFormat.association : ObjectFormat.undefined
            i.compressedSize = UInt64(o.data.count) >= largeThreshold ? 0xFFFF_FFFF : UInt32(o.data.count)
            i.parent = o.parent; i.associationType = o.folder ? 1 : 0; i.fileName = o.name; i.modificationDate = o.modified
            send(i.encoded())
        case OpCode.getObject:
            guard let o = objects[param(0)], !o.folder else { return err(0x2009) }
            send(o.data, large: UInt64(o.data.count) >= largeThreshold)
        case OpCode.getPartialObject64:
            guard supportsPartial64 else { return err(0x2005) }
            guard let o = objects[param(0)], !o.folder else { return err(0x2009) }
            let off = Int(UInt64(param(1)) | UInt64(param(2)) << 32)
            guard off <= o.data.count else { return err(0x201D) }
            let len = min(Int(param(3)), o.data.count - off)
            send(o.data.subdata(in: off..<(off + len)))
        case OpCode.getObjectPropValue:
            guard let o = objects[param(0)] else { return err(0x2009) }
            guard param(1) == UInt32(PropCode.objectSize) else { return err(0xA80A) }
            var w = ByteWriter(); w.u64(UInt64(o.data.count)); send(w.data)
        case OpCode.getObjectPropList:
            guard supportsPropList else { return err(0x2005) }
            let h = param(0), depth = param(4)
            guard depth <= 1 else { return err(0xA811) }
            var list: [UInt32] = []
            if h != 0 && h != 0xFFFF_FFFF { guard objects[h] != nil else { return err(0x2009) }; list.append(h) }   // AOSP includes the object itself
            if depth == 1 && (h == 0 || h == 0xFFFF_FFFF) { rootListings += 1 }
            if depth == 1 {
                let parent = (h == 0 || h == 0xFFFF_FFFF) ? 0 : h
                list += objects.filter { $0.value.parent == parent }.map(\.key).sorted()
            }
            var w = ByteWriter()
            w.u32(UInt32(list.count * 7))
            for k in list {
                let o = objects[k]!
                w.u32(k); w.u16(PropCode.storageID); w.u16(0x0006); w.u32(o.storage)
                w.u32(k); w.u16(PropCode.objectFormat); w.u16(0x0004); w.u16(o.folder ? ObjectFormat.association : ObjectFormat.undefined)
                w.u32(k); w.u16(PropCode.objectSize); w.u16(0x0008); w.u64(UInt64(o.data.count))
                w.u32(k); w.u16(PropCode.fileName); w.u16(0xFFFF); w.string(o.name)
                w.u32(k); w.u16(PropCode.dateModified); w.u16(0xFFFF); w.string(o.modified)
                w.u32(k); w.u16(PropCode.parentObject); w.u16(0x0006); w.u32(o.parent)
                w.u32(k); w.u16(0xDC41); w.u16(0x000A); w.u64(UInt64(k)); w.u64(0)   // persistent UID: a 128-bit value the host must skip
            }
            send(w.data)
        case OpCode.sendObjectInfo:
            guard let d = data, let info = try? ObjectInfo(parsing: d) else { violations.append("unparseable ObjectInfo"); return err(0x2002) }
            guard param(0) == storageID else { return err(0x2008) }
            let parent = param(1) == 0xFFFF_FFFF ? 0 : param(1)
            if parent != 0 { guard let po = objects[parent], po.folder else { return err(0x201A) } }
            let h = nextHandle; nextHandle += 1
            let folder = info.format == ObjectFormat.association
            objects[h] = Obj(storage: storageID, parent: parent, name: info.fileName, folder: folder, data: Data(),
                             modified: info.modificationDate.isEmpty ? "20261205T120000" : info.modificationDate)
            if !folder { pendingSend = (h, info.compressedSize) }
            ok([storageID, parent == 0 ? 0xFFFF_FFFF : parent, h])
        case OpCode.sendObject:
            guard let ps = pendingSend, let d = data else { return err(0x2002) }
            pendingSend = nil
            if ps.size != 0xFFFF_FFFF && Int(ps.size) != d.count { violations.append("SendObject sent \(d.count) bytes, ObjectInfo said \(ps.size)") }
            objects[ps.handle]?.data = d
            ok()
        case OpCode.beginEditObject:
            guard supportsEdit else { return err(0x2005) }
            guard let o = objects[param(0)], !o.folder else { return err(0x2009) }
            guard !editing.contains(param(0)) else { return err(0x2019) }
            editing.insert(param(0)); ok()
        case OpCode.sendPartialObject:
            guard supportsEdit else { return err(0x2005) }
            guard editing.contains(param(0)), let d = data else { violations.append("SendPartialObject outside an edit"); return err(0x2002) }
            let off = Int(UInt64(param(1)) | UInt64(param(2)) << 32)
            guard let cur = objects[param(0)]?.data, off <= cur.count else { return err(0x201D) }
            if d.count != Int(param(3)) { violations.append("SendPartialObject sent \(d.count) bytes, length parameter \(param(3))") }
            var buf = cur
            buf.replaceSubrange(off..<min(off + d.count, buf.count), with: d)
            objects[param(0)]!.data = buf; ok()
        case OpCode.endEditObject:
            guard editing.remove(param(0)) != nil else { return err(0x2002) }
            editsCommitted += 1; ok()
        case OpCode.deleteObject:
            guard objects[param(0)] != nil else { return err(0x2009) }
            func remove(_ h: UInt32) { objects.filter { $0.value.parent == h }.forEach { remove($0.key) }; objects[h] = nil }
            remove(param(0)); ok()
        case OpCode.setObjectPropValue:
            guard objects[param(0)] != nil, let d = data else { return err(0x2009) }
            guard param(1) == UInt32(PropCode.fileName) else { return err(0xA80A) }
            var r = ByteReader(d)
            guard let name = try? r.string(), !name.isEmpty else { return err(0xA803) }
            objects[param(0)]!.name = name; ok()
        case OpCode.moveObject:
            guard objects[param(0)] != nil else { return err(0x2009) }
            let parent = param(2) == 0xFFFF_FFFF ? 0 : param(2)
            if param(2) == 0xFFFF_FFFF { violations.append("MoveObject used 0xFFFFFFFF for root; PTP uses 0") }
            if parent != 0 { guard let po = objects[parent], po.folder else { return err(0x201A) } }
            objects[param(0)]!.parent = parent; ok()
        default:
            err(0x2005)
        }
    }

    // MARK: bytes
    private func header(_ d: Data) -> (UInt32, UInt16, UInt16, UInt32) { (u32(d, 0), u16(d, 4), u16(d, 6), u32(d, 8)) }
    private func u16(_ d: Data, _ o: Int) -> UInt16 { UInt16(d[d.startIndex + o]) | UInt16(d[d.startIndex + o + 1]) << 8 }
    private func u32(_ d: Data, _ o: Int) -> UInt32 { UInt32(u16(d, o)) | UInt32(u16(d, o + 2)) << 16 }
    private func le32(_ v: UInt32) -> Data { var w = ByteWriter(); w.u32(v); return w.data }
    private func container(type: UInt16, code: UInt16, tx: UInt32, params: [UInt32], payload: Data = Data()) -> Data {
        var w = ByteWriter()
        w.u32(UInt32(12 + params.count * 4 + payload.count)); w.u16(type); w.u16(code); w.u32(tx)
        params.forEach { w.u32($0) }
        return w.data + payload
    }
}
