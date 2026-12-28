// Headless tests of FerryCore (the app's device and transfer layer) against the simulated phone.
// Run: swift run ferry-harness
import Foundation
import MTPKit
import FerryCore
import FakePhone
import LinkCore
import Network

setvbuf(stdout, nil, _IOLBF, 0)

// Cross-language check of the phone's join and resume (run by hand, see docs/LINK-PROTOCOL.md "Device keyring"):
// FERRY_KEYRING_SERVE=<port> swift run ferry-harness serves one Mac with a keyring on 127.0.0.1:<port> (no Bonjour),
// adds whoever asks to join, sends its list to each phone session, prints what happens, and exits after 40 s.
if let p = ProcessInfo.processInfo.environment["FERRY_KEYRING_SERVE"], let port = UInt16(p) {
    final class TCP: LinkTransport {
        let c: NWConnection; init(_ c: NWConnection) { self.c = c }
        var kind: String { "wifi" }; var host: String? { nil }
        func start(queue: DispatchQueue, onFail: @escaping (String) -> Void) {
            c.stateUpdateHandler = { if case .failed(let e) = $0 { onFail("\(e)") }; if case .cancelled = $0 { onFail("cancelled") } }
            c.start(queue: queue)
        }
        func receive(exactly n: Int, _ cb: @escaping (Data?, String?) -> Void) {
            c.receive(minimumIncompleteLength: n, maximumLength: n) { d, _, eof, err in
                if let d, d.count == n { cb(d, nil) } else { cb(nil, err.map { "\($0)" } ?? (eof ? "eof" : "short")) } }
        }
        func send(_ d: Data, done: @escaping (String?) -> Void) { c.send(content: d, completion: .contentProcessed { done($0.map { "\($0)" }) }) }
        func cancel() { c.cancel() }
    }
    let kr = Keyring(selfId: "mac-serve", selfName: "Serve Mac", url: nil, legacy: nil)
    let server = LinkServer(macId: "mac-serve", macName: "Serve Mac", store: kr)
    server.keyring = kr
    server.onJoin = { r in print("SERVE join asked by \(r.kind) \(r.name) number \(r.sas)"); r.decide(true) }
    server.onSession = { s in
        print("SERVE phone session open: \(s.peerName) (\(s.peerId))")
        s.onMessage = { m in
            if m["t"] as? String == "keyring", let t = m["list"] as? String, let l = KeyringList(text: t) {
                print("SERVE keyring from phone: merged=\(kr.merge(l)) devices=\(kr.list.live.count)")
            }
        }
        s.send(["t": "keyring", "list": kr.list.text])
    }
    let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
    let params = NWParameters(tls: nil, tcp: tcp)
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
    let l = try! NWListener(using: params)
    l.newConnectionHandler = { server.accept(TCP($0)) }
    l.stateUpdateHandler = { print("SERVE listener \($0)") }
    l.start(queue: .main)
    RunLoop.main.run(until: Date().addingTimeInterval(40))
    print("SERVE done: \(kr.list.live.map { "\($0.kind) \($0.name)" }.joined(separator: ", "))")
    exit(0)
}
// FERRY_REDACT=<file> prints the file through the bug-report redaction (P6.7) and exits; FERRY_REDACT_NAMES is a
// "|"-separated list of names, as the Mac app would pass them. Used to check real logs for leaks offline.
if let f = ProcessInfo.processInfo.environment["FERRY_REDACT"] {
    let names = (ProcessInfo.processInfo.environment["FERRY_REDACT_NAMES"] ?? "").split(separator: "|").map(String.init)
    print(LogRedact.clean((try? String(contentsOfFile: f, encoding: .utf8)) ?? "", names: names), terminator: "")
    exit(0)
}
// FERRY_STUBRELAY=<seconds> runs the stand-in relay on every interface, port FERRY_STUBRELAY_PORT (default 47199), for
// the P3.4 device test (the real Worker waits for the owner's account, D1), then exits.
if let v = ProcessInfo.processInfo.environment["FERRY_STUBRELAY"], let secs = Double(v) {
    let port = UInt16(ProcessInfo.processInfo.environment["FERRY_STUBRELAY_PORT"] ?? "") ?? 47199
    let r = try StubRelay(lan: true, port: port)
    print("stub relay on port \(r.port) for \(Int(secs)) s"); fflush(stdout)
    Thread.sleep(forTimeInterval: secs)
    print("stub relay: \(r.sizes.value.count) frames forwarded"); exit(0)
}
var passed = 0, failed = 0
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ferry-harness-\(getpid())")
try! FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

func check(_ cond: Bool, _ what: String, line: Int = #line) {
    // In shards/solo-direct, a check outside any test (top-level) counts in shard 0 only.
    if !inTest, harnessOnlyDirect || ((harnessShard?.0 ?? 0) != 0) { return }
    if cond { passed += 1 } else { failed += 1; print("  FAIL line \(line): \(what)") }
}
var inTest = false
/// CI runs the harness as several processes at once (12-15; the tests mostly wait on real time, not the CPU):
/// FERRY_HARNESS_SHARD=i/n runs every n-th test from the i-th (0-based). Unset: everything, in order, as before.
let harnessShard: (Int, Int)? = {
    let p = (ProcessInfo.processInfo.environment["FERRY_HARNESS_SHARD"] ?? "").split(separator: "/").compactMap { Int($0) }
    return p.count == 2 && p[1] > 1 && (0..<p[1]).contains(p[0]) ? (p[0], p[1]) : nil
}()
let harnessSkipDirect: Bool = ProcessInfo.processInfo.environment["FERRY_HARNESS_SKIP_DIRECT"] == "1"
let harnessOnlyDirect: Bool = ProcessInfo.processInfo.environment["FERRY_HARNESS_ONLY_DIRECT"] == "1"
var testIndex = 0
func test(_ name: String, _ body: () throws -> Void) {
    let isDirect = name.hasPrefix("direct stream:")
    if harnessSkipDirect && isDirect { return }
    if harnessOnlyDirect && !isDirect { return }
    defer { testIndex += 1 }
    if !harnessOnlyDirect, let (i, n) = harnessShard, testIndex % n != i { return }
    inTest = true; defer { inTest = false }
    let before = failed
    do { try body() } catch { failed += 1; print("  FAIL: threw \(error)") }
    print("\(failed == before ? "ok  " : "FAIL") \(name)")
}
/// GitHub's shared runners are slower and busier than a real Mac: there every wait may take 3× as long (12-14: one of
/// 300 closes took over 3 s there). A condition that comes true still returns at once; kit/localci.sh keeps 1×.
let ciSlack: Double = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" ? 3 : 1
/// Spins the main run loop (PhoneController delivers on the main queue) until `cond` or timeout.
@discardableResult
func wait(_ seconds: Double = 5, _ cond: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds * ciSlack)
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

