import Foundation

/// SECURITY fix 3: the Mac's long-term secrets (code pairings' LT, the keyring's identity key) live in the Keychain, with
/// the plain files as the fallback. Rules (reliability first):
/// - the Keychain is read once, at launch, off the main thread; afterwards every secret comes from memory (`value`), so
///   nothing on the link path, a timer or the main thread touches it;
/// - a secret leaves its file only after it was written to the Keychain and read back byte for byte;
/// - any Keychain failure (denied, locked, no answer) keeps the file as it is and the move is tried at the next launch;
/// - a secret the file says is in the Keychain but isn't there is logged and treated as gone (pair again, as before).
public enum KeychainResult: Equatable { case ok(Data), missing, failed(String) }

/// The Keychain, behind a protocol so the harness never touches the real one.
public protocol SecretKeychain: AnyObject {
    func read(_ account: String) -> KeychainResult
    /// nil when written.
    func write(_ account: String, _ data: Data) -> String?
    func delete(_ account: String)
}

public final class SecretVault {
    /// One secret at launch: what its file holds, and whether the file says it was moved to the Keychain.
    public struct Entry { public let file: Data?; public let marked: Bool
        public init(file: Data?, marked: Bool) { self.file = file; self.marked = marked } }

    public enum Outcome: Equatable {
        /// In the Keychain (read, or moved and verified now): the file may drop it and keep the marker.
        case keychain(Data)
        /// Stays in the file this run (the Keychain failed or the read-back differed); moved again next launch.
        case file
        /// The file says Keychain, the Keychain has no such item: gone (pair again).
        case missing
        /// The file says Keychain, but the Keychain didn't answer: unknown this run (tried again next launch).
        case unavailable
    }

    public static let pairPrefix = "pair:", identityAccount = "keyring-identity"

    private let keychain: SecretKeychain?
    private let lock = NSLock()
    private var cache: [String: Data] = [:]
    private var inKeychain = Set<String>(), inFile = Set<String>()
    private var _lastError: String?
    /// False when the Keychain failed at launch: writes stay in the files for the rest of this run.
    private var _usable: Bool

    public init(keychain: SecretKeychain?) { self.keychain = keychain; _usable = keychain != nil }

    public var usable: Bool { lock.withLock { _usable } }
    public var lastError: String? { lock.withLock { _lastError } }
    /// Where the secrets live: "keychain", "file", "mixed" or "none", and how many are in the Keychain.
    public var summary: (place: String, keychainItems: Int) {
        lock.withLock {
            let place = inKeychain.isEmpty ? (inFile.isEmpty ? "none" : "file") : (inFile.isEmpty ? "keychain" : "mixed")
            return (place, inKeychain.count)
        }
    }

    /// From memory only (never the Keychain).
    public func value(_ account: String) -> Data? { lock.withLock { cache[account] } }

    /// The launch read and move. Blocking: call it once, on a background queue.
    public func load(_ entries: [String: Entry]) -> [String: Outcome] {
        var out: [String: Outcome] = [:]
        var denied = keychain == nil
        for (a, e) in entries.sorted(by: { $0.key < $1.key }) {
            if e.marked {
                switch denied ? .failed("skipped") : keychain!.read(a) {
                case .ok(let d): out[a] = .keychain(d); setKC(a, d)
                case .missing:
                    linkLog("keychain: \(Self.label(a)) should be in the Keychain but isn't there; it must be paired again")
                    out[a] = .missing; note("item missing: \(Self.label(a))")
                case .failed(let why):
                    if !denied { linkLog("keychain: couldn't read \(Self.label(a)) (\(why)); tried again at the next launch") }
                    denied = true; note(why); out[a] = .unavailable
                }
                continue
            }
            guard let f = e.file else { continue }
            setFile(a, f)
            if denied { out[a] = .file; continue }
            if let why = keychain!.write(a, f) {
                linkLog("keychain: couldn't store secrets (\(why)); they stay in their files and the move is tried at the next launch")
                denied = true; note(why); out[a] = .file; continue
            }
            switch keychain!.read(a) {
            case .ok(let back) where back == f: out[a] = .keychain(f); setKC(a, f)
            case .ok:
                linkLog("keychain: \(Self.label(a)) read back different; it stays in its file"); note("read-back mismatch"); out[a] = .file
            case .missing: note("read-back missing"); out[a] = .file
            case .failed(let why): note(why); denied = true; out[a] = .file
            }
        }
        if denied { lock.withLock { _usable = false } }
        return out
    }

    /// The launch read gave no answer in time: everything stays in the files this run.
    public func gaveUp(_ entries: [String: Entry]) {
        lock.withLock { _usable = false; _lastError = "no answer at launch" }
        for (a, e) in entries { if let f = e.file { setFile(a, f) } }
    }

    /// A new or changed secret (a pairing, a new key): in memory at once; `done(true)` once it is in the Keychain and
    /// read back (then its file may drop it). Runs the Keychain on `queue`, never the caller's thread.
    public func store(_ account: String, _ data: Data, queue: DispatchQueue, done: @escaping (Bool) -> Void) {
        setFile(account, data)
        guard usable, let kc = keychain else { return done(false) }
        queue.async { [self] in
            if let why = kc.write(account, data) { note(why); return done(false) }
            guard case .ok(let back) = kc.read(account), back == data else { note("read-back mismatch"); return done(false) }
            setKC(account, data); done(true)
        }
    }

    /// A pairing forgotten: out of memory, and out of the Keychain on `queue`.
    public func forget(_ account: String, queue: DispatchQueue) {
        let had = lock.withLock { () -> Bool in cache[account] = nil; inFile.remove(account); return inKeychain.remove(account) != nil }
        if had, let kc = keychain { queue.async { kc.delete(account) } }
    }

    private func setKC(_ a: String, _ d: Data) { lock.withLock { cache[a] = d; inKeychain.insert(a); inFile.remove(a) } }
    private func setFile(_ a: String, _ d: Data) { lock.withLock { cache[a] = d; inFile.insert(a); inKeychain.remove(a) } }
    private func note(_ e: String) { lock.withLock { _lastError = e } }
    /// Names an item for the log without its id's secret part (ids aren't secret; values never appear).
    static func label(_ a: String) -> String { a == identityAccount ? "the keyring key" : "the pairing " + a.dropFirst(pairPrefix.count) }
}
