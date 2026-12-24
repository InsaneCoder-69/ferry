import AppKit
import LinkCore

/// Opt-in Folder Sync runner built on top of `FsClient` + `FolderSync`.
/// Strictly light on RAM: concurrency = 1, streams 64 KB chunks to/from disk, commits atomically via temp+rename,
/// creates `.conflict-<ts>` copies on simultaneous edits, and pauses on cellular/relay unless opted in.
final class FolderSyncRunner {
    private static let folderKey = "folderSyncLocalPath"
    private static let remoteFolder = "Download/FerrySync"
    private static let manifestKey = "folderSyncManifestV1"

    private let queue = DispatchQueue(label: "ferry.foldersync", qos: .utility)
    private var busy = false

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

    func chooseFolder() -> URL? {
        let p = NSOpenPanel()
        p.canChooseFiles = false
        p.canChooseDirectories = true
        p.canCreateDirectories = true
        p.message = "Choose a local folder to sync with \(Self.remoteFolder) on your phone."
        p.prompt = "Sync This Folder"
        guard p.runModal() == .OK, let url = p.url else { return nil }
        Self.localFolderURL = url
        return url
    }

    func syncNow(fs: FsClient, transportKind: String, status: @escaping (String) -> Void) {
        guard !busy else { status("Folder sync is already running."); return }
        guard FolderSync.shouldRun(transportKind: transportKind, allowOverRelay: Self.allowOverRelay, allowOverCellular: false, cellular: false) else {
            status("Folder sync is paused on the far-apart relay to save data. Connect over Wi-Fi or USB.")
            return
        }
        guard let root = Self.localFolderURL else { status("Choose a sync folder first."); return }
        busy = true
        status("Scanning folders…")
        queue.async { [weak self] in
            defer { DispatchQueue.main.async { self?.busy = false } }
            do {
                let summary = try self?.runSync(root: root, fs: fs) ?? "Done"
                DispatchQueue.main.async { status(summary) }
            } catch {
                DispatchQueue.main.async { status("Folder sync stopped: \(error.localizedDescription). Try again when connected.") }
            }
        }
    }

    private func runSync(root: URL, fs: FsClient) throws -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
        }
        let local = try scanLocal(root: root)
        _ = try? fs.call(["t": "fs_mkdir", "path": Self.remoteFolder], timeout: 15)
        let remoteItems = (try? fs.list(Self.remoteFolder)) ?? []
        let remote = try scanRemote(fs: fs, items: remoteItems)
        let last = loadManifest()
        let now = Int64(Date().timeIntervalSince1970)
        let ops = FolderSync.plan(local: local, remote: remote, lastSynced: last, now: now)
        var nextManifest = last
        var pushed = 0, pulled = 0, conflicts = 0

        for op in ops {
            switch op {
            case .skip(let path):
                if let e = local.first(where: { $0.path == path }) { nextManifest[path] = e.sha256 }
            case .push(let path):
                guard FolderSync.isSafeRelativePath(path) else { continue }
                let src = root.appendingPathComponent(path)
                try streamPush(fs: fs, localURL: src, remotePath: "\(Self.remoteFolder)/\(path)")
                if let sha = try? FolderSync.sha256File(url: src) { nextManifest[path] = sha }
                pushed += 1
            case .pull(let path):
                guard FolderSync.isSafeRelativePath(path) else { continue }
                let dst = root.appendingPathComponent(path)
                let size = remote.first(where: { $0.path == path })?.size ?? 0
                try streamPull(fs: fs, remotePath: "\(Self.remoteFolder)/\(path)", size: size, localURL: dst)
                if let sha = try? FolderSync.sha256File(url: dst) { nextManifest[path] = sha }
                pulled += 1
            case .conflict(let path, let cname):
                guard FolderSync.isSafeRelativePath(path), FolderSync.isSafeRelativePath(cname) else { continue }
                let localDst = root.appendingPathComponent(cname)
                let size = remote.first(where: { $0.path == path })?.size ?? 0
                try streamPull(fs: fs, remotePath: "\(Self.remoteFolder)/\(path)", size: size, localURL: localDst)
                conflicts += 1
            }
        }
        saveManifest(nextManifest)
        return "Synced: \(pushed) pushed, \(pulled) pulled, \(conflicts) conflicts."
    }

    private func scanLocal(root: URL) throws -> [FolderSync.Entry] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
        var out: [FolderSync.Entry] = []
        for name in names where !name.hasPrefix(".") {
            let u = root.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            guard FolderSync.isSafeRelativePath(name) else { continue }
            let attrs = try fm.attributesOfItem(atPath: u.path)
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            let mtime = Int64(((attrs[.modificationDate] as? Date) ?? Date()).timeIntervalSince1970)
            let sha = try FolderSync.sha256File(url: u)
            out.append(.init(path: name, size: size, mtime: mtime, sha256: sha))
            if out.count >= FolderSync.maxManifestEntries { break }
        }
        return out
    }

    private func scanRemote(fs: FsClient, items: [[String: Any]]) throws -> [FolderSync.Entry] {
        var out: [FolderSync.Entry] = []
        for o in items {
            // FsServer.fs_list returns compact keys: "n" (name), "d" (isDir), "s" (size), "m" (mtime ms).
            if (o["d"] as? Bool ?? o["dir"] as? Bool) == true { continue }
            guard let name = (o["n"] as? String) ?? (o["name"] as? String), !name.hasPrefix("."), FolderSync.isSafeRelativePath(name) else { continue }
            let size = ((o["s"] as? NSNumber) ?? (o["size"] as? NSNumber))?.uint64Value ?? 0
            let mtime = Int64((((o["m"] as? NSNumber) ?? (o["mtime"] as? NSNumber))?.doubleValue ?? 0) / 1000.0)
            let resp = try? fs.call(["t": "fs_sha", "path": "\(Self.remoteFolder)/\(name)"], timeout: 30)
            let sha = resp?["sha256"] as? String ?? ""
            if sha.count == 64 {
                out.append(.init(path: name, size: size, mtime: mtime, sha256: sha))
            }
            if out.count >= FolderSync.maxManifestEntries { break }
        }
        return out
    }

    private func streamPush(fs: FsClient, localURL: URL, remotePath: String) throws {
        let fh = try FileHandle(forReadingFrom: localURL)
        defer { try? fh.close() }
        var offset: UInt64 = 0
        var first = true
        while let chunk = try fh.read(upToCount: FolderSync.streamChunkBytes), !chunk.isEmpty {
            try fs.write(remotePath, offset: offset, data: chunk, trunc: first, part: true)
            offset += UInt64(chunk.count)
            first = false
        }
        if first { try fs.write(remotePath, offset: 0, data: Data(), trunc: true, part: true) }
        let mtime = (try? FileManager.default.attributesOfItem(atPath: localURL.path)[.modificationDate] as? Date)
        try fs.commit(remotePath, mtime: mtime)
    }

    private func streamPull(fs: FsClient, remotePath: String, size: UInt64, localURL: URL) throws {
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

    private func loadManifest() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: Self.manifestKey),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map
    }

    private func saveManifest(_ map: [String: String]) {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: Self.manifestKey)
        }
    }
}