test("MTP refusals: every advice line is plain words (no \"error\"); unsupported and bad-parameter codes say so") {
    let codes: [UInt16] = Array(0x2000...0x2020) + Array(0xA800...0xA80F) + [0xFFFF]
    for c in codes {
        let a = MTPError.advice(c)
        check(!a.isEmpty && !a.lowercased().contains("error"), String(format: "0x%04X: %@", c, a))
    }
    for c: UInt16 in [0x2005, 0x2006, 0x201D] {
        check(MTPError.advice(c).hasPrefix("This phone doesn't support that."), String(format: "0x%04X has its own words", c))
    }
    check(MTPError.advice(0x2002) == MTPError.advice(0xFFFF), "the rest keep the default")
    // P5.4 forced failures: every file error the person can see names what to do (cancelled and raw io text excepted).
    let action = ["Unlock", "Unplug", "unplug", "Try", "try again", "Turn on", "turn on", "Close", "Quit", "Free", "Wait", "Refresh", "Pick", "Open", "Rename", "Plug", "tap"]
    let forced: [MTPError] = [.noDevice, .deviceBusy(owner: "ptpcamerad"), .deviceBusy(owner: "other"), .openFailed("x"), .noStorage, .timeout, .usb("x"),
                              .response(op: 0x100D, code: 0x200C), .response(op: 0x100D, code: 0xAF01), .response(op: 0x100D, code: 0xAF02),
                              .response(op: 0x100D, code: 0xAF03), .protocolError("x"), .notFound("a.txt"), .notAFolder("a.txt"),
                              .isAFolder("DCIM"), .alreadyExists("a.txt"), .unsupported("x"), .disconnected]
    for e in forced { check(action.contains { e.description.contains($0) }, "forced failure names an action: \(e.description.prefix(50))") }
}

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
    var replied = false, finished = false, inLoop = false
    // AppKit adds its modal mode to the common modes, so main-queue blocks run in it. A bare harness has no NSApplication:
    // add it the same way, or the reply can't arrive in the loop (until 12-15 this test waited out its 5 s and then
    // checked the reply that came afterwards, so it passed without testing this).
    CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode("NSModalPanelRunLoopMode" as CFString))
    // AppKit's modal loop always has event sources; an empty mode returns at once without running blocks.
    let keepAlive = Timer(timeInterval: 0.05, repeats: true) { _ in }
    RunLoop.main.add(keepAlive, forMode: RunLoop.Mode("NSModalPanelRunLoopMode"))
    defer { keepAlive.invalidate() }
    DispatchQueue.main.async {
        // Like NSApp.terminate inside a DispatchQueue.main block: wait for the reply in a nested run loop.
        c.shutdown { replied = true }
        let end = Date().addingTimeInterval(5)
        while !replied && Date() < end { _ = RunLoop.main.run(mode: RunLoop.Mode("NSModalPanelRunLoopMode"), before: Date().addingTimeInterval(0.05)) }
        inLoop = replied
        finished = true
    }
    _ = wait { finished }
    check(inLoop, "shutdown reply arrives inside the nested run loop")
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

func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }
func unhex(_ s: String) -> Data { Data(stride(from: 0, to: s.count, by: 2).map { UInt8(s[s.index(s.startIndex, offsetBy: $0)..<s.index(s.startIndex, offsetBy: $0 + 2)], radix: 16)! }) }
let bleLT = Data(0..<32), blePhoneSalt = Data(0x40..<0x50), bleMacSalt = Data(0x50..<0x60)

test("BLE side channel: key vector shared with the phone (BleWireTest.java)") {
    // K, p2m, m2p and the want token were computed independently with Python's hmac/hashlib; the sealed frames come
    // from CryptoKit here and are checked against javax.crypto by android/test/BleWireTest.java at every phone build.
    check(hex(BleWire.key(lt: bleLT)) == "16f5c4122cbdbd245192ded1c4785fad755c63645f7051dc3e4d0dc7181e4b37", "K = HKDF(LT, ferry-ble-v1)")
    let k = BleWire.sessionKeys(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt)
    check(hex(LinkCrypto.bytes(k.p2m)) == "4aade6415621ada1caf62cfce13b0389587fedbadb4241d780485f543a2f921c", "p2m key")
    check(hex(LinkCrypto.bytes(k.m2p)) == "6a31fb36b99fbc0a0e0274eb9c2a056bedf9dd10d9155a1f1ef550211e55f3e6", "m2p key")
    check(hex(BleWire.wantToken(secret: bleLT, slot: 1_984_000)) == "7a1f0005fc6e6163f04e2d760b7048de", "want token")
    let u = BleWire.uuids(secret: bleLT, slot: 1_984_000)
    check(hex(u.service) == "7a1f00027dd695805896e3bdc750d89c" && hex(u.write) == "7a1f00037dd695805896e3bdc750d89c"
          && hex(u.notify) == "7a1f00047dd695805896e3bdc750d89c", "service = beacon token; characteristics share its secret bytes")
    var phone = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: false)
    var mac = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: true)
    let ring = phone.seal(Data(#"{"t":"ring"}"#.utf8))!, wake = mac.seal(Data(#"{"t":"wake"}"#.utf8))!
    check(hex(ring) == "00000000000000000000000098e0ba7999a374709b79c9a0b87a209f221851cfd86c5bbca9233910", "phone's first frame: " + hex(ring))
    check(hex(wake) == "000000000000000000000000f93449acbdb5324eaee2ef61841983519726f734a948407e26a79839", "Mac's first frame: " + hex(wake))
    check((try? mac.open(ring)) == Data(#"{"t":"ring"}"#.utf8) && (try? phone.open(wake)) == Data(#"{"t":"wake"}"#.utf8), "each side opens the other's")
    check(BleWire.hello(salt: blePhoneSalt).count == 18 && BleWire.parseHello(BleWire.hello(salt: blePhoneSalt)) == blePhoneSalt, "hello round trip")
    check(BleWire.parseHello(Data([0x01, 0x02]) + blePhoneSalt) == nil && BleWire.parseHello(Data([0x01, 0x01]) + blePhoneSalt.prefix(15)) == nil, "bad hello refused")
}

test("BLE side channel: chunking to the MTU and reassembly, 4 KB cap") {
    for size in [20, 23, 182, 244, 509] {
        for n in [0, 1, 17, 100, 600, BleWire.maxMessage] {
            var a = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: false)
            var b = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: true)
            let msg = random(n, UInt64(n + size))
            let sealed = a.seal(msg)!
            let ps = BleWire.packets(sealed, size: size)
            check(ps.allSatisfy { $0.count <= size }, "packets fit \(size)")
            var r = BleReassembler(), got: Data?
            for (i, p) in ps.enumerated() {
                let o = r.feed(p)
                if i < ps.count - 1 { check(o == .none, "no message before the last packet") }
                else if case .message(let m) = o { got = m }
            }
            check(got == sealed && (try? b.open(got!)) == msg, "\(n) bytes over \(size)-byte packets")
        }
    }
    var s = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: false)
    check(s.seal(Data(count: BleWire.maxMessage + 1)) == nil, "over 4 KB refused by the sender")
    var r = BleReassembler()
    if case .refused = r.feed(Data([BleWire.kFirst, 0x10, 0x1D]) + Data(count: 10)) { check(true, "") } else { check(false, "4125 announced: refused") }
    if case .refused = r.feed(Data([BleWire.kMore, 1, 2])) { check(true, "") } else { check(false, "continuation without a start refused") }
    _ = r.feed(Data([BleWire.kFirst, 0x00, 0x20]) + Data(count: 30))
    if case .refused = r.feed(Data([BleWire.kMore]) + Data(count: 5)) { check(true, "") } else { check(false, "longer than announced refused") }
    if case .refused = r.feed(Data([0x09, 1])) { check(true, "") } else { check(false, "unknown kind refused") }
}

