import Foundation
import MTPKit

public enum PhoneState: Equatable {
    /// No phone in file-transfer mode is plugged in.
    case searching
    case connecting(String)
    /// Another program (usually macOS Photos / Image Capture) holds the phone. Retried automatically.
    case busy(name: String, message: String)
    /// The phone exposes no storage until it is unlocked. Retried automatically.
    case locked(String)
    case ready(String)
    case failed(name: String, message: String)
}

public struct Storage {
    public let id: UInt32
    public let info: StorageInfo
}

/// Owns the phone. Every MTP call runs on one serial worker (MTP allows one transaction at a time).
/// Public methods and callbacks are main-thread only. Long copies yield between 32 MiB segments, so
/// browsing, renaming and deleting stay responsive during a 5 GB transfer.
public final class PhoneController {
    // MARK: main-thread state
    public private(set) var state: PhoneState = .searching
    public private(set) var phoneName = ""
    /// The connected phone's descriptor id (0 when none): tells which route to the phone is in use.
    public private(set) var phoneID: UInt64 = 0
    public private(set) var storages: [Storage] = []
    public private(set) var transfers: [Transfer] = []
    /// When confined, browsing starts in one folder and never goes above it (used for testing on a personal phone).
    /// `confineToNewFolder` creates that folder at the top of the first storage, so the test never needs to list
    /// anything of the owner's: MTP handles are only valid within one session, so a handle from another program
    /// can't be trusted.
    public let isConfined: Bool
    private let confineNewName: String?
    private let initialConfinedHandle: UInt32?
    /// Worker-only: the confined folder's handle in the current session.
    private var confinedHandle: UInt32?
    public private(set) var confinedFolder: FolderRef?
    public private(set) var confinedName: String?

    public var onStateChange: ((PhoneState) -> Void)?
    /// A folder's contents changed (upload, new folder, rename, delete): reload it if visible.
    public var onContentsChanged: ((FolderRef) -> Void)?
    /// The transfer list changed (added, started, finished). Poll `summary()` for byte progress.
    public var onTransfersChanged: (() -> Void)?
    /// Called on the main thread when a name already exists. Return the choice and whether it applies to the rest of the batch.
    public var conflictHandler: ((ConflictQuestion) -> (ConflictChoice, applyToAll: Bool))?

    // MARK: worker-only state
    private let provider: PhoneProvider
    private let worker = DispatchQueue(label: "ferry.mtp", qos: .userInitiated)
    private var session: MTPSession?
    private var phone: PhoneDescriptor?
    /// Asked before each file copy starts (not folders), on the worker: a reason means the copy fails at once with it
    /// and moves no bytes. Arguments: the transfer and the open phone's id. P3.4: Phone Files over a far link.
    public var transferGuard: ((Transfer, UInt64) -> String?)?
    private var allowed = Set<UInt32>()
    private var nameCache: [FolderRef: [String: MTPObject]] = [:]
    private var conflictDefault: ConflictChoice?
    private var retryGeneration = 0

    private let quickLock = NSLock()
    private var quickTasks: [() -> Void] = []
    private var nextID = 1
    private var batchStart = Date()

    /// Test hooks: applied to each new session.
    public var sessionSetup: ((MTPSession) -> Void)?

    public init(provider: PhoneProvider, confinedHandle: UInt32? = nil, confineToNewFolder: String? = nil) {
        self.provider = provider
        self.initialConfinedHandle = confinedHandle
        self.confinedHandle = confinedHandle
        self.confineNewName = confinedHandle == nil ? confineToNewFolder : nil
        self.isConfined = confinedHandle != nil || confineToNewFolder != nil
    }

    public func start() {
        provider.startWatching { [weak self] in self?.devicesChanged() }
        devicesChanged()
    }

    /// Re-checks for phones now (also the "Try Again" button).
    public func devicesChanged() {
        // Read on main, where transfers live; from elsewhere assume busy (never drop a copy for a route change).
        let busy = Thread.isMainThread ? hasActiveTransfers : true
        worker.async { self.checkDevices(busy: busy) }
    }

    // MARK: - Connection (worker)

    private func checkDevices(busy: Bool = true) {
        if let p = phone {
            if p.isPresent(), session != nil {
                // A better route to the phone appeared (the provider lists its best first, e.g. the phone's own
                // file mode on USB ahead of the same phone over the link): move to it while nothing is copying.
                guard !busy, let best = provider.phones().first, best.id != p.id else { return }
                log("moving to a better connection: \(best.name)")
                lost()
                return connect(best)
            }
            if !p.isPresent() { lost() }
        }
        guard let p = provider.phones().first else { emptySince = nil; reopenedEmpty = false; publish(.searching); return }
        connect(p)
    }

