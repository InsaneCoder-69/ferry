package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.MessageDigest;
import java.security.PrivateKey;
import java.security.PublicKey;
import java.security.spec.PKCS8EncodedKeySpec;
import java.security.spec.X509EncodedKeySpec;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.List;
import java.util.TreeMap;
import java.util.TreeSet;

/**
 * The phone's device keyring (ecosystem plan step 3; docs/LINK-PROTOCOL.md, "Device keyring"). Plain Java, no android.*
 * imports, so android/test/KeyringTest.java checks it on the build machine against the Mac's vectors.
 *
 * The phone has one X25519 identity key. The keyring is the list of devices that trust each other (by identity key) plus
 * the keys that were removed. Lists only arrive over authenticated links and are merged as a set union, so every device
 * ends up with the same list. The secret this phone shares with a Mac is derived from the two identity keys, so a Mac
 * the phone never paired with by code accepts it once the lists say both belong. A pairing made with a code keeps its
 * long-term secret ("lt"), and the Mac keeps preferring it, so old pairings work unchanged.
 * Must stay byte-identical to Sources/LinkCore/Keyring.swift.
 */
final class Keyring {
    /** Where the identity and list live (SharedPreferences on the phone, a map in tests). */
    interface Store { String get(String k); void put(String k, String v); }

    static final class Member {
        /** skey: the device's Ed25519 signing key (32 bytes), or empty for a device listed before signed adds. */
        final byte[] key, skey; final String id, name, kind;
        Member(byte[] key, String id, String name, String kind) { this(key, id, name, kind, new byte[0]); }
        Member(byte[] key, String id, String name, String kind, byte[] skey) {
            this.key = key; this.id = id; this.name = name; this.kind = kind; this.skey = skey == null ? new byte[0] : skey;
        }
        String fp() { return fingerprint(key); }
        private String skeyText() { return skey.length == 32 ? Base64.getEncoder().encodeToString(skey) : "-"; }
        /** The part of a line every device must agree on, without the signing key (the name is cosmetic). */
        String base() {
            Base64.Encoder e = Base64.getEncoder();
            return "m " + e.encodeToString(key) + " " + e.encodeToString(id.getBytes(StandardCharsets.UTF_8)) + " "
                    + e.encodeToString(name.getBytes(StandardCharsets.UTF_8)) + " " + kind;
        }
        String line() { return base() + " " + skeyText(); }
        /** What a signed add signs: the device's identity, kind and signing key (not its name, so renames keep it). */
        byte[] payload() {
            Base64.Encoder e = Base64.getEncoder();
            return ("ferry-keyring add\n" + e.encodeToString(key) + "\n" + e.encodeToString(id.getBytes(StandardCharsets.UTF_8))
                    + "\n" + kind + "\n" + skeyText()).getBytes(StandardCharsets.UTF_8);
        }
        static Member parse(String line) {
            String[] p = line.split(" ", -1);
            if ((p.length != 5 && p.length != 6) || !p[0].equals("m") || p[4].isEmpty() || !p[4].matches("[a-z]+")) return null;
            try {
                Base64.Decoder d = Base64.getDecoder();
                byte[] k = d.decode(p[1]);
                String id = new String(d.decode(p[2]), StandardCharsets.UTF_8), name = new String(d.decode(p[3]), StandardCharsets.UTF_8);
                if (k.length != 32 || id.isEmpty()) return null;
                byte[] sk = new byte[0];
                if (p.length == 6 && !p[5].equals("-")) { sk = d.decode(p[5]); if (sk.length != 32) return null; }
                return new Member(k, id, name, p[4], sk);
            } catch (IllegalArgumentException e) { return null; }
        }
    }

    /** Checked signatures, so a list is never checked twice (Ed25519.verify takes milliseconds in plain Java). */
    private static final java.util.Map<String, Boolean> checked = java.util.Collections.synchronizedMap(
            new java.util.LinkedHashMap<String, Boolean>(64, 0.75f, true) {
                @Override protected boolean removeEldestEntry(java.util.Map.Entry<String, Boolean> e) { return size() > 2000; }
            });
    static boolean verifyAdd(Member signer, Member m, String sig) {
        if (signer == null || m == null || signer.skey.length != 32) return false;
        String k = signer.fp() + " " + Base64.getEncoder().encodeToString(signer.skey) + " " + Base64.getEncoder().encodeToString(m.payload()) + " " + sig;
        Boolean v = checked.get(k);
        if (v == null) {
            try { v = Ed25519.verify(signer.skey, m.payload(), Base64.getDecoder().decode(sig)); } catch (IllegalArgumentException e) { v = false; }
            checked.put(k, v);
        }
        return v;
    }