test("BLE side channel: replays, gaps, other connections and tampering rejected") {
    var phone = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: false)
    var mac = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: true)
    let f0 = phone.seal(Data(#"{"t":"clip","text":"a"}"#.utf8))!, f1 = phone.seal(Data(#"{"t":"clip","text":"b"}"#.utf8))!
    let f2 = phone.seal(Data(#"{"t":"clip","text":"c"}"#.utf8))!
    check((try? mac.open(f0)) != nil, "first frame opens")
    check((try? mac.open(f0)) == nil, "the same frame again: replay rejected")
    check((try? mac.open(f2)) == nil, "skipping a frame: rejected")
    check((try? mac.open(f1)) != nil && (try? mac.open(f2)) != nil, "in order: accepted")
    // A recorded frame replayed on a later connection: that connection has new salts, so new keys.
    var mac2 = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: Data(repeating: 0x77, count: 16), isMac: true)
    check((try? mac2.open(f0)) == nil, "frame from another connection rejected")
    var wrong = BleSession(lt: Data(repeating: 9, count: 32), phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: true)
    var p3 = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: false)
    check((try? wrong.open(p3.seal(Data("{}".utf8))!)) == nil, "another pairing's key rejected")
    var p4 = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: false)
    var m4 = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: true)
    var t = p4.seal(Data("{}".utf8))!; t[t.count - 1] ^= 1
    check((try? m4.open(t)) == nil, "tampered frame rejected")
    // Bench 12-14: a frame that fails to open must not use up the counter: the real frame with that number still opens.
    var pf = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: false)
    var mf = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: true)
    let real = pf.seal(Data("{}".utf8))!; var forged = real; forged[forged.count - 1] ^= 1
    check((try? mf.open(forged)) == nil && (try? mf.open(real)) != nil, "a forged frame doesn't use up the real one's number")
    check((try? mf.open(f0)) == nil && (try? mf.open(pf.seal(Data("{}".utf8))!)) != nil, "another connection's frame changes nothing")
    var p5 = BleSession(lt: bleLT, phoneSalt: blePhoneSalt, macSalt: bleMacSalt, isMac: false)
    let own = p5.seal(Data("{}".utf8))!
    check((try? p5.open(own)) == nil, "a reflected frame (own direction) rejected")
}

// MARK: - Private network (ecosystem step 4): PrivNetRules and PrivNetMachine

test("private network: when it is used") {
    let big = PrivNetJob.file(bytes: 100_000_000), small = PrivNetJob.file(bytes: 4_999_999)
    check(PrivNetRules.refusal(job: big, path: .none, canAsk: true, enabled: true) == nil, "no link, a side channel, a big file: yes")
    check(PrivNetRules.refusal(job: .screen, path: .none, canAsk: true, enabled: true) == nil, "Phone Screen with no link: yes")
    check(PrivNetRules.refusal(job: .file(bytes: 5_000_000), path: .none, canAsk: true, enabled: true) == nil, "5 MB exactly: yes")
    check(PrivNetRules.refusal(job: small, path: .none, canAsk: true, enabled: true) != nil, "under 5 MB: no")
    check(PrivNetRules.refusal(job: big, path: .none, canAsk: false, enabled: true) != nil, "no way to ask the phone: no")
    check(PrivNetRules.refusal(job: big, path: .cable, canAsk: true, enabled: true) != nil, "the cable is already direct: no")
    check(PrivNetRules.refusal(job: big, path: .network, canAsk: true, enabled: true) != nil, "shared network: no")
    check(PrivNetRules.refusal(job: big, path: .none, canAsk: true, enabled: false) != nil, "switched off: no")
    check(PrivNetRules.refusal(job: .test, path: .network, canAsk: true, enabled: false) == nil, "the test hook runs even on a shared Wi-Fi")
    check(PrivNetRules.refusal(job: .test, path: .cable, canAsk: true, enabled: true) != nil, "...but never instead of the cable")
}

test("private network: the lines it shows") {
    check(PrivNetRules.noticeLine(home: "Home", wifiOn: true, job: .file(bytes: 1))
          == "Your Mac will leave Home for about a minute to reach the phone directly.", "the plan's line")
    check(PrivNetRules.noticeLine(home: nil, wifiOn: true, job: .test).contains("leave its Wi-Fi"), "name hidden: still one plain line")
    check(PrivNetRules.noticeLine(home: "Home", wifiOn: true, job: .screen).contains("while Phone Screen is open"), "screen: no false 'a minute'")
    check(PrivNetRules.noticeLine(home: nil, wifiOn: false, job: .test).contains("turn on Wi-Fi"), "Wi-Fi was off")
    for w in ["permission", "unsupported", "incompatible", "background", "disallowed", "no_channel", "noanswer", "nolink", "phonelost", "phonestopped", "moved", "cap", "nohome", "join:not found", "x"] {
        let l = PrivNetRules.failLine(w)
        check(!l.isEmpty && !l.contains("\n") && l.count < 120, "one short line for \(w): \(l)")
    }
    check(PrivNetRules.backLine(home: "Home", wifiOn: true, ok: true) == "Your Mac is back on Home.", "back line")
    check(PrivNetRules.backLine(home: "Home", wifiOn: true, ok: false).contains("Wi-Fi menu"), "couldn't go back: says what to do")
}

