import Foundation

/// A transfer's speed as the person reads it: bytes moved over the last few seconds.
///
/// 12-13 (owner): the speed "jumps to 500, then falls to 400, 300, 200" and sometimes reads 3 or 15. It was an average
/// since the batch started: a resumed file's earlier part, or a first burst into the phone's buffers, landed in the
/// first second and inflated it, and then it sank for minutes. Counting only bytes moved in this batch, over a short
/// window, shows what the path does now.
public struct RateMeter {
    public static let window: TimeInterval = 3
    private var samples: [(t: TimeInterval, bytes: Int64)] = []

    public init() {}

    /// moved: bytes actually moved so far in this batch (never a resumed part). now: any monotonic clock, in seconds.
    public mutating func add(now: TimeInterval, moved: Int64) {
        if let l = samples.last, moved < l.bytes { samples.removeAll() }      // a new batch or a restart
        samples.append((now, moved))
        while samples.count > 2, let f = samples.first, now - f.t > Self.window { samples.removeFirst() }
    }

    /// Bytes per second over the window; nil until a second of samples exists.
    public var rate: Double? {
        guard let f = samples.first, let l = samples.last, l.t - f.t >= 1 else { return nil }
        return max(0, Double(l.bytes - f.bytes) / (l.t - f.t))
    }

    /// Seconds left for `remaining` bytes at the current rate (nil while unknown or stalled).
    public func secondsLeft(remaining: Int64) -> Double? {
        guard let r = rate, r > 0, remaining > 0 else { return nil }
        return Double(remaining) / r
    }

    public mutating func reset() { samples.removeAll() }
}
