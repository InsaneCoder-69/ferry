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
    /// The device's Ed25519 key for signed adds (32 bytes), or empty for a device listed before signed adds.
    public let skey: Data
    public init(key: Data, id: String, name: String, kind: String, skey: Data = Data()) {
        self.key = key; self.id = id; self.name = name; self.kind = kind; self.skey = skey.count == 32 ? skey : Data()
    }
    public var fingerprint: String { Keyring.fingerprint(key) }
    private var skeyText: String { skey.count == 32 ? skey.base64EncodedString() : "-" }
    /// The part of a line every device must agree on, without the signing key (the name is cosmetic).
    public var base: String {
        "m \(key.base64EncodedString()) \(Data(id.utf8).base64EncodedString()) \(Data(name.utf8).base64EncodedString()) \(kind)"
    }
    var line: String { base + " " + skeyText }
    /// What a signed add signs: the device's identity, kind and signing key (not its name, so renames keep it).
    public var payload: Data {
        Data("ferry-keyring add\n\(key.base64EncodedString())\n\(Data(id.utf8).base64EncodedString())\n\(kind)\n\(skeyText)".utf8)
    }
    init?(line: Substring) {
        let p = line.split(separator: " ", omittingEmptySubsequences: false)
        guard p.count == 5 || p.count == 6, p[0] == "m", let k = Data(base64Encoded: String(p[1])), k.count == 32,
              let i = Data(base64Encoded: String(p[2])).flatMap({ String(data: $0, encoding: .utf8) }), !i.isEmpty,
              let n = Data(base64Encoded: String(p[3])).flatMap({ String(data: $0, encoding: .utf8) }),
              !p[4].isEmpty, p[4].allSatisfy({ $0 >= "a" && $0 <= "z" }) else { return nil }
        var sk = Data()
        if p.count == 6 && p[5] != "-" {
            guard let d = Data(base64Encoded: String(p[5])), d.count == 32 else { return nil }
            sk = d
        }
        self.init(key: k, id: i, name: n, kind: String(p[4]), skey: sk)
    }
}

/// Checked signatures, so a list is never checked twice. Same role as Keyring.java's cache.
private let checkedLock = NSLock()
private var checkedSigs: [String: Bool] = [:]

/// The member list. Canonical text form (also the wire form, the "list" field of a "keyring" message):
///   "ferry-keyring 2", then one sorted line per member "m <key b64> <id b64> <name b64> <kind> <signing key b64 or ->",
///   then one sorted line per removed key "r <fingerprint>", then one sorted line per signed add
///   "s <member fingerprint> <signer fingerprint> <signature b64>" (SECURITY.md section 7).
/// "ferry-keyring 1" lists (before signed adds: five fields, no "s" lines) are still read.
public struct KeyringList: Equatable {
    /// Every member ever seen, removed ones included (so a removal can name the device), by fingerprint.
    public private(set) var members: [String: KeyringMember] = [:]
    /// Fingerprints of removed keys. Never shrinks.
    public private(set) var removed: Set<String> = []
    /// Signed adds: "<member fp> <signer fp>" -> signature (base64), one per pair, only ones that check.
    public private(set) var sigs: [String: String] = [:]
    /// This device's own fingerprint on its own list (Keyring sets it); nil on a list heard from another device.
    public var anchor: String?
    /// 1 for a list written before signed adds (its members were never signed), else 2.
    public private(set) var format = 2
    public init() {}

    public static func == (a: KeyringList, b: KeyringList) -> Bool {
        a.members == b.members && a.removed == b.removed && a.sigs == b.sigs   // same content; whose view it is doesn't count
    }

    /// Grows by one with every add and every removal (members ever added + keys removed).
    public var version: Int { members.count + removed.count }

    static func verifyAdd(signer: KeyringMember?, member: KeyringMember?, sig: String) -> Bool {
        guard let signer, let member, signer.skey.count == 32 else { return false }
        let k = "\(signer.fingerprint) \(signer.skey.base64EncodedString()) \(member.payload.base64EncodedString()) \(sig)"
        if let v = checkedLock.withLock({ checkedSigs[k] }) { return v }
        var ok = false
        if let s = Data(base64Encoded: sig), let pk = try? Curve25519.Signing.PublicKey(rawRepresentation: signer.skey) {
            ok = pk.isValidSignature(s, for: member.payload)
        }
        checkedLock.withLock { if checkedSigs.count > 2000 { checkedSigs.removeAll() }; checkedSigs[k] = ok }
        return ok
    }