test("private network: going home and the launch check") {
    let t = Date(timeIntervalSince1970: 1_000)
    var mk = PrivNetMarker(home: "Home", wifiWasOn: true, wasJoined: true, hotspot: "AndroidShare_1234", gateway: "192.168.77.1", at: t)
    check(PrivNetMarker.decode(mk.encoded()) == mk, "marker survives a relaunch (encode/decode)")
    let old = Data(#"{"home":"Home","wifiWasOn":true,"wasJoined":true,"hotspot":"AndroidShare_1234","at":0}"#.utf8)
    check(PrivNetMarker.decode(old)?.knownBefore == nil && PrivNetMarker.decode(old)?.forgetAfter == true, "an older build's marker still reads, and its network is forgotten")
    check(mk.forgetAfter, "the phone's network leaves Known Networks after the round")
    var kept = mk; kept.knownBefore = true
    check(!kept.forgetAfter && PrivNetMarker.decode(kept.encoded()) == kept, "a network the person already had stays known")
    check(PrivNetMarker.decode(Data("junk".utf8)) == nil && PrivNetMarker.decode(nil) == nil, "a bad marker reads as none")
    check(PrivNetRules.homeSteps(mk) == [.joinHome("Home"), .powerCycle], "known home: rejoin it, then Wi-Fi off/on")
    mk.home = nil
    check(PrivNetRules.homeSteps(mk) == [.powerCycle], "name hidden: Wi-Fi off/on")
    check(PrivNetRules.homeSteps(PrivNetMarker(home: nil, wifiWasOn: true, wasJoined: false, hotspot: "A", at: t)) == [.disassociate], "was on no network: leave the phone's")
    check(PrivNetRules.homeSteps(PrivNetMarker(home: nil, wifiWasOn: false, wasJoined: false, hotspot: "A", at: t)) == [.powerOff], "Wi-Fi was off: off again")
    mk.home = "Home"
    check(PrivNetRules.mustReturnAtLaunch(mk, ssid: "AndroidShare_1234", gateway: nil, hasAddress: true, wifiOn: true), "still on the phone's network: go back")
    check(!PrivNetRules.mustReturnAtLaunch(mk, ssid: "Home", gateway: "192.168.1.1", hasAddress: true, wifiOn: true), "already home: drop the marker")
    check(PrivNetRules.mustReturnAtLaunch(mk, ssid: nil, gateway: "192.168.77.1", hasAddress: true, wifiOn: true), "name hidden, the phone's router: go back")
    check(!PrivNetRules.mustReturnAtLaunch(mk, ssid: nil, gateway: "10.0.0.1", hasAddress: true, wifiOn: true), "name hidden, another router: home")
    mk.gateway = nil
    check(PrivNetRules.mustReturnAtLaunch(mk, ssid: nil, gateway: nil, hasAddress: false, wifiOn: true), "on no network where it was on one: go back")
    check(PrivNetRules.mustReturnAtLaunch(PrivNetMarker(home: nil, wifiWasOn: false, wasJoined: false, hotspot: "A", at: t), ssid: nil, gateway: nil, hasAddress: false, wifiOn: true), "Wi-Fi was off and is on: turn it off")
}

/// Drives a machine with a fake clock.
struct PN {
    var m = PrivNetMachine(); var now = Date(timeIntervalSince1970: 50_000)
    mutating func on(_ e: PrivNetMachine.Event) -> [PrivNetMachine.Action] { m.on(e, now: now) }
    /// Ticks every 0.5 s for \`s\` seconds; returns every action.
    mutating func run(_ s: Double, busy: Bool = false) -> [PrivNetMachine.Action] {
        var out: [PrivNetMachine.Action] = []
        for _ in 0..<Int(s * 2) { now += 0.5; out += m.on(.tick(busy: busy), now: now) }
        return out
    }
    /// Up to a running job on the private link.
    mutating func toRunning(_ job: PrivNetJob = .file(bytes: 100_000_000)) {
        _ = on(.start(job)); _ = on(.ready(ssid: "AndroidShare_1", pass: "pw")); _ = run(2.5); _ = on(.joined(ok: true, why: "")); _ = on(.privateSessionUp)
    }
}

test("private network: a whole round") {
    var p = PN()
    check(p.on(.start(.file(bytes: 100_000_000))) == [.askPhone] && p.m.state == .asking, "asks the phone")
    check(p.on(.start(.screen)).isEmpty, "a second job while asking just waits")
    check(p.on(.ready(ssid: "AndroidShare_1", pass: "pw")) == [.notice] && p.m.state == .notice, "the line before leaving")
    check(p.run(1.5).isEmpty && !p.m.leftHome, "doesn't leave before the line had its 2 s")
    check(p.run(1) == [.leave(ssid: "AndroidShare_1", pass: "pw")] && p.m.leftHome && p.m.state == .joining, "then leaves")
    check(p.on(.joined(ok: true, why: "")) == [.wake] && p.m.state == .linking, "joined: wakes the phone")
    check(p.run(2).filter { $0 == .wake }.count == 2, "wakes again each second until the link is up")
    check(p.on(.privateSessionUp) == [.runJobs] && p.m.state == .running, "link up: the job runs")
    _ = p.run(40, busy: true)
    check(p.m.state == .running, "stays while the job runs")
    let a = p.run(1.5)
    check(p.m.state == .ending && !a.contains(.goHome), "job ended: waits a moment for another one")
    check(p.run(1) == [.stopPhone, .goHome] && p.m.state == .returning, "then goes home within 2 s of the end")
    check(p.on(.returned(ok: true)) == [.finish(failure: nil)] && p.m.state == .idle && !p.m.leftHome, "done, no failure")
}

test("private network: keeps the phone's hotspot alive only while needed") {
    var p = PN(); p.toRunning()
    let a = p.run(65, busy: true)
    check(a.filter { $0 == .keepPhone }.count == 2, "privnet_busy every 30 s (the phone stops after 2 min without)")
}

test("private network: a second job after the first one ends keeps the round") {
    var p = PN(); p.toRunning()
    _ = p.run(3, busy: true); _ = p.run(1)
    check(p.m.state == .ending, "ending")
    _ = p.run(0.5, busy: true)
    check(p.m.state == .running, "a new job: running again, no trip home in between")
}

test("private network: every failure goes home") {
    var p = PN(); p.toRunning()
    check(p.on(.sessionLost).isEmpty && p.m.state == .lost, "link dropped: lost")
    check(p.on(.privateSessionUp) == [.runJobs] && p.m.state == .running, "back within the grace: carries on")
    _ = p.on(.sessionLost)
    let a = p.run(10.5)
    check(a.contains(.goHome) && p.m.state == .returning && p.m.failure == "phonelost", "lost for 10 s: home")

    p = PN(); _ = p.on(.start(.test)); _ = p.on(.ready(ssid: "A", pass: "p")); _ = p.run(2.5)
    check(p.on(.joined(ok: false, why: "not found")) == [.stopPhone, .goHome] && p.m.failure == "join:not found", "join failed: home")

    p = PN(); _ = p.on(.start(.test)); _ = p.on(.ready(ssid: "A", pass: "p")); _ = p.run(2.5); _ = p.on(.joined(ok: true, why: ""))
    let b = p.run(20.5)
    check(b.contains(.goHome) && p.m.failure == "nolink", "no link over the phone's network in 20 s: home")

    p = PN(); p.toRunning()
    check(p.on(.phoneStopped) == [.goHome] && p.m.failure == "phonestopped", "the phone turned it off: home")

    p = PN(); p.toRunning()
    check(p.on(.otherSessionUp) == [.stopPhone, .goHome] && p.m.failure == nil, "the cable came: the job moves there, home")

    p = PN(); p.toRunning()
    check(p.on(.wifiMoved) == [.stopPhone, .goHome] && p.m.failure == "moved", "the owner picked another Wi-Fi: phone stops, no fight")
    p = PN(); _ = p.on(.start(.test)); _ = p.on(.ready(ssid: "A", pass: "p")); _ = p.run(2.5)
    check(p.on(.wifiMoved).isEmpty, "still joining: a network change is the join itself, not a move")

    p = PN(); p.toRunning()
    check(p.on(.abort("abort")) == [.stopPhone, .goHome] && p.m.failure == "abort", "privnet:abort / the menu: home at once")
    check(p.on(.abort("again")).isEmpty, "a second abort while going home does nothing")

    p = PN(); p.toRunning(.screen)
    _ = p.run(3600, busy: true)
    check(p.m.state == .running, "Phone Screen may run an hour")
    p = PN(); p.toRunning(.file(bytes: 100_000_000))
    let c = p.run(15 * 60, busy: true)
    check(c.contains(.goHome) && p.m.failure == "cap", "a file round never keeps the Mac away past 15 min")
    check(p.on(.returned(ok: false)) == [.finish(failure: "cap")], "the first reason is the one reported")
}

test("private network: before leaving, nothing to undo") {
    var p = PN(); _ = p.on(.start(.file(bytes: 9_000_000)))
    check(p.on(.phoneFailed("permission")) == [.finish(failure: "permission")] && p.m.state == .idle && !p.m.leftHome, "phone refused: never left")
    p = PN(); _ = p.on(.start(.test))
    let a = p.run(25.5)
    check(a == [.stopPhone, .finish(failure: "noanswer")] && p.m.state == .idle, "no answer in 25 s: stop, never left")
    p = PN(); _ = p.on(.start(.test)); _ = p.on(.phoneAsking)
    check(p.run(40).isEmpty && p.m.state == .asking, "the phone is asking for Nearby devices: waits longer")
    check(p.run(36) == [.stopPhone, .finish(failure: "noanswer")], "...but not forever")
    p = PN(); _ = p.on(.start(.test)); _ = p.on(.ready(ssid: "A", pass: "p"))
    check(p.on(.abort("abort")) == [.stopPhone, .finish(failure: "abort")] && !p.m.leftHome, "stopped during the line: never left")
    check(p.on(.returned(ok: true)).isEmpty && p.on(.privateSessionUp).isEmpty, "stray events when idle do nothing")
}

// MARK: - Device keyring (ecosystem plan step 3). Same vectors as android/test/.../KeyringTest.java.

final class MemPairs: LegacyPairStore {
    private let lock = NSLock()
    private var p: [String: [String: String]] = [:]
    var pairs: [String: [String: String]] { lock.withLock { p } }
    func secret(for id: String) -> Data? { lock.withLock { p[id]?["secret"] }.flatMap { Data(base64Encoded: $0) } }
    func save(phoneId: String, name: String, secret: Data) { lock.withLock { p[phoneId] = ["name": name, "secret": secret.base64EncodedString()] } }
    func remove(phoneId: String) { lock.withLock { p[phoneId] = nil } }
}
final class Box<T> { private let l = NSLock(); private var v: T; init(_ v: T) { self.v = v }
    var value: T { get { l.withLock { v } } set { l.withLock { v = newValue } } } }
func hexData(_ s: String) -> Data { Data(stride(from: 0, to: s.count, by: 2).map { UInt8(s.dropFirst($0).prefix(2), radix: 16)! }) }
import CryptoKit
// RFC 7748 section 6.1 keys.
let alicePriv = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hexData("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a"))
let bobPriv = try! Curve25519.KeyAgreement.PrivateKey(rawRepresentation: hexData("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb"))

