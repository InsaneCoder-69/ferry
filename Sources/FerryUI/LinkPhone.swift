import Foundation
import MTPKit
import FerryCore
import FerryLink
import LinkCore

/// Phone Files over the Ferry link (USB cable or Wi-Fi): answers the file browser's MTP requests at the transfer
/// level (the same framing as a USB phone, as FakePhone does) and carries them out with the phone's file server.
final class LinkPhone: MTPTransport {
    let maxPacketSize = 512
    let transferSize = 256 * 1024
    private let fs: FsClient
    private let name: String
    private let onNeedsPermission: () -> Void
    private var permissionLoggedAt = Date.distantPast
    private static let storageID: UInt32 = 0x0001_0001

    private struct Entry { var path: String; var folder: Bool; var size: UInt64; var mtime: Date; var parent: UInt32 }
    private var entries: [UInt32: Entry] = [:]
    private var handleFor: [String: UInt32] = [:]
    private var nextHandle: UInt32 = 0x10
    private var sessionOpen = false

    // host -> phone data phase
    private var awaiting: (op: UInt16, tx: UInt32, params: [UInt32])?
    private var incoming = Data()
    private var declared: UInt32 = 0
    private var expectZLP = false
    private var pendingSend: (handle: UInt32, size: UInt32)?
    /// An upload started with an empty SendObject: segments may follow (BeginEdit … EndEdit), or it was an empty file.
    private var uncommitted: UInt32?
    // phone -> host
    private var queue: [Data] = []

    init(fs: FsClient, name: String, onNeedsPermission: @escaping () -> Void) {
        self.fs = fs; self.name = name; self.onNeedsPermission = onNeedsPermission
    }

    // MARK: MTPTransport

    func write(_ bytes: UnsafeRawBufferPointer, timeout: TimeInterval) throws {
        guard fs.isAlive else { throw MTPError.disconnected }
        let d = Data(bytes)
        if expectZLP {
            expectZLP = false
            finishData()
            if d.isEmpty { return }
        }
        if let a = awaiting {
            if incoming.isEmpty && declared == 0 {
                guard d.count >= 12 else { return }
                declared = u32(d, 0)
                incoming.append(d.dropFirst(12))
                _ = a
            } else {
                incoming.append(d)
            }
            if declared != 0xFFFF_FFFF {
                if incoming.count + 12 >= Int(declared) {
                    if Int(declared) % maxPacketSize == 0 { expectZLP = true } else { finishData() }
                }
            } else if d.count % maxPacketSize != 0 || d.isEmpty {
                finishData()
            }
            return
        }
        guard d.count >= 12 else { return }
        let op = u16(d, 6), tx = u32(d, 8)
        var params: [UInt32] = []
        var o = 12
        while o + 4 <= d.count { params.append(u32(d, o)); o += 4 }
        if [OpCode.sendObjectInfo, OpCode.sendObject, OpCode.setObjectPropValue, OpCode.sendPartialObject].contains(op) {
            awaiting = (op, tx, params); incoming = Data(); declared = 0
        } else {
            handle(op, tx, params, nil)
        }
    }

    func read(timeout: TimeInterval, _ body: (UnsafeRawBufferPointer) throws -> Void) throws -> Int {
        guard fs.isAlive else { throw MTPError.disconnected }
        guard !queue.isEmpty else { throw MTPError.timeout }
        let head = queue[0]
        let chunk: Data
        if head.count > transferSize {
            chunk = head.prefix(transferSize)
            queue[0] = Data(head.dropFirst(transferSize))
        } else {
            chunk = head
            queue.removeFirst()
            if head.count < transferSize, head.count % maxPacketSize == 0, queue.first?.isEmpty == true { queue.removeFirst() }
        }
        try chunk.withUnsafeBytes { try body($0) }
        return chunk.count
    }

    func cancel(transaction txid: UInt32) {}
    func close() {}

    // MARK: objects

    private func handle(of path: String, folder: Bool, size: UInt64, mtime: Date, parent: UInt32) -> UInt32 {
        let h: UInt32
        if let k = handleFor[path] { h = k } else { h = nextHandle; nextHandle += 1; handleFor[path] = h }
        entries[h] = Entry(path: path, folder: folder, size: size, mtime: mtime, parent: parent)
        return h
    }
    private func path(of h: UInt32) -> String? { h == 0 || h == 0xFFFF_FFFF ? "" : entries[h]?.path }
    private func join(_ p: String, _ n: String) -> String { p.isEmpty ? n : p + "/" + n }