    /** The member list; its text form is the "list" field of a "keyring" message. */
    static final class KList {
        final TreeMap<String, Member> members = new TreeMap<>();   // by fingerprint, removed ones included
        final TreeSet<String> removed = new TreeSet<>();
        /** Signed adds: "<member fp> <signer fp>" -> signature (base64), one per pair, only ones that check. */
        final TreeMap<String, String> sigs = new TreeMap<>();
        /** This device's own fingerprint on its own list (Keyring sets it); null on a list heard from another device. */
        String anchor;
        /** 1 for a list written before signed adds (its members were never signed), else 2. */
        int format = 2;

        int version() { return members.size() + removed.size(); }

        /** Whether signer's signature on m's add is in this list and checks. */
        boolean vouched(String memberFp, String signerFp) {
            String s = sigs.get(memberFp + " " + signerFp);
            return s != null && verifyAdd(members.get(signerFp), members.get(memberFp), s);
        }

        /** Fingerprints this device trusts. On its own list: itself, then every member signed by a trusted member, and so
         *  on (removed keys never count, so a removed device's adds stop counting too). On a list from elsewhere
         *  (no anchor): every key not removed. Same rule as KeyringList.trusted on the Mac. */
        java.util.Set<String> trusted() {
            java.util.Set<String> t = new java.util.TreeSet<>();
            if (anchor == null) { for (String fp : members.keySet()) if (!removed.contains(fp)) t.add(fp); return t; }
            if (!members.containsKey(anchor) || removed.contains(anchor)) return t;
            t.add(anchor);
            for (boolean grew = true; grew; ) {
                grew = false;
                for (String fp : members.keySet()) {
                    if (t.contains(fp) || removed.contains(fp)) continue;
                    for (String s : new ArrayList<>(t)) if (vouched(fp, s)) { t.add(fp); grew = true; break; }
                }
            }
            return t;
        }
        List<Member> live() {
            java.util.Set<String> t = trusted();
            List<Member> out = new ArrayList<>();
            for (Member m : members.values()) if (t.contains(m.fp())) out.add(m);
            return out;
        }
        Member member(String id) {
            Member best = null;
            for (Member m : live()) if (m.id.equals(id) && (best == null || m.fp().compareTo(best.fp()) > 0)) best = m;
            return best;
        }
        /** True when this device id had a key here and it has no trusted key now (removed, or no longer signed for). */
        boolean isRemoved(String id) {
            boolean had = false;
            for (Member m : members.values()) if (m.id.equals(id)) had = true;
            return had && member(id) == null;
        }
        /** True when this device id had a key here and every key it had was removed (not only left unsigned). */
        boolean isTombstoned(String id) {
            boolean had = false;
            for (Member m : members.values()) if (m.id.equals(id)) { had = true; if (!removed.contains(m.fp())) return false; }
            return had;
        }
        private void insert(Member m) {
            Member old = members.get(m.fp());
            if (old == null) { members.put(m.fp(), m); return; }
            // Trust gap (review, "Lock down the device list"): a key belongs to one device. A line giving a known key
            // another id, kind or signing key is removed; the same in any order, so lists still converge. Same rule as the Mac.
            boolean skeyClash = old.skey.length == 32 && m.skey.length == 32 && !Arrays.equals(old.skey, m.skey);
            if (!old.id.equals(m.id) || !old.kind.equals(m.kind) || skeyClash) removed.add(m.fp());
            // Deterministic merge: the larger line (without the signing key) wins; a signing key wins over none.
            Member w = old.base().compareTo(m.base()) >= 0 ? old : m;
            byte[] sk = old.skey.length == 32 && m.skey.length == 32
                    ? (Base64.getEncoder().encodeToString(old.skey).compareTo(Base64.getEncoder().encodeToString(m.skey)) >= 0 ? old.skey : m.skey)
                    : (old.skey.length == 32 ? old.skey : m.skey);
            members.put(m.fp(), new Member(w.key, w.id, w.name, w.kind, sk));
        }
        /** Keeps the signatures that check against the members as they are now: one per member and signer, the
         *  smallest wins. Deterministic, so lists still converge. */
        private void prune(java.util.Map<String, java.util.Set<String>> cand) {
            sigs.clear();
            for (java.util.Map.Entry<String, java.util.Set<String>> e : cand.entrySet()) {
                String[] k = e.getKey().split(" ");
                for (String s : e.getValue())     // a TreeSet: smallest first
                    if (verifyAdd(members.get(k[1]), members.get(k[0]), s)) { sigs.put(e.getKey(), s); break; }
            }
        }
        private java.util.Map<String, java.util.Set<String>> candidates() {
            java.util.Map<String, java.util.Set<String>> c = new TreeMap<>();
            for (java.util.Map.Entry<String, String> e : sigs.entrySet()) c.computeIfAbsent(e.getKey(), x -> new TreeSet<>()).add(e.getValue());
            return c;
        }
        /** Devices that became live in a merge without a confirm here: live in after, not live in before, except the
         *  sender's own entry and this device; none when before held only this device. Same rule as the Mac. */
        static List<Member> arrivals(KList before, KList after, String sender, String selfId) {
            List<Member> out = new ArrayList<>();
            boolean others = false;
            java.util.Set<String> had = new java.util.HashSet<>();
            for (Member m : before.live()) { had.add(m.fp()); if (!m.id.equals(selfId)) others = true; }
            if (!others) return out;
            for (Member m : after.live())
                if (!had.contains(m.fp()) && !m.id.equals(selfId) && !m.id.equals(sender)) out.add(m);
            return out;
        }
        boolean add(Member m) {
            if (removed.contains(m.fp())) return false;
            for (Member o : members.values()) if (o.id.equals(m.id) && !o.fp().equals(m.fp())) removed.add(o.fp());
            java.util.Map<String, java.util.Set<String>> c = candidates();
            insert(m);
            prune(c);
            return true;
        }
        /** Adds a signature on member's add by signer (only kept if it checks). */
        void addSig(String memberFp, String signerFp, String sig) {
            java.util.Map<String, java.util.Set<String>> c = candidates();
            c.computeIfAbsent(memberFp + " " + signerFp, x -> new TreeSet<>()).add(sig);
            prune(c);
        }
        /** Union of members, removals and signatures; true when this list changed. */
        boolean merge(KList o) {
            String before = text();
            java.util.Map<String, java.util.Set<String>> c = candidates();
            for (java.util.Map.Entry<String, String> e : o.sigs.entrySet()) c.computeIfAbsent(e.getKey(), x -> new TreeSet<>()).add(e.getValue());
            for (Member m : o.members.values()) insert(m);
            removed.addAll(o.removed);
            prune(c);
            return !before.equals(text());
        }
        String text() {
            List<String> lines = new ArrayList<>();
            for (Member m : members.values()) lines.add(m.line());
            java.util.Collections.sort(lines);
            StringBuilder s = new StringBuilder("ferry-keyring 2");
            for (String l : lines) s.append('\n').append(l);
            for (String r : removed) s.append("\nr ").append(r);
            for (java.util.Map.Entry<String, String> e : sigs.entrySet()) s.append("\ns ").append(e.getKey()).append(' ').append(e.getValue());
            return s.toString();
        }
        static KList parse(String text) {
            if (text == null) return null;
            String[] lines = text.split("\n");
            if (lines.length == 0 || !(lines[0].equals("ferry-keyring 1") || lines[0].equals("ferry-keyring 2"))) return null;
            KList l = new KList();
            l.format = lines[0].equals("ferry-keyring 1") ? 1 : 2;
            java.util.Map<String, java.util.Set<String>> c = new TreeMap<>();
            for (int i = 1; i < lines.length; i++) {
                String x = lines[i];
                if (x.isEmpty()) continue;
                if (x.startsWith("r ")) {
                    String fp = x.substring(2).toLowerCase(java.util.Locale.ROOT);
                    if (!fp.matches("[0-9a-f]{32}")) return null;
                    l.removed.add(fp);
                } else if (x.startsWith("s ")) {
                    String[] p = x.split(" ", -1);
                    if (l.format == 1 || p.length != 4 || !p[1].matches("[0-9a-f]{32}") || !p[2].matches("[0-9a-f]{32}")) return null;
                    try { if (Base64.getDecoder().decode(p[3]).length != 64) return null; } catch (IllegalArgumentException e) { return null; }
                    c.computeIfAbsent(p[1] + " " + p[2], k -> new TreeSet<>()).add(p[3]);
                } else {
                    Member m = Member.parse(x);
                    if (m == null) return null;
                    l.insert(m);
                }
            }
            l.prune(c);
            return l;
        }
        KList copy() { KList c = parse(text()); c.anchor = anchor; return c; }
        String digest() { return hex(Arrays.copyOf(sha256(text().getBytes(StandardCharsets.UTF_8)), 8)); }
    }

