import AppKit
import LinkCore

/// Opt-in Folder Sync v2 runner built on top of `FsClient` + `FolderSync`.
/// - Recursive subfolder walk (local + remote, bounded `maxManifestEntries = 10,000`, max depth 16).
/// - Fast `size + mtime` manifest skip (avoids redundant remote `fs_sha` & local re-hashing on unchanged files).
/// - Live progress reported on `TransferBoard.shared` (`"Syncing X of Y · <file>"`).
/// - Lightweight debounced 30 s auto-sync watcher (active ONLY when a folder is chosen & auto-sync is enabled,
///   automatically paused on cellular/relay).
/// - Flat RAM: concurrency = 1, 64 KB streaming chunks, atomic temp+rename, `.conflict-<ts>` safety.
final class FolderSyncRunner {
    private static let folderKey = "folderSyncLocalPath"
    private static let remoteFolder = "Download/FerrySync"
    private static let manifestV2Key = "folderSyncManifestV2"
    private static let legacyManifestKey = "folderSyncManifestV1"
    private static let autoSyncKey = "folderSyncAutoWatch"
    private static let maxDepth = 16

    private let queue = DispatchQueue(label: "ferry.foldersync", qos: .utility)
    private var busy = false
    private var watchTimer: Timer?

    static var localFolderURL: URL? {
        get {
            guard let path = UserDefaults.standard.string(forKey: folderKey), !path.isEmpty else { return nil }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        set {
            UserDefaults.standard.set(newValue?.path, forKey: folderKey)
        }
    }

    static var allowOverRelay: Bool {
        get { UserDefaults.standard.bool(forKey: "folderSyncAllowRelay") }
        set { UserDefaults.standard.set(newValue, forKey: "folderSyncAllowRelay") }
    }

    static var autoSyncEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: autoSyncKey) }
        set { UserDefaults.standard.set(newValue, forKey: autoSyncKey) }
    }

    func startWatcher(fs: @escaping () -> FsClient?, transportKind: @escaping () -> String?, onStatus: @escaping (String) -> Void) {
        stopWatcher()
        guard Self.localFolderURL != nil, Self.autoSyncEnabled else { return }
        watchTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            guard let self, !self.busy, !TransferBoard.shared.isBusy,
                  let fsc = fs(), let kind = transportKind() else { return }
            guard FolderSync.shouldRun(transportKind: kind, allowOverRelay: Self.allowOverRelay, allowOverCellular: false, cellular: false) else { return }
            self.syncNow(fs: fsc, transportKind: kind, quiet: true, status: onStatus)
        }
    }

    func stopWatcher() {
        watchTimer?.invalidate()
        watchTimer = nil
    }

    func openFolder() -> Bool {
        guard let url = Self.localFolderURL else { return false }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return NSWorkspace.shared.open(url)
    }

    func chooseFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.message = "Choose a local folder to sync recursively with \(Self.remoteFolder) on your phone."
        p.prompt = "Sync This Folder"
        guard p.runModal() == .OK, let url = p.url else { return nil }
        Self.localFolderURL = url
        return url
    }

    func syncNow(fs: FsClient, transportKind: String, quiet: Bool = false, status: @escaping (String) -> Void) {
        guard !busy else { if !quiet { status("Folder sync is already running.") }; return }
        guard FolderSync.shouldRun(transportKind: transportKind, allowOverRelay: Self.allowOverRelay, allowOverCellular: false, cellular: false) else {
            if !quiet { status("Folder sync is paused on the far-apart relay to save data. Connect over Wi-Fi or USB.") }
            return
        }
        guard let root = Self.localFolderURL else { if !quiet { status("Choose a sync folder first.") }; return }
        busy = true
        if !quiet { status("Scanning folders…") }
        queue.async { [weak self] in
            defer { DispatchQueue.main.async { self?.busy = false } }
            do {
                let summary = try self?.runSync(root: root, fs: fs, quiet: quiet) ?? "Done"
                if !quiet || !summary.hasPrefix("Up to date") {
                    DispatchQueue.main.async { status(summary) }
                }
            } catch {
                if !quiet {
                    DispatchQueue.main.async { status("Folder sync stopped: \(error.localizedDescription). Try again when connected.") }
                }
            }
        }
    }

    private func runSync(root: URL, fs: FsClient, quiet: Bool) throws -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        var manifest = loadManifest()
        let local = try scanLocal(root: root, cached: manifest)
        _ = try? fs.call(["t": "fs_mkdir", "path": Self.remoteFolder], timeout: 15)
        let remote = try scanRemote(fs: fs, rootRemote: Self.remoteFolder, cached: manifest)

        let lastSha = manifest.mapValues(\.sha256)
        let now = Int64(Date().timeIntervalSince1970)
        let ops = FolderSync.plan(local: local, remote: remote, lastSynced: lastSha, now: now)
        let activeOps = ops.filter { if case .skip = $0 { return false }; return true }

        let localMap = Dictionary(uniqueKeysWithValues: local.map { ($0.path, $0) })
        let remoteMap = Dictionary(uniqueKeysWithValues: remote.map { ($0.path, $0) })

        for op in ops {
            if case .skip(let path) = op, let e = localMap[path] {
                manifest[path] = .init(size: e.size, mtime: e.mtime, sha256: e.sha256)
            }
        }
        if activeOps.isEmpty {
            saveManifest(manifest)
            return "Up to date (\(local.count) files)."
        }

        let totalBytes: Int64 = activeOps.reduce(0) { sum, op in
            switch op {
            case .push(let p): return sum + Int64(localMap[p]?.size ?? 0)
            case .pull(let p), .conflict(let p, _): return sum + Int64(remoteMap[p]?.size ?? 0)
            case .skip: return sum
            }
        }
        let boardId = "foldersync"
        TransferBoard.shared.start(boardId, name: "Syncing \(activeOps.count) file\(activeOps.count == 1 ? "" : "s")", size: max(1, totalBytes), toPhone: true, quiet: quiet)
        var doneBytes: Int64 = 0
        var pushed = 0, pulled = 0, conflicts = 0
        var madeRemoteDirs = Set<String>([Self.remoteFolder])

        do {
            for op in activeOps {
                switch op {
                case .skip:
                    break
                case .push(let path):
                    guard FolderSync.isSafeRelativePath(path) else { continue }
                    let src = root.appendingPathComponent(path)
                    let remotePath = "\(Self.remoteFolder)/\(path)"
                    ensureRemoteParents(for: remotePath, fs: fs, made: &madeRemoteDirs)
                    try streamPush(fs: fs, localURL: src, remotePath: remotePath) { delta in
                        doneBytes += Int64(delta)
                        TransferBoard.shared.progress(boardId, done: doneBytes)
                    }
                    if let attrs = try? fm.attributesOfItem(atPath: src.path),
                       let sha = try? FolderSync.sha256File(url: src) {
                        let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                        let mt = Int64(((attrs[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970)
                        manifest[path] = .init(size: sz, mtime: mt, sha256: sha)
                    }
                    pushed += 1
                case .pull(let path):
                    guard FolderSync.isSafeRelativePath(path) else { continue }
                    let dst = root.appendingPathComponent(path)
                    let size = remoteMap[path]?.size ?? 0
                    try streamPull(fs: fs, remotePath: "\(Self.remoteFolder)/\(path)", size: size, localURL: dst) { delta in
                        doneBytes += Int64(delta)
                        TransferBoard.shared.progress(boardId, done: doneBytes)
                    }
                    if let attrs = try? fm.attributesOfItem(atPath: dst.path),
                       let sha = try? FolderSync.sha256File(url: dst) {
                        let sz = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
                        let mt = Int64(((attrs[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970)
                        manifest[path] = .init(size: sz, mtime: mt, sha256: sha)
                    }
                    pulled += 1
                case .conflict(let path, let cname):
                    guard FolderSync.isSafeRelativePath(path), FolderSync.isSafeRelativePath(cname) else { continue }
                    let localDst = root.appendingPathComponent(cname)
                    let size = remoteMap[path]?.size ?? 0
                    try streamPull(fs: fs, remotePath: "\(Self.remoteFolder)/\(path)", size: size, localURL: localDst) { delta in
                        doneBytes += Int64(delta)
                        TransferBoard.shared.progress(boardId, done: doneBytes)
                    }
                    conflicts += 1
                }
            }
            TransferBoard.shared.end(boardId, ok: true)
        } catch {
            TransferBoard.shared.end(boardId, ok: false)
            throw error
        }
        saveManifest(manifest)
        return "Synced: \(pushed) pushed, \(pulled) pulled, \(conflicts) conflicts."
    }

    private func ensureRemoteParents(for remotePath: String, fs: FsClient, made: inout Set<String>) {
        let parts = remotePath.split(separator: "/").dropLast()
        var acc = ""
        for p in parts {
            acc = acc.isEmpty ? String(p) : "\(acc)/\(p)"
            if made.insert(acc).inserted {
                _ = try? fs.call(["t": "fs_mkdir", "path": acc], timeout: 15)
            }
        }
    }

    private func scanLocal(root: URL, cached: [String: FolderSync.ManifestRecord]) throws -> [FolderSync.Entry] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let en = fm.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else { return [] }
        let rootPath = root.standardizedFileURL.path
        var out: [FolderSync.Entry] = []
        for case let u as URL in en {
            let vals = try? u.resourceValues(forKeys: Set(keys))
            if vals?.isSymbolicLink == true { en.skipDescendants(); continue }
            let full = u.standardizedFileURL.path
            guard full.hasPrefix(rootPath + "/") else { continue }
            let rel = String(full.dropFirst(rootPath.count + 1))
            if rel.split(separator: "/").count > Self.maxDepth {
                if vals?.isDirectory == true { en.skipDescendants() }
                continue
            }
            guard vals?.isRegularFile == true, FolderSync.isSafeRelativePath(rel) else { continue }
            let size = UInt64(max(0, vals?.fileSize ?? 0))
            let mtime = Int64((vals?.contentModificationDate ?? Date()).timeIntervalSince1970)
            let prev = cached[rel]
            let sha: String
            if let prev, !FolderSync.shouldRehash(cached: prev, size: size, mtime: mtime) {
                sha = prev.sha256
            } else {
                sha = try FolderSync.sha256File(url: u)
            }
            out.append(.init(path: rel, size: size, mtime: mtime, sha256: sha))
            if out.count >= FolderSync.maxManifestEntries { break }
        }
        return out
    }

    private func scanRemote(fs: FsClient, rootRemote: String, cached: [String: FolderSync.ManifestRecord]) throws -> [FolderSync.Entry] {
        var out: [FolderSync.Entry] = []
        var stack: [(relDir: String, depth: Int)] = [("", 0)]
        while let (relDir, depth) = stack.popLast() {
            if depth > Self.maxDepth || out.count >= FolderSync.maxManifestEntries { continue }
            let target = relDir.isEmpty ? rootRemote : "\(rootRemote)/\(relDir)"
            let items = (try? fs.list(target)) ?? []
            for o in items {
                // FsServer.fs_list returns compact keys: "n" (name), "d" (isDir), "s" (size), "m" (mtime ms).
                guard let name = (o["n"] as? String) ?? (o["name"] as? String), !name.hasPrefix(".") else { continue }
                let rel = relDir.isEmpty ? name : "\(relDir)/\(name)"
                guard FolderSync.isSafeRelativePath(rel) else { continue }
                if (o["d"] as? Bool ?? o["dir"] as? Bool) == true {
                    stack.append((rel, depth + 1))
                    continue
                }
                let size = ((o["s"] as? NSNumber) ?? (o["size"] as? NSNumber))?.uint64Value ?? 0
                let mtime = Int64((((o["m"] as? NSNumber) ?? (o["mtime"] as? NSNumber))?.doubleValue ?? 0) / 1000.0)
                let prev = cached[rel]
                let sha: String
                if let prev, !FolderSync.shouldRehash(cached: prev, size: size, mtime: mtime) {
                    sha = prev.sha256
                } else {
                    let resp = try? fs.call(["t": "fs_sha", "path": "\(rootRemote)/\(rel)"], timeout: 30)
                    sha = resp?["sha256"] as? String ?? ""
                }
                if sha.count == 64 {
                    out.append(.init(path: rel, size: size, mtime: mtime, sha256: sha))
                }
                if out.count >= FolderSync.maxManifestEntries { break }
            }
        }
        return out
    }

    private func streamPush(fs: FsClient, localURL: URL, remotePath: String, onBytes: (Int) -> Void) throws {
        let fh = try FileHandle(forReadingFrom: localURL)
        defer { try? fh.close() }
        var offset: UInt64 = 0
        var first = true
        while let chunk = try fh.read(upToCount: FolderSync.streamChunkBytes), !chunk.isEmpty {
            try fs.write(remotePath, offset: offset, data: chunk, trunc: first, part: true)
            offset += UInt64(chunk.count)
            onBytes(chunk.count)
            first = false
        }
        if first { try fs.write(remotePath, offset: 0, data: Data(), trunc: true, part: true) }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.modificationDate] as? Date)
        try fs.commit(remotePath, mtime: mtime)
    }

    private func streamPull(fs: FsClient, remotePath: String, size: UInt64, localURL: URL, onBytes: (Int) -> Void) throws {
        let fm = FileManager.default
        let dir = localURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(localURL.lastPathComponent).ferrytmp")
        fm.createFile(atPath: tmp.path, contents: nil)
        let fh = try FileHandle(forWritingTo: tmp)
        do {
            var offset: UInt64 = 0
            while offset < size {
                let want = min(UInt64(FolderSync.streamChunkBytes), size - offset)
                let data = try fs.read(remotePath, offset: offset, length: want)
                if data.isEmpty { break }
                try fh.write(contentsOf: data)
                offset += UInt64(data.count)
                onBytes(data.count)
            }
            try fh.synchronize()
            try fh.close()
            if fm.fileExists(atPath: localURL.path) {
                _ = try fm.replaceItemAt(localURL, withItemAt: tmp)
            } else {
                try fm.moveItem(at: tmp, to: localURL)
            }
        } catch {
            try? fh.close()
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    private func loadManifest() -> [String: FolderSync.ManifestRecord] {
        if let data = UserDefaults.standard.data(forKey: Self.manifestV2Key),
           let map = try? JSONDecoder().decode([String: FolderSync.ManifestRecord].self, from: data) {
            return map
        }
        // Migrate legacy v1 SHA-only manifest seamlessly.
        if let data = UserDefaults.standard.data(forKey: Self.legacyManifestKey),
           let old = try? JSONDecoder().decode([String: String].self, from: data) {
            return old.mapValues { FolderSync.ManifestRecord(size: 0, mtime: 0, sha256: $0) }
        }
        return [:]
    }

    private func saveManifest(_ map: [String: FolderSync.ManifestRecord]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: Self.manifestV2Key)
        }
    }
}