test("keyring: pair secret, SAS and list text vectors (shared with KeyringTest.java)") {
    let ab = Keyring.pairSecret(own: alicePriv, peer: bobPriv.publicKey.rawRepresentation)
    let ba = Keyring.pairSecret(own: bobPriv, peer: alicePriv.publicKey.rawRepresentation)
    check(ab != nil && ab == ba, "both sides derive the same pair secret")
    check(Keyring.hex(ab ?? Data()) == "ca5d4cd253d8b7b0619f25280d81a1f368cad2197a3a3b82714fb05765c8ef6d", "pair secret vector: \(Keyring.hex(ab ?? Data()))")
    let shared = try! alicePriv.sharedSecretFromKeyAgreement(with: bobPriv.publicKey).withUnsafeBytes { Data($0) }
    check(Keyring.hex(shared) == "4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742", "X25519 matches RFC 7748")
    check(Keyring.pairSecret(own: alicePriv, peer: Data(count: 32)) == nil, "a low-order key gives no secret")
    let k = KeyringJoin.keys(dh: Data((0..<32).map { UInt8($0) }), transcript: Data("hello".utf8))
    check(k.sas == "670947", "SAS vector: \(k.sas)")
    check(Keyring.hex(KeyringJoin.commit(ek: Data(repeating: 1, count: 32), idk: Data(repeating: 2, count: 32))) == "d45dc8e763fdb1b998251d8f2fd19b37de0f9b60de454a6f2818e80b09605b1b",
          "commit vector: \(Keyring.hex(KeyringJoin.commit(ek: Data(repeating: 1, count: 32), idk: Data(repeating: 2, count: 32))))")
    var l = KeyringList()
    l.add(KeyringMember(key: alicePriv.publicKey.rawRepresentation, id: "mac-1", name: "MacBook Air", kind: "mac"))
    l.add(KeyringMember(key: bobPriv.publicKey.rawRepresentation, id: "phone-1", name: "realme RMX3853", kind: "phone"))
    l.remove(id: "phone-1")
    check(l.version == 3 && l.live.count == 1 && l.isRemoved(id: "phone-1"), "version counts adds and removals")
    check(KeyringList(text: l.text) == l, "text round trip")
    check(l.digest == "4a3494f9b5578d88", "list digest vector: \(l.digest)\n\(l.text)")
    check(KeyringList(text: "ferry-keyring 1\nm zz") == nil && KeyringList(text: "nope") == nil, "bad text refused")
}