    /// Whether signer's signature on the member's add is in this list and checks.
    public func vouched(_ memberFp: String, by signerFp: String) -> Bool {
        guard let s = sigs[memberFp + " " + signerFp] else { return false }
        return Self.verifyAdd(signer: members[signerFp], member: members[memberFp], sig: s)
    }

    /// Fingerprints this device trusts. On its own list: itself, then every member signed by a trusted member, and so on
    /// (removed keys never count, so a removed device's adds stop counting too). On a list from elsewhere (no anchor):
    /// every key not removed. Same rule as KList.trusted in the phone app.
    public var trusted: Set<String> {
        guard let anchor else { return Set(members.keys).subtracting(removed) }
        guard members[anchor] != nil, !removed.contains(anchor) else { return [] }
        var t: Set<String> = [anchor]
        var grew = true
        while grew {
            grew = false
            for fp in members.keys.sorted() where !t.contains(fp) && !removed.contains(fp) {
                if t.contains(where: { vouched(fp, by: $0) }) { t.insert(fp); grew = true }
            }
        }
        return t
    }

    public var live: [KeyringMember] {
        let t = trusted
        return members.values.filter { t.contains($0.fingerprint) }.sorted { ($0.kind, $0.name, $0.id, $0.fingerprint) < ($1.kind, $1.name, $1.id, $1.fingerprint) }
    }
    /// The live member with this device id (the newest key wins if a merge ever left two).
    public func member(id: String) -> KeyringMember? {
        live.filter { $0.id == id }.max { $0.fingerprint < $1.fingerprint }
    }
    /// The newest key listed for this device id that isn't removed, trusted here or not.
    public func listed(id: String) -> KeyringMember? {
        members.values.filter { $0.id == id && !removed.contains($0.fingerprint) }.max { $0.fingerprint < $1.fingerprint }
    }
    /// True when this device id had a key here and it has no trusted key now (removed, or no longer signed for).
    public func isRemoved(id: String) -> Bool {
        members.values.contains { $0.id == id } && member(id: id) == nil
    }
    /// True when this device id had a key here and every key it had was removed (not only left unsigned).
    public func isTombstoned(id: String) -> Bool {
        let keys = members.values.filter { $0.id == id }
        return !keys.isEmpty && keys.allSatisfy { removed.contains($0.fingerprint) }
    }

    mutating func insert(_ m: KeyringMember) {
        guard let old = members[m.fingerprint] else { members[m.fingerprint] = m; return }
        // Trust gap (review, "Lock down the device list"): a key belongs to one device. A line that gives a known key
        // another device id, kind or signing key is a claim nobody legitimate makes (renaming only changes the name), so
        // the key is removed. The rule gives the same list whatever order the lines arrive in, so lists still converge.
        let skeyClash = old.skey.count == 32 && m.skey.count == 32 && old.skey != m.skey
        if old.id != m.id || old.kind != m.kind || skeyClash { removed.insert(m.fingerprint) }
        // Deterministic merge: the larger line (without the signing key) wins; a signing key wins over none.
        let w = old.base >= m.base ? old : m
        let sk = old.skey.count == 32 && m.skey.count == 32
            ? (old.skey.base64EncodedString() >= m.skey.base64EncodedString() ? old.skey : m.skey)
            : (old.skey.count == 32 ? old.skey : m.skey)
        members[m.fingerprint] = KeyringMember(key: w.key, id: w.id, name: w.name, kind: w.kind, skey: sk)
    }