    private func connect(_ p: PhoneDescriptor) {
        publish(.connecting(p.name))
        let t0 = Date()
        do {
            let t = try p.open()
            let s = MTPSession(transport: t)
            sessionSetup?(s)
            s.betweenSegments = { [weak self] in self?.runQuickTasks() }
            // A healthy phone answers OpenSession at once; don't sit on "Connecting…" for the full 30 s.
            let normal = s.timeout
            s.timeout = 6
            do { try s.open() } catch { t.close(); throw error }
            s.timeout = normal
            session = s
            phone = p
            // While file mode shows no storage, say which phone each session lands on (12-13 14:44: 25 s of silence).
            if emptySince != nil { log(String(format: "connect: %@ (id %llx) open in %.1f s", p.name, p.id, Date().timeIntervalSince(t0))) }
            loadStorages()
        } catch MTPError.deviceBusy(let owner) {
            publish(.busy(name: p.name, message: MTPError.deviceBusy(owner: owner).description))
            retry(after: 2)
        } catch MTPError.timeout {
            log("connect: phone not answering")
            provider.notAnswering(p.id)
            // Another route to the same phone (the Ferry link) takes over at once when there is one.
            if let other = provider.phones().first, other.id != p.id {
                log("connect: using \(other.name) instead until the phone is plugged in again")
                return connect(other)
            }
            publish(.failed(name: p.name, message: "The phone isn’t answering. Wake and unlock it. If that doesn’t help, unplug it, plug it back in and choose File transfer."))
            retry(after: 3)
        } catch {
            log("connect failed: \(error)")
            publish(.failed(name: p.name, message: "\(error)"))
            retry(after: 3)
        }
    }

    private func loadStorages() {
        guard let s = session, let p = phone else { return }
        do {
            let ids = try s.storageIDs()
            if ids.isEmpty {
                // 12-13: the phone said its file mode was unlocked, yet this session listed no storage for 16 s.
                // Log it, and after 4 s open a fresh session (Android may have restarted its MTP service when the data
                // unlocked, leaving this session on the locked one).
                if emptySince == nil || emptyID != p.id {
                    emptySince = Date(); emptyID = p.id; emptyLogged = Date(); reopenedEmpty = false
                    log("file mode: \(p.name) shows no storage yet (locked or still starting)")
                } else if Date().timeIntervalSince(emptyLogged) >= 5 {
                    emptyLogged = Date()
                    log(String(format: "file mode: %@ still shows no storage after %.0f s", p.name, Date().timeIntervalSince(emptySince!)))
                }
                if Date().timeIntervalSince(emptySince!) > 4, !reopenedEmpty {
                    reopenedEmpty = true
                    log("file mode: still no storage after 4 s; opening a fresh session")
                    lost(); retry(after: 0.5); return
                }
                publish(.locked(p.name)); retry(after: 1.5); return
            }
            if let e = emptySince, emptyID == p.id { log(String(format: "file mode: %@ shows %d storage(s) after %.1f s%@", p.name, ids.count, Date().timeIntervalSince(e), reopenedEmpty ? " (fresh session)" : "")) }
            emptySince = nil; reopenedEmpty = false
            let list = try ids.map { Storage(id: $0, info: try s.storageInfo($0)) }
            var confined: (FolderRef, String)?
            if let name = confineNewName {
                // Created once per run. A later session can't find it again (handles change), so stop there.
                if confinedHandle != nil {
                    throw MTPError.io("The connection to the phone was lost during the test. Ferry won’t look for its test folder “\(name)” again, "
                        + "because that would mean listing your top-level folders. Delete “\(name)” on the phone.")
                }
                let o = try s.makeFolder(name, storage: ids[0], parent: MTPSession.root)
                confinedHandle = o.handle
                allowed = [o.handle]
                confined = (FolderRef(storage: o.storageID, handle: o.handle), o.name)
            } else if let h = confinedHandle {
                let o: MTPObject
                do { o = try s.object(h) } catch MTPError.response(_, 0x2009) { throw MTPError.notFound(String(format: "@0x%x", h)) }
                guard o.isFolder else { throw MTPError.notAFolder(o.name) }
                allowed = [h]
                confined = (FolderRef(storage: o.storageID, handle: h), o.name)
            }
            onMain {
                self.storages = list
                self.phoneName = p.name
                self.phoneID = p.id
                self.confinedFolder = confined?.0
                self.confinedName = confined?.1
                self.setState(.ready(p.name))
            }
        } catch {
            log("loading storages failed: \(error)")
            if isLost(error) { lost(); return }
            // Close the session so "Try Again" and the retry start from scratch.
            session?.close()
            session = nil
            phone = nil
            publish(.failed(name: p.name, message: "\(error)"))
            if confineNewName == nil, initialConfinedHandle == nil { retry(after: 3) }
        }
    }

