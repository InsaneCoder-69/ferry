import Foundation

/// One MTP session with a phone. Not thread-safe: MTP allows one transaction at a time, so callers serialize.
public final class MTPSession {
    /// Parent value meaning "root of the storage".
    public static let root: UInt32 = 0xFFFF_FFFF

    public struct Response {
        public let code: UInt16
        public let params: [UInt32]
    }

    public let transport: MTPTransport
    public private(set) var deviceInfo = DeviceInfo()
    public private(set) var isOpen = false
    /// Objects at least this large use the 64-bit paths (GetPartialObject64, 0xFFFFFFFF lengths). Tests lower it.
    public var largeFileThreshold: UInt64 = 0xFFFF_FFFF
    /// Segment size for segmented transfers (GetPartialObject64 downloads, SendPartialObject uploads).
    /// Cancelling waits for at most one segment: phones may ignore the PTP Cancel request (realme does),
    /// so MTPKit never abandons a data phase mid-way. 32 MiB costs ~2% throughput (measured).
    public var partialSegment: UInt64 = 32 << 20
    /// Use GetObjectPropList (one round trip per folder) when the phone supports it.
    public var useFastListing = true
    /// Polled during transfers; return true to cancel (e.g. after Ctrl-C).
    public var shouldCancel: () -> Bool = { false }
    /// Called between segments of a long transfer, when no transaction is in progress. An app can run
    /// short operations here (listing a folder, renaming) so browsing doesn't wait for a 5 GB copy.
    public var betweenSegments: (() -> Void)?
    public var timeout: TimeInterval = 30

