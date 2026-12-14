import Foundation
import CryptoKit

// Ferry device keyring (ecosystem plan step 3; docs/LINK-PROTOCOL.md, "Device keyring").
//
// Every device has one X25519 identity key. The keyring is the list of devices that trust each other, by identity key,
// plus the keys that were removed (tombstones). Any member can add a device (after a one-tap confirm with a matching
// number) or remove one. Lists only travel over links that are already authenticated between members, so the link
// itself vouches for the sender; no list is ever accepted from a stranger. Merging is a set union of members and of
// tombstones, so every device ends up with the same list whatever order the updates arrive in, and a removed key can
// never come back (re-joining makes a new key).
//
// The secret for any two members is derived from their identity keys (X25519, then HKDF), so no group secret exists:
// a removed device only ever knew its own pair secrets, and every other member stops accepting them.
// Pairings made with a code before the keyring keep their long-term secret (LT) and keep working unchanged.
// Must stay byte-identical to android/src/.../Keyring.java (vectors in ferry-harness and KeyringTest.java).

public struct KeyringMember: Equatable, Hashable {
    /// The device's X25519 identity public key (32 bytes).
    public let key: Data
    public let id: String
    public let name: String
    /// "mac" or "phone" (a tablet runs the phone app, so it is a "phone").
    public let kind: String
    public init(key: Data, id: String, name: String, kind: String) {
        self.key = key; self.id = id; self.name = name; self.kind = kind
    }
    public var fingerprint: String { Keyring.fingerprint(key) }
    var line: String {
        "m \(key.base64EncodedString()) \(Data(id.utf8).base64EncodedString()) \(Data(name.utf8).base64EncodedString()) \(kind)"
    }
    init?(line: Substring) {
        let p = line.split(separator: " ", omittingEmptySubsequences: false)
        guard p.count == 5, p[0] == "m", let k = Data(base64Encoded: String(p[1])), k.count == 32,
              let i = Data(base64Encoded: String(p[2])).flatMap({ String(data: $0, encoding: .utf8) }), !i.isEmpty,
              let n = Data(base64Encoded: String(p[3])).flatMap({ String(data: $0, encoding: .utf8) }),
              !p[4].isEmpty, p[4].allSatisfy({ $0 >= "a" && $0 <= "z" }) else { return nil }
        self.init(key: k, id: i, name: n, kind: String(p[4]))
    }
}

/// The member list. Canonical text form (also the wire form, the "list" field of a "keyring" message):
///   "ferry-keyring 1", then one sorted line per member "m <key b64> <id b64> <name b64> <kind>",
///   then one sorted line per removed key "r <fingerprint>", joined with "\n".
public struct KeyringList: Equatable {
    /// Every member ever seen, removed ones included (so a removal can name the device), by fingerprint.
    public private(set) var members: [String: KeyringMember] = [:]
    /// Fingerprints of removed keys. Never shrinks.
    public private(set) var removed: Set<String> = []
    public init() {}

    /// Grows by one with every add and every removal (members ever added + keys removed).
    public var version: Int { members.count + removed.count }
    public var live: [KeyringMember] {
        members.values.filter { !removed.contains($0.fingerprint) }.sorted { ($0.kind, $0.name, $0.id, $0.fingerprint) < ($1.kind, $1.name, $1.id, $1.fingerprint) }
    }
    /// The live member with this device id (the newest key wins if a merge ever left two).
    public func member(id: String) -> KeyringMember? {
        members.values.filter { $0.id == id && !removed.contains($0.fingerprint) }.max { $0.fingerprint < $1.fingerprint }
    }
    /// True when this device id had a key here and every key it had is removed.
    public func isRemoved(id: String) -> Bool {
        members.values.contains { $0.id == id } && member(id: id) == nil
    }