    private var emptySince: Date?, reopenedEmpty = false, emptyID: UInt64 = 0, emptyLogged = Date.distantPast

    private func retry(after seconds: Double) {
        retryGeneration += 1
        let gen = retryGeneration
        worker.asyncAfter(deadline: .now() + seconds) {
            guard gen == self.retryGeneration else { return }
            if self.session != nil { self.loadStorages() } else { self.checkDevices() }
        }
    }

    private func isLost(_ error: Error) -> Bool {
        if case MTPError.disconnected = error { return true }
        return phone.map { !$0.isPresent() } ?? false
    }

    /// The phone went away: forget the session and fail whatever was still queued.
    private func lost() {
        log("phone disconnected; cancelling unfinished transfers")
        session?.close()
        session = nil
        phone = nil
        allowed = []
        nameCache = [:]
        onMain {
            for t in self.transfers where !t.isFinished { t.cancel() }
            self.storages = []
            self.phoneID = 0
            self.setState(.searching)
        }
    }

    /// One line per connection or transfer error on stderr (the only record of why a copy stopped).
    private func log(_ message: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        FileHandle.standardError.write(Data("ferry \(f.string(from: Date())) \(message)\n".utf8))
    }

    private func publish(_ s: PhoneState) { onMain { self.setState(s) } }
    private func setState(_ s: PhoneState) {
        guard s != state else { return }
        state = s
        onStateChange?(s)
    }
    private func onMain(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }

    // MARK: - Short operations (run between transfer segments)

    private func quick(_ work: @escaping (MTPSession) throws -> Void, fail: @escaping (Error) -> Void) {
        quickLock.lock()
        quickTasks.append { [self] in
            guard let s = session else { onMain { fail(MTPError.noDevice) }; return }
            do { try work(s) } catch {
                if isLost(error) { lost() }
                onMain { fail(error) }
            }
        }
        quickLock.unlock()
        worker.async { self.runQuickTasks() }
    }

    private func runQuickTasks() {
        while true {
            quickLock.lock()
            if quickTasks.isEmpty { quickLock.unlock(); return }
            let task = quickTasks.removeFirst()
            quickLock.unlock()
            task()
        }
    }

    private func permitted(_ folder: FolderRef) -> Bool { !isConfined || allowed.contains(folder.handle) }
    private func permitted(_ obj: MTPObject) -> Bool { !isConfined || allowed.contains(obj.parent) || allowed.contains(obj.handle) }
    private func refuse() -> MTPError { .unsupported("browsing outside the confined test folder") }

