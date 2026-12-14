package io.github.ferry_mtp.ferry;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.KeyFactory;
import java.security.KeyPair;
import java.security.KeyPairGenerator;
import java.security.MessageDigest;
import java.security.PublicKey;
import java.security.spec.X509EncodedKeySpec;
import java.util.Arrays;
import javax.crypto.Cipher;
import javax.crypto.KeyAgreement;
import javax.crypto.Mac;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/** Key schedule and frame sealing for Ferry link v1 (docs/LINK-PROTOCOL.md). X25519 needs API 33+. */
final class LinkCrypto {
    static final byte[] SALT = "ferrylink-v1".getBytes(StandardCharsets.UTF_8);
    private static final byte[] X509_PREFIX = hex("302a300506032b656e032100");

    static byte[] hex(String s) {
        byte[] b = new byte[s.length() / 2];
        for (int i = 0; i < b.length; i++) b[i] = (byte) Integer.parseInt(s.substring(2 * i, 2 * i + 2), 16);
        return b;
    }

    static byte[] concat(byte[]... parts) {
        int n = 0; for (byte[] p : parts) n += p.length;
        byte[] out = new byte[n]; int o = 0;
        for (byte[] p : parts) { System.arraycopy(p, 0, out, o, p.length); o += p.length; }
        return out;
    }

    static byte[] hmac(byte[] key, byte[] data) throws Exception {
        Mac m = Mac.getInstance("HmacSHA256");
        m.init(new SecretKeySpec(key, "HmacSHA256"));
        return m.doFinal(data);
    }

    /** RFC 5869 HKDF-SHA256 with the protocol salt, 32-byte output. */
    static byte[] hkdf(byte[] ikm, String info) throws Exception {
        byte[] prk = hmac(SALT, ikm);
        return Arrays.copyOf(hmac(prk, concat(info.getBytes(StandardCharsets.UTF_8), new byte[]{1})), 32);
    }

    static byte[] auth(byte[] kAuth, String label, byte[] t) throws Exception {
        return hmac(kAuth, concat(label.getBytes(StandardCharsets.UTF_8), t));
    }

    static KeyPair newEphemeral() throws Exception {
        // Android's Conscrypt rejects NamedParameterSpec here (measured on Android 16); its XDH default is X25519.
        return KeyPairGenerator.getInstance("XDH").generateKeyPair();
    }

    static byte[] rawPublic(KeyPair kp) {
        byte[] enc = kp.getPublic().getEncoded();
        return Arrays.copyOfRange(enc, enc.length - 32, enc.length);
    }

    static byte[] dh(KeyPair own, byte[] peerRaw) throws Exception {
        PublicKey peer = KeyFactory.getInstance("XDH").generatePublic(new X509EncodedKeySpec(concat(X509_PREFIX, peerRaw)));
        KeyAgreement ka = KeyAgreement.getInstance("XDH");
        ka.init(own.getPrivate());
        ka.doPhase(peer, true);
        return ka.generateSecret();
    }

    /** Pair mode (EKE): XOR a public key with a pad from the code; the top bit, ignored by X25519, is randomized. */
    static byte[] mask(byte[] key, String code, String label) throws Exception {
        byte[] k = key.clone();
        k[31] |= (byte) (new java.security.SecureRandom().nextBoolean() ? 0x80 : 0);
        byte[] p = hkdf(code.getBytes(StandardCharsets.UTF_8), label);
        for (int i = 0; i < 32; i++) k[i] ^= p[i];
        return k;
    }

    static byte[] unmask(byte[] wire, String code, String label) throws Exception {
        byte[] p = hkdf(code.getBytes(StandardCharsets.UTF_8), label), k = new byte[32];
        for (int i = 0; i < 32; i++) k[i] = (byte) (wire[i] ^ p[i]);
        k[31] &= 0x7f;
        return k;
    }

    static boolean equal(byte[] a, byte[] b) { return MessageDigest.isEqual(a, b); }

    /** One direction of AES-256-GCM with a strict counter nonce. */
    static final class FrameCipher {
        private final SecretKeySpec key;
        private long counter = 0;
        FrameCipher(byte[] k) { key = new SecretKeySpec(k, "AES"); }

        private static byte[] nonce(long c) { return ByteBuffer.allocate(12).putInt(0).putLong(c).array(); }

        byte[] seal(byte[] plain) throws Exception {
            byte[] n = nonce(counter++);
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.ENCRYPT_MODE, key, new GCMParameterSpec(128, n));
            return concat(n, c.doFinal(plain));
        }

        byte[] open(byte[] body) throws Exception {
            if (body.length < 28) throw new Exception("short frame");
            byte[] n = Arrays.copyOf(body, 12);
            if (!Arrays.equals(n, nonce(counter))) throw new Exception("nonce out of order");
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128, n));
            byte[] d = c.doFinal(body, 12, body.length - 12);
            counter++;      // only once the frame proved genuine: a forged one with this number must not use it up
            return d;
        }
    }
}