    private func candidates() -> [String: Set<String>] { sigs.mapValues { [$0] } }
    /// Keeps the signatures that check against the members as they are now: one per member and signer, the smallest
    /// wins. Deterministic, so lists still converge.
    private mutating func prune(_ cand: [String: Set<String>]) {
        var out: [String: String] = [:]
        for (k, ss) in cand {
            let p = k.split(separator: " ").map(String.init)
            guard p.count == 2 else { continue }
            if let s = ss.sorted().first(where: { Self.verifyAdd(signer: members[p[1]], member: members[p[0]], sig: $0) }) { out[k] = s }
        }
        sigs = out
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
        let c = candidates()
        insert(m)
        prune(c)
        return true
    }

    /// Adds a signature on a member's add by a signer (only kept if it checks).
    public mutating func addSig(member: String, signer: String, sig: String) {
        var c = candidates()
        c[member + " " + signer, default: []].insert(sig)
        prune(c)
    }

    /// Removes every key of this device id. Returns the members removed.
    @discardableResult
    public mutating func remove(id: String) -> [KeyringMember] {
        let gone = members.values.filter { $0.id == id && !removed.contains($0.fingerprint) }
        for m in gone { removed.insert(m.fingerprint) }
        return gone
    }

    /// Union of members, removals and signatures. True when this list changed.
    @discardableResult
    public mutating func merge(_ o: KeyringList) -> Bool {
        let before = self
        var c = candidates()
        for (k, s) in o.sigs { c[k, default: []].insert(s) }
        for m in o.members.values { insert(m) }
        removed.formUnion(o.removed)
        prune(c)
        return self != before
    }

    public var text: String {
        (["ferry-keyring 2"] + members.values.map(\.line).sorted() + removed.sorted().map { "r " + $0 }
            + sigs.keys.sorted().map { "s \($0) \(sigs[$0]!)" }).joined(separator: "\n")
    }