test("keyring: merges converge in any order; removed keys never come back") {
    var rng = SystemRandomNumberGenerator()
    let keys = (0..<6).map { _ in Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation }
    // Three devices each make their own changes, then hear each other in different orders.
    var a = KeyringList(), b = KeyringList(), c = KeyringList()
    for (i, k) in keys.enumerated() {
        let m = KeyringMember(key: k, id: "d\(i)", name: "Device \(i)", kind: i % 2 == 0 ? "mac" : "phone")
        _ = [0, 1, 2].randomElement(using: &rng) == 0 ? a.add(m) : (Bool.random() ? b.add(m) : c.add(m))
    }
    a.merge(b); a.merge(c); b.merge(a)
    c.merge(a); b.remove(id: "d1"); c.remove(id: "d4")
    var x = a, y = b, z = c
    x.merge(y); x.merge(z); z.merge(y); z.merge(x); y.merge(z)
    check(x == y && y == z && x.digest == z.digest, "same list everywhere")
    check(x.member(id: "d1") == nil && x.member(id: "d4") == nil && x.live.count == 4, "both removals kept")
    var again = x
    check(!again.add(KeyringMember(key: keys[1], id: "d1", name: "Device 1", kind: "phone")) && again.member(id: "d1") == nil,
          "a removed key can't be added back")
    let fresh = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
    check(again.add(KeyringMember(key: fresh, id: "d1", name: "Device 1", kind: "phone")) && again.member(id: "d1")?.key == fresh,
          "the same device re-joins with a new key")
    let newKey = Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation
    again.add(KeyringMember(key: newKey, id: "d0", name: "Device 0", kind: "mac"))
    check(again.member(id: "d0")?.key == newKey && again.removed.contains(Keyring.fingerprint(keys[0])), "a new key for a device retires its old one")
}

test("keyring: identity and list survive a restart; code pairings stay; removal drops both") {
    let url = tmp.appendingPathComponent("kr/keyring.json")
    let legacy = MemPairs()
    legacy.save(phoneId: "old-phone", name: "Old phone", secret: Data(repeating: 7, count: 32))
    let k1 = Keyring(selfId: "mac-A", selfName: "Mac A", url: url, legacy: legacy)
    let phone = Curve25519.KeyAgreement.PrivateKey()
    k1.add(KeyringMember(key: phone.publicKey.rawRepresentation, id: "p1", name: "Pixel", kind: "phone"))
    let k2 = Keyring(selfId: "mac-A", selfName: "Mac A", url: url, legacy: legacy)
    check(k2.publicKey == k1.publicKey && k2.list == k1.list, "same identity and list after reload")
    let perms = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
    check(perms == 0o600, "keyring file is 0600 (\(String(perms, radix: 8)))")
    check(k2.secret(for: "old-phone") == Data(repeating: 7, count: 32), "a code pairing keeps its LT")
    check(k2.secret(for: "p1") == Keyring.pairSecret(own: phone, peer: k2.publicKey), "a keyring member gets the derived secret")
    check(k2.secret(for: "nobody") == nil, "strangers get nothing")
    let lost = Box<[String]>([])
    k2.onChange = { lost.value += $0 }
    check(k2.remove(id: "old-phone") && legacy.secret(for: "old-phone") == nil && k2.secret(for: "old-phone") == nil, "removing a code-paired phone forgets its LT")
    check(k2.remove(id: "p1") && k2.secret(for: "p1") == nil && k2.isRemoved(id: "p1"), "removing a member")
    check(lost.value.sorted() == ["old-phone", "p1"], "onChange names the removed devices: \(lost.value)")
    check(!k2.remove(id: "mac-A"), "a device can't remove itself")
    check(k2.describe().first?.contains("version 3") == true, "describe: \(k2.describe().first ?? "")")
}

var keepServers: [LinkServer] = []
/// A Mac's link server with a keyring, no listener: sessions come in over pipes.
func keyringMac(_ id: String, legacy: MemPairs = MemPairs(), autoAnswer: Bool? = true) -> (LinkServer, Keyring, Box<[Session]>, Box<[JoinRequest]>) {
    let kr = Keyring(selfId: id, selfName: "Mac \(id)", url: nil, legacy: legacy)
    let s = LinkServer(macId: id, macName: "Mac \(id)", store: kr)
    keepServers.append(s)            // sessions hold their server unowned, as in the app where it lives forever
    s.keyring = kr
    let phones = Box<[Session]>([]), asks = Box<[JoinRequest]>([])
    s.onSession = { phones.value.append($0) }
    s.onJoin = { r in asks.value.append(r); if let a = autoAnswer { r.decide(a) } }
    kr.onChange = { [weak s] gone in s?.queue.async { for p in phones.value where gone.contains(p.peerId) { p.close("removed") } } }
    return (s, kr, phones, asks)
}
func dial(_ server: LinkServer, _ kr: Keyring) -> KeyringClient {
    let (a, b) = PipeTransport.pair()
    server.accept(a)
    return KeyringClient(transport: b, queue: DispatchQueue(label: "client"), keyring: kr)
}
func outcome(_ f: (@escaping (KeyringClient.Outcome) -> Void) -> Void) -> KeyringClient.Outcome? {
    let o = Box<KeyringClient.Outcome?>(nil)
    f { o.value = $0 }
    wait(5) { o.value != nil }
    return o.value
}

test("keyring: a new phone joins with one confirm, then connects with the derived secret") {
    let (mac, macKr, phones, asks) = keyringMac("mac-A")
    let tablet = Keyring(selfId: "tab-1", selfName: "Galaxy Tab", kind: "phone", url: nil, legacy: nil)
    let shown = Box<String?>(nil)
    let c = dial(mac, tablet)
    let o = outcome { done in c.join(kind: "phone", onNumber: { sas, _ in shown.value = sas }, done) }
    check(o == .ok(peerId: "mac-A"), "joined: \(String(describing: o))")
    check(shown.value != nil && shown.value == asks.value.first?.sas, "both sides show the same number (\(shown.value ?? "-"))")
    check(macKr.list.member(id: "tab-1")?.key == tablet.publicKey && tablet.list.member(id: "mac-A")?.key == macKr.publicKey, "both lists hold both")
    let r = dial(mac, tablet)
    check(outcome { r.resume(kind: "phone", $0) } == .ok(peerId: "mac-A"), "resume with the derived secret")
    check(wait(3) { phones.value.count == 1 } && phones.value.first?.peerId == "tab-1", "the Mac gets an ordinary phone session")
    r.close()
}

