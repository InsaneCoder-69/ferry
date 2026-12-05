// Offline tests for MTPKit against FakePhone. Run: swift run mtpkit-selftest
import Foundation
import MTPKit
import FakePhone

setvbuf(stdout, nil, _IOLBF, 0)
var passed = 0, failed = 0
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mtpkit-selftest-\(getpid())")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

func check(_ cond: Bool, _ what: String, file: String = #file, line: Int = #line) {
    if cond { passed += 1 } else { failed += 1; print("  FAIL line \(line): \(what)") }
}
func test(_ name: String, _ body: () throws -> Void) {
    let before = failed
    do { try body() } catch { failed += 1; print("  FAIL: threw \(error)") }
    print("\(failed == before ? "ok  " : "FAIL") \(name)")
}
func randomData(_ n: Int, seed: UInt64) -> Data {
    var x = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    return Data((0..<n).map { _ in x ^= x << 13; x ^= x >> 7; x ^= x << 17; return UInt8(truncatingIfNeeded: x) })
}
func writeFile(_ name: String, _ data: Data) -> URL {
    let u = tmp.appendingPathComponent(name); try! data.write(to: u); return u
}
func newSession(_ phone: FakePhone) throws -> MTPSession {
    let s = MTPSession(transport: phone)
    try s.open()
    return s
}

// MARK: -

test("open drains a stale reply and reads DeviceInfo") {
    let phone = FakePhone()
    phone.leaveStaleReply()
    let s = try newSession(phone)
    check(s.deviceInfo.model == "Pixel Fake", "model parsed")
    check(s.deviceInfo.isAndroid, "android extension detected")
    check(s.deviceInfo.supports(OpCode.getPartialObject64), "ops parsed")
    check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
}

test("open tolerates an already-open session") {
    let phone = FakePhone()
    phone.sessionOpen = true
    let s = try newSession(phone)
    check(s.isOpen, "session usable")
}

test("storages") {
    let phone = FakePhone()
    let s = try newSession(phone)
    let ids = try s.storageIDs()
    check(ids == [phone.storageID], "storage IDs")
    let info = try s.storageInfo(ids[0])
    check(info.description == "Internal shared storage" && info.freeSpace == 1_000_000_000, "storage info")
}

for fast in [true, false] {
    test("folders, listing, paths (\(fast ? "GetObjectPropList" : "GetObjectHandles fallback"))") {
        let phone = FakePhone()
        phone.supportsPropList = fast
        let s = try newSession(phone)
        let st = phone.storageID
        let top = try s.makeFolder("Test", storage: st, parent: MTPSession.root)
        let sub = try s.makeFolder("Sub Folder", storage: st, parent: top.handle)
        _ = try s.makeFolder("Ünïcødé 文件夹", storage: st, parent: top.handle)
        let rootKids = try s.children(of: MTPSession.root, storage: st)
        check(rootKids.map(\.name) == ["Test"], "root lists Test: \(rootKids.map(\.name))")
        let kids = try s.children(of: top.handle, storage: st)
        check(Set(kids.map(\.name)) == ["Sub Folder", "Ünïcødé 文件夹"], "folder lists its children only (not itself): \(kids.map(\.name))")
        check(kids.allSatisfy(\.isFolder), "children are folders")
        check(try s.resolve("/Test/Sub Folder", storage: st)?.handle == sub.handle, "resolve absolute path")
        check(try s.resolve("/test/sub folder", storage: st)?.handle == sub.handle, "resolve case-insensitively")
        check(try s.resolve(String(format: "@0x%x/Sub Folder", top.handle), storage: st)?.handle == sub.handle, "resolve from @handle")
        check(try s.resolve("/", storage: st) == nil, "root resolves to nil")
        check(try s.resolve("/Test/Ünïcødé 文件夹", storage: st) != nil, "unicode names round-trip")
        do { _ = try s.resolve("/Test/missing", storage: st); check(false, "missing path throws") }
        catch MTPError.notFound { check(true, "missing path throws notFound") }
        check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
    }
}

