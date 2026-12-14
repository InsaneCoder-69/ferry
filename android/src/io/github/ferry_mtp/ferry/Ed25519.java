package io.github.ferry_mtp.ferry;

import java.math.BigInteger;
import java.security.MessageDigest;
import java.util.Arrays;

/**
 * Ed25519 signatures (RFC 8032), for signed adds in the device keyring (Keyring.java). Plain Java on BigInteger, a
 * direct port of the RFC's section 6 reference code, because Android's own Ed25519 support depends on the version.
 * It is slow (a few milliseconds per signature) but only signs and checks keyring entries, and Keyring caches checks.
 * Not constant time: it only ever signs with a key derived for the keyring, on the phone itself, a handful of times.
 * Checked against the RFC's test vectors and the Mac's CryptoKit in Ed25519Test.java and ferry-harness.
 */
final class Ed25519 {
    private Ed25519() { }

    private static final BigInteger P = BigInteger.ONE.shiftLeft(255).subtract(BigInteger.valueOf(19));
    private static final BigInteger Q = BigInteger.ONE.shiftLeft(252).add(new BigInteger("27742317777372353535851937790883648493"));
    private static final BigInteger TWO = BigInteger.valueOf(2);
    private static final BigInteger D = BigInteger.valueOf(-121665).multiply(inv(BigInteger.valueOf(121666))).mod(P);
    private static final BigInteger SQRT_M1 = TWO.modPow(P.subtract(BigInteger.ONE).shiftRight(2), P);
    private static final BigInteger[] G;
    static {
        BigInteger gy = BigInteger.valueOf(4).multiply(inv(BigInteger.valueOf(5))).mod(P);
        BigInteger gx = recoverX(gy, 0);
        G = new BigInteger[]{gx, gy, BigInteger.ONE, gx.multiply(gy).mod(P)};
    }

    private static BigInteger inv(BigInteger x) { return x.modPow(P.subtract(TWO), P); }

    private static BigInteger[] add(BigInteger[] p, BigInteger[] q) {
        BigInteger a = p[1].subtract(p[0]).multiply(q[1].subtract(q[0])).mod(P);
        BigInteger b = p[1].add(p[0]).multiply(q[1].add(q[0])).mod(P);
        BigInteger c = TWO.multiply(p[3]).multiply(q[3]).multiply(D).mod(P);
        BigInteger d = TWO.multiply(p[2]).multiply(q[2]).mod(P);
        BigInteger e = b.subtract(a), f = d.subtract(c), g = d.add(c), h = b.add(a);
        return new BigInteger[]{e.multiply(f).mod(P), g.multiply(h).mod(P), f.multiply(g).mod(P), e.multiply(h).mod(P)};
    }

    private static BigInteger[] mul(BigInteger s, BigInteger[] p) {
        BigInteger[] q = {BigInteger.ZERO, BigInteger.ONE, BigInteger.ONE, BigInteger.ZERO};
        for (int i = 0; i < s.bitLength(); i++) {
            if (s.testBit(i)) q = add(q, p);
            p = add(p, p);
        }
        return q;
    }

    private static boolean equal(BigInteger[] p, BigInteger[] q) {
        return p[0].multiply(q[2]).subtract(q[0].multiply(p[2])).mod(P).signum() == 0
                && p[1].multiply(q[2]).subtract(q[1].multiply(p[2])).mod(P).signum() == 0;
    }

    private static BigInteger recoverX(BigInteger y, int sign) {
        if (y.compareTo(P) >= 0) return null;
        BigInteger y2 = y.multiply(y);
        BigInteger x2 = y2.subtract(BigInteger.ONE).multiply(inv(D.multiply(y2).add(BigInteger.ONE))).mod(P);
        if (x2.signum() == 0) return sign == 1 ? null : BigInteger.ZERO;
        BigInteger x = x2.modPow(P.add(BigInteger.valueOf(3)).shiftRight(3), P);
        if (x.multiply(x).subtract(x2).mod(P).signum() != 0) x = x.multiply(SQRT_M1).mod(P);
        if (x.multiply(x).subtract(x2).mod(P).signum() != 0) return null;
        if ((x.testBit(0) ? 1 : 0) != sign) x = P.subtract(x);
        return x;
    }