    public init?(text: String) {
        let lines = text.split(separator: "\n")
        guard lines.first == "ferry-keyring 1" || lines.first == "ferry-keyring 2" else { return nil }
        format = lines.first == "ferry-keyring 1" ? 1 : 2
        var c: [String: Set<String>] = [:]
        func isFp(_ s: Substring) -> Bool { s.count == 32 && s.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) } }
        for l in lines.dropFirst() {
            if l.hasPrefix("r ") {
                let fp = String(l.dropFirst(2))
                guard fp.count == 32, fp.allSatisfy(\.isHexDigit) else { return nil }
                removed.insert(fp.lowercased())
            } else if l.hasPrefix("s ") {
                let p = l.split(separator: " ", omittingEmptySubsequences: false)
                guard format == 2, p.count == 4, isFp(p[1]), isFp(p[2]), Data(base64Encoded: String(p[3]))?.count == 64 else { return nil }
                c["\(p[1]) \(p[2])", default: []].insert(String(p[3]))
            } else if let m = KeyringMember(line: l) { insert(m) } else { return nil }
        }
        prune(c)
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
    private var identity: Curve25519.KeyAgreement.PrivateKey {
        didSet { signing = Keyring.signingKey(identity) }
    }
    /// The Ed25519 key for signed adds, derived from the identity key (HKDF "keyring-sign"), so nothing new is stored.
    private var signing: Curve25519.Signing.PrivateKey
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
        let id0 = key ?? Curve25519.KeyAgreement.PrivateKey()
        identity = id0
        signing = Keyring.signingKey(id0)
        let old = _list.format == 1 && !_list.members.isEmpty
        _list.anchor = Keyring.fingerprint(id0.publicKey.rawRepresentation)
        let me = meLocked()
        let cur = _list.members[me.fingerprint]
        if cur == nil || _list.member(id: selfId) == nil || cur?.name != selfName || cur?.skey != me.skey { _list.add(me) }
        if old { migrateLocked() }
        lock.withLock { write() }
    }

    /// The Ed25519 signing key derived from an identity key: seed = HKDF(raw private key, "keyring-sign").
    public static func signingKey(_ identity: Curve25519.KeyAgreement.PrivateKey) -> Curve25519.Signing.PrivateKey {
        // A 32-byte seed is always a valid Ed25519 private key.
        try! Curve25519.Signing.PrivateKey(rawRepresentation: LinkCrypto.bytes(LinkCrypto.hkdf(identity.rawRepresentation, "keyring-sign")))
    }
    private func meLocked() -> KeyringMember {
        KeyringMember(key: identity.publicKey.rawRepresentation, id: selfId, name: selfName, kind: selfKind,
                      skey: signing.publicKey.rawRepresentation)
    }
    /// Signs m's add with this device's key, unless a signature of ours on it already checks. Caller holds lock.
    @discardableResult
    private func vouchLocked(_ m: KeyringMember?) -> Bool {
        let own = Keyring.fingerprint(identity.publicKey.rawRepresentation)
        guard let m, m.fingerprint != own, !_list.vouched(m.fingerprint, by: own),
              let sig = try? signing.signature(for: m.payload) else { return false }
        _list.addSig(member: m.fingerprint, signer: own, sig: sig.base64EncodedString())
        return _list.vouched(m.fingerprint, by: own)
    }
    /// After a list from before signed adds was loaded: this device signs every device it already trusted, so the
    /// devices it had keep working (they were trusted on the strength of that list alone, as before). Caller holds lock.
    private func migrateLocked() {
        let a = _list.anchor
        _list.anchor = nil
        let had = _list.live
        _list.anchor = a
        for m in had { vouchLocked(m) }
    }

    public var publicKey: Data { lock.withLock { identity.publicKey.rawRepresentation } }
    public var list: KeyringList { lock.withLock { _list } }
    /// This device's Ed25519 public key for signed adds (sent as "sk" in the join handshake).
    public var signPublicKey: Data { lock.withLock { signing.publicKey.rawRepresentation } }
    public var fingerprint: String { Keyring.fingerprint(publicKey) }

    /// A new identity key, for a device that was removed and is joining again (its old key stays removed everywhere).
    public func renew() {
        lock.withLock {
            identity = Curve25519.KeyAgreement.PrivateKey()
            identityInKeychain = false        // the new key goes to the file first, then to the Keychain (onNewIdentity)
            _list.anchor = Keyring.fingerprint(identity.publicKey.rawRepresentation)
            _list.add(meLocked())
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
            if ok { vouchLocked(_list.members[m.fingerprint]) }   // the person confirmed it here: this device signs its add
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

    /// The person confirmed this device (the join's matching number): this device signs its add.
    @discardableResult
    public func vouch(id: String) -> Bool {
        lock.withLock {
            let r = vouchLocked(_list.listed(id: id))
            if r { write() }
            return r
        }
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
            let own = Keyring.fingerprint(identity.publicKey.rawRepresentation)
            // The sender's own entry: if this device had signed it, and its line now gives the signing key it lacked (a
            // device that updated since), this device signs it again. Only the sender's: the link vouches for that end.
            let sent = sender.flatMap { _list.listed(id: $0) }
            let hadOurs = sent.map { _list.vouched($0.fingerprint, by: own) } ?? false
            var changed = _list.merge(other)
            if let sent, hadOurs, !_list.removed.contains(sent.fingerprint), vouchLocked(_list.members[sent.fingerprint]) { changed = true }
            // A device this one paired with by code: the person confirmed it with the code, so its own entry is signed.
            if let sender, legacy?.secret(for: sender) != nil, vouchLocked(_list.listed(id: sender)) { changed = true }
            if changed { write() }
            return (changed, lostIds(before), KeyringList.arrivals(before: before, after: _list, sender: sender, selfId: selfId))
        }
        // A device removed elsewhere also loses its code pairing here (not one that is only no longer signed for:
        // a code pairing is its own trust).
        let tomb = lock.withLock { _list }
        for id in r.1 where tomb.isTombstoned(id: id) && legacy?.secret(for: id) != nil { legacy?.remove(phoneId: id) }
        if r.0 { onChange?(r.1) }
        if !r.2.isEmpty {
            linkLog("keyring: arrived through \(sender ?? "a merge"): " + r.2.map { "\($0.kind) \($0.name) key=\($0.fingerprint.prefix(8))" }.joined(separator: ", "))
            onArrivals?(r.2, sender)
        }
        return r.0
    }

    public func isRemoved(id: String) -> Bool { lock.withLock { _list.isRemoved(id: id) } }
    public func isTombstoned(id: String) -> Bool { lock.withLock { _list.isTombstoned(id: id) } }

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