    private static final byte[] PKCS8_PREFIX = LinkCrypto.hex("302e020100300506032b656e04220420");
    private static final byte[] X509_PREFIX = LinkCrypto.hex("302a300506032b656e032100");

    final String selfId, selfName;
    private final Store store;
    private KeyPair identity;
    private byte[] publicKey;
    /** The Ed25519 key for signed adds, derived from the identity key (HKDF "keyring-sign"), so nothing new is stored. */
    private byte[] signSeed, signPublic;
    private KList list;

    static byte[] signSeed(byte[] rawPrivate) throws Exception { return LinkCrypto.hkdf(rawPrivate, "keyring-sign"); }
    private void deriveSigning(byte[] rawPrivate) throws Exception {
        signSeed = signSeed(rawPrivate); signPublic = Ed25519.publicKey(signSeed);
    }
    private static byte[] rawPrivate(KeyPair kp) {
        byte[] enc = kp.getPrivate().getEncoded();
        return Arrays.copyOfRange(enc, enc.length - 32, enc.length);
    }
    private Member me() { return new Member(publicKey, selfId, selfName, "phone", signPublic); }

    /** Signs m's add with this phone's key, unless a signature of ours on it already checks. Caller holds the lock. */
    private boolean vouchLocked(Member m) {
        String own = fingerprint(publicKey);
        if (m == null || m.fp().equals(own) || list.vouched(m.fp(), own)) return false;
        list.addSig(m.fp(), own, Base64.getEncoder().encodeToString(Ed25519.sign(signSeed, m.payload())));
        return list.vouched(m.fp(), own);
    }
    /** After a list text from before signed adds was loaded: this phone signs every device it already trusted, so the
     *  devices it had keep working (they were trusted on the strength of that list alone, as before). */
    private void migrateLocked() {
        list.anchor = null;
        List<Member> had = list.live();
        list.anchor = fingerprint(publicKey);
        for (Member m : had) vouchLocked(m);
    }