    /// Lists a folder on the phone and returns the child handles.
    private func children(_ parent: UInt32) throws -> [UInt32] {
        guard let p = path(of: parent) else { throw FsClient.Failure(description: "no such folder") }
        let items = try fs.list(p)
        let ph: UInt32 = parent == 0xFFFF_FFFF ? 0 : parent
        return items.compactMap { it in
            guard let n = it["n"] as? String else { return nil }
            let ms = (it["m"] as? NSNumber)?.doubleValue ?? 0
            return handle(of: join(p, n), folder: it["d"] as? Bool ?? false, size: (it["s"] as? NSNumber)?.uint64Value ?? 0,
                          mtime: Date(timeIntervalSince1970: ms / 1000), parent: ph)
        }.sorted()
    }

    private func rename(_ h: UInt32, to newPath: String) {
        guard let old = entries[h]?.path else { return }
        for (k, e) in entries where e.path == old || e.path.hasPrefix(old + "/") {
            let np = newPath + e.path.dropFirst(old.count)
            handleFor[e.path] = nil; handleFor[np] = k; entries[k]?.path = np
        }
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyyMMdd'T'HHmmss"; return f
    }()
    private static func parseDate(_ s: String) -> Date? { s.isEmpty ? nil : dateFmt.date(from: String(s.prefix(15))) }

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
        func send(_ payload: Data) {
            let c = container(type: 2, code: op, tx: tx, params: [], payload: payload)
            queue.append(c)
            if c.count % maxPacketSize == 0 { queue.append(Data()) }
            ok()
        }
        func param(_ i: Int) -> UInt32 { i < p.count ? p[i] : 0 }
        func fail(_ e: Error) {
            if "\(e)" == "needs_permission" {
                // Retried every few seconds until the person allows it on the phone: one log line a minute is enough.
                if Date().timeIntervalSince(permissionLoggedAt) > 60 { permissionLoggedAt = Date(); linkLog("phone files: the phone hasn't allowed file access yet") }
                onNeedsPermission(); return err(ResponseCode.ferryNeedsFileAccess)
            }
            linkLog("phone files: \(MTPKitName(op)) failed: \(e)")
            err(0x2002)
        }

