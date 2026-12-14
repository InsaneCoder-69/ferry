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
        final byte[] key; final String id, name, kind;
        Member(byte[] key, String id, String name, String kind) { this.key = key; this.id = id; this.name = name; this.kind = kind; }
        String fp() { return fingerprint(key); }
        String line() {
            Base64.Encoder e = Base64.getEncoder();
            return "m " + e.encodeToString(key) + " " + e.encodeToString(id.getBytes(StandardCharsets.UTF_8)) + " "
                    + e.encodeToString(name.getBytes(StandardCharsets.UTF_8)) + " " + kind;
        }
        static Member parse(String line) {
            String[] p = line.split(" ", -1);
            if (p.length != 5 || !p[0].equals("m") || p[4].isEmpty() || !p[4].matches("[a-z]+")) return null;
            try {
                Base64.Decoder d = Base64.getDecoder();
                byte[] k = d.decode(p[1]);
                String id = new String(d.decode(p[2]), StandardCharsets.UTF_8), name = new String(d.decode(p[3]), StandardCharsets.UTF_8);
                if (k.length != 32 || id.isEmpty()) return null;
                return new Member(k, id, name, p[4]);
            } catch (IllegalArgumentException e) { return null; }
        }
    }

    /** The member list; its text form is the "list" field of a "keyring" message. */
    static final class KList {
        final TreeMap<String, Member> members = new TreeMap<>();   // by fingerprint, removed ones included
        final TreeSet<String> removed = new TreeSet<>();

        int version() { return members.size() + removed.size(); }
        List<Member> live() {
            List<Member> out = new ArrayList<>();
            for (Member m : members.values()) if (!removed.contains(m.fp())) out.add(m);
            return out;
        }
        Member member(String id) {
            Member best = null;
            for (Member m : live()) if (m.id.equals(id) && (best == null || m.fp().compareTo(best.fp()) > 0)) best = m;
            return best;
        }
        boolean isRemoved(String id) {
            boolean had = false;
            for (Member m : members.values()) if (m.id.equals(id)) had = true;
            return had && member(id) == null;
        }
        private void insert(Member m) {
            Member old = members.get(m.fp());
            if (old != null) {
                // Trust gap (review, "Lock down the device list"): a key belongs to one device. A line giving a known key
                // another id or kind is removed; the same in any order, so lists still converge. Same rule as the Mac.
                if (!old.id.equals(m.id) || !old.kind.equals(m.kind)) removed.add(m.fp());
                if (old.line().compareTo(m.line()) >= 0) return;
            }
            members.put(m.fp(), m);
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
            insert(m);
            return true;
        }
        /** Union of members and removals; true when this list changed. */
        boolean merge(KList o) {
            String before = text();
            for (Member m : o.members.values()) insert(m);
            removed.addAll(o.removed);
            return !before.equals(text());
        }
        String text() {
            List<String> lines = new ArrayList<>();
            for (Member m : members.values()) lines.add(m.line());
            java.util.Collections.sort(lines);
            StringBuilder s = new StringBuilder("ferry-keyring 1");
            for (String l : lines) s.append('\n').append(l);
            for (String r : removed) s.append("\nr ").append(r);
            return s.toString();
        }
        static KList parse(String text) {
            if (text == null) return null;
            String[] lines = text.split("\n");
            if (lines.length == 0 || !lines[0].equals("ferry-keyring 1")) return null;
            KList l = new KList();
            for (int i = 1; i < lines.length; i++) {
                String x = lines[i];
                if (x.isEmpty()) continue;
                if (x.startsWith("r ")) {
                    String fp = x.substring(2).toLowerCase(java.util.Locale.ROOT);
                    if (!fp.matches("[0-9a-f]{32}")) return null;
                    l.removed.add(fp);
                } else {
                    Member m = Member.parse(x);
                    if (m == null) return null;
                    l.insert(m);
                }
            }
            return l;
        }
        String digest() { return hex(Arrays.copyOf(sha256(text().getBytes(StandardCharsets.UTF_8)), 8)); }
    }

    private static final byte[] PKCS8_PREFIX = LinkCrypto.hex("302e020100300506032b656e04220420");
    private static final byte[] X509_PREFIX = LinkCrypto.hex("302a300506032b656e032100");

    final String selfId, selfName;
    private final Store store;
    private KeyPair identity;
    private byte[] publicKey;
    private KList list;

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
        KList l = KList.parse(store.get("kr_list"));
        list = l != null ? l : new KList();
        Member me = list.member(selfId);
        if (me == null || !Arrays.equals(me.key, publicKey) || !me.name.equals(selfName)) list.add(new Member(publicKey, selfId, selfName, "phone"));
        // Migration: keep the code pairing's secret under its Mac, so it survives switching to another Mac of the keyring.
        String lt = store.get("lt"), mac = store.get("macId");
        if (lt != null && mac != null && store.get("lt:" + mac) == null) store.put("lt:" + mac, lt);
        save();
    }

    /** For test vectors only: a fixed identity. */
    Keyring(Store store, String selfId, String selfName, byte[] rawPrivate, byte[] rawPublic) throws Exception {
        this.store = store; this.selfId = selfId; this.selfName = selfName;
        identity = new KeyPair(null, privateFromRaw(rawPrivate)); publicKey = rawPublic;
        list = new KList();
        list.add(new Member(publicKey, selfId, selfName, "phone"));
    }

    synchronized byte[] publicKey() { return publicKey.clone(); }

    /** True when this phone's own key is in the removed list (it was removed, then paired again with a code). */
    synchronized boolean selfRemoved() { return list.removed.contains(fingerprint(publicKey)); }

    /** A new identity key, for a phone that was removed and joins again (its old key stays removed everywhere). */
    synchronized void renew() throws Exception {
        identity = LinkCrypto.newEphemeral();
        publicKey = LinkCrypto.rawPublic(identity);
        store.put("kr_priv", Base64.getEncoder().encodeToString(identity.getPrivate().getEncoded()));
        store.put("kr_pub", Base64.getEncoder().encodeToString(publicKey));
        list.add(new Member(publicKey, selfId, selfName, "phone"));
        save();
    }
    synchronized KList list() { return KList.parse(list.text()); }
    synchronized String text() { return list.text(); }

    /** Devices the last merge brought in without a confirm here (KList.arrivals); logged so they never join unseen. */
    List<Member> lastArrivals = new ArrayList<>();

    /** Merges a list heard from a Mac. Returns true when this phone's list changed. */
    synchronized boolean merge(KList o) { return merge(o, null); }
    synchronized boolean merge(KList o, String sender) {
        java.util.Set<String> before = new java.util.HashSet<>();
        for (Member m : list.live()) before.add(m.id);
        KList was = KList.parse(list.text());
        boolean changed = list.merge(o);
        lastArrivals = was == null ? new ArrayList<>() : KList.arrivals(was, list, sender, selfId);
        // A device removed elsewhere also loses its code pairing here.
        for (String id : before) if (list.member(id) == null) store.put("lt:" + id, null);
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