    private static BigInteger le(byte[] b, int off, int len) {
        byte[] be = new byte[len + 1];
        for (int i = 0; i < len; i++) be[len - i] = b[off + i];
        return new BigInteger(be);
    }

    private static byte[] le32(BigInteger v) {
        byte[] out = new byte[32];
        byte[] be = v.toByteArray();
        for (int i = 0; i < 32 && i < be.length; i++) out[i] = be[be.length - 1 - i];
        return out;
    }

    private static byte[] compress(BigInteger[] p) {
        BigInteger zi = inv(p[2]);
        BigInteger x = p[0].multiply(zi).mod(P), y = p[1].multiply(zi).mod(P);
        byte[] out = le32(y);
        if (x.testBit(0)) out[31] |= (byte) 0x80;
        return out;
    }

    private static BigInteger[] decompress(byte[] s) {
        if (s.length != 32) return null;
        BigInteger y = le(s, 0, 32);
        int sign = y.testBit(255) ? 1 : 0;
        y = y.clearBit(255);
        BigInteger x = recoverX(y, sign);
        if (x == null) return null;
        return new BigInteger[]{x, y, BigInteger.ONE, x.multiply(y).mod(P)};
    }

    private static byte[] sha512(byte[]... parts) {
        try {
            MessageDigest md = MessageDigest.getInstance("SHA-512");
            for (byte[] p : parts) md.update(p);
            return md.digest();
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    private static BigInteger sha512ModQ(byte[]... parts) { return le(sha512(parts), 0, 64).mod(Q); }

    private static BigInteger expand(byte[] seed) {
        byte[] h = sha512(seed);
        BigInteger a = le(h, 0, 32);
        a = a.and(BigInteger.ONE.shiftLeft(254).subtract(BigInteger.valueOf(8))).setBit(254);
        return a;
    }

    /** The public key (32 bytes) for a 32-byte private seed. */
    static byte[] publicKey(byte[] seed) {
        if (seed.length != 32) throw new IllegalArgumentException("seed must be 32 bytes");
        return compress(mul(expand(seed), G));
    }

    /** A signature (64 bytes) of msg with the 32-byte private seed. Deterministic, as RFC 8032 says. */
    static byte[] sign(byte[] seed, byte[] msg) {
        if (seed.length != 32) throw new IllegalArgumentException("seed must be 32 bytes");
        byte[] h = sha512(seed);
        BigInteger a = expand(seed);
        byte[] pub = compress(mul(a, G));
        BigInteger r = sha512ModQ(Arrays.copyOfRange(h, 32, 64), msg);
        byte[] rs = compress(mul(r, G));
        BigInteger k = sha512ModQ(rs, pub, msg);
        BigInteger s = r.add(k.multiply(a)).mod(Q);
        byte[] out = new byte[64];
        System.arraycopy(rs, 0, out, 0, 32);
        System.arraycopy(le32(s), 0, out, 32, 32);
        return out;
    }

    /** True when sig is a valid signature of msg by the 32-byte public key. */
    static boolean verify(byte[] pub, byte[] msg, byte[] sig) {
        if (pub == null || sig == null || pub.length != 32 || sig.length != 64) return false;
        BigInteger[] a = decompress(pub);
        if (a == null) return false;
        byte[] rs = Arrays.copyOfRange(sig, 0, 32);
        BigInteger[] r = decompress(rs);
        if (r == null) return false;
        BigInteger s = le(sig, 32, 32);
        if (s.compareTo(Q) >= 0) return false;
        BigInteger k = sha512ModQ(rs, pub, msg);
        return equal(mul(s, G), add(r, mul(k, a)));
    }
}