        // P3.4: a backstop for big copies far apart (PhoneController.transferGuard refuses them first, with the same
        // words, before any byte moves). Small reads of a big file (previews) still go.
        func far(_ bytes: UInt64) -> UInt16? {
            fs.farCopyWhy(bytes: Int64(clamping: bytes)).map { $0 == .relay(settingOn: true) ? ResponseCode.ferryFarApartOptInOn : ResponseCode.ferryFarApart }
        }
        if op != OpCode.openSession && op != OpCode.getDeviceInfo && !sessionOpen { return err(0x2003) }
        do {
            if let u = uncommitted, ![OpCode.beginEditObject, OpCode.sendPartialObject, OpCode.endEditObject, OpCode.deleteObject].contains(op) {
                uncommitted = nil
                if let e = entries[u] { try? fs.commit(e.path, mtime: e.mtime) }
            }
            switch op {
            case OpCode.openSession:
                sessionOpen = true; ok()
            case OpCode.closeSession:
                sessionOpen = false; ok()
            case OpCode.getDeviceInfo:
                var d = DeviceInfo()
                d.vendorExtensionID = 6; d.extensions = "microsoft.com: 1.0; android.com: 1.0;"
                d.operations = [0x1001, 0x1002, 0x1003, 0x1004, 0x1005, 0x1007, 0x1008, 0x1009, 0x100B, 0x100C, 0x100D,
                                0x1019, 0x101A, 0x101B, 0x9801, 0x9802, 0x9803, 0x9804, 0x9805, 0x95C1, 0x95C2, 0x95C3, 0x95C4, 0x95C5]
                d.manufacturer = "Ferry"; d.model = name; d.deviceVersion = "link"; d.serialNumber = "ferry-link"
                send(d.encoded())
            case OpCode.getStorageIDs:
                _ = try fs.call(["t": "fs_stat"])          // also checks "All files access"
                var w = ByteWriter(); w.u32(1); w.u32(Self.storageID); send(w.data)
            case OpCode.getStorageInfo:
                let a = try fs.call(["t": "fs_stat"])
                var s = StorageInfo(); s.description = "Internal shared storage"
                s.maxCapacity = (a["total"] as? NSNumber)?.uint64Value ?? 0; s.freeSpace = (a["free"] as? NSNumber)?.uint64Value ?? 0
                send(s.encoded())
            case OpCode.getObjectHandles:
                let hs = try children(param(2) == 0xFFFF_FFFF ? 0 : param(2))
                var w = ByteWriter(); w.u32(UInt32(hs.count)); hs.forEach { w.u32($0) }; send(w.data)
            case OpCode.getObjectInfo:
                guard let e = entries[param(0)] else { return err(0x2009) }
                var i = ObjectInfo()
                i.storageID = Self.storageID; i.format = e.folder ? ObjectFormat.association : ObjectFormat.undefined
                i.compressedSize = e.size >= 0xFFFF_FFFF ? 0xFFFF_FFFF : UInt32(e.size)
                i.parent = e.parent; i.associationType = e.folder ? 1 : 0
                i.fileName = (e.path as NSString).lastPathComponent; i.modificationDate = Self.dateFmt.string(from: e.mtime)
                send(i.encoded())
            case OpCode.getObject:
                guard let e = entries[param(0)], !e.folder else { return err(0x2009) }
                if let c = far(e.size) { linkLog("phone files: refused a \(e.size)-byte read far apart"); return err(c) }
                send(try fs.read(e.path, offset: 0, length: e.size))
            case OpCode.getPartialObject64:
                guard let e = entries[param(0)], !e.folder else { return err(0x2009) }
                let off = UInt64(param(1)) | UInt64(param(2)) << 32
                if off + UInt64(param(3)) > UInt64(FarGuard.bigFileBytes), let c = far(e.size) {
                    linkLog("phone files: refused reading past 20 MB of a \(e.size)-byte file far apart"); return err(c)
                }
                // 12-13: at most 8 MB per answer (the client asks 32 MB and continues from what came): every MB asked was
                // held twice in memory, and macOS kept the freed blocks (the owner saw Ferry at 230+ MB).
                send(try fs.read(e.path, offset: off, length: min(UInt64(param(3)), 8 << 20)))
            case OpCode.getObjectPropValue:
                guard let e = entries[param(0)] else { return err(0x2009) }
                guard param(1) == UInt32(PropCode.objectSize) else { return err(0xA80A) }
                var w = ByteWriter(); w.u64(e.size); send(w.data)
            case OpCode.getObjectPropList:
                let h = param(0), depth = param(4)
                guard depth <= 1 else { return err(0xA811) }
                var list: [UInt32] = []
                if h != 0 && h != 0xFFFF_FFFF { guard entries[h] != nil else { return err(0x2009) }; list.append(h) }
                if depth == 1 { list += try children(h == 0xFFFF_FFFF ? 0 : h) }
                var w = ByteWriter()
                w.u32(UInt32(list.count * 6))
                for k in list {
                    let o = entries[k]!
                    w.u32(k); w.u16(PropCode.storageID); w.u16(0x0006); w.u32(Self.storageID)
                    w.u32(k); w.u16(PropCode.objectFormat); w.u16(0x0004); w.u16(o.folder ? ObjectFormat.association : ObjectFormat.undefined)
                    w.u32(k); w.u16(PropCode.objectSize); w.u16(0x0008); w.u64(o.size)
                    w.u32(k); w.u16(PropCode.fileName); w.u16(0xFFFF); w.string((o.path as NSString).lastPathComponent)
                    w.u32(k); w.u16(PropCode.dateModified); w.u16(0xFFFF); w.string(Self.dateFmt.string(from: o.mtime))
                    w.u32(k); w.u16(PropCode.parentObject); w.u16(0x0006); w.u32(o.parent)
                }
                send(w.data)
            case OpCode.sendObjectInfo:
                guard let d = data, let info = try? ObjectInfo(parsing: d) else { return err(0x2002) }
                let parent = param(1) == 0xFFFF_FFFF ? 0 : param(1)
                guard let pp = path(of: parent) else { return err(0x201A) }
                let np = join(pp, info.fileName)
                let folder = info.format == ObjectFormat.association
                if !folder, let c = far(info.compressedSize == 0xFFFF_FFFF ? UInt64.max : UInt64(info.compressedSize)) {
                    linkLog("phone files: refused a big upload far apart"); return err(c)
                }
                if folder { try fs.call(["t": "fs_mkdir", "path": np]) }
                let h = handle(of: np, folder: folder, size: UInt64(info.compressedSize == 0xFFFF_FFFF ? 0 : info.compressedSize),
                               mtime: Self.parseDate(info.modificationDate) ?? Date(), parent: parent)
                if !folder { pendingSend = (h, info.compressedSize) }
                ok([Self.storageID, parent == 0 ? 0xFFFF_FFFF : parent, h])
            case OpCode.sendObject:
                guard let ps = pendingSend, let d = data, let e = entries[ps.handle] else { return err(0x2002) }
                pendingSend = nil
                try fs.write(e.path, offset: 0, data: d, trunc: true, mtime: e.mtime, part: true)
                entries[ps.handle]?.size = UInt64(d.count)
                if d.isEmpty { uncommitted = ps.handle } else { try fs.commit(e.path, mtime: e.mtime) }
                ok()
            case OpCode.beginEditObject:
                if uncommitted == param(0) { uncommitted = nil }       // segments follow: EndEdit commits
                guard let e = entries[param(0)], !e.folder else { return err(0x2009) }
                ok()
            case OpCode.sendPartialObject:
                guard let e = entries[param(0)], let d = data else { return err(0x2002) }
                let off = UInt64(param(1)) | UInt64(param(2)) << 32
                if let c = far(off + UInt64(d.count)) { linkLog("phone files: refused an upload past 20 MB far apart"); return err(c) }
                try fs.write(e.path, offset: off, data: d, trunc: false, part: true)
                entries[param(0)]?.size = max(e.size, off + UInt64(d.count))
                ok()
            case OpCode.endEditObject:
                if uncommitted == param(0) { uncommitted = nil }
                if let e = entries[param(0)] { try fs.commit(e.path, mtime: e.mtime) }
                ok()
            case OpCode.deleteObject:
                if uncommitted == param(0) { uncommitted = nil }
                guard let e = entries[param(0)] else { return err(0x2009) }
                try fs.call(["t": "fs_delete", "path": e.path])
                for (k, x) in entries where x.path == e.path || x.path.hasPrefix(e.path + "/") { entries[k] = nil; handleFor[x.path] = nil }
                ok()
            case OpCode.setObjectPropValue:
                guard let e = entries[param(0)], let d = data else { return err(0x2009) }
                guard param(1) == UInt32(PropCode.fileName) else { return err(0xA80A) }
                var r = ByteReader(d)
                guard let n = try? r.string(), !n.isEmpty else { return err(0xA803) }
                try fs.call(["t": "fs_rename", "path": e.path, "name": n])
                rename(param(0), to: join((e.path as NSString).deletingLastPathComponent, n))
                ok()
            case OpCode.moveObject:
                guard let e = entries[param(0)] else { return err(0x2009) }
                let parent = param(2) == 0xFFFF_FFFF ? 0 : param(2)
                guard let pp = path(of: parent) else { return err(0x201A) }
                let to = join(pp, (e.path as NSString).lastPathComponent)
                try fs.call(["t": "fs_move", "path": e.path, "to": to])
                rename(param(0), to: to); entries[param(0)]?.parent = parent
                ok()
            default:
                err(0x2005)
            }
        } catch { fail(error) }
    }

    private func MTPKitName(_ op: UInt16) -> String { String(format: "0x%04X", op) }

    // MARK: bytes
    private func u16(_ d: Data, _ o: Int) -> UInt16 { UInt16(d[d.startIndex + o]) | UInt16(d[d.startIndex + o + 1]) << 8 }
    private func u32(_ d: Data, _ o: Int) -> UInt32 { UInt32(u16(d, o)) | UInt32(u16(d, o + 2)) << 16 }
    private func container(type: UInt16, code: UInt16, tx: UInt32, params: [UInt32], payload: Data = Data()) -> Data {
        var w = ByteWriter()
        w.u32(UInt32(12 + params.count * 4 + payload.count)); w.u16(type); w.u16(code); w.u32(tx)
        params.forEach { w.u32($0) }
        return w.data + payload
    }
}

