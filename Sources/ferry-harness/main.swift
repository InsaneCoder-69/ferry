// Headless tests of FerryCore (the app's device and transfer layer) against the simulated phone.
// Run: swift run ferry-harness
import Foundation
import MTPKit
import FerryCore
import FakePhone
import LinkCore

setvbuf(stdout, nil, _IOLBF, 0)
var passed = 0, failed = 0
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-harness-\(getpid())")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

func check(_ cond: Bool, _ what: String, line: Int = #line) {
    if cond { passed += 1 } else { failed += 1; print("  FAIL line \(line): \(what)") }
}
func test(_ name: String, _ body: () throws -> Void) {
    let before = failed
    do { try body() } catch { failed += 1; print("  FAIL: threw \(error)") }
    print("\(failed == before ? "ok  " : "FAIL") \(name)")
}
/// Spins the main run loop (PhoneController delivers on the main queue) until `cond` or timeout.
@discardableResult
func wait(_ seconds: Double = 5, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !cond() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    return cond()
}
func random(_ n: Int, _ seed: UInt64) -> Data {
    var x = seed &* 0x9E37_79B9_7F4A_7C15 | 1
    return Data((0..<n).map { _ in x ^= x << 13; x ^= x >> 7; x ^= x << 17; return UInt8(truncatingIfNeeded: x) })
}
func file(_ rel: String, _ data: Data) -> URL {
    let u = tmp.appendingPathComponent(rel)
    try! FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! data.write(to: u)
    return u
}

/// A controller with a ready simulated phone. `segment` shrinks transfer segments so cancel/yield paths run.
func ready(confine: ((FakeProvider) -> UInt32)? = nil, segment: UInt64? = nil, setup: ((FakeProvider) -> Void)? = nil)
    -> (PhoneController, FakeProvider) {
    let p = FakeProvider(FakePhone())
    setup?(p)
    let c = PhoneController(provider: p, confinedHandle: confine?(p))
    if let segment { c.sessionSetup = { $0.partialSegment = segment } }
    c.start()
    wait { if case .ready = c.state { return true }; return false }
    return (c, p)
}
func list(_ c: PhoneController, _ f: FolderRef) -> Result<[MTPObject], Error>? {
    var r: Result<[MTPObject], Error>?
    c.list(f) { r = $0 }
    wait { r != nil }
    return r
}
func names(_ p: FakeProvider, in parent: UInt32) -> [String] { p.phone.objects.values.filter { $0.parent == parent }.map(\.name).sorted() }
func handle(_ p: FakeProvider, _ name: String, in parent: UInt32) -> UInt32? { p.phone.objects.first { $0.value.parent == parent && $0.value.name == name }?.key }
func idle(_ c: PhoneController, _ seconds: Double = 10) -> Bool { wait(seconds) { !c.hasActiveTransfers } }

let S = FakePhone().storageID
func root() -> FolderRef { FolderRef(storage: S, handle: MTPSession.root) }

// MARK: - Device states

test("connects and shows storages") {
    let (c, _) = ready()
    check(c.state == .ready("Pixel Fake"), "ready")
    check(c.storages.count == 1 && c.storages[0].info.description == "Internal shared storage", "storage listed")
}

test("no phone, then hot-plug") {
    let p = FakeProvider(FakePhone()); p.pluggedIn = false
    let c = PhoneController(provider: p); c.start()
    check(wait { c.state == .searching }, "searching without a phone")
    p.pluggedIn = true; p.notify()
    check(wait { c.state == .ready("Pixel Fake") }, "ready after plug-in")
}

test("busy (macOS holds the phone), then released") {
    let p = FakeProvider(FakePhone()); p.busyOwner = "ptpcamerad"
    let c = PhoneController(provider: p); c.start()
    check(wait { if case .busy = c.state { return true }; return false }, "busy state")
    if case .busy(_, let m) = c.state { check(m.contains("Photos"), "message tells the user what to quit") }
    p.busyOwner = nil
    check(wait(4) { c.state == .ready("Pixel Fake") }, "retries by itself and connects")
}

test("locked phone, then unlocked") {
    let p = FakeProvider(FakePhone()); p.phone.locked = true
    let c = PhoneController(provider: p); c.start()
    check(wait { c.state == .locked("Pixel Fake") }, "locked state")
    p.phone.locked = false
    check(wait(4) { c.state == .ready("Pixel Fake") }, "ready after unlock")
    check(c.storages.count == 1, "storages loaded")
}

