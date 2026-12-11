package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.Set;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * SECURITY.md fix 4: names only sealed with the handshake's keys (docs/LINK-PROTOCOL.md, "Names"). Byte-identical to
 * Sources/LinkCore/LinkNames.swift. Pure: no Android calls, so the host test (NamesTest) runs it.
 */
final class LinkNames {
    private LinkNames() {}

    /** The clear "name" this phone sends; old Macs show it (it was already their default for a phone without a name). */
    static final String PHONE_PLACEHOLDER = "Android";
    static final int MAX_BYTES = 128;

    /** AES-256-GCM(HKDF(ikm, label), nonce = 12 zero bytes, aad = t): ciphertext ‖ tag. One message per key. */
    static byte[] seal(String name, byte[] ikm, byte[] t, String label) throws Exception {
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.ENCRYPT_MODE, new SecretKeySpec(LinkCrypto.hkdf(ikm, label), "AES"), new GCMParameterSpec(128, new byte[12]));
        c.updateAAD(t);
        return c.doFinal(clip(name).getBytes(StandardCharsets.UTF_8));
    }

    /** The name, or null when it doesn't open. */
    static String open(byte[] sealed, byte[] ikm, byte[] t, String label) {
        if (sealed == null || sealed.length < 16 || sealed.length > MAX_BYTES * 4 + 16) return null;
        try {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, new SecretKeySpec(LinkCrypto.hkdf(ikm, label), "AES"), new GCMParameterSpec(128, new byte[12]));
            c.updateAAD(t);
            String s = clip(new String(c.doFinal(sealed), StandardCharsets.UTF_8).trim());
            return s.isEmpty() ? null : s;
        } catch (Exception e) {
            return null;
        }
    }

    /** At most MAX_BYTES of UTF-8, cut between characters (code points). */
    static String clip(String s) {
        StringBuilder out = new StringBuilder();
        int bytes = 0;
        for (int i = 0; i < s.length(); ) {
            int cp = s.codePointAt(i);
            String ch = new String(Character.toChars(cp));
            int n = ch.getBytes(StandardCharsets.UTF_8).length;
            if (bytes + n > MAX_BYTES) break;
            out.append(ch); bytes += n; i += Character.charCount(cp);
        }
        return out.toString();
    }

    // ---- Bonjour: which Ferry Mac a discovered service is (the Mac's name is generic from 0.4.146: "Ferry-xxxx").

    static final int NOT_OURS = 0, OURS = 1, FAMILY = 2;

    /**
     * Decides from a resolved service. txtId: the TXT "id" (null if none). Matched by id; by name only when the service
     * has no id at all (a Mac too old to publish one) and the name is the saved one.
     * familyIds: ids of the other Macs of this phone's devices that it holds a secret for.
     */
    static int match(String serviceName, String txtId, String macId, String savedName, Set<String> familyIds) {
        if (txtId != null && !txtId.isEmpty()) {
            if (txtId.equals(macId)) return OURS;
            return familyIds.contains(txtId) ? FAMILY : NOT_OURS;
        }
        return serviceName != null && !serviceName.isEmpty() && serviceName.equals(savedName) ? OURS : NOT_OURS;
    }

    /** The TXT "id" from NsdServiceInfo.getAttributes(). */
    static String txtId(Map<String, byte[]> attrs) {
        byte[] v = attrs == null ? null : attrs.get("id");
        return v == null ? null : new String(v, StandardCharsets.UTF_8);
    }
}
