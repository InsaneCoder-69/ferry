import Foundation
import MTPKit

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
mtpcli: copy files to and from an Android phone over USB (MTP).

usage: mtpcli [options] <command> [arguments]

commands:
  devices                       list connected phones
  info                          phone model, capabilities and storage space
  ls [path]                     list a folder (default: storage root)
  get <phone-path> [local]      copy a file from the phone (resumable with --resume)
  put <local-file> [phone-dir]  copy a file to the phone (default: storage root)
  mkdir <phone-path>            create a folder
  rm <phone-path>               delete a file (folders need -r)
  mv <phone-path> <new-name | phone-folder>
                                rename, or move into an existing folder
  bench [MiB]                   speed test in a temporary folder (deleted afterwards)

options:
  -d N        use phone N from 'devices' (default 1)
  -s N        use storage N from 'info' (default 1)
  -l          long listing (size, date)
  -r          allow deleting folders with everything in them
  -f          overwrite existing files; with mkdir, skip the duplicate-name check
  --resume    continue an interrupted 'get'
  --slow-list don't use GetObjectPropList (for troubleshooting)

paths: "/DCIM/Camera/IMG_1.jpg" from the storage root, or "@0x2a/name" from an object handle.
"""

// MARK: - arguments
var args = Array(CommandLine.arguments.dropFirst())
var deviceIndex = 1, storageIndex = 1
var longList = false, recursive = false, force = false, resume = false, slowList = false
var positional: [String] = []
while !args.isEmpty {
    let a = args.removeFirst()
    switch a {
    case "-d": deviceIndex = Int(args.isEmpty ? "" : args.removeFirst()) ?? 0
    case "-s": storageIndex = Int(args.isEmpty ? "" : args.removeFirst()) ?? 0
    case "-l": longList = true
    case "-r": recursive = true
    case "-f": force = true
    case "--resume": resume = true
    case "--slow-list": slowList = true
    case "-h", "--help", "help": print(usage); exit(0)
    default: positional.append(a)
    }
}
guard let command = positional.first else { print(usage); exit(64) }
let operands = Array(positional.dropFirst())

// MARK: - helpers
// Ctrl-C must not interrupt the thread doing USB I/O: a signal aborts the in-flight request
// (kIOReturnAborted) and leaves the phone mid-transfer. So the signal itself is ignored and delivered
// through a dispatch source on another thread; transfers poll the flag and stop at a clean boundary.
var cancelRequested: sig_atomic_t = 0
signal(SIGINT, SIG_IGN)
let sigintSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
sigintSource.setEventHandler {
    if cancelRequested != 0 { exit(130) }     // second Ctrl-C: quit immediately
    cancelRequested = 1
    FileHandle.standardError.write("\nstopping at the next safe point (Ctrl-C again to quit now)...\n".data(using: .utf8)!)
}
sigintSource.resume()

func fail(_ message: String, _ code: Int32 = 1) -> Never {
    FileHandle.standardError.write("mtpcli: \(message)\n".data(using: .utf8)!)
    exit(code)
}

func bytes(_ n: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file) }

final class Progress {
    let label: String
    let start = Date()
    var last = Date.distantPast
    var first: UInt64? = nil      // bytes already there when we started (resume): excluded from the speed
    var lastDone: UInt64 = 0
    init(_ label: String) { self.label = label }
    func update(_ done: UInt64, _ total: UInt64) {
        if first == nil { first = done }
        lastDone = done
        let now = Date()
        guard now.timeIntervalSince(last) >= 0.1 || done == total else { return }
        last = now
        let t = max(now.timeIntervalSince(start), 0.001)
        let rate = Double(done - min(first ?? 0, done)) / t
        let eta = rate > 0 && total > done ? String(format: "  ETA %.0fs", Double(total - done) / rate) : ""
        let pct = total > 0 ? String(format: "%3.0f%%", Double(done) * 100 / Double(total)) : ""
        FileHandle.standardError.write(String(format: "\r\u{1B}[K%@  %@  %@ / %@  %.1f MB/s%@", label, pct, bytes(done), bytes(total), rate / 1e6, eta).data(using: .utf8)!)
    }
    func finish(_ total: UInt64) {
        let t = max(Date().timeIntervalSince(start), 0.001)
        let moved = total - min(first ?? 0, total)
        let note = moved < total ? " (resumed: \(bytes(moved)) transferred)" : ""
        FileHandle.standardError.write(String(format: "\r\u{1B}[K%@  %@ in %.1fs (%.1f MB/s)%@\n", label, bytes(total), t, Double(moved) / t / 1e6, note).data(using: .utf8)!)
    }
}

func splitParent(_ path: String) -> (parent: String, name: String) {
    let trimmed = path.hasSuffix("/") ? String(path.dropLast()) : path
    guard let slash = trimmed.lastIndex(of: "/") else { return ("", trimmed) }
    return (String(trimmed[..<slash]), String(trimmed[trimmed.index(after: slash)...]))
}

func openDevice() throws -> USBTransport {
    let devices = USBTransport.discover()
    guard !devices.isEmpty else { throw MTPError.noDevice }
    guard deviceIndex >= 1, deviceIndex <= devices.count else { fail("no phone number \(deviceIndex); see 'mtpcli devices'") }
    return try USBTransport(devices[deviceIndex - 1], transferSize: (ProcessInfo.processInfo.environment["MTP_XFER_KB"].flatMap { Int($0) } ?? 1024) << 10)
}

/// Opens the phone, runs `body`, always closes the session (handing the phone back to macOS).
func withSession(needStorage: Bool = true, _ body: (MTPSession, UInt32) throws -> Void) {
    do {
        let session = MTPSession(transport: try openDevice())
        session.shouldCancel = { cancelRequested != 0 }
        session.useFastListing = !slowList
        defer { session.close() }
        try session.open()
        var storage: UInt32 = 0
        if needStorage {
            let ids = try session.storageIDs()
            guard !ids.isEmpty else { throw MTPError.noStorage }
            guard storageIndex >= 1, storageIndex <= ids.count else { throw MTPError.io("no storage number \(storageIndex); see 'mtpcli info'") }
            storage = ids[storageIndex - 1]
        }
        try body(session, storage)
    } catch let e as MTPError {
        if case .cancelled = e { FileHandle.standardError.write("\n".data(using: .utf8)!) }
        fail(e.description)
    } catch {
        fail("\(error)")
    }
}

func folderHandle(_ obj: MTPObject?, _ path: String) throws -> (handle: UInt32, storage: UInt32?) {
    guard let o = obj else { return (MTPSession.root, nil) }
    guard o.isFolder else { throw MTPError.notAFolder(path) }
    return (o.handle, o.storageID)
}

// MARK: - commands
switch command {
case "devices":
    let devices = USBTransport.discover()
    if devices.isEmpty { fail(MTPError.noDevice.description) }
    for (i, d) in devices.enumerated() {
        let status = d.owner.map { "in use by \($0)" } ?? "available"
        print(String(format: "%d  %@  (%04x:%04x)  %@", i + 1, d.name, d.vendorID, d.productID, status))
    }

case "status", "reset":
    // USB-level check that opens no session and reads no files. 'reset' also sends PTP Device Reset.
    do {
        let t = try openDevice()
        func show(_ label: String) {
            if let s = t.deviceStatus() {
                print("\(label): 0x\(String(s.code, radix: 16)) " + s.raw.map { String(format: "%02x", $0) }.joined(separator: " "))
            } else { print("\(label): no reply") }
        }
        show("status")
        if command == "reset" {
            print("device reset: \(t.resetDevice() ? "sent" : "refused")")
            t.clearStalls()
            show("status")
        }
        t.close()
    } catch let e as MTPError { fail(e.description) } catch { fail("\(error)") }

case "info":
    withSession(needStorage: false) { s, _ in
        let d = s.deviceInfo
        print("phone:       \(d.manufacturer) \(d.model)")
        print("version:     \(d.deviceVersion)")
        print("extensions:  \(d.extensions)")
        let fast: [(UInt16, String)] = [(OpCode.getObjectPropList, "fast folder listing"), (OpCode.getPartialObject64, "resume, files over 4 GB"),
                                        (OpCode.sendPartialObject, "partial upload"), (OpCode.moveObject, "move"), (OpCode.copyObject, "copy on phone")]
        print("features:    " + fast.map { "\(d.supports($0.0) ? "+" : "-")\($0.1)" }.joined(separator: ", "))
        let ids = try s.storageIDs()
        if ids.isEmpty { print("storage:     none visible (unlock the phone)") }
        for (i, id) in ids.enumerated() {
            let si = try s.storageInfo(id)
            print(String(format: "storage %d:   %@: %@ free of %@%@", i + 1, si.description.isEmpty ? String(format: "0x%08x", id) : si.description,
                         bytes(si.freeSpace), bytes(si.maxCapacity), si.isReadOnly ? " (read-only)" : ""))
        }
    }

case "ls":
    let path = operands.first ?? "/"
    withSession { s, storage in
        let target = try s.resolve(path, storage: storage)
        var items: [MTPObject]
        if let t = target, !t.isFolder {
            items = [t]
        } else {
            let (h, st) = try folderHandle(target, path)
            items = try s.children(of: h, storage: st ?? storage)
        }
        items.sort { ($0.isFolder ? 0 : 1, $0.name.lowercased()) < ($1.isFolder ? 0 : 1, $1.name.lowercased()) }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm"
        for o in items {
            if longList {
                let size = o.isFolder ? "-" : bytes(o.size)
                let date = o.modified.map { df.string(from: $0) } ?? "                "
                print(String(format: "%@  %10@  %@  %@%@", o.isFolder ? "d" : "-", size, date, o.name, o.isFolder ? "/" : ""))
            } else {
                print(o.name + (o.isFolder ? "/" : ""))
            }
        }
    }

case "get":
    guard let remote = operands.first else { fail("usage: mtpcli get <phone-path> [local]") }
    withSession { s, storage in
        guard let obj = try s.resolve(remote, storage: storage) else { throw MTPError.isAFolder("/") }
        if obj.isFolder { throw MTPError.isAFolder(remote) }
        var dest = URL(fileURLWithPath: operands.count > 1 ? operands[1] : obj.name)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: dest.path, isDirectory: &isDir), isDir.boolValue {
            dest.appendPathComponent(obj.name)
        }
        if FileManager.default.fileExists(atPath: dest.path) && !force { throw MTPError.alreadyExists(dest.path + " (use -f to overwrite)") }
        let p = Progress("get \(obj.name)")
        try s.download(obj, to: dest, resume: resume, progress: p.update)
        p.finish(obj.size)
    }

case "put":
    guard let local = operands.first else { fail("usage: mtpcli put <local-file> [phone-dir]") }
    let file = URL(fileURLWithPath: local)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: file.path, isDirectory: &isDir) else { fail("no such file: \(local)") }
    if isDir.boolValue { fail("\(local) is a folder; folder upload is not supported yet") }
    let dir = operands.count > 1 ? operands[1] : "/"
    withSession { s, storage in
        let (parent, st) = try folderHandle(try s.resolve(dir, storage: storage), dir)
        let target = st ?? storage
        if let existing = try s.find(file.lastPathComponent, in: parent, storage: target) {
            guard force, !existing.isFolder else { throw MTPError.alreadyExists(file.lastPathComponent + (existing.isFolder ? "" : " (use -f to overwrite)")) }
            try s.delete(existing)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? UInt64) ?? 0
        if let free = try? s.storageInfo(target).freeSpace, free < size { throw MTPError.response(op: OpCode.sendObjectInfo, code: 0x200C) }
        let p = Progress("put \(file.lastPathComponent)")
        let obj = try s.upload(file, storage: target, parent: parent, progress: p.update)
        p.finish(obj.size)
    }

case "mkdir":
    guard let path = operands.first else { fail("usage: mtpcli mkdir <phone-path>") }
    let (parentPath, name) = splitParent(path)
    guard !name.isEmpty else { fail("missing folder name") }
    withSession { s, storage in
        let (parent, st) = try folderHandle(try s.resolve(parentPath, storage: storage), parentPath)
        if !force, try s.find(name, in: parent, storage: st ?? storage) != nil { throw MTPError.alreadyExists(path) }
        let f = try s.makeFolder(name, storage: st ?? storage, parent: parent)
        print(String(format: "created %@ (@0x%x)", path, f.handle))
    }

case "rm":
    guard let path = operands.first else { fail("usage: mtpcli rm [-r] <phone-path>") }
    withSession { s, storage in
        guard let obj = try s.resolve(path, storage: storage) else { throw MTPError.io("refusing to delete a storage root") }
        if obj.isFolder && !recursive { throw MTPError.isAFolder("\(path) (use -r to delete it and everything in it)") }
        try s.delete(obj)
        print("deleted \(path)")
    }

case "mv":
    guard operands.count == 2 else { fail("usage: mtpcli mv <phone-path> <new-name | phone-folder>") }
    let (src, dst) = (operands[0], operands[1])
    withSession { s, storage in
        guard let obj = try s.resolve(src, storage: storage) else { throw MTPError.io("cannot move a storage root") }
        if !dst.contains("/") && !dst.hasPrefix("@") {
            if try s.find(dst, in: obj.parent == 0 ? MTPSession.root : obj.parent, storage: obj.storageID) != nil { throw MTPError.alreadyExists(dst) }
            try s.rename(obj, to: dst)
            print("renamed to \(dst)")
        } else {
            let (parent, st) = try folderHandle(try s.resolve(dst, storage: storage), dst)
            try s.move(obj, toStorage: st ?? storage, parent: parent)
            print("moved into \(dst)")
        }
    }

case "bench":
    let mib = UInt64(operands.first.flatMap { Int($0) } ?? 256)
    withSession { s, storage in
        // MTP_SEGMENT_MB=n: upload in n MiB edit segments; 0 = one plain SendObject (to compare phones' speeds).
        if let v = ProcessInfo.processInfo.environment["MTP_SEGMENT_MB"].flatMap({ UInt64($0) }) {
            s.partialSegment = v == 0 ? .max : v << 20
            print("segment: \(v == 0 ? "none (one SendObject)" : "\(v) MiB")")
        }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mtpcli-bench-\(getpid())")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let src = tmp.appendingPathComponent("random.bin"), back = tmp.appendingPathComponent("back.bin")
        // random test data, written in 1 MiB blocks (odd total so the last packet is short)
        let total = Int(mib << 20) + 12345
        FileManager.default.createFile(atPath: src.path, contents: nil)
        let fh = try FileHandle(forWritingTo: src)
        var block = Data(count: 1 << 20)
        var left = total
        while left > 0 {
            let n = min(left, block.count)
            block.withUnsafeMutableBytes { _ = SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
            fh.write(block.prefix(n)); left -= n
        }
        try fh.close()

        let folder = try s.makeFolder("mtpcli-bench-\(Int(Date().timeIntervalSince1970))", storage: storage, parent: MTPSession.root)
        var cleanupNeeded = true
        defer {
            if cleanupNeeded {
                cancelRequested = 0
                _ = try? s.delete(folder)
                print((try? s.object(folder.handle)) == nil ? "cleanup: test folder deleted" : "cleanup: WARNING, test folder still on the phone")
            }
        }
        let up = Progress("upload  ")
        let obj = try s.upload(src, storage: storage, parent: folder.handle, progress: up.update)
        up.finish(obj.size)
        let down = Progress("download")
        try s.download(obj, to: back, progress: down.update)
        down.finish(obj.size)
        let same = FileManager.default.contentsEqual(atPath: src.path, andPath: back.path)
        print("verify:  \(same ? "identical" : "MISMATCH")")
        try s.delete(folder)
        cleanupNeeded = false
        print((try? s.object(folder.handle)) == nil ? "cleanup: test folder deleted" : "cleanup: WARNING, test folder still on the phone")
        if !same { exit(2) }
    }

default:
    fail("unknown command '\(command)'. Run 'mtpcli help'.", 64)
}