    /** Loads this phone's identity and list, or makes them (the first run after an update: the migration). */
    Keyring(Store store, String selfId, String selfName) throws Exception {
        this.store = store; this.selfId = selfId; this.selfName = selfName;
        KeyPair kp = null; byte[] pub = null;
        String priv = store.get("kr_priv"), pubS = store.get("kr_pub");
        if (priv != null && pubS != null) {
            try {
                pub = Base64.getDecoder().decode(pubS);
                KeyFactory f = KeyFactory.getInstance("XDH");
                kp = new KeyPair(f.generatePublic(new X509EncodedKeySpec(LinkCrypto.concat(X509_PREFIX, pub))),
                        f.generatePrivate(new PKCS8EncodedKeySpec(Base64.getDecoder().decode(priv))));
            } catch (Exception e) { kp = null; }
        }
        if (kp == null) {
            kp = LinkCrypto.newEphemeral();
            pub = LinkCrypto.rawPublic(kp);
            store.put("kr_priv", Base64.getEncoder().encodeToString(kp.getPrivate().getEncoded()));
            store.put("kr_pub", Base64.getEncoder().encodeToString(pub));
            store.put("kr_list", null);
        }
        identity = kp; publicKey = pub;
        deriveSigning(rawPrivate(kp));
        KList l = KList.parse(store.get("kr_list"));
        list = l != null ? l : new KList();
        boolean old = l != null && l.format == 1;
        list.anchor = fingerprint(publicKey);
        Member cur = list.members.get(fingerprint(publicKey));
        if (cur == null || list.member(selfId) == null || !cur.name.equals(selfName) || !Arrays.equals(cur.skey, signPublic)) list.add(me());
        if (old) migrateLocked();
        // Migration: keep the code pairing's secret under its Mac, so it survives switching to another Mac of the keyring.
        String lt = store.get("lt"), mac = store.get("macId");
        if (lt != null && mac != null && store.get("lt:" + mac) == null) store.put("lt:" + mac, lt);
        save();
    }