// MARK: - Confinement (the guard used when testing on a personal phone)

test("confined mode never lists outside the test folder") {
    var a: UInt32 = 0, b: UInt32 = 0, inner: UInt32 = 0, secret: UInt32 = 0
    let (c, p) = ready(confine: { p in
        a = p.add("TestFolder", folder: true); b = p.add("Personal", folder: true)
        inner = p.add("inner", folder: true, parent: a); p.add("x.txt", parent: a, size: 10)
        secret = p.add("secret", folder: true, parent: b)
        return a
    })
    _ = p
    check(c.confinedFolder == FolderRef(storage: S, handle: a) && c.confinedName == "TestFolder", "confined folder resolved")
    guard case .success(let kids)? = list(c, FolderRef(storage: S, handle: a)) else { check(false, "list confined folder"); return }
    check(kids.map(\.name).sorted() == ["inner", "x.txt"], "confined folder listed")
    check(((try? list(c, FolderRef(storage: S, handle: inner))?.get()) ?? nil) != nil, "child folder allowed after its parent was listed")
    for (what, f) in [("root", root()), ("sibling", FolderRef(storage: S, handle: b)), ("folder inside sibling", FolderRef(storage: S, handle: secret))] {
        if case .failure? = list(c, f) {} else { check(false, "listing \(what) must be refused") }
    }
    var err: Error?; var called = false
    c.delete([MTPObject(handle: secret, storageID: S, parent: b, name: "secret", format: ObjectFormat.association, size: 0, modified: nil)]) { err = $0; called = true }
    wait { called }
    check(err != nil && p.phone.objects[secret] != nil, "deleting outside refused")
}

test("confined to a missing handle fails instead of browsing") {
    let p = FakeProvider(FakePhone())
    let c = PhoneController(provider: p, confinedHandle: 0x999); c.start()
    check(wait { if case .failed = c.state { return true }; return false }, "failed state")
}

test("test-folder mode: creates its own folder, never lists the top, deletes it after") {
    let p = FakeProvider(FakePhone())
    p.add("Personal", folder: true)
    let c = PhoneController(provider: p, confineToNewFolder: "ferry-e2e-test-1"); c.start()
    check(wait { if case .ready = c.state { return true }; return false }, "ready (state: \(c.state))")
    guard let f = c.confinedFolder else { check(false, "confined folder set"); return }
    check(p.phone.objects[f.handle]?.name == "ferry-e2e-test-1" && p.phone.objects[f.handle]?.parent == 0, "folder created at the top")
    if case .failure? = list(c, root()) {} else { check(false, "listing the top must be refused") }
    let up = file("tf/a.bin", random(70_000, 9))
    c.upload([up], to: f)
    check(idle(c) && names(p, in: f.handle) == ["a.bin"], "upload into the test folder")
    var done = false; var err: Error?
    c.removeCreatedTestFolder { err = $0; done = true }
    check(wait { done } && err == nil, "cleanup reports verified gone")
    check(p.phone.objects[f.handle] == nil && !p.phone.objects.values.contains { $0.name == "a.bin" }, "folder and contents deleted")
    check(names(p, in: 0) == ["Personal"], "owner's files untouched")
    check(p.phone.rootListings == 0, "never listed the top of the storage")
}

test("test-folder mode deletes its folder when the app quits") {
    let p = FakeProvider(FakePhone())
    let c = PhoneController(provider: p, confineToNewFolder: "ferry-e2e-test-2"); c.start()
    check(wait { if case .ready = c.state { return true }; return false }, "ready")
    guard let f = c.confinedFolder else { return }
    c.upload([file("tq/b.bin", random(5_000, 3))], to: f)
    _ = idle(c)
    var done = false
    c.shutdown { done = true }
    check(wait { done }, "shutdown finished")
    check(p.phone.objects[f.handle] == nil && names(p, in: 0).isEmpty, "test folder gone after quit")
    check(!p.phone.sessionOpen, "session closed")
}

