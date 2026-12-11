package io.github.ferry_mtp.ferry;

/** SECURITY.md fix 7: checks the tag on the Mac's UDP wake (see WakeTag.swift for the format). */
final class WakeTag {
    private WakeTag() {}

    static String tag(byte[] secret, long slot) throws Exception {
        byte[] m = new byte[10 + 8];
        System.arraycopy("ferry-wake".getBytes(java.nio.charset.StandardCharsets.UTF_8), 0, m, 0, 10);
        for (int i = 0; i < 8; i++) m[10 + i] = (byte) (slot >>> (56 - 8 * i));
        byte[] h = LinkCrypto.hmac(secret, m);
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < 8; i++) sb.append(String.format("%02x", h[i] & 0xff));
        return sb.toString();
    }

    /** The tag at the end of the datagram ("ferry-wake [privnet ]<16 hex>"), or null when there is none. */
    static String tagOf(String msg) {
        String[] p = msg.trim().split(" ");
        String t = p[p.length - 1];
        return t.length() == 16 && t.matches("[0-9a-f]{16}") ? t : null;
    }

    /** True when the tag verifies against any of the secrets within ±2 slots of now. */
    static boolean ok(String tag, java.util.List<byte[]> secrets, long nowMillis) {
        if (tag == null) return false;
        long s = Math.floorDiv(nowMillis / 1000, 30);
        for (byte[] k : secrets) for (long d = -2; d <= 2; d++) {
            try { if (java.security.MessageDigest.isEqual(tag.getBytes(), tag(k, s + d).getBytes())) return true; }
            catch (Exception ignored) { }
        }
        return false;
    }
}
