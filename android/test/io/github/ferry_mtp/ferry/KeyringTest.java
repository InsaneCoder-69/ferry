package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.util.HashMap;
import java.util.Map;

/**
 * Host-side check (run by build.sh, never packed): the phone's keyring derives the same pair secret, join number,
 * commitment and list text as the Mac (same vectors as "keyring: ... vectors" in Sources/ferry-harness), merges converge,
 * and the identity survives a reload.
 */
public final class KeyringTest {
    static int bad = 0, ok = 0;
    static void check(boolean c, String what) { if (c) ok++; else { bad++; System.err.println("KeyringTest FAIL: " + what); } }

    static Keyring.Store mem(Map<String, String> m) {
        return new Keyring.Store() {
            public String get(String k) { return m.get(k); }
            public void put(String k, String v) { if (v == null) m.remove(k); else m.put(k, v); }
        };
    }

    static byte[] seed(int n) { byte[] b = new byte[32]; java.util.Arrays.fill(b, (byte) n); return b; }
    static byte[] key(int n) { byte[] b = new byte[32]; b[0] = (byte) n; b[31] = 0x40; return b; }
    static void sign(Keyring.KList l, Keyring.Member signer, byte[] seed, Keyring.Member m) {
        l.addSig(m.fp(), signer.fp(), java.util.Base64.getEncoder().encodeToString(Ed25519.sign(seed, m.payload())));
    }
    static Keyring.KList listOf(Keyring.Member... ms) { Keyring.KList l = new Keyring.KList(); for (Keyring.Member m : ms) l.add(m); return l; }
    static final String SIGNED_DIGEST = "e55a03f4f1ebde34", ALICE_SIGN_PUB = "124a01ed556afc791383074eec6422defe1e213dec6741663a34a2b3d4344e51";