test("upload + download, sizes around packet and transfer boundaries") {
    let phone = FakePhone(transferSize: 4096)
    let s = try newSession(phone)
    let folder = try s.makeFolder("T", storage: phone.storageID, parent: MTPSession.root)
    // 12-byte header: 500 and 1012 end exactly on a 512-byte packet; 4084 fills one 4096 transfer; 12276 fills three.
    for (i, size) in [0, 1, 499, 500, 501, 1012, 4084, 4085, 12276, 100_000, 1_000_003].enumerated() {
        let data = randomData(size, seed: UInt64(i + 1))
        let src = writeFile("up-\(size).bin", data)
        var lastProgress: UInt64 = 0
        let obj = try s.upload(src, storage: phone.storageID, parent: folder.handle, progress: { done, _ in lastProgress = done })
        check(phone.objects[obj.handle]?.data == data, "phone received \(size) bytes intact")
        check(lastProgress == UInt64(size), "upload progress reached \(size)")
        let info = try s.object(obj.handle)
        check(info.size == UInt64(size) && info.name == "up-\(size).bin", "ObjectInfo for \(size)")
        let dst = tmp.appendingPathComponent("down-\(size).bin")
        try s.download(info, to: dst)
        check((try? Data(contentsOf: dst)) == data, "download of \(size) bytes intact")
        check(!FileManager.default.fileExists(atPath: dst.path + ".mtpart"), "partial file renamed for \(size)")
    }
    check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
}

test("resume an interrupted download with GetPartialObject64") {
    let phone = FakePhone()
    let s = try newSession(phone)
    s.partialSegment = 65_536
    let data = randomData(300_007, seed: 42)
    let obj = try s.upload(writeFile("big.bin", data), storage: phone.storageID, parent: MTPSession.root)
    let dst = tmp.appendingPathComponent("resumed.bin")
    try data.prefix(123_456).write(to: URL(fileURLWithPath: dst.path + ".mtpart"))   // what a cut-off download leaves behind
    try s.download(try s.object(obj.handle), to: dst, resume: true)
    check((try? Data(contentsOf: dst)) == data, "resumed file intact")
    check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
}

test("4 GB-style objects: 0xFFFFFFFF sizes and lengths (threshold lowered to 200 KB)") {
    let phone = FakePhone()
    phone.largeThreshold = 200_000
    let s = try newSession(phone)
    s.largeFileThreshold = 200_000
    s.partialSegment = 100_000
    // 204788 + 12 header = 400 packets exactly: the unknown-length upload must end with a zero-length packet.
    for size in [300_001, 204_788] {
        let data = randomData(size, seed: UInt64(size))
        let obj = try s.upload(writeFile("large-\(size).bin", data), storage: phone.storageID, parent: MTPSession.root)
        check(phone.objects[obj.handle]?.data == data, "unknown-length upload of \(size) intact")
        let info = try s.object(obj.handle)
        check(info.size == UInt64(size), "64-bit size via ObjectSize property: \(info.size)")
        let dst = tmp.appendingPathComponent("large-down-\(size).bin")
        try s.download(info, to: dst)
        check((try? Data(contentsOf: dst)) == data, "segmented download of \(size) intact")
    }
    check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
}

test("rename, move, delete") {
    let phone = FakePhone()
    let s = try newSession(phone)
    let st = phone.storageID
    let a = try s.makeFolder("A", storage: st, parent: MTPSession.root)
    let b = try s.makeFolder("B", storage: st, parent: a.handle)
    let f = try s.upload(writeFile("f.txt", Data("hello".utf8)), storage: st, parent: a.handle)
    try s.rename(f, to: "g.txt")
    check(try s.resolve("/A/g.txt", storage: st)?.handle == f.handle, "renamed")
    try s.move(try s.object(f.handle), toStorage: st, parent: b.handle)
    check(try s.resolve("/A/B/g.txt", storage: st)?.handle == f.handle, "moved into folder")
    try s.move(try s.object(f.handle), toStorage: st, parent: MTPSession.root)
    check(try s.resolve("/g.txt", storage: st)?.handle == f.handle, "moved to root")
    try s.delete(a)
    check(phone.objects[a.handle] == nil && phone.objects[b.handle] == nil, "folder deleted recursively")
    do { _ = try s.object(b.handle); check(false, "deleted handle is gone") }
    catch MTPError.response(_, let code) { check(code == 0x2009, "deleted handle -> invalid object handle") }
    check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
}