test("test-folder mode: phone drops mid-upload, says so plainly, never lists the top") {
    let p = FakeProvider(FakePhone())
    p.add("Personal", folder: true)
    let c = PhoneController(provider: p, confineToNewFolder: "ferry-e2e-test-3"); c.start()
    check(wait { if case .ready = c.state { return true }; return false }, "ready")
    guard let f = c.confinedFolder else { return }
    p.phone.delayPerTransfer = 0.002
    let t = c.upload([file("td/c.bin", random(2_000_000, 4))], to: f)[0]
    check(wait { t.bytesDone > 200_000 }, "upload under way")
    p.pluggedIn = false; p.phone.unplugged = true; p.notify()
    check(idle(c) && wait { c.state == .searching }, "drop noticed")
    p.pluggedIn = true; p.notify()
    var msg = ""
    check(wait { if case .failed(_, let m) = c.state { msg = m; return true }; return false }, "stops after reconnecting")
    check(msg.contains("lost during the test") && msg.contains("ferry-e2e-test-3") && !msg.contains("Not supported"), "plain message: \(msg)")
    check(p.phone.rootListings == 0, "never listed the top of the storage")
    check(wait { !p.phone.sessionOpen }, "session closed")
    check(names(p, in: 0).sorted() == ["Personal", "ferry-e2e-test-3"], "nothing else created or touched")
}

test("a failure after connecting closes the session, so Try Again reconnects") {
    let p = FakeProvider(FakePhone())
    let c = PhoneController(provider: p, confinedHandle: 0x999); c.start()
    check(wait { if case .failed = c.state { return true }; return false }, "failed")
    check(wait { !p.phone.sessionOpen }, "session closed after the failure")
    let h = p.add("Late", folder: true)
    _ = h
    c.devicesChanged()
    check(wait { if case .connecting = c.state { return true }; if case .failed = c.state { return p.phone.sessionOpen == false }; return false }, "Try Again runs a fresh connect")
}

// MARK: - Transfers

test("upload a folder tree, then download it back") {
    var a: UInt32 = 0
    let (c, p) = ready(confine: { p in a = p.add("T", folder: true); return a })
    let src = tmp.appendingPathComponent("tree")
    let files = ["a.bin": random(10_000, 1), "sub/b.bin": random(70_000, 2), "sub/deeper/c.txt": Data("hi".utf8), "sub/empty/": Data()]
    for (k, v) in files { if k.hasSuffix("/") { try FileManager.default.createDirectory(at: src.appendingPathComponent(k), withIntermediateDirectories: true) } else { _ = file("tree/" + k, v) } }
    _ = file("tree/.DS_Store", Data("junk".utf8))
    var changedFolders = Set<FolderRef>()
    c.onContentsChanged = { changedFolders.insert($0) }
    c.upload([src], to: FolderRef(storage: S, handle: a))
    check(idle(c), "upload finished")
    let s = c.summary()
    check(s.filesTotal == 3 && s.filesDone == 3 && s.failed.isEmpty, "3 files copied (\(s.filesDone)/\(s.filesTotal), failed \(s.failed.map(\.status)))")
    check(s.bytesDone == 80_002, "bytes counted: \(s.bytesDone)")
    guard let tree = handle(p, "tree", in: a), let sub = handle(p, "sub", in: tree) else { check(false, "folders created"); return }
    check(names(p, in: tree) == ["a.bin", "sub"], "hidden files skipped: \(names(p, in: tree))")
    check(names(p, in: sub) == ["b.bin", "deeper", "empty"], "nested folders")
    check(p.phone.objects[handle(p, "b.bin", in: sub)!]!.data == files["sub/b.bin"], "content intact")
    check(changedFolders.contains(FolderRef(storage: S, handle: a)), "contents-changed fired")

    let out = tmp.appendingPathComponent("back"); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    let obj = try! list(c, FolderRef(storage: S, handle: a))!.get().first { $0.name == "tree" }!
    c.download([obj], into: out)
    check(idle(c), "download finished")
    check(c.summary().filesDone == 3, "3 files downloaded")
    for (k, v) in files where !k.hasSuffix("/") { check((try? Data(contentsOf: out.appendingPathComponent("tree/" + k))) == v, "\(k) identical") }
    check(FileManager.default.fileExists(atPath: out.appendingPathComponent("tree/sub/empty").path), "empty folder recreated")
    let leftovers = FileManager.default.enumerator(atPath: out.path)!.compactMap { $0 as? String }.filter { $0.hasSuffix(".mtpart") }
    check(leftovers.isEmpty, "no partial files")
}

