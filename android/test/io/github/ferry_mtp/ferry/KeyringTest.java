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
        check(l.digest().equals("886c7a1dfc142058"), "list digest vector: " + l.digest() + "\n" + l.text());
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
            check(x.digest().equals("39991999f66a1a0e"), "conflict digest vector: " + x.digest());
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
        check(k2.merge(fromMac) && k2.secretsFor("mac-1").size() == 2 && k2.homeSecret("mac-1").length == 32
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