    mutating func insert(_ m: KeyringMember) {
        if let old = members[m.fingerprint] {
            // Trust gap (review, "Lock down the device list"): a key belongs to one device. A line that gives a known key
            // another device id or kind is a claim nobody legitimate makes (renaming only changes the name), so the key is
            // removed. The rule gives the same list whatever order the lines arrive in, so lists still converge.
            if old.id != m.id || old.kind != m.kind { removed.insert(m.fingerprint) }
            // Deterministic choice if two lists disagree about a key's name: the larger line wins everywhere.
            if old.line >= m.line { return }
        }
        members[m.fingerprint] = m
    }

    /// Devices that became live in a merge and that the person hasn't seen confirmed here: every live member of `after`
    /// that wasn't live in `before`, except the sender's own entry (an authenticated link vouches for its own end) and
    /// this device. Empty when `before` held only this device (it just joined: the person asked for the whole list).
    /// Same rule as Keyring.KList.arrivals in the phone app (vectors in KeyringTest.java and ferry-harness).
    public static func arrivals(before: KeyringList, after: KeyringList, sender: String?, selfId: String) -> [KeyringMember] {
        guard before.live.contains(where: { $0.id != selfId }) else { return [] }
        let had = Set(before.live.map(\.fingerprint))
        return after.live.filter { !had.contains($0.fingerprint) && $0.id != selfId && $0.id != sender }
    }

    /// Adds a device. A device has one identity: any other live key with the same id is removed.
    /// False if this key was removed before (a removed device must re-join with a new key).
    @discardableResult
    public mutating func add(_ m: KeyringMember) -> Bool {
        guard !removed.contains(m.fingerprint) else { return false }
        for o in members.values where o.id == m.id && o.fingerprint != m.fingerprint { removed.insert(o.fingerprint) }
        insert(m)
        return true
    }

    /// Removes every key of this device id. Returns the members removed.
    @discardableResult
    public mutating func remove(id: String) -> [KeyringMember] {
        let gone = live.filter { $0.id == id }
        for m in gone { removed.insert(m.fingerprint) }
        return gone
    }

    /// Union of members and of removals. True when this list changed.
    @discardableResult
    public mutating func merge(_ o: KeyringList) -> Bool {
        let before = self
        for m in o.members.values { insert(m) }
        removed.formUnion(o.removed)
        return self != before
    }

    public var text: String {
        (["ferry-keyring 1"] + members.values.map(\.line).sorted() + removed.sorted().map { "r " + $0 }).joined(separator: "\n")
    }

    public init?(text: String) {
        let lines = text.split(separator: "\n")
        guard lines.first == "ferry-keyring 1" else { return nil }
        for l in lines.dropFirst() {
            if l.hasPrefix("r ") {
                let fp = String(l.dropFirst(2))
                guard fp.count == 32, fp.allSatisfy(\.isHexDigit) else { return nil }
                removed.insert(fp.lowercased())
            } else if let m = KeyringMember(line: l) { insert(m) } else { return nil }
        }
    }

    /// Short hash of the canonical text: two devices with the same digest hold the same list.
    public var digest: String { Keyring.hex(Data(SHA256.hash(data: Data(text.utf8))).prefix(8)) }
}

/// Where code pairings (LT secrets) live; the keyring wraps it (LinkController's FileStore).
public protocol LegacyPairStore: PairStore {
    var pairs: [String: [String: String]] { get }
    func remove(phoneId: String)
}

/// One device's keyring: its identity key, the member list, and the code pairings from before.
/// Thread-safe. It is the link server's PairStore: a code pairing's LT wins, else the secret derived from the keys.
public final class Keyring: PairStore {
    public let selfId: String
    public let selfKind: String
    public private(set) var selfName: String
    public let legacy: LegacyPairStore?
    private let url: URL?
    private let lock = NSLock()
    private var identity: Curve25519.KeyAgreement.PrivateKey
    private var _list = KeyringList()
    /// After every change (on the thread that made it): the device ids that just lost access (may be empty).
    public var onChange: ((_ removedIds: [String]) -> Void)?
    /// SECURITY fix 3: true once the identity key is verified in the Keychain; the file then keeps a marker, not the key.
    private var identityInKeychain = false
    /// After renew(), with the new raw key (the app moves it to the Keychain, then calls markIdentityInKeychain).
    public var onNewIdentity: ((Data) -> Void)?