test("keyring: declined join adds nothing; a second ask waits for the first") {
    let (mac, macKr, _, _) = keyringMac("mac-A", autoAnswer: false)
    let t = Keyring(selfId: "tab-2", selfName: "Tab", kind: "phone", url: nil, legacy: nil)
    let o = outcome { done in dial(mac, t).join(kind: "phone", onNumber: { _, _ in }, done) }
    check(o == .failed("declined on Mac mac-A"), "declined: \(String(describing: o))")
    check(macKr.list.member(id: "tab-2") == nil && t.list.member(id: "mac-A") == nil, "nobody added")
    let (mac2, _, _, asks2) = keyringMac("mac-B", autoAnswer: nil)
    let first = dial(mac2, t)
    first.join(kind: "phone", onNumber: { _, _ in }) { _ in }
    wait(3) { asks2.value.count == 1 }
    let o2 = outcome { done in dial(mac2, Keyring(selfId: "x", selfName: "X", kind: "phone", url: nil, legacy: nil)).join(kind: "phone", onNumber: { _, _ in }, done) }
    check(o2 == .failed("busy: try again in a few minutes"), "second ask refused while one waits: \(String(describing: o2))")
    first.close()
}

test("keyring: an old phone (code pairing, no kind) still connects, and a new one migrates by itself") {
    let legacy = MemPairs()
    let lt = Data(repeating: 9, count: 32)
    legacy.save(phoneId: "p-old", name: "Old", secret: lt)
    let (mac, macKr, phones, _) = keyringMac("mac-A", legacy: legacy)
    let phoneLegacy = MemPairs(); phoneLegacy.save(phoneId: "mac-A", name: "Mac", secret: lt)
    let phone = Keyring(selfId: "p-old", selfName: "Old", kind: "phone", url: nil, legacy: phoneLegacy)
    let c = dial(mac, phone)
    check(outcome { c.resume(kind: nil, $0) } == .ok(peerId: "mac-A"), "resume with the code pairing's LT, hello without kind")
    check(wait(3) { phones.value.count == 1 } && phones.value[0].peerKind == "phone", "attached as a phone")
    // A keyring-aware phone hears the Mac's list and answers with its own (LinkController/LinkService do this).
    let got = Box<String?>(nil)
    c.onMessage = { m in if m["t"] as? String == "keyring" { got.value = m["list"] as? String } }
    c.readLoop { }
    phones.value[0].send(["t": "keyring", "list": macKr.list.text])
    check(wait(3) { got.value != nil }, "phone hears the Mac's list")
    phone.merge(KeyringList(text: got.value!)!, from: "mac-A")
    // As DeviceFamily does: the list is merged as the session's phone's (its code pairing vouches for its own entry).
    phones.value[0].onMessage = { m in if let t = m["list"] as? String, let l = KeyringList(text: t) { macKr.merge(l, from: "p-old") } }
    c.send(["t": "keyring", "list": phone.list.text])
    check(wait(3) { macKr.list.member(id: "p-old")?.key == phone.publicKey }, "the Mac now has the phone's key")
    check(macKr.secret(for: "p-old") == lt, "and still uses the code pairing's LT for it")
    check(macKr.remove(id: "p-old") && legacy.secret(for: "p-old") == nil, "removal forgets the LT too")
    check(wait(3) { phones.value[0].isClosed }, "the removed phone's open session is closed at once")
    let again = dial(mac, phone)
    check(outcome { again.resume(kind: "phone", $0) } == .failed("removed from your Ferry devices"), "and it can't come back")
}

test("keyring: second Mac joins; a removal on one Mac locks the device out of the other within seconds") {
    let (macA, krA, _, _) = keyringMac("mac-A")
    let (macB, krB, phonesB, _) = keyringMac("mac-B")
    // Mac B joins Mac A's devices (confirm on A), as the "Join Another Mac's Ferry Devices" menu does.
    check(outcome { done in dial(macA, krB).join(kind: "mac", onNumber: { _, _ in }, done) } == .ok(peerId: "mac-A"), "Mac B joined")
    // A phone joins on Mac A, then works with Mac B too once the lists are compared (Mac ↔ Mac sync).
    let phone = Keyring(selfId: "p-1", selfName: "Pixel", kind: "phone", url: nil, legacy: nil)
    check(outcome { done in dial(macA, phone).join(kind: "phone", onNumber: { _, _ in }, done) } == .ok(peerId: "mac-A"), "phone joined on A")
    check(phone.list.member(id: "mac-B") != nil, "the phone learned about Mac B from A's list")
    check(outcome { dial(macA, krB).sync($0) } == .ok(peerId: "mac-A"), "B compares lists with A")
    check(krB.list == krA.list, "A and B hold the same list")
    let toB = dial(macB, phone)
    check(outcome { toB.resume(kind: "phone", $0) } == .ok(peerId: "mac-B"), "the phone connects to Mac B with no code and no confirm")
    check(wait(3) { phonesB.value.count == 1 }, "B has the phone's session")
    // Remove the phone on A; A tells B (here: A dials B, as KeyringSync does on every change).
    let t0 = Date()
    krA.remove(id: "p-1")
    check(outcome { dial(macB, krA).sync($0) } == .ok(peerId: "mac-B"), "A dials B after the change")
    check(wait(3) { phonesB.value[0].isClosed }, "B closed the removed phone's open session")
    let secs = Date().timeIntervalSince(t0)
    check(secs < 60, "locked out everywhere in \(String(format: "%.2f", secs)) s (bar: 60 s)")
    check(outcome { dial(macB, phone).resume(kind: "phone", $0) } == .failed("removed from your Ferry devices"), "B refuses the phone")
    check(outcome { dial(macA, phone).resume(kind: "phone", $0) } == .failed("removed from your Ferry devices"), "A refuses the phone")
    // The removed device can't use its old key to sneak back in through a join either: a new join needs a new confirm,
    // and its old key stays removed.
    check(!krA.add(KeyringMember(key: phone.publicKey, id: "p-1", name: "Pixel", kind: "phone")), "old key refused")
}

test("keyring: a removed Mac is told once, stops using keyring secrets, and its phones refuse it") {
    let (macA, krA, _, _) = keyringMac("mac-A")
    let (macB, krB, phonesB, _) = keyringMac("mac-B")
    check(outcome { done in dial(macA, krB).join(kind: "mac", onNumber: { _, _ in }, done) } == .ok(peerId: "mac-A"), "Mac B joined")
    let phone = Keyring(selfId: "p-2", selfName: "Pixel", kind: "phone", url: nil, legacy: nil)
    check(outcome { done in dial(macA, phone).join(kind: "phone", onNumber: { _, _ in }, done) } == .ok(peerId: "mac-A"), "phone joined")
    check(outcome { dial(macA, krB).sync($0) } == .ok(peerId: "mac-A"), "lists compared")
    let onB = dial(macB, phone)
    check(outcome { onB.resume(kind: "phone", $0) } == .ok(peerId: "mac-B"), "phone works with B")
    check(krA.remove(id: "mac-B") && krA.removedMacs.map(\.id) == ["mac-B"], "B removed on A")
    check(krA.secrets(for: "mac-B").isEmpty && krA.farewellSecrets(for: "mac-B").count == 1, "only the farewell secret is left for B")
    let bye = dial(macB, krA); bye.secretsFor = krA.farewellSecrets
    check(outcome { bye.sync($0) } == .ok(peerId: "mac-B"), "A tells B")
    check(krB.selfRemoved, "B knows it was removed")
    check(krB.secrets(for: "p-2").isEmpty, "B no longer has keyring secrets")
    check(outcome { dial(macB, phone).resume(kind: "phone", $0) } != .ok(peerId: "mac-B"), "B no longer accepts the phone")
    phone.merge(krA.list)
    check(phone.secrets(for: "mac-B").isEmpty, "and the phone, once it hears the list, has no secret for B")
    _ = phonesB
}