    /** For test vectors only: a fixed identity. */
    Keyring(Store store, String selfId, String selfName, byte[] rawPrivate, byte[] rawPublic) throws Exception {
        this.store = store; this.selfId = selfId; this.selfName = selfName;
        identity = new KeyPair(null, privateFromRaw(rawPrivate)); publicKey = rawPublic;
        deriveSigning(rawPrivate);
        list = new KList();
        list.anchor = fingerprint(publicKey);
        list.add(me());
    }

    synchronized byte[] publicKey() { return publicKey.clone(); }

    /** True when this phone's own key is in the removed list (it was removed, then paired again with a code). */
    synchronized boolean selfRemoved() { return list.removed.contains(fingerprint(publicKey)); }

    /** A new identity key, for a phone that was removed and joins again (its old key stays removed everywhere). */
    synchronized void renew() throws Exception {
        identity = LinkCrypto.newEphemeral();
        publicKey = LinkCrypto.rawPublic(identity);
        deriveSigning(rawPrivate(identity));
        store.put("kr_priv", Base64.getEncoder().encodeToString(identity.getPrivate().getEncoded()));
        store.put("kr_pub", Base64.getEncoder().encodeToString(publicKey));
        list.anchor = fingerprint(publicKey);
        list.add(me());
        save();
    }
    synchronized KList list() { return list.copy(); }
    /** This phone's Ed25519 public key for signed adds (sent as "sk" when it joins). */
    synchronized byte[] signPublicKey() { return signPublic.clone(); }

    /** The person confirmed this device (the join's matching number): this phone signs its add. */
    synchronized boolean vouch(String id) {
        boolean r = vouchLocked(listed(id));
        if (r) save();
        return r;
    }
    /** The newest key listed for this device id that isn't removed, trusted here or not. Caller holds the lock. */
    private Member listed(String id) {
        Member best = null;
        if (id == null) return null;
        for (Member m : list.members.values())
            if (m.id.equals(id) && !list.removed.contains(m.fp()) && (best == null || m.fp().compareTo(best.fp()) > 0)) best = m;
        return best;
    }
    synchronized String text() { return list.text(); }

    /** Devices the last merge brought in without a confirm here (KList.arrivals); logged so they never join unseen. */
    List<Member> lastArrivals = new ArrayList<>();

    /** Merges a list heard from a Mac. Returns true when this phone's list changed. */
    synchronized boolean merge(KList o) { return merge(o, null); }
    synchronized boolean merge(KList o, String sender) {
        java.util.Set<String> before = new java.util.HashSet<>();
        for (Member m : list.live()) before.add(m.id);
        KList was = list.copy();
        // The sender's own entry: if this phone had signed it, and its line now gives the signing key it lacked (a
        // device that updated since), this phone signs it again. Only the sender's: the link itself vouches for that end.
        String own = fingerprint(publicKey);
        Member sent = listed(sender);
        boolean hadOurs = sent != null && list.vouched(sent.fp(), own);
        boolean changed = list.merge(o);
        if (hadOurs && !list.removed.contains(sent.fp()) && vouchLocked(list.members.get(sent.fp()))) changed = true;
        // A Mac this phone paired with by code: the person confirmed it with the code, so its own entry is signed here.
        if (sender != null && store.get("lt:" + sender) != null && vouchLocked(listed(sender))) changed = true;
        lastArrivals = KList.arrivals(was, list, sender, selfId);
        // A device removed elsewhere also loses its code pairing here (not one that is only no longer signed for:
        // a code pairing is its own trust).
        for (String id : before) if (list.isTombstoned(id)) store.put("lt:" + id, null);
        if (changed) save();
        return changed;
    }

    /** Every secret this phone may share with that Mac, preferred first: its code pairing's LT, then the derived one. */
    synchronized List<byte[]> secretsFor(String macId) {
        List<byte[]> out = new ArrayList<>();
        if (macId == null) return out;
        // A code pairing is its own trust: removal deletes it, so one that exists was made (again) after any removal.
        String lt = store.get("lt:" + macId);
        if (lt != null) out.add(Base64.getDecoder().decode(lt));
        Member m = list.member(macId);
        // Keyring secrets only between live members; a removed phone stops using them.
        if (list.removed.contains(fingerprint(publicKey))) m = null;
        if (m != null) { try { byte[] s = pairSecret(identity, publicKey, m.key); if (s != null) out.add(s); } catch (Exception ignored) { } }
        return out;
    }