    /// Lists a folder. In confined mode only the confined folder and folders below it can be listed.
    public func list(_ folder: FolderRef, completion: @escaping (Result<[MTPObject], Error>) -> Void) {
        quick({ [self] s in
            guard permitted(folder) else { throw refuse() }
            let kids = try s.children(of: folder.handle, storage: folder.storage)
            if isConfined { kids.filter(\.isFolder).forEach { allowed.insert($0.handle) } }
            nameCache[folder] = Dictionary(kids.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            onMain { completion(.success(kids)) }
        }, fail: { completion(.failure($0)) })
    }

    public func makeFolder(named name: String, in folder: FolderRef, completion: @escaping (Result<MTPObject, Error>) -> Void) {
        quick({ [self] s in
            guard permitted(folder) else { throw refuse() }
            let o = try s.makeFolder(name, storage: folder.storage, parent: folder.handle)
            if isConfined { allowed.insert(o.handle) }
            nameCache[folder] = nil
            onMain { completion(.success(o)); self.onContentsChanged?(folder) }
        }, fail: { completion(.failure($0)) })
    }

    public func rename(_ obj: MTPObject, to name: String, completion: @escaping (Error?) -> Void) {
        quick({ [self] s in
            guard permitted(obj) else { throw refuse() }
            try s.rename(obj, to: name)
            let f = FolderRef.containing(obj)
            nameCache[f] = nil
            onMain { completion(nil); self.onContentsChanged?(f) }
        }, fail: { completion($0) })
    }

    /// Deletes files and folders (folders with everything inside).
    public func delete(_ objs: [MTPObject], completion: @escaping (Error?) -> Void) {
        quick({ [self] s in
            var folders = Set<FolderRef>()
            for o in objs {
                guard permitted(o), o.handle != confinedHandle else { throw refuse() }
                try s.delete(o)
                folders.insert(.containing(o))
            }
            folders.forEach { nameCache[$0] = nil }
            onMain { completion(nil); folders.forEach { self.onContentsChanged?($0) } }
        }, fail: { completion($0) })
    }

    /// Test cleanup for `confineToNewFolder`: deletes the folder this run created, with everything in it,
    /// then checks the phone no longer knows it. Completion gets nil once it is verified gone.
    public func removeCreatedTestFolder(_ completion: @escaping (Error?) -> Void) {
        quick({ [self] s in
            guard confineNewName != nil, let h = confinedHandle else { throw MTPError.unsupported("no test folder was created") }
            let o = try s.object(h)
            try s.delete(o)
            do { _ = try s.object(h); throw MTPError.io("test folder still there after delete") }
            catch MTPError.response(_, 0x2009) {}
            catch MTPError.notFound {}
            onMain { completion(nil) }
        }, fail: { completion($0) })
    }

    /// Re-reads free space.
    public func refreshStorages() {
        quick({ [self] s in
            let list = try s.storageIDs().map { Storage(id: $0, info: try s.storageInfo($0)) }
            onMain { self.storages = list; self.onStateChange?(self.state) }
        }, fail: { _ in })
    }

    // MARK: - Transfers

    /// Copies Mac files and folders into a phone folder.
    @discardableResult
    /// names: the name each file gets on the phone (default: its own).
    public func upload(_ urls: [URL], to folder: FolderRef, names: [String]? = nil) -> [Transfer] {
        let items = urls.enumerated().map { i, url -> Transfer in
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            let size = isDir.boolValue ? 0 : ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0) ?? 0
            let name = names.flatMap { i < $0.count ? $0[i] : nil } ?? url.lastPathComponent
            return Transfer(id: takeID(), direction: .toPhone, name: name, isFolder: isDir.boolValue, local: url,
                            destination: folder, object: nil, size: size, parent: nil)
        }
        enqueue(items)
        return items
    }

    /// Copies phone files and folders into a Mac folder.
    @discardableResult
    public func download(_ objs: [MTPObject], into directory: URL) -> [Transfer] {
        let items = objs.map { o in
            Transfer(id: takeID(), direction: .toMac, name: o.name, isFolder: o.isFolder, local: directory.appendingPathComponent(o.name),
                     destination: nil, object: o, size: o.size, parent: nil)
        }
        enqueue(items)
        return items
    }

    /// Copies one phone file or folder to an exact Mac path (drag-out file promises). `completion` runs on main.
    @discardableResult
    public func download(_ obj: MTPObject, toExactly url: URL, completion: @escaping (Error?) -> Void) -> Transfer {
        let t = Transfer(id: takeID(), direction: .toMac, name: obj.name, isFolder: obj.isFolder, local: url,
                         destination: nil, object: obj, size: obj.size, parent: nil, askOnConflict: false)
        t.completion = { t in
            switch t.status {
            case .done: completion(nil)
            case .failed(let m): completion(MTPError.io(m))
            default: completion(MTPError.cancelled)
            }
        }
        enqueue([t])
        return t
    }

    public var hasActiveTransfers: Bool { transfers.contains { !$0.isFinished } }
    public func cancelAllTransfers() { transfers.forEach { $0.cancel() } }

    /// Progress of the current batch (everything queued since the queue was last idle).
    public func summary() -> TransferSummary {
        var s = TransferSummary()
        s.active = hasActiveTransfers
        for t in transfers {
            if t.status == .running && !t.isFolder { s.current = t }
            guard !t.isFolder else { continue }
            s.filesTotal += 1
            s.bytesTotal += t.size
            switch t.status {
            case .done: s.filesDone += 1; s.bytesDone += t.size
            case .running: s.bytesDone += t.bytesDone
            case .failed: s.failed.append(t)
            case .cancelled: s.cancelled += 1
            case .skipped: s.skipped += 1; s.bytesTotal -= t.size
            case .waiting: break
            }
        }
        s.elapsed = Date().timeIntervalSince(batchStart)
        return s
    }