test("errors: downloading a folder, missing parent") {
    let phone = FakePhone()
    let s = try newSession(phone)
    let d = try s.makeFolder("D", storage: phone.storageID, parent: MTPSession.root)
    do { try s.download(d, to: tmp.appendingPathComponent("x")); check(false, "folder download throws") }
    catch MTPError.isAFolder { check(true, "folder download -> isAFolder") }
    do { _ = try s.makeFolder("x", storage: phone.storageID, parent: 0xDEAD); check(false, "bad parent throws") }
    catch MTPError.response(_, let code) { check(code == 0x201A, "bad parent -> invalid parent object") }
    // the session keeps working after errors
    check(try s.children(of: MTPSession.root, storage: phone.storageID).count == 1, "session still usable")
}

test("segmented upload via Android edit operations") {
    let phone = FakePhone()
    let s = try newSession(phone)
    s.partialSegment = 65_536
    let data = randomData(300_007, seed: 11)
    var last: UInt64 = 0
    let obj = try s.upload(writeFile("seg.bin", data), storage: phone.storageID, parent: MTPSession.root, progress: { d, _ in last = d })
    check(phone.objects[obj.handle]?.data == data, "segmented upload intact")
    check(phone.editsCommitted == 1 && phone.editing.isEmpty, "edit begun and committed once")
    check(last == UInt64(data.count), "progress reached the end")
    check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
}

// Phones may ignore the PTP Cancel request (a realme phone does), so cancelling must never leave
// the protocol mid-data-phase. Each case checks the session keeps working afterwards.
for (segmented, label) in [(true, "segmented"), (false, "phone without segmented operations")] {
    test("cancel a download (\(label))") {
        let phone = FakePhone()
        phone.supportsPartial64 = segmented
        let s = try newSession(phone)
        s.partialSegment = 65_536
        let data = randomData(400_000, seed: 3)
        let obj = try s.upload(writeFile("c.bin", data), storage: phone.storageID, parent: MTPSession.root)
        var calls = 0
        s.shouldCancel = { calls += 1; return calls > 30 }
        let dst = tmp.appendingPathComponent("cancel-\(segmented).bin")
        do { try s.download(obj, to: dst); check(false, "cancel throws") }
        catch MTPError.cancelled { check(true, "cancelled") }
        check(!FileManager.default.fileExists(atPath: dst.path), "no final file after cancel")
        s.shouldCancel = { false }
        check(try s.storageIDs() == [phone.storageID], "session usable after cancel")
        if segmented {
            try s.download(obj, to: dst, resume: true)
            check((try? Data(contentsOf: dst)) == data, "resume after cancel gives the whole file")
        }
        check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
    }
    test("cancel an upload (\(label))") {
        let phone = FakePhone()
        phone.supportsEdit = segmented
        let s = try newSession(phone)
        s.partialSegment = 65_536
        var calls = 0
        s.shouldCancel = { calls += 1; return calls > 30 }
        do { _ = try s.upload(writeFile("u.bin", randomData(400_000, seed: 5)), storage: phone.storageID, parent: MTPSession.root); check(false, "cancel throws") }
        catch MTPError.cancelled { check(true, "cancelled") }
        s.shouldCancel = { false }
        check(phone.objects.isEmpty, "partial file removed from the phone: \(phone.objects.values.map(\.name))")
        check(phone.editing.isEmpty, "no edit left open")
        check(try s.storageIDs() == [phone.storageID], "session usable after cancel")
        check(phone.violations.isEmpty, "no protocol violations: \(phone.violations)")
    }
}

print("\n\(passed) checks passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
