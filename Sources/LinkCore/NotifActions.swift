import Foundation

/// Safe, bounded parsing and stable identifiers for Android notification action buttons mirrored to macOS.
public enum NotifActions {
    public struct Action: Equatable {
        public let idx: Int
        public let title: String
        public init(idx: Int, title: String) { self.idx = idx; self.title = title }
    }

    public static let maxActions = 3
    public static let maxTitleChars = 28
    private static let prefix = "ACT:"

    public static func parse(_ raw: Any?) -> [Action] {
        guard let list = raw as? [[String: Any]] else { return [] }
        var out: [Action] = []
        var seenIdx: Set<Int> = []
        for item in list {
            guard out.count < maxActions,
                  let idx = (item["idx"] as? NSNumber)?.intValue,
                  idx >= 0, idx < 16, !seenIdx.contains(idx),
                  let t = item["title"] as? String else { continue }
            let clean = t.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : String($0) }
                .joined().trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty else { continue }
            let clipped = clean.count <= maxTitleChars ? clean : String(clean.prefix(maxTitleChars - 1)) + "…"
            seenIdx.insert(idx)
            out.append(Action(idx: idx, title: clipped))
        }
        return out
    }

    public static func actionId(_ idx: Int) -> String { "\(prefix)\(idx)" }

    public static func actionIndex(_ identifier: String) -> Int? {
        guard identifier.hasPrefix(prefix), let idx = Int(identifier.dropFirst(prefix.count)), idx >= 0, idx < 16 else { return nil }
        return idx
    }

    /// Stable category identifier for a (canReply, actions) tuple so macOS reuses registered categories.
    public static func categoryId(canReply: Bool, actions: [Action]) -> String {
        guard !actions.isEmpty else { return canReply ? "PHONE_REPLY" : "PHONE" }
        var h: UInt32 = 2166136261
        let sig = (canReply ? "R" : "N") + "|" + actions.map { "\($0.idx)=\($0.title)" }.joined(separator: "\u{1F}")
        for b in sig.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return "PHONE_A_" + (canReply ? "R_" : "") + String(format: "%08x", h)
    }
}
