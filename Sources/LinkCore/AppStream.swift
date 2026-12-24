import Foundation

/// Per-app floating Mac window streaming model (`VirtualDisplay` on Android, floating window on Mac).
/// Strictly bounded for light RAM usage: at most 2 concurrent streamed app windows, an LRU icon cache capped at
/// 32 entries / 192 KB total, and a drop-oldest video frame queue capped at 3 pending frames.
public enum AppStream {
    public static let maxConcurrentWindows = 2
    public static let maxIconCount = 32
    public static let maxIconBytes = 192 * 1024       // ~6 KB per 48x48 PNG
    public static let maxSingleIconBytes = 16 * 1024
    public static let maxQueuedFrames = 3

    public struct Entry: Equatable, Hashable, Sendable {
        public let package: String
        public let label: String
        public let activity: String

        public init(package: String, label: String, activity: String = "") {
            self.package = package
            self.label = label
            self.activity = activity
        }
    }

    public enum WindowState: Equatable, Sendable {
        case opening
        case live(displayId: Int, width: Int, height: Int)
        case fallback(reason: String)      // e.g. "os_blocked", "oem_restricted", "limit_reached"
        case closed
    }

    /// Bounded LRU cache for 48x48 PNG app icons. Total retained bytes never exceed `maxBytes`.
    public struct IconCache: Sendable {
        public let maxCount: Int
        public let maxBytes: Int
        private var entries: [String: Data] = [:]
        private var order: [String] = []              // oldest first
        public private(set) var totalBytes: Int = 0

        public init(maxCount: Int = AppStream.maxIconCount, maxBytes: Int = AppStream.maxIconBytes) {
            self.maxCount = max(1, maxCount)
            self.maxBytes = max(1, maxBytes)
        }

        public var count: Int { entries.count }

        public mutating func get(_ package: String) -> Data? {
            guard let data = entries[package] else { return nil }
            touch(package)
            return data
        }

        @discardableResult
        public mutating func put(_ package: String, png: Data) -> Bool {
            guard !package.isEmpty, !png.isEmpty, png.count <= AppStream.maxSingleIconBytes, png.count <= maxBytes else {
                return false
            }
            if let old = entries.removeValue(forKey: package) {
                totalBytes -= old.count
                order.removeAll { $0 == package }
            }
            while (entries.count >= maxCount || totalBytes + png.count > maxBytes), let oldest = order.first {
                order.removeFirst()
                if let removed = entries.removeValue(forKey: oldest) {
                    totalBytes -= removed.count
                }
            }
            entries[package] = png
            order.append(package)
            totalBytes += png.count
            return true
        }

        public mutating func clear() {
            entries.removeAll(keepingCapacity: false)
            order.removeAll(keepingCapacity: false)
            totalBytes = 0
        }

        private mutating func touch(_ package: String) {
            order.removeAll { $0 == package }
            order.append(package)
        }
    }

    /// Tracks open virtual-display app windows and enforces the concurrent cap cleanly.
    public struct WindowRegistry: Sendable {
        public let maxWindows: Int
        private var windows: [String: WindowState] = [:]

        public init(maxWindows: Int = AppStream.maxConcurrentWindows) {
            self.maxWindows = max(1, maxWindows)
        }

        public var activeCount: Int {
            windows.values.filter {
                switch $0 { case .opening, .live: return true; default: return false }
            }.count
        }

        public func state(for package: String) -> WindowState? { windows[package] }

        public mutating func requestOpen(_ package: String) -> Bool {
            if let s = windows[package] {
                switch s { case .opening, .live: return true; default: break }
            }
            guard activeCount < maxWindows else {
                windows[package] = .fallback(reason: "limit_reached")
                return false
            }
            windows[package] = .opening
            return true
        }

        public mutating func markLive(_ package: String, displayId: Int, width: Int, height: Int) {
            windows[package] = .live(displayId: displayId, width: width, height: height)
        }

        public mutating func markFallback(_ package: String, reason: String) {
            windows[package] = .fallback(reason: reason)
        }

        public mutating func close(_ package: String) {
            windows.removeValue(forKey: package)
        }

        public mutating func closeAll() {
            windows.removeAll(keepingCapacity: false)
        }
    }

    /// Bounded drop-oldest queue for encoded video frames. Prevents RAM growth if decode stalls.
    public struct BoundedFrameQueue<T>: Sendable where T: Sendable {
        public let capacity: Int
        private var items: [T] = []
        public private(set) var dropped: Int = 0

        public init(capacity: Int = AppStream.maxQueuedFrames) {
            self.capacity = max(1, capacity)
        }

        public var count: Int { items.count }

        public mutating func push(_ item: T) {
            if items.count >= capacity {
                items.removeFirst()
                dropped += 1
            }
            items.append(item)
        }

        public mutating func pop() -> T? {
            items.isEmpty ? nil : items.removeFirst()
        }

        public mutating func clear() {
            items.removeAll(keepingCapacity: false)
        }
    }
}
