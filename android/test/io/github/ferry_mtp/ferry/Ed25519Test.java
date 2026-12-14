package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.Signature;
import java.security.spec.EdECPrivateKeySpec;
import java.security.spec.NamedParameterSpec;
import java.util.Random;

/**
 * Host-side check (run by build.sh, never packed): the phone's own Ed25519 (signed adds in the keyring) gives the
 * RFC 8032 test vectors, agrees with the JDK's Ed25519 on random keys and messages, and refuses tampered signatures.
 */
public final class Ed25519Test {
    static int bad = 0, ok = 0;
    static void check(boolean c, String what) { if (c) ok++; else { bad++; System.err.println("Ed25519Test FAIL: " + what); } }

    static void vector(String seed, String pub, String msg, String sig) {
        byte[] s = LinkCrypto.hex(seed), p = LinkCrypto.hex(pub), m = LinkCrypto.hex(msg), g = LinkCrypto.hex(sig);
        check(java.util.Arrays.equals(Ed25519.publicKey(s), p), "RFC 8032 public key " + pub.substring(0, 8));
        check(java.util.Arrays.equals(Ed25519.sign(s, m), g), "RFC 8032 signature " + sig.substring(0, 8));
        check(Ed25519.verify(p, m, g), "RFC 8032 signature checks " + sig.substring(0, 8));
    }

    public static void main(String[] a) throws Exception {
        // RFC 8032 section 7.1, tests 1 to 3.
        vector("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
               "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "",
               "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b");
        vector("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
               "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72",
               "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00");
        vector("c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
               "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025", "af82",
               "6291d657deec24024827e69c3abe01a30ce548a284743a445e3680d7db5ac3ac18ff9b538d16f290ae67f760984dc6594a7c15e9716ed28dc027beceea1ec40a");

        // Against the JDK's own Ed25519 (the build machine's Java has it; Android's may not, hence this class).
        Random r = new Random(7);
        boolean jdk = true;
        try { KeyFactory.getInstance("Ed25519"); } catch (Exception e) { jdk = false; }
        if (jdk) {
            for (int i = 0; i < 20; i++) {
                byte[] seed = new byte[32], msg = new byte[r.nextInt(200)];
                r.nextBytes(seed); r.nextBytes(msg);
                Signature js = Signature.getInstance("Ed25519");
                js.initSign(KeyFactory.getInstance("Ed25519").generatePrivate(new EdECPrivateKeySpec(NamedParameterSpec.ED25519, seed)));
                js.update(msg);
                byte[] want = js.sign();
                byte[] got = Ed25519.sign(seed, msg);
                check(java.util.Arrays.equals(want, got), "same signature as the JDK, key " + i);
                check(Ed25519.verify(Ed25519.publicKey(seed), msg, want), "the JDK's signature checks, key " + i);
            }
        } else System.out.println("Ed25519Test: this Java has no Ed25519; only the RFC vectors were checked");

        // Refusals.
        byte[] seed = LinkCrypto.hex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60");
        byte[] pub = Ed25519.publicKey(seed), msg = "ferry-keyring add".getBytes(StandardCharsets.UTF_8);
        byte[] sig = Ed25519.sign(seed, msg);
        check(Ed25519.verify(pub, msg, sig), "own signature checks");
        for (int i : new int[]{0, 31, 32, 63}) {
            byte[] t = sig.clone(); t[i] ^= 1;
            check(!Ed25519.verify(pub, msg, t), "a signature with byte " + i + " changed is refused");
        }
        byte[] m2 = msg.clone(); m2[0] ^= 1;
        check(!Ed25519.verify(pub, m2, sig), "another message is refused");
        byte[] other = Ed25519.publicKey(LinkCrypto.hex("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb"));
        check(!Ed25519.verify(other, msg, sig), "another key is refused");
        byte[] bigS = sig.clone(); for (int i = 32; i < 64; i++) bigS[i] = (byte) 0xff;
        check(!Ed25519.verify(pub, msg, bigS), "S at or above the group order is refused");
        check(!Ed25519.verify(pub, msg, new byte[63]) && !Ed25519.verify(new byte[31], msg, sig), "wrong lengths are refused");

        System.out.println("Ed25519Test: " + ok + " checks passed" + (bad > 0 ? ", " + bad + " FAILED" : ""));
        if (bad > 0) System.exit(1);
    }
}
