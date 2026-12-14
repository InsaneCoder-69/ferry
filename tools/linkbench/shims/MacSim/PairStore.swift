// The Mac app's code-pairing store (FerryLink's FileStore), minus the Keychain: phoneId -> {name, secret}, in a file.
import Foundation
import LinkCore

final class BenchPairStore: LegacyPairStore {
    let url: URL
    private let lock = NSLock()
    private var _pairs: [String: [String: String]] = [:]
    var pairs: [String: [String: String]] { lock.withLock { _pairs } }
    init(url: URL) {
        self.url = url
        if let d = try? Data(contentsOf: url), let p = try? JSONDecoder().decode([String: [String: String]].self, from: d) { _pairs = p }
    }
    func secret(for phoneId: String) -> Data? { lock.withLock { _pairs[phoneId]?["secret"] }.flatMap { Data(base64Encoded: $0) } }
    func name(for phoneId: String) -> String? { lock.withLock { _pairs[phoneId]?["name"] } }
    func save(phoneId: String, name: String, secret: Data) { lock.withLock { _pairs[phoneId] = ["name": name, "secret": secret.base64EncodedString()]; write() } }
    func remove(phoneId: String) { lock.withLock { _pairs[phoneId] = nil; write() } }
    private func write() { if let d = try? JSONEncoder().encode(_pairs) { try? d.write(to: url, options: .atomic) } }
}
