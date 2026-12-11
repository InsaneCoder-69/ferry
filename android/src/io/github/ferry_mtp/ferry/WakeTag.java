package io.github.ferry_mtp.ferry;

/** SECURITY.md fix 7 (v2): checks the nonce and tag on the Mac's UDP wake (format in WakeTag.swift). */
final class WakeTag {
    private WakeTag() {}
    static final int WINDOW = 10;          // slots of 30 s either side: clocks 5 min apart still work

    static final class Wake { boolean privnet; byte[] nonce; String nonceHex, tag; }

    static String tag(byte[] secret, boolean privnet, long slot, byte[] nonce) throws Exception {
        byte[] p = "ferry-wake2".getBytes(java.nio.charset.StandardCharsets.UTF_8);
        byte[] m = new byte[p.length + 1 + 8 + nonce.length];
        System.arraycopy(p, 0, m, 0, p.length);
        m[p.length] = (byte) (privnet ? 1 : 0);
        for (int i = 0; i < 8; i++) m[p.length + 1 + i] = (byte) (slot >>> (56 - 8 * i));
        System.arraycopy(nonce, 0, m, p.length + 9, nonce.length);
        byte[] h = LinkCrypto.hmac(secret, m);
        StringBuilder sb = new StringBuilder();
        for (int i = 0; i < 8; i++) sb.append(String.format("%02x", h[i] & 0xff));
        return sb.toString();
    }

    private static boolean hex16(String s) { return s.length() == 16 && s.matches("[0-9a-f]{16}"); }

    /** The nonce and tag of a v2 wake, or null for a bare or older one. */
    static Wake parse(String msg) {
        String[] p = msg.trim().split(" ");
        if (p.length < 3 || !p[0].equals("ferry-wake")) return null;
        int i = 1; Wake w = new Wake();
        if (p[1].equals("privnet")) { w.privnet = true; i = 2; }
        if (p.length != i + 2 || !hex16(p[i]) || !hex16(p[i + 1])) return null;
        w.nonceHex = p[i]; w.tag = p[i + 1];
        w.nonce = new byte[8];
        for (int k = 0; k < 8; k++) w.nonce[k] = (byte) Integer.parseInt(p[i].substring(2 * k, 2 * k + 2), 16);
        return w;
    }

    /** True when the tag verifies against any of the secrets within ±WINDOW slots of now. */
    static boolean ok(Wake w, java.util.List<byte[]> secrets, long nowMillis) {
        if (w == null) return false;
        long s = Math.floorDiv(nowMillis / 1000, 30);
        for (byte[] k : secrets) for (long d = -WINDOW; d <= WINDOW; d++) {
            try { if (java.security.MessageDigest.isEqual(w.tag.getBytes(), tag(k, w.privnet, s + d, w.nonce).getBytes())) return true; }
            catch (Exception ignored) { }
        }
        return false;
    }
}