test("keyring: a removed device can come back: a code pairing works again, and a join renews its key") {
    let macLegacy = MemPairs()
    let (mac, macKr, _, asks) = keyringMac("mac-A", legacy: macLegacy)
    let phoneLegacy = MemPairs()
    let phone = Keyring(selfId: "p-3", selfName: "Pixel", kind: "phone", url: nil, legacy: phoneLegacy)
    check(outcome { done in dial(mac, phone).join(kind: "phone", onNumber: { _, _ in }, done) } == .ok(peerId: "mac-A"), "joined")
    let oldKey = phone.publicKey
    check(macKr.remove(id: "p-3"), "removed")
    // Join again: the Mac refuses the removed key without asking anyone; the device renews and asks once more.
    let before = asks.value.count
    check(outcome { done in dial(mac, phone).join(kind: "phone", onNumber: { _, _ in }, done) } == .failed(Session.newKeyNeeded), "old key refused")
    check(asks.value.count == before, "nobody was asked about the old key")
    phone.renew()
    check(outcome { done in dial(mac, phone).join(kind: "phone", onNumber: { _, _ in }, done) } == .ok(peerId: "mac-A"), "joined again with a new key")
    check(macKr.list.member(id: "p-3")?.key == phone.publicKey && phone.publicKey != oldKey, "the new key is the live one")
    check(outcome { dial(mac, phone).resume(kind: "phone", $0) } == .ok(peerId: "mac-A"), "and it connects")
    // Removed again, then paired with a code: the code pairing's LT works although the key is still removed.
    check(macKr.remove(id: "p-3"), "removed again")
    let lt = Data(repeating: 5, count: 32)
    macKr.save(phoneId: "p-3", name: "Pixel", secret: lt); phoneLegacy.save(phoneId: "mac-A", name: "Mac", secret: lt)
    check(outcome { dial(mac, phone).resume(kind: "phone", $0) } == .ok(peerId: "mac-A"), "a new code pairing works after removal")
}

try? FileManager.default.removeItem(at: tmp)
test("log export: personal fields removed, times and states kept (same vectors as the phone)") {
    for (input, names, want) in LogRedact.vectors {
        let got = LogRedact.clean(input, names: names)
        check(got == want, "redact: \(want)" + (got == want ? "" : " (got \(got))"))
    }
}

relayTokenTests()     // P3.2: relay room id and token match the phone (RelayTokenTests.swift)
wakeTagTests()        // SECURITY fix 7: UDP wake tag matches the phone (WakeTagTests.swift)
relayTransportTests() // P3.4: Mac relay transport through a stand-in relay (RelayTransportTests.swift)
namesTests()          // SECURITY fix 4: names only sealed; old/new phone and Mac (NamesTests.swift)
directPathTests()     // P3.5: STUN, probes, candidates, loopback punch match the phone (DirectPathTests.swift)
directStreamTests()   // P3.5 part 2: relay notes, DirectStream, a session over it (DirectStreamTests.swift)
rateMeterTests()   // 12-13 speed over the last 3 s (RateMeterTests.swift)
menuModelTests()   // menu bar quick panel and icon (MenuModelTests.swift)
updateCheckTests()  // owner 12-15: new releases announced on the Mac (UpdateCheckTests.swift)
cableCopyTests()   // P1.14 copies on the cable, File transfer pick, Wired Internet (CableCopyTests.swift)
usbSettleTests()   // P1.14 cable replug settle wait (UsbSettleTests.swift)
usbHealthTests()   // USB stability-gated fail count, backoff, and stale-clear skip (UsbHealthTests.swift)
clipSyncTests()    // autonomous clipboard seq receipts, handover retry, offline mutual exclusion (ClipSyncTests.swift)
walkAwayTests()   // 12-13 review: walk-away re-arm, relay room phone (WalkAwayTests.swift)
presenceHintTests()   // P4.6 walk-away lock hints (PresenceHintTests.swift)
nightCutTests()   // P1.1 night standby hint (NightCutTests.swift)
secretVaultTests()   // SECURITY fix 3: Keychain move, fake Keychain (SecretVaultTests.swift)
phoneAppRestartTests()   // after an update over direct/relay: drop the stale session at once (PhoneAppRestartTests.swift)
cableAfterUpdateTests()   // after an update over the cable: reopen, re-plug only as the fallback (CableAfterUpdateTests.swift)
farGuardTests()       // P3.4/P3.5: Phone Screen and big files: local, direct with the opt-in, never relay (FarGuardTests.swift)
transferCancelTests()  // file_cancel: stop a link transfer from either device (TransferCancelTests.swift)
videoNalTests()       // 12-13 Phone Screen in H.265: NAL types, codec from the header, real decode (VideoNalTests.swift)
pointerFeelTests()  // 12-13 trackpad on the phone: macOS scrolling and momentum, Android's speed-up undone (PointerFeelTests.swift)
phoneLaneTests()      // 12-13 phone → Mac big files over the cable: the question, the pull path (PhoneLaneTests.swift)
macSetupTests()       // 12-13 P5.1 the Mac's setup in one ordered list (MacSetupTests.swift)

heldBackTests()       // 12-13 P1.6: requests wait out the battery flip gap (HeldBackTests.swift; timeline as BatteryGapTest)
quarantineTests()     // plan step 5: received files carry a browser-style quarantine mark (QuarantineTests.swift)
nowPlayingTests(); nowPlayingWildNumbers(); nowPlayingMenuTests()   // media controls, same vectors as the phone (NowPlayingTests.swift)
adbInstallTests()   // first install of the phone app over the cable with adb (AdbInstallTests.swift)
keyringTrustTests(); keyringPeerSyncTests(); keyringSignedTests(); macSideTests()   // review: a known key cannot change hands; devices arriving in a list are reported (KeyringTrustTests.swift)
relayWakeTests()      // P3.8 12-13: wake pushes stay on the project relay when rooms move (RelayWakeTests.swift)
continuityV2Tests()   // Ferry 2.2.0: AppStream, DeviceRoles, CallMediaPause, AudioBridge, NotifRules, QrCode, FolderSync, MemStats
print("\n\(passed) checks passed, \(failed) failed")
exit(failed == 0 ? 0 : 1)