    /** The secret to keep as "lt" for this Mac (what the Mac itself uses: the code pairing's LT if any, else derived). */
    byte[] homeSecret(String macId) { List<byte[]> s = secretsFor(macId); return s.isEmpty() ? null : s.get(0); }

    /** Remembers a code pairing's LT under its Mac (LinkService.pair). */
    synchronized void savePairing(String macId, byte[] lt) { store.put("lt:" + macId, Base64.getEncoder().encodeToString(lt)); }

    /** Removes one paired Mac (tombstones its key(s) in the keyring and deletes its code-pairing secret). */
    synchronized boolean removeMac(String macId) {
        if (macId == null || macId.isEmpty() || macId.equals(selfId)) return false;
        boolean changed = false;
        for (Member m : membersSnapshot()) {
            if (m.id.equals(macId)) {
                if (list.removed.add(m.fp())) changed = true;
            }
        }
        if (store.get("lt:" + macId) != null) { store.put("lt:" + macId, null); changed = true; }
        if (changed) save();
        return changed;
    }

    private List<Member> membersSnapshot() { return new ArrayList<>(list.members.values()); }

    /** Lines for the Mac's log (test hook "keyring" → phone): ids, names, kinds and short fingerprints, never secrets. */
    synchronized List<String> describe() {
        List<String> out = new ArrayList<>();
        out.add("phone keyring: version " + list.version() + ", digest " + list.digest() + ", " + list.live().size() + " devices, " + list.removed.size() + " removed");
        for (Member m : list.live()) out.add("  " + m.kind + " " + m.name + " id=" + m.id + " key=" + m.fp().substring(0, 8)
                + (m.id.equals(selfId) ? " (this phone)" : store.get("lt:" + m.id) != null ? " (code pairing)" : " (keyring)"));
        return out;
    }

    private void save() { store.put("kr_list", list.text()); }

    // ---- crypto (shared with the Mac)

    static String hex(byte[] b) { StringBuilder s = new StringBuilder(); for (byte x : b) s.append(String.format("%02x", x)); return s.toString(); }
    static byte[] sha256(byte[]... parts) {
        try { MessageDigest d = MessageDigest.getInstance("SHA-256"); for (byte[] p : parts) d.update(p); return d.digest(); }
        catch (Exception e) { throw new IllegalStateException(e); }
    }
    static String fingerprint(byte[] key) { return hex(Arrays.copyOf(sha256(key), 16)); }
    static PrivateKey privateFromRaw(byte[] raw) throws Exception {
        return KeyFactory.getInstance("XDH").generatePrivate(new PKCS8EncodedKeySpec(LinkCrypto.concat(PKCS8_PREFIX, raw)));
    }

    /** HKDF(X25519(own, peer) ‖ lower key ‖ higher key, "keyring-pair"); null for an all-zero result. */
    static byte[] pairSecret(KeyPair own, byte[] ownPub, byte[] peer) throws Exception {
        byte[] dh = LinkCrypto.dh(own, peer);
        boolean zero = true; for (byte x : dh) if (x != 0) zero = false;
        if (zero) return null;
        boolean ownFirst = Arrays.compareUnsigned(ownPub, peer) < 0;
        return LinkCrypto.hkdf(LinkCrypto.concat(dh, ownFirst ? ownPub : peer, ownFirst ? peer : ownPub), "keyring-pair");
    }

    /** Join: SHA-256("ferry-join" ‖ ephemeral key ‖ identity key), sent before the Mac's keys are seen. */
    static byte[] commit(byte[] ek, byte[] idk) { return sha256("ferry-join".getBytes(StandardCharsets.UTF_8), ek, idk); }

    /** Join keys: {c2s, s2c, sas (6 ASCII digits)} from the DH and the three handshake frames as sent. */
    static byte[][] joinKeys(byte[] dh, byte[] transcript) throws Exception {
        byte[] ikm = LinkCrypto.concat(dh, sha256(transcript));
        byte[] s = LinkCrypto.hkdf(ikm, "join-sas");
        long n = (((s[0] & 0xFFL) << 24) | ((s[1] & 0xFFL) << 16) | ((s[2] & 0xFFL) << 8) | (s[3] & 0xFFL)) % 1_000_000L;
        return new byte[][]{LinkCrypto.hkdf(ikm, "join-c2s"), LinkCrypto.hkdf(ikm, "join-s2c"),
                String.format(java.util.Locale.ROOT, "%06d", n).getBytes(StandardCharsets.US_ASCII)};
    }
}
