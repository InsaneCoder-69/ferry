package io.github.ferry_mtp.ferry;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.UUID;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * The Mac's Bluetooth LE beacon token (ecosystem plan steps 0–1). Plain Java, no android.* imports, so
 * android/test/MacTokenTest.java can check it on the build machine against the same vector as the Mac's harness.
 *
 * The token is the Mac's whole advertised service UUID: 7A1F0002 followed by the first 12 bytes of
 * HMAC-SHA256(LT, "ferry-mac-adv" ‖ u64be(slot)), slot = unix seconds / 900. Must match MacBeaconToken in
 * Sources/LinkCore/Crypto.swift byte for byte.
 */
final class MacToken {
    static final long SLOT_SECONDS = 900;
    private static final byte[] PREFIX = {0x7A, 0x1F, 0x00, 0x02};

    private MacToken() {}

    static long slot(long unixMillis) { return Math.floorDiv(unixMillis / 1000, SLOT_SECONDS); }

    static UUID uuid(byte[] secret, long slot) {
        try {
            Mac h = Mac.getInstance("HmacSHA256");
            h.init(new SecretKeySpec(secret, "HmacSHA256"));
            h.update("ferry-mac-adv".getBytes(StandardCharsets.UTF_8));
            h.update(ByteBuffer.allocate(8).putLong(slot).array());
            byte[] mac = h.doFinal();
            ByteBuffer b = ByteBuffer.allocate(16).put(PREFIX).put(mac, 0, 12);
            b.flip();
            return new UUID(b.getLong(), b.getLong());
        } catch (Exception e) {
            throw new IllegalStateException(e);
        }
    }
}
