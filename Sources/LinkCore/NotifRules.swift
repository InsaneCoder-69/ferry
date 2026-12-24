import Foundation

/// Per-app notification rules on the Mac (mute / allowlist / priority). Lightweight value type with a strict cap.
public struct NotifRules: Equatable, Codable, Sendable {
    public static let maxEntries = 200

    public enum Policy: String, Equatable, Codable, Sendable {
        case allow
        case muted
        case priority     // breaks through non-urgent Focus filters
    }

    public var allowlistOnly: Bool = false
    public private(set) var rules: [String: Policy] = [:]

    public init(allowlistOnly: Bool = false, rules: [String: Policy] = [:]) {
        self.allowlistOnly = allowlistOnly
        self.rules = rules
    }

    public mutating func set(_ policy: Policy, for package: String) {
        let key = package.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        if rules[key] == nil && rules.count >= Self.maxEntries { return }
        rules[key] = policy
    }

    public mutating func remove(package: String) {
        rules.removeValue(forKey: package)
    }

    public func policy(for package: String) -> Policy? { rules[package] }

    public func shouldDeliver(package: String, phoneDndActive: Bool = false) -> Bool {
        let p = rules[package]
        if p == .muted { return false }
        if p == .priority { return true }
        if allowlistOnly { return p == .allow }
        return !phoneDndActive
    }
}
