package io.github.ferry_mtp.ferry;

import java.util.Arrays;

/**
 * Relay room id and auth token (P3.2; see docs/LINK-PROTOCOL.md, "Relay auth"). Same derivation as
 * Sources/LinkCore/RelayToken.swift: the link's HKDF (salt "ferrylink-v1") over the pairing secret LT, one label each.
 */
final class RelayToken {
    private RelayToken() {}

    /** First 16 bytes of HKDF(LT, "ferry-relay-room"), lowercase hex (32 characters). */
    static String roomId(byte[] secret) throws Exception {
        return hex(Arrays.copyOf(LinkCrypto.hkdf(secret, "ferry-relay-room"), 16));
    }

    /** HKDF(LT, "ferry-relay-auth"), 32 bytes; the same token for both sides of a pair. */
    static byte[] authToken(byte[] secret) throws Exception {
        return LinkCrypto.hkdf(secret, "ferry-relay-auth");
    }

    /** The token as sent in the {@code Authorization: Bearer} header, lowercase hex (64 characters). */
    static String authHeader(byte[] secret) throws Exception {
        return hex(authToken(secret));
    }

    static String hex(byte[] b) {
        StringBuilder s = new StringBuilder(b.length * 2);
        for (byte x : b) s.append(String.format("%02x", x & 0xff));
        return s.toString();
    }
}
