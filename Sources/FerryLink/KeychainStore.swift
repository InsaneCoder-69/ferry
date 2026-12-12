import Foundation
import Security
import LinkCore

/// SECURITY fix 3: the real Keychain for SecretVault. The legacy file-based login keychain (no data-protection keychain:
/// that needs a paid team id), generic passwords under one service, the default ACL (the app that made an item may read
/// it; Ferry is signed with a stable self-signed certificate, so that survives updates).
/// Never called on the main thread or the link path: only by SecretVault.load at launch and its background writes.
final class KeychainStore: SecretKeychain {
    static let service = "Ferry link secrets"

    private func base(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: Self.service, kSecAttrAccount as String: account]
    }

    func read(_ account: String) -> KeychainResult {
        var q = base(account)
        q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        switch st {
        case errSecSuccess: return (out as? Data).map { .ok($0) } ?? .failed("no data")
        case errSecItemNotFound: return .missing
        default: return .failed(Self.why(st))
        }
    }

    func write(_ account: String, _ data: Data) -> String? {
        let st = SecItemUpdate(base(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if st == errSecSuccess { return nil }
        guard st == errSecItemNotFound else { return Self.why(st) }
        var q = base(account)
        q[kSecValueData as String] = data
        q[kSecAttrLabel as String] = Self.service
        let add = SecItemAdd(q as CFDictionary, nil)
        return add == errSecSuccess ? nil : Self.why(add)
    }

    func delete(_ account: String) { SecItemDelete(base(account) as CFDictionary) }

    static func why(_ st: OSStatus) -> String {
        let text = (SecCopyErrorMessageString(st, nil) as String?) ?? "error"
        return "\(st) \(text)"
    }
}