test("name conflicts: skip keeps the old file, replace swaps it safely") {
    var a: UInt32 = 0
    let (c, p) = ready(confine: { p in a = p.add("T", folder: true); return a })
    let f = FolderRef(storage: S, handle: a)
    let u = file("conf/same.bin", random(5000, 3))
    c.upload([u], to: f); check(idle(c), "first upload")
    let original = p.phone.objects[handle(p, "same.bin", in: a)!]!.data
    try random(6000, 4).write(to: u)
    var asked = 0
    c.conflictHandler = { q in asked += 1; check(q.name == "same.bin" && q.toPhone, "question"); return (.skip, false) }
    c.upload([u], to: f); check(idle(c), "second upload")
    check(asked == 1 && c.summary().skipped == 1, "asked once and skipped")
    check(p.phone.objects[handle(p, "same.bin", in: a)!]!.data == original, "old file kept")
    c.conflictHandler = { _ in (.replace, false) }
    c.upload([u], to: f); check(idle(c), "third upload")
    check(names(p, in: a) == ["same.bin"], "exactly one file, no temp left: \(names(p, in: a))")
    check(p.phone.objects[handle(p, "same.bin", in: a)!]!.data == random(6000, 4), "replaced with the new content")
}

test("stop mid-upload: nothing partial left, later items cancelled") {
    var a: UInt32 = 0
    let (c, p) = ready(confine: { p in a = p.add("T", folder: true); return a }, segment: 64 << 10)
    p.phone.delayPerTransfer = 0.002
    let big = file("stop/big.bin", random(2_000_000, 5)), next = file("stop/next.bin", random(1000, 6))
    let ts = c.upload([big, next], to: FolderRef(storage: S, handle: a))
    check(wait { ts[0].bytesDone > 300_000 }, "upload under way")
    c.cancelAllTransfers()
    check(idle(c), "stopped")
    check(ts[0].status == .cancelled && ts[1].status == .cancelled, "both cancelled: \(ts.map(\.status))")
    check(names(p, in: a).isEmpty, "partial upload removed from the phone: \(names(p, in: a))")
    check(p.phone.editing.isEmpty, "edit session closed")
}

test("browsing stays responsive during a long copy") {
    var a: UInt32 = 0
    let (c, p) = ready(confine: { p in a = p.add("T", folder: true); return a }, segment: 64 << 10)
    p.phone.delayPerTransfer = 0.002
    let t = c.upload([file("long/long.bin", random(3_000_000, 7))], to: FolderRef(storage: S, handle: a))[0]
    check(wait { t.bytesDone > 200_000 }, "copy under way")
    let start = Date()
    let r = list(c, FolderRef(storage: S, handle: a))
    let waited = Date().timeIntervalSince(start)
    check(r != nil && t.status == .running, "folder listed while the copy is still running")
    check(waited < 1.0, String(format: "listing waited %.2f s", waited))
    check(idle(c, 30) && t.status == .done, "copy completed afterwards")
}

test("unplugging mid-download: transfer fails, no partial file, reconnects later") {
    var a: UInt32 = 0
    let (c, p) = ready(confine: { p in a = p.add("T", folder: true); return a }, segment: 64 << 10)
    let h = p.add("movie.bin", parent: a, size: 0)
    p.phone.objects[h]!.data = random(2_000_000, 8)
    p.phone.delayPerTransfer = 0.002
    let obj = try! list(c, FolderRef(storage: S, handle: a))!.get()[0]
    let out = tmp.appendingPathComponent("unplug"); try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: out.appendingPathComponent("x"), withIntermediateDirectories: true)
    let ts = c.download([obj, obj], into: out.appendingPathComponent("x"))
    check(wait { ts[0].bytesDone > 300_000 }, "download under way")
    p.pluggedIn = false; p.phone.unplugged = true; p.notify()
    check(idle(c), "queue settled")
    if case .failed(let m) = ts[0].status { check(m.contains("disconnected"), "says disconnected: \(m)") } else { check(false, "first failed: \(ts[0].status)") }
    check(ts[1].isFinished && ts[1].status != .done, "queued item not run: \(ts[1].status)")
    check(wait { c.state == .searching }, "back to searching")
    let left = (try? FileManager.default.contentsOfDirectory(atPath: out.appendingPathComponent("x").path)) ?? []
    check(left.isEmpty, "no partial file left: \(left)")
    p.pluggedIn = true; p.notify()
    check(wait { c.state == .ready("Pixel Fake") }, "reconnects after plug-in")
}

test("quitting mid-copy closes cleanly") {
    var a: UInt32 = 0
    let (c, p) = ready(confine: { p in a = p.add("T", folder: true); return a }, segment: 64 << 10)
    p.phone.delayPerTransfer = 0.002
    let t = c.upload([file("quit/q.bin", random(2_000_000, 9))], to: FolderRef(storage: S, handle: a))[0]
    check(wait { t.bytesDone > 200_000 }, "copy under way")
    var done = false
    let start = Date()
    c.shutdown { done = true }
    check(wait { done }, "shutdown completed")
    check(Date().timeIntervalSince(start) < 2, "within 2 s")
    check(!p.phone.sessionOpen, "MTP session closed")
    check(names(p, in: a).isEmpty, "partial upload removed")
}