    /// What the file holds for the identity key: the key, and whether it says the key is in the Keychain.
    public static func fileIdentity(_ url: URL) -> (key: Data?, inKeychain: Bool) {
        guard let d = try? Data(contentsOf: url), let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: String] else { return (nil, false) }
        return (o["identity"].flatMap { Data(base64Encoded: $0) }, o["inKeychain"] == "1")
    }

    /// url: where the identity and list are kept (0600), nil to keep them in memory (tests).
    /// identity: a fixed key, for test vectors only.
    public init(selfId: String, selfName: String, kind: String = "mac", url: URL?, legacy: LegacyPairStore?,
                identity fixed: Curve25519.KeyAgreement.PrivateKey? = nil) {
        self.selfId = selfId; self.selfName = selfName; self.selfKind = kind; self.url = url; self.legacy = legacy
        var key = fixed
        if fixed == nil, let url, let d = try? Data(contentsOf: url),
           let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: String] {
            if let raw = o["identity"].flatMap({ Data(base64Encoded: $0) }) { key = try? .init(rawRepresentation: raw) }
            if key != nil, let t = o["list"], let l = KeyringList(text: t) { _list = l }
        } else if let fixed, let url, let d = try? Data(contentsOf: url),
                  let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: String], o["inKeychain"] == "1" {
            // The key came from the Keychain (SECURITY fix 3): the list is still in the file; the file keeps the marker.
            identityInKeychain = true
            if let t = o["list"], let l = KeyringList(text: t) { _list = l }
            _ = fixed
        }
        identity = key ?? Curve25519.KeyAgreement.PrivateKey()
        let me = KeyringMember(key: identity.publicKey.rawRepresentation, id: selfId, name: selfName, kind: kind)
        if _list.member(id: selfId)?.key != me.key || _list.member(id: selfId)?.name != selfName { _list.add(me) }
        lock.withLock { write() }
    }

    public var publicKey: Data { lock.withLock { identity.publicKey.rawRepresentation } }
    public var list: KeyringList { lock.withLock { _list } }
    public var fingerprint: String { Keyring.fingerprint(publicKey) }

    /// A new identity key, for a device that was removed and is joining again (its old key stays removed everywhere).
    public func renew() {
        lock.withLock {
            identity = Curve25519.KeyAgreement.PrivateKey()
            identityInKeychain = false        // the new key goes to the file first, then to the Keychain (onNewIdentity)
            _list.add(KeyringMember(key: identity.publicKey.rawRepresentation, id: selfId, name: selfName, kind: selfKind))
            write()
        }
        linkLog("keyring: this device made a new key (\(fingerprint.prefix(8))); its old one stays removed")
        onNewIdentity?(lock.withLock { identity.rawRepresentation })
    }

    /// The key `raw` is verified in the Keychain: the file drops it and keeps a marker (only if it is still this key).
    public func markIdentityInKeychain(_ raw: Data) {
        lock.withLock {
            guard identity.rawRepresentation == raw, !identityInKeychain else { return }
            identityInKeychain = true; write()
        }
    }

    // MARK: secrets (PairStore)

    /// A code pairing's LT if there is one, else the pair secret derived from both identity keys.
    public func secret(for id: String) -> Data? { secrets(for: id).first }

    /// Every secret this device may share with that one, preferred first (a client tries each against the server's tag).
    public func secrets(for id: String) -> [Data] {
        let (m, me, meRemoved) = lock.withLock { (_list.member(id: id), identity, selfRemovedLocked) }
        var out: [Data] = []
        // A code pairing is its own trust: removal deletes it, so one that exists was made (again) after any removal.
        if let lt = legacy?.secret(for: id) { out.append(lt) }
        // Keyring secrets only between live members; a removed device stops using them.
        if let m, id != selfId, !meRemoved, let s = Keyring.pairSecret(own: me, peer: m.key) { out.append(s) }
        return out
    }

    public func save(phoneId: String, name: String, secret: Data) { legacy?.save(phoneId: phoneId, name: name, secret: secret) }

    /** The secret with a Mac that was just removed, used once to tell it so (it then tells its phones and stops). */
    public func farewellSecrets(for id: String) -> [Data] {
        let m: KeyringMember? = lock.withLock { _list.members.values.filter { $0.id == id && $0.kind == "mac" }.max { $0.fingerprint < $1.fingerprint } }
        guard let m, id != selfId, let s = Keyring.pairSecret(own: lock.withLock({ identity }), peer: m.key) else { return [] }
        return [s]
    }

    /// Macs that were removed (to be told once, see farewellSecrets).
    public var removedMacs: [KeyringMember] {
        lock.withLock { _list.members.values.filter { $0.kind == "mac" && $0.id != selfId && _list.removed.contains($0.fingerprint) && _list.member(id: $0.id) == nil } }
    }

    // MARK: changes

    /// A device joins (the person confirmed it). False if its key was removed before.
    @discardableResult
    public func add(_ m: KeyringMember) -> Bool {
        let r: (Bool, [String]) = lock.withLock {
            let before = _list
            let ok = _list.add(m)
            if _list != before { write() }
            return (ok && _list != before, lostIds(before))
        }
        if r.0 { onChange?(r.1) }
        return r.0 || list.member(id: m.id)?.key == m.key
    }

    /// Removes a device everywhere this list reaches: its keys and any code pairing with it. False if unknown or self.
    @discardableResult
    public func remove(id: String) -> Bool {
        guard id != selfId else { return false }
        let hadLegacy = legacy?.secret(for: id) != nil
        let ids: [String] = lock.withLock {
            let before = _list
            _list.remove(id: id)
            if _list != before { write() }
            return lostIds(before)
        }
        if hadLegacy { legacy?.remove(phoneId: id) }
        guard hadLegacy || !ids.isEmpty else { return false }
        onChange?(Array(Set(ids + [id])))
        return true
    }

    /// Devices that arrived through a merge rather than a confirm on this device (see KeyringList.arrivals), with the
    /// id of the device whose list brought them. The Mac shows each one, so nothing joins silently.
    public var onArrivals: ((_ added: [KeyringMember], _ via: String?) -> Void)?

    /// Takes in a list heard over an authenticated link (sender: the device at the other end, if known).
    /// Returns true when ours changed.
    @discardableResult
    public func merge(_ other: KeyringList, from sender: String? = nil) -> Bool {
        let r: (Bool, [String], [KeyringMember]) = lock.withLock {
            let before = _list
            let changed = _list.merge(other)
            if changed { write() }
            return (changed, lostIds(before), KeyringList.arrivals(before: before, after: _list, sender: sender, selfId: selfId))
        }
        // A device removed elsewhere also loses its code pairing here.
        for id in r.1 where legacy?.secret(for: id) != nil { legacy?.remove(phoneId: id) }
        if r.0 { onChange?(r.1) }
        if !r.2.isEmpty {
            linkLog("keyring: arrived through \(sender ?? "a merge"): " + r.2.map { "\($0.kind) \($0.name) key=\($0.fingerprint.prefix(8))" }.joined(separator: ", "))
            onArrivals?(r.2, sender)
        }
        return r.0
    }

    public func isRemoved(id: String) -> Bool { lock.withLock { _list.isRemoved(id: id) } }

    /// Mac-to-Mac list sync is only for a peer the list holds as a live Mac (its secret is derived from that key; a phone
    /// or a code pairing that says "kind":"mac" in its hello is refused).
    public static func mayPeerSync(list: KeyringList, peerId: String) -> Bool { list.member(id: peerId)?.kind == "mac" }

    /// This device was removed by another member (it can still talk to code-paired phones that have not heard).
    public var selfRemoved: Bool { lock.withLock { selfRemovedLocked } }
    private var selfRemovedLocked: Bool { _list.removed.contains(Keyring.fingerprint(identity.publicKey.rawRepresentation)) }

    /// Lines for the "keyring" test hook: never secrets, only ids, names, kinds and short fingerprints.
    public func describe() -> [String] {
        let l = list
        let legacyPairs = legacy?.pairs ?? [:]
        var out = ["keyring: version \(l.version), digest \(l.digest), \(l.live.count) devices, \(l.removed.count) removed\(selfRemoved ? ", THIS DEVICE WAS REMOVED" : "")"]
        for m in l.live {
            let how = m.id == selfId ? "this device" : (legacyPairs[m.id] != nil ? "code pairing" : "keyring")
            out.append("  \(m.kind) \(m.name) id=\(m.id) key=\(m.fingerprint.prefix(8)) (\(how))")
        }
        for (id, p) in legacyPairs.sorted(by: { $0.key < $1.key }) where l.member(id: id) == nil {
            out.append("  phone \(p["name"] ?? "?") id=\(id) (code pairing; its app has no keyring yet)")
        }
        for m in l.members.values.filter({ l.removed.contains($0.fingerprint) }).sorted(by: { $0.id < $1.id }) {
            out.append("  removed: \(m.kind) \(m.name) id=\(m.id) key=\(m.fingerprint.prefix(8))")
        }
        return out
    }

    /// Ids that had a live key before and have none now. Caller holds lock.
    private func lostIds(_ before: KeyringList) -> [String] {
        Set(before.live.map(\.id)).filter { _list.member(id: $0) == nil }.sorted()
    }

    /// Caller holds lock.
    private func write() {
        guard let url else { return }
        let o = identityInKeychain ? ["inKeychain": "1", "list": _list.text]       // caller holds lock
            : ["identity": identity.rawRepresentation.base64EncodedString(), "list": _list.text]
        if let d = try? JSONSerialization.data(withJSONObject: o) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    // MARK: crypto (shared with the phone)

    public static func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// First 16 bytes of SHA-256 of the key, in hex.
    public static func fingerprint(_ key: Data) -> String { hex(Data(SHA256.hash(data: key)).prefix(16)) }

    /// The secret two members share: HKDF(X25519(own, peer) ‖ lower key ‖ higher key, "keyring-pair"), keys compared
    /// as bytes. Nil for a key that gives an all-zero result (a low-order point).
    public static func pairSecret(own: Curve25519.KeyAgreement.PrivateKey, peer: Data) -> Data? {
        guard let pk = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer),
              let s = try? own.sharedSecretFromKeyAgreement(with: pk) else { return nil }
        let dh = s.withUnsafeBytes { Data($0) }
        if dh.allSatisfy({ $0 == 0 }) { return nil }
        let a = own.publicKey.rawRepresentation
        let (lo, hi) = a.lexicographicallyPrecedes(peer) ? (a, peer) : (peer, a)
        return LinkCrypto.bytes(LinkCrypto.hkdf(dh + lo + hi, "keyring-pair"))
    }
}

/// The join handshake's key schedule (mode "join"; see LINK-PROTOCOL.md).
public enum KeyringJoin {
    /// The joining side commits to its keys before it sees the other side's, so a man in the middle can't search for
    /// keys that make both screens show the same number: SHA-256("ferry-join" ‖ ephemeral key ‖ identity key).
    public static func commit(ek: Data, idk: Data) -> Data { Data(SHA256.hash(data: Data("ferry-join".utf8) + ek + idk)) }

    /// transcript = the three handshake frames as sent (hello ‖ reply ‖ reveal), so names, ids and keys are all bound.
    public static func keys(dh: Data, transcript: Data) -> (c2s: SymmetricKey, s2c: SymmetricKey, sas: String) {
        let ikm = dh + Data(SHA256.hash(data: transcript))
        let s = LinkCrypto.bytes(LinkCrypto.hkdf(ikm, "join-sas"))
        let n = s.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 1_000_000
        return (LinkCrypto.hkdf(ikm, "join-c2s"), LinkCrypto.hkdf(ikm, "join-s2c"), String(format: "%06d", n))
    }
}