    public static void main(String[] a) throws Exception {
        // RFC 7748 section 6.1 keys.
        byte[] alicePriv = LinkCrypto.hex("77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a");
        byte[] alicePub = LinkCrypto.hex("8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a");
        byte[] bobPriv = LinkCrypto.hex("5dab087e624a8a4b79e17f8b83800ee66f3bb1292618b6fd1c2f8b27ff88e0eb");
        byte[] bobPub = LinkCrypto.hex("de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f");
        KeyPair alice = new KeyPair(null, Keyring.privateFromRaw(alicePriv)), bob = new KeyPair(null, Keyring.privateFromRaw(bobPriv));
        check(Keyring.hex(LinkCrypto.dh(alice, bobPub)).equals("4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742"), "X25519 matches RFC 7748");
        byte[] ab = Keyring.pairSecret(alice, alicePub, bobPub), ba = Keyring.pairSecret(bob, bobPub, alicePub);
        check(java.util.Arrays.equals(ab, ba), "both sides derive the same pair secret");
        check(Keyring.hex(ab).equals("ca5d4cd253d8b7b0619f25280d81a1f368cad2197a3a3b82714fb05765c8ef6d"), "pair secret vector: " + Keyring.hex(ab));
        byte[] dh = new byte[32]; for (int i = 0; i < 32; i++) dh[i] = (byte) i;
        String sas = new String(Keyring.joinKeys(dh, "hello".getBytes(StandardCharsets.UTF_8))[2], StandardCharsets.US_ASCII);
        check(sas.equals("670947"), "SAS vector: " + sas);
        byte[] ones = new byte[32], twos = new byte[32]; java.util.Arrays.fill(ones, (byte) 1); java.util.Arrays.fill(twos, (byte) 2);
        check(Keyring.hex(Keyring.commit(ones, twos)).equals("d45dc8e763fdb1b998251d8f2fd19b37de0f9b60de454a6f2818e80b09605b1b"), "commit vector: " + Keyring.hex(Keyring.commit(ones, twos)));

        Keyring.KList l = new Keyring.KList();
        l.add(new Keyring.Member(alicePub, "mac-1", "MacBook Air", "mac"));
        l.add(new Keyring.Member(bobPub, "phone-1", "realme RMX3853", "phone"));
        for (Keyring.Member m : l.live()) if (m.id.equals("phone-1")) l.removed.add(m.fp());
        check(l.version() == 3 && l.live().size() == 1 && l.isRemoved("phone-1"), "version counts adds and removals");
        check(Keyring.KList.parse(l.text()).text().equals(l.text()), "text round trip");
        check(l.digest().equals("4a3494f9b5578d88"), "list digest vector: " + l.digest() + "\n" + l.text());
        check(Keyring.KList.parse("ferry-keyring 1\nm zz") == null && Keyring.KList.parse("nope") == null, "bad text refused");
        check(!l.add(new Keyring.Member(bobPub, "phone-1", "x", "phone")), "a removed key can't come back");

        // Trust gap (review): a known key can't be given another id or kind; arrivals are reported. Same vectors as
        // "keyring: a key can't change hands; arrivals are reported" in ferry-harness.
        {
            byte[] k3 = new byte[32]; k3[0] = 9;     // X25519 base point: any 32 bytes are a key for the list's purposes
            Keyring.KList mac = new Keyring.KList();
            mac.add(new Keyring.Member(alicePub, "mac-1", "MacBook Air", "mac"));
            mac.add(new Keyring.Member(bobPub, "phone-1", "Pixel", "phone"));
            Keyring.KList evil = Keyring.KList.parse(mac.text());
            evil.members.put(new Keyring.Member(bobPub, "mac-2", "Pixel", "mac").fp(), new Keyring.Member(bobPub, "mac-2", "Pixel", "mac"));
            Keyring.KList x = Keyring.KList.parse(mac.text()); x.merge(evil);
            Keyring.KList y = Keyring.KList.parse(evil.text()); y.merge(mac);
            check(x.text().equals(y.text()), "conflicting lines: same list in either order");
            check(x.member("phone-1") == null && x.member("mac-2") == null && x.removed.contains(new Keyring.Member(bobPub, "", "", "").fp()), "the key whose id or kind was changed is removed");
            check(x.digest().equals("abc59cb0ef82478d"), "conflict digest vector: " + x.digest());
            Keyring.KList renamed = Keyring.KList.parse(mac.text()); renamed.add(new Keyring.Member(bobPub, "phone-1", "Pixel 9", "phone"));
            Keyring.KList r = Keyring.KList.parse(mac.text()); r.merge(renamed);
            check(r.member("phone-1") != null && r.member("phone-1").name.equals("Pixel 9"), "renaming still works");

            Keyring.KList before = Keyring.KList.parse(mac.text());
            Keyring.KList after = Keyring.KList.parse(mac.text());
            after.add(new Keyring.Member(k3, "mac-9", "Stranger Mac", "mac"));
            check(Keyring.KList.arrivals(before, after, "phone-1", "mac-1").size() == 1
                    && Keyring.KList.arrivals(before, after, "phone-1", "mac-1").get(0).id.equals("mac-9"), "a device in a phone's list is reported");
            check(Keyring.KList.arrivals(before, after, "mac-9", "mac-1").isEmpty(), "the sender vouching for itself is not");
            Keyring.KList justMe = new Keyring.KList(); justMe.add(new Keyring.Member(alicePub, "mac-1", "MacBook Air", "mac"));
            check(Keyring.KList.arrivals(justMe, after, "x", "mac-1").isEmpty(), "a device that just joined isn't told about each member");
            check(Keyring.KList.arrivals(before, before, "x", "mac-1").isEmpty(), "nothing new: nothing reported");
        }


        // Signed adds (SECURITY.md section 7): a device trusts itself, then each device signed by one it trusts. Same
        // rules as "keyring: signed adds" in ferry-harness, and the same vector list.
        {
            byte[] sa = seed(1), sb = seed(2), se = seed(3);
            Keyring.Member ma = new Keyring.Member(key(11), "mac-a", "Mac A", "mac", Ed25519.publicKey(sa));
            Keyring.Member b = new Keyring.Member(key(12), "mac-b", "Mac B", "mac", Ed25519.publicKey(sb));
            Keyring.Member e = new Keyring.Member(key(13), "mac-e", "Stranger", "mac", Ed25519.publicKey(se));
            Map<String, String> pp = new HashMap<>();
            Keyring ph = new Keyring(mem(pp), "phone-s", "Pixel S");
            Keyring.Member p = ph.list().member("phone-s");
            check(p != null && p.skey.length == 32 && java.util.Arrays.equals(p.skey, ph.signPublicKey()), "the phone lists its signing key");

            // Mac A's list after the phone joined it: A signed the phone.
            Keyring.KList la = new Keyring.KList();
            la.add(ma); la.add(p); sign(la, ma, sa, p);
            check(la.vouched(p.fp(), ma.fp()), "ma signature checks");
            ph.merge(Keyring.KList.parse(la.text()));
            check(ph.list().member("mac-a") == null && ph.secretsFor("mac-a").isEmpty(), "ma Mac the phone never confirmed isn't trusted");
            check(ph.vouch("mac-a") && ph.list().member("mac-a") != null && ph.secretsFor("mac-a").size() == 1, "after the join's number, the phone signs Mac A");
            check(!ph.vouch("mac-a"), "signing twice adds nothing");

            // A adds B (signed): trusted through A. Something adds E unsigned, or with ma bad signature: ignored.
            la.add(b); sign(la, ma, sa, b);
            Keyring.KList bad = Keyring.KList.parse(la.text());
            bad.add(e);
            ph.merge(Keyring.KList.parse(bad.text()), "mac-a");
            check(ph.list().member("mac-b") != null && ph.secretsFor("mac-b").size() == 1, "ma Mac signed by ma trusted Mac is trusted");
            check(ph.list().member("mac-e") == null && ph.secretsFor("mac-e").isEmpty() && ph.list().isRemoved("mac-e")
                    && !ph.list().isTombstoned("mac-e"), "an unsigned add is ignored (not removed: ma later signature can still count)");
            Keyring.KList forged = Keyring.KList.parse(bad.text());
            forged.addSig(e.fp(), b.fp(), java.util.Base64.getEncoder().encodeToString(Ed25519.sign(se, e.payload())));
            check(!forged.text().contains(e.fp() + " " + b.fp()), "ma signature made with another key is dropped");
            Keyring.Member eOther = new Keyring.Member(e.key, e.id, e.name, e.kind, Ed25519.publicKey(seed(4)));
            Keyring.KList swapped = Keyring.KList.parse(bad.text());
            swapped.addSig(e.fp(), ma.fp(), java.util.Base64.getEncoder().encodeToString(Ed25519.sign(sa, eOther.payload())));
            check(!swapped.vouched(e.fp(), ma.fp()), "ma signature over another signing key doesn't count");
            Keyring.KList skeyClash = Keyring.KList.parse(la.text()); skeyClash.merge(listOf(new Keyring.Member(b.key, b.id, b.name, b.kind, Ed25519.publicKey(seed(5)))));
            check(skeyClash.removed.contains(b.fp()), "ma known key given another signing key is removed");

            // A is removed: what only A signed stops counting (B), the phone's code pairing with B stays.
            pp.put("lt:mac-b", java.util.Base64.getEncoder().encodeToString(new byte[32]));
            Keyring.KList rmA = Keyring.KList.parse(la.text()); rmA.removed.add(ma.fp());
            ph.merge(rmA);
            check(ph.list().member("mac-a") == null && ph.list().member("mac-b") == null && ph.list().isTombstoned("mac-a")
                    && !ph.list().isTombstoned("mac-b"), "removing Mac A takes away what only it signed");
            check(pp.get("lt:mac-b") != null && ph.secretsFor("mac-b").size() == 1, "ma code pairing with Mac B is its own trust and stays");
            // Mac B's next list over its code pairing: the phone signs B, so B is trusted again on its own.
            ph.merge(Keyring.KList.parse(rmA.text()), "mac-b");
            check(ph.list().member("mac-b") != null && ph.secretsFor("mac-b").size() == 2, "ma code-paired Mac's own entry is signed by the phone");

            // Lists with signatures still converge.
            Keyring.KList u = Keyring.KList.parse(la.text()), v = Keyring.KList.parse(bad.text());
            u.merge(Keyring.KList.parse(rmA.text())); v.merge(Keyring.KList.parse(la.text())); v.merge(Keyring.KList.parse(rmA.text()));
            Keyring.KList w = Keyring.KList.parse(rmA.text()); w.merge(Keyring.KList.parse(bad.text()));
            check(v.text().equals(w.text()), "same list with signatures in any order");
            check(Keyring.KList.parse(la.text()).text().equals(la.text()), "signed list text round trip");
            Keyring.KList vec = listOf(ma, b); sign(vec, ma, sa, b); sign(vec, b, sb, ma);
            check(vec.digest().equals(SIGNED_DIGEST), "signed list vector: " + vec.digest() + "\n" + vec.text());
            if (System.getenv("KEYRING_PRINT_VECTOR") != null) System.out.println("VECTOR<<" + vec.text() + ">>VECTOR");

            // Before signed adds: ma phone with an old list trusts what it had, by signing it once.
            Map<String, String> po = new HashMap<>();
            Keyring fresh = new Keyring(mem(po), "phone-o", "Pixel O");
            Keyring.Member oldMac = new Keyring.Member(key(21), "mac-o", "Old Mac", "mac");
            String v1 = "ferry-keyring 1\n" + oldMac.base() + "\n" + new Keyring.Member(fresh.publicKey(), "phone-o", "Pixel O", "phone").base();
            po.put("kr_list", v1);
            Keyring migrated = new Keyring(mem(po), "phone-o", "Pixel O");
            check(migrated.list().member("mac-o") != null && migrated.secretsFor("mac-o").size() == 1 && migrated.text().startsWith("ferry-keyring 2")
                    && migrated.text().contains("\ns " + oldMac.fp() + " "), "an old list: what the phone had stays trusted, signed once");
            // That Mac updates and now lists its signing key: the phone signs its new line when the Mac itself sends it.
            Keyring.Member oldMacNow = new Keyring.Member(oldMac.key, oldMac.id, oldMac.name, oldMac.kind, Ed25519.publicKey(seed(6)));
            check(migrated.list().member("mac-o") != null, "before the update");
            Keyring.KList third = listOf(oldMacNow);
            Keyring migrated2 = new Keyring(mem(new HashMap<>(po)), "phone-o", "Pixel O");
            migrated2.merge(Keyring.KList.parse(third.text()), "mac-x");
            check(migrated2.list().member("mac-o") == null, "another device giving ma Mac its signing key doesn't make the phone sign it");
            migrated.merge(Keyring.KList.parse(third.text()), "mac-o");
            check(migrated.list().member("mac-o") != null && java.util.Arrays.equals(migrated.list().member("mac-o").skey, oldMacNow.skey),
                    "the Mac giving its own signing key: the phone signs the new line");

            // A Mac-made signature (ferry-harness prints it from CryptoKit; signatures are deterministic in BoringSSL).
            check(Keyring.hex(Ed25519.publicKey(Keyring.signSeed(alicePriv))).equals(ALICE_SIGN_PUB), "signing key vector: "
                    + Keyring.hex(Ed25519.publicKey(Keyring.signSeed(alicePriv))));
        }

        // A phone that was paired with a code before the keyring: identity made once, LT kept under its Mac.
        Map<String, String> prefs = new HashMap<>();
        prefs.put("lt", java.util.Base64.getEncoder().encodeToString(new byte[32])); prefs.put("macId", "mac-1");
        Keyring k1 = new Keyring(mem(prefs), "phone-9", "Pixel 9");
        Keyring k2 = new Keyring(mem(prefs), "phone-9", "Pixel 9");
        check(java.util.Arrays.equals(k1.publicKey(), k2.publicKey()), "identity survives a reload");
        check(prefs.get("lt:mac-1") != null && k2.secretsFor("mac-1").size() == 1, "the code pairing's LT is kept under its Mac");
        // The Mac's list arrives: the phone now also has the derived secret, LT first (the Mac prefers the LT).
        Keyring.KList fromMac = new Keyring.KList();
        fromMac.add(new Keyring.Member(alicePub, "mac-1", "MacBook Air", "mac"));
        check(!k2.merge(fromMac) || k2.secretsFor("mac-1").size() == 1, "a list from nowhere doesn't make its Mac trusted");
        check(k2.merge(fromMac, "mac-1") && k2.secretsFor("mac-1").size() == 2 && k2.homeSecret("mac-1").length == 32
                && java.util.Arrays.equals(k2.homeSecret("mac-1"), new byte[32]), "LT first, then the derived secret");
        // Mac-side derivation matches: alice (the Mac) with the phone's public key.
        byte[] macSide = Keyring.pairSecret(alice, alicePub, k2.publicKey());
        check(java.util.Arrays.equals(k2.secretsFor("mac-1").get(1), macSide), "phone and Mac derive the same secret");
        // Removal of the Mac reaches the phone: no secrets for it any more.
        Keyring.KList rm = Keyring.KList.parse(fromMac.text()); rm.removed.add(Keyring.fingerprint(alicePub));
        check(k2.merge(rm) && k2.secretsFor("mac-1").isEmpty(), "a removed Mac gets nothing");
        // Two orders of merging give the same list.
        Keyring.KList x = Keyring.KList.parse(k1.text()), y = Keyring.KList.parse(rm.text());
        x.merge(rm); y.merge(Keyring.KList.parse(k1.text()));
        check(x.text().equals(y.text()) && x.digest().equals(y.digest()), "merge order doesn't matter");

        // Removed, then paired again with a code: the code pairing works, and a new key joins the phone again.
        Map<String, String> p3 = new HashMap<>();
        Keyring k3 = new Keyring(mem(p3), "phone-3", "Pixel 3");
        byte[] oldKey = k3.publicKey();
        Keyring.KList gone = Keyring.KList.parse(k3.text()); gone.add(new Keyring.Member(alicePub, "mac-1", "MacBook Air", "mac"));
        gone.removed.add(Keyring.fingerprint(oldKey));
        k3.savePairing("mac-1", new byte[32]);
        check(k3.merge(gone) && k3.selfRemoved() && k3.secretsFor("mac-1").size() == 1, "a removed phone keeps only a fresh code pairing");
        k3.renew();
        k3.merge(Keyring.KList.parse(gone.text()), "mac-1");     // the next list from its code-paired Mac
        check(!k3.selfRemoved() && !java.util.Arrays.equals(oldKey, k3.publicKey()) && k3.list().member("phone-3") != null
                && k3.secretsFor("mac-1").size() == 2, "a new key makes it a member again");
        Keyring k3b = new Keyring(mem(p3), "phone-3", "Pixel 3");
        check(java.util.Arrays.equals(k3b.publicKey(), k3.publicKey()), "the new key is the one kept");
        // A Mac removed elsewhere loses its code pairing on this phone too.
        Keyring.KList macGone = k3.list(); macGone.removed.add(Keyring.fingerprint(alicePub));
        check(k3.merge(macGone) && p3.get("lt:mac-1") == null && k3.secretsFor("mac-1").isEmpty(), "removing a Mac drops its code pairing");

        if (bad > 0) System.exit(1);
        System.out.println("KeyringTest: " + ok + " checks passed (matches the Mac's vectors)");
    }
}