    private var txid: UInt32 = 0
    /// Set MTPKIT_TRACE=1 to log every transaction (op, params, response, time) to stderr.
    public var trace = ProcessInfo.processInfo.environment["MTPKIT_TRACE"] != nil
    private func log(_ s: String) { if trace { FileHandle.standardError.write((String(format: "[mtp %.3f] ", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)) + s + "\n").data(using: .utf8)!) } }
    private let scratch: UnsafeMutableRawBufferPointer

    public init(transport: MTPTransport) {
        self.transport = transport
        scratch = .allocate(byteCount: transport.transferSize, alignment: 16)
    }
    deinit { scratch.deallocate() }

    // MARK: - Session

    /// Opens the session. First drains any reply an interrupted client left queued: until it is read,
    /// the phone accepts no new command (measured on a realme phone).
    public func open() throws {
        drain()
        do { try transact(OpCode.openSession, [1]) }
        catch MTPError.response(_, let code) where code == ResponseCode.sessionAlreadyOpen {}
        deviceInfo = try DeviceInfo(parsing: transactIn(OpCode.getDeviceInfo).data)
        isOpen = true
    }

    public func close() {
        if isOpen {
            timeout = 2                       // never hang on close, even if an error left the phone mid-transfer
            _ = try? transact(OpCode.closeSession)
        }
        isOpen = false
        transport.close()
    }

    /// Reads and discards whatever the phone has queued on bulk-IN. Returns the number of bytes discarded.
    /// Reads until the phone has been quiet for 0.25 s (or `limit` seconds pass).
    @discardableResult
    public func drain(limit: TimeInterval = 120) -> Int {
        var total = 0
        let start = Date()
        while Date().timeIntervalSince(start) < limit {
            guard let n = try? transport.read(timeout: 0.25, { _ in }) else { break }
            total += n
        }
        return total
    }

    // MARK: - Transactions

    /// Runs one MTP transaction: command, optional data phase (out via `send`, in via `receive`), response.
    @discardableResult
    public func transact(_ op: UInt16, _ params: [UInt32] = [], send: DataSource? = nil, unknownLength: Bool = false,
                         receive: ((UnsafeRawBufferPointer) throws -> Void)? = nil,
                         progress: ((UInt64) -> Void)? = nil) throws -> Response {
        txid = txid &+ 1
        if txid == 0 || txid == 0xFFFF_FFFF { txid = 1 }
        let tx = txid
        let started = Date()
        log(String(format: "-> 0x%04X tx %u %@", op, tx, params.map { String(format: "0x%X", $0) }.joined(separator: " ")))
        var w = ByteWriter()
        w.u32(UInt32(12 + 4 * params.count)); w.u16(1); w.u16(op); w.u32(tx)
        params.forEach { w.u32($0) }
        try w.bytes.withUnsafeBytes { try transport.write($0, timeout: timeout) }

        cancelPending = false
        if let source = send { try sendData(op: op, tx: tx, source: source, unknownLength: unknownLength, progress: progress) }

        while true {
            var type: UInt16 = 0, code: UInt16 = 0, rtx: UInt32 = 0, length: UInt32 = 0
            var respParams: [UInt32] = []
            var received: UInt64 = 0
            let n = try transport.read(timeout: timeout) { buf in
                guard buf.count >= 12 else { return }
                var r = ByteReader(Data(buf.prefix(32)))
                length = try r.u32(); type = try r.u16(); code = try r.u16(); rtx = try r.u32()
                if type == 3 {
                    var left = min(Int(length), buf.count) - 12
                    while left >= 4, r.remaining >= 4 { respParams.append(try r.u32()); left -= 4 }
                } else if type == 2, rtx == tx {
                    let payload = UnsafeRawBufferPointer(rebasing: buf[12...])
                    try receive?(payload)
                    received = UInt64(payload.count)
                }
            }
            if n < 12 { continue }                       // zero-length packet ending an earlier data phase
            switch type {
            case 3:
                if rtx != tx { continue }                // stale response from an interrupted transaction
                log(String(format: "<- 0x%04X tx %u in %.0f ms%@", code, tx, Date().timeIntervalSince(started) * 1000, cancelPending ? " (cancelled)" : ""))
                if cancelPending { cancelPending = false; throw MTPError.cancelled }
                guard code == ResponseCode.ok else { throw MTPError.response(op: op, code: code) }
                return Response(code: code, params: respParams)
            case 2:
                if rtx != tx {                           // stale data phase: discard the rest of it
                    try finishDataPhase(length: length, first: n, received: 0, tx: tx, receive: nil, progress: nil)
                    continue
                }
                progress?(received)
                try finishDataPhase(length: length, first: n, received: received, tx: tx, receive: receive, progress: progress)
            default:
                throw MTPError.protocolError("unexpected container type \(type)")
            }
        }
    }

    /// Reads the remainder of a data phase whose first transfer (`first` bytes, header included) was already read.
    private func finishDataPhase(length: UInt32, first: Int, received: UInt64, tx: UInt32,
                                 receive: ((UnsafeRawBufferPointer) throws -> Void)?, progress: ((UInt64) -> Void)?) throws {
        var got = received
        if length != 0xFFFF_FFFF {
            let total = UInt64(length) - 12
            while got < total {
                noteCancel()
                let m = try transport.read(timeout: timeout) { if !cancelPending { try receive?($0) } }
                if m == 0 { throw MTPError.protocolError("data phase ended early (\(got) of \(total) bytes)") }
                got += UInt64(m)
                if !cancelPending { progress?(got) }
            }
        } else {                                         // length unknown (>4 GB): ends with a short transfer
            var full = first == transport.transferSize
            while full {
                noteCancel()
                let m = try transport.read(timeout: timeout) { if !cancelPending { try receive?($0) } }
                got += UInt64(m)
                if !cancelPending { progress?(got) }
                full = m == transport.transferSize
            }
        }
    }

    private func sendData(op: UInt16, tx: UInt32, source: DataSource, unknownLength: Bool, progress: ((UInt64) -> Void)?) throws {
        let total = source.count
        let unknown = unknownLength || total + 12 > 0xFFFF_FFFE
        var w = ByteWriter()
        w.u32(unknown ? 0xFFFF_FFFF : UInt32(total + 12)); w.u16(2); w.u16(op); w.u32(tx)
        w.bytes.withUnsafeBytes { scratch.baseAddress!.copyMemory(from: $0.baseAddress!, byteCount: 12) }

        let size = transport.transferSize
        var sent: UInt64 = 0
        var n = 12 + (try source.fill(UnsafeMutableRawBufferPointer(rebasing: scratch[12..<min(size, 12 + Int(min(total, UInt64(size))))])))
        sent = UInt64(n - 12)
        try transport.write(UnsafeRawBufferPointer(rebasing: scratch[0..<n]), timeout: timeout)
        progress?(sent)
        while sent < total {
            noteCancel()                     // a data-out phase must still be completed; the caller discards the object
            let want = Int(min(UInt64(size), total - sent))
            n = try source.fill(UnsafeMutableRawBufferPointer(rebasing: scratch[0..<want]))
            if n == 0 { throw MTPError.io("Source ended early (\(sent) of \(total) bytes)") }
            try transport.write(UnsafeRawBufferPointer(rebasing: scratch[0..<n]), timeout: timeout)
            sent += UInt64(n)
            progress?(sent)
        }
        // A transfer that ends exactly on a packet boundary must be terminated by a zero-length packet.
        if n % transport.maxPacketSize == 0 {
            try transport.write(UnsafeRawBufferPointer(start: nil, count: 0), timeout: timeout)
        }
    }

    /// Records a cancel request. The current data phase is finished (data-in is discarded) so the protocol
    /// stays in step, then the transaction throws `.cancelled`.
    private var cancelPending = false
    private func noteCancel() { if !cancelPending && shouldCancel() { cancelPending = true } }

    /// Transaction with a data-in phase collected into memory (for small datasets).
    public func transactIn(_ op: UInt16, _ params: [UInt32] = []) throws -> (data: Data, response: Response) {
        var data = Data()
        let r = try transact(op, params, receive: { data.append(contentsOf: $0) })
        return (data, r)
    }

    // MARK: - Storage

    public func storageIDs() throws -> [UInt32] {
        var r = ByteReader(try transactIn(OpCode.getStorageIDs).data)
        return try r.u32Array()
    }

    public func storageInfo(_ id: UInt32) throws -> StorageInfo {
        try StorageInfo(parsing: transactIn(OpCode.getStorageInfo, [id]).data)
    }

    // MARK: - Objects

    public func object(_ handle: UInt32) throws -> MTPObject {
        let info = try ObjectInfo(parsing: transactIn(OpCode.getObjectInfo, [handle]).data)
        var obj = MTPObject(handle: handle, info: info)
        if info.compressedSize == 0xFFFF_FFFF {        // 4 GB or larger: ask for the 64-bit size property
            var r = ByteReader(try transactIn(OpCode.getObjectPropValue, [handle, UInt32(PropCode.objectSize)]).data)
            obj.size = try r.u64()
        }
        return obj
    }

    /// Lists a folder (`parent` = handle, or `MTPSession.root` with a storage ID).
    public func children(of parent: UInt32, storage: UInt32) throws -> [MTPObject] {
        if useFastListing && deviceInfo.supports(OpCode.getObjectPropList) {
            do {
                // depth 1 = the object and its immediate children; handle 0 = root (AOSP semantics).
                let data = try transactIn(OpCode.getObjectPropList, [parent == MTPSession.root ? 0 : parent, 0, 0xFFFF_FFFF, 0, 1]).data
                let all = try parsePropList(data)
                return all.filter { o in
                    guard o.handle != parent else { return false }
                    let parentOK = parent == MTPSession.root ? (o.parent == 0 || o.parent == MTPSession.root) : o.parent == parent
                    return parentOK && (o.storageID == storage || o.storageID == 0 || parent != MTPSession.root)
                }
            } catch let e as MTPError {
                switch e {
                case .response, .protocolError: useFastListing = false   // fall back for the rest of the session
                default: throw e
                }
            }
        }
        var r = ByteReader(try transactIn(OpCode.getObjectHandles, [storage, 0, parent]).data)
        return try r.u32Array().map { try object($0) }
    }

    /// Finds `name` in a folder: exact match first, then a unique case-insensitive match.
    public func find(_ name: String, in parent: UInt32, storage: UInt32) throws -> MTPObject? {
        let kids = try children(of: parent, storage: storage)
        if let exact = kids.first(where: { $0.name == name }) { return exact }
        let ci = kids.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        return ci.count == 1 ? ci[0] : nil
    }

    /// Resolves "/DCIM/Camera/x.jpg" (relative to the storage root) or "@0x2a/sub" (relative to a handle).
    /// Returns nil for the storage root itself.
    public func resolve(_ path: String, storage: UInt32) throws -> MTPObject? {
        var comps = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        var current: MTPObject? = nil
        if let first = comps.first, first.hasPrefix("@") {
            let text = first.dropFirst()
            let value = text.lowercased().hasPrefix("0x") ? UInt32(text.dropFirst(2), radix: 16) : UInt32(text)
            guard let h = value else { throw MTPError.notFound(path) }
            do { current = try object(h) }
            catch MTPError.response(_, 0x2009) { throw MTPError.notFound(String(first)) }   // handle no longer exists
            comps.removeFirst()
        }
        for c in comps {
            if c == ".." { throw MTPError.unsupported("'..' in paths") }
            if let cur = current, !cur.isFolder { throw MTPError.notAFolder(cur.name) }
            guard let next = try find(c, in: current?.handle ?? MTPSession.root, storage: current?.storageID ?? storage) else {
                throw MTPError.notFound(path)
            }
            current = next
        }
        return current
    }

    // MARK: - Transfers

    /// Downloads a file to `destination`, streaming to disk (memory use is constant).
    /// Data goes to "<destination>.mtpart" and is renamed when complete; with `resume`, an existing .mtpart continues.
    public func download(_ obj: MTPObject, to destination: URL, resume: Bool = false,
                         progress: ((UInt64, UInt64) -> Void)? = nil) throws {
        if obj.isFolder { throw MTPError.isAFolder(obj.name) }
        let part = URL(fileURLWithPath: destination.path + ".mtpart")
        let fd = Darwin.open(part.path, O_WRONLY | O_CREAT | (resume ? 0 : O_TRUNC), 0o644)
        guard fd >= 0 else { throw MTPError.io("Cannot write \(part.path): \(String(cString: strerror(errno)))") }
        defer { Darwin.close(fd) }
        var st = stat(); fstat(fd, &st)
        var offset = UInt64(st.st_size)
        if offset > obj.size { ftruncate(fd, 0); offset = 0 }
        lseek(fd, off_t(offset), SEEK_SET)
        progress?(offset, obj.size)                              // starting point (non-zero when resuming)
        if obj.size > 64 << 20 { _ = fcntl(fd, F_NOCACHE, 1) }   // don't evict the user's file cache for huge copies

        var written = offset
        let sink: (UnsafeRawBufferPointer) throws -> Void = { buf in
            var done = 0
            while done < buf.count {
                let n = write(fd, buf.baseAddress! + done, buf.count - done)
                if n < 0 { if errno == EINTR { continue }; throw MTPError.io("Write error: \(String(cString: strerror(errno)))") }
                done += n
            }
            written += UInt64(buf.count)
            progress?(written, obj.size)
        }

        if offset < obj.size || obj.size == 0 {
            if obj.size == 0 || !deviceInfo.supports(OpCode.getPartialObject64) {
                if offset > 0 { throw MTPError.unsupported("resuming downloads") }
                try transact(OpCode.getObject, [obj.handle], receive: sink)
            } else {
                // Segmented: a cancel stops after the current segment, and the .mtpart file can be resumed.
                while offset < obj.size {
                    if offset > 0 { betweenSegments?() }
                    if shouldCancel() { throw MTPError.cancelled }
                    let len = min(partialSegment, obj.size - offset)
                    let before = written
                    try transact(OpCode.getPartialObject64, [obj.handle, UInt32(offset & 0xFFFF_FFFF), UInt32(offset >> 32), UInt32(len)], receive: sink)
                    if written == before { throw MTPError.protocolError("phone returned no data at offset \(offset)") }
                    offset = written
                }
            }
        }
        guard written == obj.size else { throw MTPError.io("Size mismatch: got \(written) bytes, expected \(obj.size)") }
        if let m = obj.modified {
            var times = [timespec(tv_sec: Int(m.timeIntervalSince1970), tv_nsec: 0), timespec(tv_sec: Int(m.timeIntervalSince1970), tv_nsec: 0)]
            futimens(fd, &times)
        }
        if Darwin.rename(part.path, destination.path) != 0 { throw MTPError.io("Cannot rename into \(destination.path): \(String(cString: strerror(errno)))") }
    }

    /// Uploads a local file into `parent` (a folder handle or `MTPSession.root`). Streams from disk.
    @discardableResult
    public func upload(_ file: URL, storage: UInt32, parent: UInt32, name: String? = nil,
                       progress: ((UInt64, UInt64) -> Void)? = nil) throws -> MTPObject {
        let source = try FileSource(url: file)
        progress?(0, source.count)
        let fileName = name ?? file.lastPathComponent
        let modified = (try? FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) ?? nil
        let large = source.count >= largeFileThreshold
        var info = ObjectInfo()
        info.storageID = storage
        info.format = ObjectFormat.undefined
        info.compressedSize = large ? 0xFFFF_FFFF : UInt32(source.count)
        info.parent = parent
        info.fileName = fileName
        if let m = modified { info.modificationDate = PTPDate.format(m) }
        // Android's edit extensions allow a segmented upload: create an empty file, then append segments.
        let segmented = source.count > partialSegment &&
            [OpCode.beginEditObject, OpCode.sendPartialObject, OpCode.endEditObject].allSatisfy(deviceInfo.supports)
        if segmented { info.compressedSize = 0 }
        let r = try transact(OpCode.sendObjectInfo, [storage, parent], send: DataBlobSource(info.encoded()))
        guard r.params.count >= 3 else { throw MTPError.protocolError("SendObjectInfo returned no handle") }
        let handle = r.params[2]
        var editing = false
        do {
            if segmented {
                try transact(OpCode.sendObject, send: DataBlobSource(Data()))
                try transact(OpCode.beginEditObject, [handle])
                editing = true
                var offset: UInt64 = 0
                while offset < source.count {
                    if offset > 0 { betweenSegments?() }
                    if shouldCancel() { throw MTPError.cancelled }
                    let len = min(partialSegment, source.count - offset)
                    let base = offset
                    try transact(OpCode.sendPartialObject, [handle, UInt32(offset & 0xFFFF_FFFF), UInt32(offset >> 32), UInt32(len)],
                                 send: LimitedSource(source, count: len), progress: { progress?(base + $0, source.count) })
                    offset += len
                }
                editing = false
                try transact(OpCode.endEditObject, [handle])
            } else {
                try transact(OpCode.sendObject, send: source, unknownLength: large, progress: { progress?($0, source.count) })
            }
        } catch {
            if case MTPError.cancelled = error {} else { drain() }
            if editing { _ = try? transact(OpCode.endEditObject, [handle]) }
            _ = try? transact(OpCode.deleteObject, [handle, 0])   // don't leave a partial file on the phone
            throw error
        }
        return MTPObject(handle: handle, storageID: storage, parent: parent == MTPSession.root ? 0 : parent, name: fileName,
                         format: ObjectFormat.undefined, size: source.count, modified: modified)
    }

    // MARK: - Folder and file operations

    @discardableResult
    public func makeFolder(_ name: String, storage: UInt32, parent: UInt32) throws -> MTPObject {
        var info = ObjectInfo()
        info.storageID = storage
        info.format = ObjectFormat.association
        info.associationType = 1          // generic folder
        info.parent = parent
        info.fileName = name
        let r = try transact(OpCode.sendObjectInfo, [storage, parent], send: DataBlobSource(info.encoded()))
        guard r.params.count >= 3 else { throw MTPError.protocolError("SendObjectInfo returned no handle") }
        return MTPObject(handle: r.params[2], storageID: storage, parent: parent == MTPSession.root ? 0 : parent, name: name,
                         format: ObjectFormat.association, size: 0, modified: Date())
    }

    /// Deletes a file, or a folder with everything in it.
    public func delete(_ obj: MTPObject) throws {
        try transact(OpCode.deleteObject, [obj.handle, 0])
    }

    public func rename(_ obj: MTPObject, to newName: String) throws {
        var w = ByteWriter()
        w.string(newName)
        try transact(OpCode.setObjectPropValue, [obj.handle, UInt32(PropCode.fileName)], send: DataBlobSource(w.data))
    }

    /// Moves into another folder (`MTPSession.root` for the storage root).
    public func move(_ obj: MTPObject, toStorage storage: UInt32, parent: UInt32) throws {
        guard deviceInfo.supports(OpCode.moveObject) else { throw MTPError.unsupported("moving files") }
        // PTP: a new parent of 0 means the storage root.
        try transact(OpCode.moveObject, [obj.handle, storage, parent == MTPSession.root ? 0 : parent])
    }
}