    /// Stops transfers at the next safe point, closes the session cleanly, then calls `done` (main thread).
    /// Quitting must go through here: abandoning a transfer leaves the phone mid-send and unusable until drained.
    public func shutdown(_ done: @escaping () -> Void) {
        cancelAllTransfers()
        worker.async {
            self.retryGeneration += 1
            // Test-folder mode leaves nothing behind on the phone (the folder may already be gone).
            if self.confineNewName != nil, let h = self.confinedHandle, let s = self.session, let o = try? s.object(h) {
                let gone = (try? s.delete(o)) != nil && (try? s.object(h)) == nil
                FileHandle.standardError.write("test folder \(o.name): \(gone ? "deleted, verified gone" : "DELETE FAILED")\n".data(using: .utf8)!)
            }
            self.session?.close()
            self.session = nil
            // Not DispatchQueue.main: AppKit waits for this reply in a nested run loop, and if `terminate`
            // was itself called from a main-queue block, the main queue can't run another block until it
            // returns. A run-loop block runs in that nested loop either way.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue, done)
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    private func takeID() -> Int { defer { nextID += 1 }; return nextID }

    private func enqueue(_ items: [Transfer]) {
        if !hasActiveTransfers { transfers.removeAll(); batchStart = Date() }
        transfers += items
        onTransfersChanged?()
        worker.async { self.conflictDefault = nil }
        for t in items { worker.async { self.run(t) } }
    }

    private func appendChildren(_ kids: [Transfer]) {
        guard !kids.isEmpty else { return }
        DispatchQueue.main.sync { self.transfers += kids; self.onTransfersChanged?() }
    }

    private func changed(_ t: Transfer) {
        onMain {
            self.onTransfersChanged?()
            if t.isFinished, t.parent == nil { t.completion?(t) }
            if !self.hasActiveTransfers { self.refreshStorages() }
        }
    }

    private struct Skipped: Error {}

    // MARK: worker

    private func run(_ t: Transfer) {
        guard t.status == .waiting else { return }
        if t.isCancelRequested { t.finish(.cancelled); changed(t); return }
        guard let s = session else { t.finish(.failed(MTPError.disconnected.description)); changed(t); return }
        if !t.isFolder, let why = transferGuard?(t, phone?.id ?? 0) {
            t.finish(.failed(why)); changed(t)
            log("\(t.direction == .toPhone ? "upload" : "download") of \(t.name) not started: \(why)")
            return
        }
        t.markRunning()
        changed(t)
        s.shouldCancel = { t.isCancelRequested }
        do {
            switch t.direction {
            case .toPhone: try runUpload(t, s)
            case .toMac: try runDownload(t, s)
            }
            t.finish(.done)
            let secs = t.started.map { Date().timeIntervalSince($0) } ?? 0
            log(String(format: "%@ of %@ done: %llu bytes in %.1f s", t.direction == .toPhone ? "upload" : "download",
                       t.name, t.bytesDone, secs))
        } catch MTPError.cancelled {
            t.finish(.cancelled)
            log("\(t.direction == .toPhone ? "upload" : "download") of \(t.name) cancelled after \(t.bytesDone) bytes")
        } catch is Skipped {
            t.finish(.skipped)
        } catch {
            t.finish(.failed("\(error)"))
            log("\(t.direction == .toPhone ? "upload" : "download") of \(t.name) failed after \(t.bytesDone) bytes: \(error)")
            if isLost(error) { lost() }
        }
        s.shouldCancel = { false }
        changed(t)
        runQuickTasks()
    }

    private func ask(_ q: ConflictQuestion) -> ConflictChoice {
        if let d = conflictDefault { return d }
        guard let handler = conflictHandler else { return .skip }
        var answer: (ConflictChoice, Bool) = (.skip, false)
        if Thread.isMainThread { answer = handler(q) } else {
            // The question is a modal dialog: run it from the run loop, not inside a main-queue block, so the rest of the
            // app's main-queue work (the phone link, the mirror) keeps going while it is open.
            let done = DispatchSemaphore(value: 0)
            RunLoop.main.perform(inModes: [.common]) { answer = handler(q); done.signal() }
            CFRunLoopWakeUp(CFRunLoopGetMain())
            done.wait()
        }
        if answer.1 { conflictDefault = answer.0 }
        return answer.0
    }

    private func names(in folder: FolderRef, _ s: MTPSession) throws -> [String: MTPObject] {
        if let c = nameCache[folder] { return c }
        guard permitted(folder) else { throw refuse() }
        let kids = try s.children(of: folder.handle, storage: folder.storage)
        let c = Dictionary(kids.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        nameCache[folder] = c
        return c
    }

    private func runUpload(_ t: Transfer, _ s: MTPSession) throws {
        let folder = t.destination!
        let existing = try names(in: folder, s)[t.name]
        if t.isFolder {
            let target: MTPObject
            if let e = existing, e.isFolder {
                target = e                                   // merge into the existing folder
            } else {
                if existing != nil {
                    if ask(ConflictQuestion(name: t.name, toPhone: true, isFolder: true)) == .skip { throw Skipped() }
                    try s.delete(existing!)
                }
                target = try s.makeFolder(t.name, storage: folder.storage, parent: folder.handle)
                nameCache[folder]?[t.name] = target
                onMain { self.onContentsChanged?(folder) }
            }
            if isConfined { allowed.insert(target.handle) }
            let dest = FolderRef(storage: folder.storage, handle: target.handle)
            let urls = (try FileManager.default.contentsOfDirectory(at: t.local, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                                                    options: [.skipsHiddenFiles]))
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            let kids = urls.map { u -> Transfer in
                let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                return Transfer(id: takeIDOnWorker(), direction: .toPhone, name: u.lastPathComponent, isFolder: v?.isDirectory ?? false,
                                local: u, destination: dest, object: nil, size: UInt64(v?.fileSize ?? 0), parent: t)
            }
            appendChildren(kids)
            kids.forEach(run)
            if t.isCancelRequested { throw MTPError.cancelled }
            return
        }
        if let e = existing {
            if e.isFolder { throw MTPError.isAFolder(t.name) }
            if ask(ConflictQuestion(name: t.name, toPhone: true, isFolder: false)) == .skip { throw Skipped() }
        }
        // Replacing: upload under a temporary name first, so a failed copy never costs the user the old file.
        let tempName = existing == nil ? t.name : ".ferry-\(UUID().uuidString.prefix(8))-\(t.name)"
        var obj = try s.upload(t.local, storage: folder.storage, parent: folder.handle, name: tempName,
                               progress: { done, total in t.setProgress(done, total) })
        if let e = existing {
            try s.delete(e)
            try s.rename(obj, to: t.name)
            obj.name = t.name
        }
        nameCache[folder]?[t.name] = obj
        onMain { self.onContentsChanged?(folder) }
    }

    private func runDownload(_ t: Transfer, _ s: MTPSession) throws {
        let obj = t.object!
        guard permitted(obj) else { throw refuse() }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: t.local.path, isDirectory: &isDir)
        if obj.isFolder {
            if exists && !isDir.boolValue {
                if ask(ConflictQuestion(name: t.name, toPhone: false, isFolder: true)) == .skip { throw Skipped() }
                try fm.removeItem(at: t.local)
            }
            try fm.createDirectory(at: t.local, withIntermediateDirectories: true)
            if isConfined { allowed.insert(obj.handle) }
            let kids = try s.children(of: obj.handle, storage: obj.storageID).map { o in
                Transfer(id: takeIDOnWorker(), direction: .toMac, name: o.name, isFolder: o.isFolder,
                         local: t.local.appendingPathComponent(o.name), destination: nil, object: o, size: o.size, parent: t)
            }
            appendChildren(kids)
            kids.forEach(run)
            if t.isCancelRequested { throw MTPError.cancelled }
            return
        }
        if exists && t.askOnConflict {
            if isDir.boolValue { throw MTPError.isAFolder(t.local.path) }
            if ask(ConflictQuestion(name: t.name, toPhone: false, isFolder: false)) == .skip { throw Skipped() }
        }
        do {
            // Writes "<name>.mtpart" and renames it over the destination only when complete.
            try s.download(obj, to: t.local, progress: { done, total in t.setProgress(done, total) })
        } catch {
            try? fm.removeItem(atPath: t.local.path + ".mtpart")
            throw error
        }
    }

    private func takeIDOnWorker() -> Int {
        var id = 0
        DispatchQueue.main.sync { id = takeID() }
        return id
    }
}