test("quit requested from a main-queue block still finishes (AppKit's terminateLater)") {
    let (c, p) = ready()
    var replied = false, finished = false
    DispatchQueue.main.async {
        // Like NSApp.terminate inside a DispatchQueue.main block: wait for the reply in a nested run loop.
        c.shutdown { replied = true }
        let end = Date().addingTimeInterval(5)
        while !replied && Date() < end { _ = RunLoop.main.run(mode: RunLoop.Mode("NSModalPanelRunLoopMode"), before: Date().addingTimeInterval(0.05)) }
        finished = true
    }
    _ = wait { finished }
    check(replied, "shutdown reply arrives inside the nested run loop")
    check(!p.phone.sessionOpen, "session closed")
}

test("drag-out file promise writes the exact path") {
    var a: UInt32 = 0
    let (c, p) = ready(confine: { p in a = p.add("T", folder: true); return a })
    let h = p.add("photo.jpg", parent: a); p.phone.objects[h]!.data = random(50_000, 10)
    let obj = try! list(c, FolderRef(storage: S, handle: a))!.get()[0]
    let dest = tmp.appendingPathComponent("promise-photo 2.jpg")
    var result: Error?? = nil
    c.download(obj, toExactly: dest) { result = .some($0) }
    check(wait { result != nil }, "completion called")
    check(result! == nil && (try? Data(contentsOf: dest)) == p.phone.objects[h]!.data, "file written and identical")
}

test("folder operations: new folder, rename, delete") {
    var a: UInt32 = 0
    let (c, p) = ready(confine: { p in a = p.add("T", folder: true); return a })
    let f = FolderRef(storage: S, handle: a)
    var made: MTPObject?
    c.makeFolder(named: "untitled folder", in: f) { made = try? $0.get() }
    check(wait { made != nil }, "folder made")
    var e: Error?? = nil
    c.rename(made!, to: "Renamed") { e = .some($0) }
    check(wait { e != nil } && names(p, in: a) == ["Renamed"], "renamed")
    e = nil
    c.delete([made!]) { e = .some($0) }
    check(wait { e != nil } && names(p, in: a).isEmpty, "deleted")
}

test("Mac beacon token: fixed vector shared with the phone (MacTokenTest.java)") {
    // LT = bytes 0x00…0x1F. The same strings are checked on the phone side by android/test/MacTokenTest.java
    // and were computed independently with Python's hmac module.
    let lt = Data(0..<32)
    check(MacBeaconToken.uuidString(secret: lt, slot: 0) == "7A1F0002-49B3-BD8B-C5FB-72E1F97C33B6", "slot 0")
    check(MacBeaconToken.uuidString(secret: lt, slot: 1_984_000) == "7A1F0002-7DD6-9580-5896-E3BDC750D89C", "slot 1984000")
    check(MacBeaconToken.uuidString(secret: lt, slot: 2_000_000_000) == "7A1F0002-6BB3-D46B-9D69-27CE4DC4C92C", "slot 2e9")
    // Both sides derive the same token from the same secret and slot; another secret or slot gives another one.
    let other = Data(repeating: 0xAB, count: 32)
    check(MacBeaconToken.bytes(secret: lt, slot: 7) == MacBeaconToken.bytes(secret: lt, slot: 7), "deterministic")
    check(MacBeaconToken.bytes(secret: lt, slot: 7) != MacBeaconToken.bytes(secret: lt, slot: 8), "slot changes the token")
    check(MacBeaconToken.bytes(secret: lt, slot: 7) != MacBeaconToken.bytes(secret: other, slot: 7), "secret changes the token")
    check(MacBeaconToken.bytes(secret: lt, slot: 7).count == 16 && MacBeaconToken.bytes(secret: lt, slot: 7).prefix(4) == Data([0x7A, 0x1F, 0x00, 0x02]), "16 bytes, fixed prefix")
    check(MacBeaconToken.slot(at: Date(timeIntervalSince1970: 899)) == 0 && MacBeaconToken.slot(at: Date(timeIntervalSince1970: 900)) == 1, "15-minute slots")
}

try? FileManager.default.removeItem(at: tmp)
print("\n\(passed) checks passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
