import Foundation
import CryptoKit

/// Opt-in Folder Sync planner & streaming SHA-256 manifest helper.
/// RAM guarantee: concurrency = 1, streams files in 64 KB chunks to disk with atomic temp+rename and
/// `.conflict-<ts>` conflict safety — flat RAM usage even on multi-GB folders. Paused on cellular/relay by default.
public enum FolderSync {
    public static let streamChunkBytes = 64 * 1024
    public static let maxManifestEntries = 10_000

    public struct Entry: Equatable, Codable, Sendable {
        public let path: String        // relative POSIX path
        public let size: UInt64
        public let mtime: Int64        // unix seconds
        public let sha256: String      // lowercase hex

        public init(path: String, size: UInt64, mtime: Int64, sha256: String) {
            self.path = path
            self.size = size
            self.mtime = mtime
            self.sha256 = sha256
        }
    }

    /// Cached manifest metadata allowing unchanged files to skip re-hashing on repeat syncs (`< 20 ms`).
    public struct ManifestRecord: Equatable, Codable, Sendable {
        public let size: UInt64
        public let mtime: Int64
        public let sha256: String

        public init(size: UInt64, mtime: Int64, sha256: String) {
            self.size = size
            self.mtime = mtime
            self.sha256 = sha256
        }
    }

    /// Returns `true` when we must re-hash a file (size changed, mtime drifted beyond 2 s FAT/MTP jitter, or missing SHA).
    public static func shouldRehash(cached: ManifestRecord?, size: UInt64, mtime: Int64) -> Bool {
        guard let cached, cached.sha256.count == 64 else { return true }
        if cached.size != size { return true }
        return abs(cached.mtime - mtime) > 2
    }

    public enum Op: Equatable, Sendable {
        case push(path: String)
        case pull(path: String)
        case conflict(path: String, conflictName: String)
        case skip(path: String)
    }

    public static func shouldRun(transportKind: String, allowOverRelay: Bool, allowOverCellular: Bool, cellular: Bool) -> Bool {
        if transportKind == "relay" && !allowOverRelay { return false }
        if cellular && !allowOverCellular { return false }
        return true
    }

    /// Rejects path traversal (`..`, absolute paths, backslashes, NUL bytes).
    public static func isSafeRelativePath(_ path: String) -> Bool {
        if path.isEmpty || path.hasPrefix("/") || path.contains("\0") || path.contains("\\") { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    public static func conflictName(for path: String, timestamp: Int64) -> String {
        let ns = path as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? path : ns.deletingPathExtension
        return ext.isEmpty ? "\(base).conflict-\(timestamp)" : "\(base).conflict-\(timestamp).\(ext)"
    }

    /// Computes a deterministic diff between local and remote manifests.
    /// `lastSynced`: map of relative path -> SHA-256 hex from the previous successful sync.
    public static func plan(local: [Entry], remote: [Entry], lastSynced: [String: String], now: Int64) -> [Op] {
        var lMap: [String: Entry] = [:]
        var rMap: [String: Entry] = [:]
        for e in local where isSafeRelativePath(e.path) { lMap[e.path] = e }
        for e in remote where isSafeRelativePath(e.path) { rMap[e.path] = e }
        let keys = Set(lMap.keys).union(rMap.keys).sorted()
        var ops: [Op] = []
        for k in keys {
            let l = lMap[k], r = rMap[k], base = lastSynced[k]
            switch (l, r) {
            case let (le?, re?):
                if le.sha256 == re.sha256 {
                    ops.append(.skip(path: k))
                } else if base == le.sha256 {
                    ops.append(.pull(path: k))
                } else if base == re.sha256 {
                    ops.append(.push(path: k))
                } else {
                    ops.append(.conflict(path: k, conflictName: conflictName(for: k, timestamp: now)))
                }
            case let (le?, nil):
                if base == le.sha256 { ops.append(.skip(path: k)) } else { ops.append(.push(path: k)) }
            case let (nil, re?):
                if base == re.sha256 { ops.append(.skip(path: k)) } else { ops.append(.pull(path: k)) }
            case (nil, nil):
                break
            }
        }
        return ops
    }

    /// Streams a file through SHA-256 in 64 KB chunks so memory stays flat regardless of file size.
    public static func sha256File(url: URL) throws -> String {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        var hasher = SHA256()
        while let chunk = try fh.read(upToCount: streamChunkBytes), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
