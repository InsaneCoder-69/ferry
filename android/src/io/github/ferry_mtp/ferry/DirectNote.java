package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * P3.5: the candidate offer and answer, each ONE relay message of class 1, sealed on its own outside the session's
 * frame counter (a shed, dropped or reordered note loses only the direct attempt). Byte-compatible with
 * Sources/LinkCore/DirectNote.swift: version 1 ‖ kind (1 offer Mac→phone, 2 answer phone→Mac) ‖ nonce (12) ‖
 * AES-256-GCM(key, nonce, aad = the first 14 bytes, UTF-8 JSON) ‖ tag (16). Keys: HKDF(session ikm, "direct-note-m2p" /
 * "direct-note-p2m"), so a note from another session never opens. Plain java.* only.
 */
final class DirectNote {
    private DirectNote() {}
    static final byte VERSION = 1, OFFER = 1, ANSWER = 2;
    static final int MAX = 2048;
    private static final SecureRandom RND = new SecureRandom();

    /** {m2p, p2m} keys from the handshake's ikm. */
    static byte[][] keys(byte[] ikm) throws Exception {
        return new byte[][]{LinkCrypto.hkdf(ikm, "direct-note-m2p"), LinkCrypto.hkdf(ikm, "direct-note-p2m")};
    }

    static byte[] seal(byte[] plain, byte kind, byte[] key, byte[] nonce) throws Exception {
        if (nonce == null) { nonce = new byte[12]; RND.nextBytes(nonce); }
        if (nonce.length != 12 || 14 + plain.length + 16 > MAX) return null;
        byte[] head = new byte[14];
        head[0] = VERSION; head[1] = kind;
        System.arraycopy(nonce, 0, head, 2, 12);
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, nonce));
        c.updateAAD(head);
        return LinkCrypto.concat(head, c.doFinal(plain));
    }

    /** The JSON bytes, or null (wrong version or kind, bad size, or it doesn't open with this key). */
    static byte[] open(byte[] d, byte kind, byte[] key) {
        if (d == null || d.length < 30 || d.length > MAX || d[0] != VERSION || d[1] != kind) return null;
        try {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, new SecretKeySpec(key, "AES"), new GCMParameterSpec(128, Arrays.copyOfRange(d, 2, 14)));
            c.updateAAD(d, 0, 14);
            return c.doFinal(d, 14, d.length - 14);
        } catch (Exception e) { return null; }
    }

    /** The offer or answer JSON, keys sorted as the Mac writes them: {"c":[…],"n":"…"[,"re":"…"],"v":1}. */
    static byte[] json(DirectPath.Candidates c, byte[] re) {
        StringBuilder b = new StringBuilder("{\"c\":[");
        List<String> w = c.wireList();
        for (int i = 0; i < w.size(); i++) b.append(i == 0 ? "" : ",").append('"').append(w.get(i)).append('"');
        b.append("],\"n\":\"").append(RelayToken.hex(c.nonce)).append('"');
        if (re != null) b.append(",\"re\":\"").append(RelayToken.hex(re)).append('"');
        b.append(",\"v\":1}");
        return b.toString().getBytes(StandardCharsets.UTF_8);
    }

    /**
     * Parses an offer or answer: {Candidates, byte[] re (null in an offer)}, or null. A small strict reader for this
     * one shape (string, integer and string-array values; no escapes, which no valid field needs), so it runs on the
     * build machine's JVM without org.json.
     */
    static Object[] parse(byte[] json) {
        if (json == null || json.length > MAX) return null;
        String s = new String(json, StandardCharsets.UTF_8);
        int[] i = {0};
        Map<String, Object> o = new HashMap<>();
        try {
            expect(s, i, '{');
            if (peek(s, i) != '}') while (true) {
                String k = str(s, i);
                expect(s, i, ':');
                char c = peek(s, i);
                Object v;
                if (c == '"') v = str(s, i);
                else if (c == '[') {
                    List<String> l = new ArrayList<>();
                    expect(s, i, '[');
                    if (peek(s, i) != ']') while (true) { l.add(str(s, i)); if (peek(s, i) == ',') { i[0]++; continue; } break; }
                    expect(s, i, ']');
                    v = l;
                } else {
                    int st = i[0];
                    while (i[0] < s.length() && (Character.isDigit(s.charAt(i[0])) || s.charAt(i[0]) == '-')) i[0]++;
                    v = Long.parseLong(s.substring(st, i[0]));
                }
                o.put(k, v);
                if (peek(s, i) == ',') { i[0]++; continue; }
                break;
            }
            expect(s, i, '}');
            if (peek(s, i) != 0) return null;
        } catch (RuntimeException e) { return null; }
        if (!(o.get("v") instanceof Long) || !(o.get("n") instanceof String) || !(o.get("c") instanceof List)) return null;
        @SuppressWarnings("unchecked") List<String> c = (List<String>) o.get("c");
        DirectPath.Candidates cands = DirectPath.Candidates.parse((int) (long) (Long) o.get("v"), (String) o.get("n"), c);
        if (cands == null) return null;
        Object re = o.get("re");
        byte[] reb = re instanceof String && ((String) re).matches("[0-9a-f]{32}") ? LinkCrypto.hex((String) re) : null;
        return new Object[]{cands, reb};
    }

    private static char peek(String s, int[] i) {
        while (i[0] < s.length() && Character.isWhitespace(s.charAt(i[0]))) i[0]++;
        return i[0] < s.length() ? s.charAt(i[0]) : 0;
    }
    private static void expect(String s, int[] i, char c) { if (peek(s, i) != c) throw new IllegalArgumentException("json"); i[0]++; }
    private static String str(String s, int[] i) {
        expect(s, i, '"');
        int e = s.indexOf('"', i[0]);
        if (e < 0) throw new IllegalArgumentException("json");
        String v = s.substring(i[0], e);
        if (v.indexOf('\\') >= 0) throw new IllegalArgumentException("json escape");
        i[0] = e + 1;
        return v;
    }
}