/// USB phones first (MTP); when none is plugged in normal mode, the phone over the Ferry link.
final class CombinedProvider: PhoneProvider {
    private let usb: PhoneProvider
    private var changed: (() -> Void)?
    var linkPhone: (() -> PhoneDescriptor?)?
    init(usb: PhoneProvider) { self.usb = usb }
    func startWatching(_ changed: @escaping () -> Void) { self.changed = changed; usb.startWatching(changed) }
    /// USB phones whose file mode never answered, until they are plugged in again (a new id) or 5 minutes pass.
    /// Seen on realme with Developer options off: picking File transfer while the cable link ran left the phone's
    /// MTP service silent (not even USB status requests), until a re-plug.
    private var stuck: [UInt64: Date] = [:]
    private let stuckLock = NSLock()
    func notAnswering(_ id: UInt64) { stuckLock.lock(); stuck[id] = Date(); stuckLock.unlock() }
    func phones() -> [PhoneDescriptor] {
        let u = usb.phones()
        let link = linkPhone?().map { [$0] } ?? []
        if u.isEmpty { return link }
        stuckLock.lock(); let st = stuck; stuckLock.unlock()
        let isStuck: (PhoneDescriptor) -> Bool = { p in st[p.id].map { Date().timeIntervalSince($0) < 300 } ?? false }
        let fresh = u.filter { !isStuck($0) }
        return fresh + link + u.filter(isStuck)
    }
    func notify() { DispatchQueue.main.async { self.changed?() } }
    /// A phone in its own file mode (MTP) is on the Mac's USB.
    var usbPhonePresent: Bool { !usb.phones().isEmpty }
    var usbPhoneID: UInt64? { usb.phones().first?.id }
}
