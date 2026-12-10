package io.github.ferry_mtp.ferry;

import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;
import java.util.UUID;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * The Bluetooth side channel's wire format (ecosystem plan step 2; docs/LINK-PROTOCOL.md, "Bluetooth side channel").
 * Plain Java, no android.* imports, so android/test/BleWireTest.java checks it on the build machine against the same
 * vector as ferry-harness. Must match BleWire/BleReassembler/BleSession in Sources/LinkCore/Ble.swift byte for byte.
 *
 * K = HKDF(LT, "ferry-ble-v1"); per connection both sides send a fresh 16-byte salt (hello) and the keys are
 * HKDF(K ‖ phoneSalt ‖ macSalt, "ferry-ble-p2m" / "ferry-ble-m2p"). Each JSON message (at most 4096 bytes) is sealed
 * whole with the link's FrameCipher (strict counter nonce: replays, gaps and reordering fail) and cut into packets:
 * 0x02 ‖ u16 total ‖ bytes, then 0x03 ‖ bytes. Hello: 0x01 ‖ version ‖ salt.
 */
final class BleWire {
    static final int VERSION = 1, MAX_MESSAGE = 4096, MAX_SEALED = MAX_MESSAGE + 28, SALT = 16;
    static final byte HELLO = 1, FIRST = 2, MORE = 3;

    private BleWire() {}

    static byte[] key(byte[] lt) throws Exception { return LinkCrypto.hkdf(lt, "ferry-ble-v1"); }

    static byte[] hello(byte[] salt) { return LinkCrypto.concat(new byte[]{HELLO, (byte) VERSION}, salt); }

    /** The peer's salt, or null. */
    static byte[] parseHello(byte[] p) {
        if (p == null || p.length != 2 + SALT || p[0] != HELLO || p[1] != VERSION) return null;
        return Arrays.copyOfRange(p, 2, p.length);
    }

    /** Cuts a sealed message into packets of at most size bytes (MTU − 3). */
    static java.util.List<byte[]> packets(byte[] s, int size) {
        size = Math.max(size, 20);
        java.util.List<byte[]> out = new java.util.ArrayList<>();
        int i = Math.min(s.length, size - 3);
        byte[] f = new byte[3 + i]; f[0] = FIRST; f[1] = (byte) (s.length >> 8); f[2] = (byte) s.length;
        System.arraycopy(s, 0, f, 3, i); out.add(f);
        while (i < s.length) {
            int n = Math.min(s.length - i, size - 1);
            byte[] p = new byte[1 + n]; p[0] = MORE; System.arraycopy(s, i, p, 1, n); out.add(p); i += n;
        }
        return out;
    }

    private static UUID uuid(byte[] b) { ByteBuffer x = ByteBuffer.wrap(b); return new UUID(x.getLong(), x.getLong()); }

    private static byte[] withPrefix(UUID token, int p3) {
        byte[] b = ByteBuffer.allocate(16).putLong(token.getMostSignificantBits()).putLong(token.getLeastSignificantBits()).array();
        b[3] = (byte) p3;
        return b;
    }

    /** Service (= the Mac beacon token), write characteristic (7A1F0003…) and notify characteristic (7A1F0004…). */
    static UUID[] uuids(byte[] lt, long slot) {
        UUID t = MacToken.uuid(lt, slot);
        return new UUID[]{t, uuid(withPrefix(t, 3)), uuid(withPrefix(t, 4))};
    }

    /** "The Mac has something for the phone": 7A1F0005 ‖ HMAC(LT, "ferry-mac-want" ‖ u64be(slot))[0..12]. */
    static UUID want(byte[] lt, long slot) {
        try {
            Mac h = Mac.getInstance("HmacSHA256");
            h.init(new SecretKeySpec(lt, "HmacSHA256"));
            h.update("ferry-mac-want".getBytes(StandardCharsets.UTF_8));
            h.update(ByteBuffer.allocate(8).putLong(slot).array());
            return uuid(ByteBuffer.allocate(16).put(new byte[]{0x7A, 0x1F, 0x00, 0x05}).put(h.doFinal(), 0, 12).array());
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    /** One connection's two directions (the phone's side: sends p2m, opens m2p). */
    static final class Session {
        private final LinkCrypto.FrameCipher tx, rx;
        Session(byte[] lt, byte[] phoneSalt, byte[] macSalt, boolean isMac) throws Exception {
            byte[] ikm = LinkCrypto.concat(key(lt), phoneSalt, macSalt);
            byte[] p2m = LinkCrypto.hkdf(ikm, "ferry-ble-p2m"), m2p = LinkCrypto.hkdf(ikm, "ferry-ble-m2p");
            tx = new LinkCrypto.FrameCipher(isMac ? m2p : p2m);
            rx = new LinkCrypto.FrameCipher(isMac ? p2m : m2p);
        }
        /** Null (refused) over MAX_MESSAGE. */
        byte[] seal(byte[] json) throws Exception { return json.length > MAX_MESSAGE ? null : tx.seal(json); }
        /** Throws on a replay, a gap, reordering, a wrong key or tampering. */
        byte[] open(byte[] sealed) throws Exception {
            byte[] d = rx.open(sealed);
            if (d.length > MAX_MESSAGE) throw new Exception("message over " + MAX_MESSAGE + " bytes");
            return d;
        }
    }

    /** Packets back into one sealed message. feed returns the message when complete, else null; refusals throw. */
    static final class Reassembler {
        private byte[] buf; private int have, want = -1;
        byte[] feed(byte[] p) throws Exception {
            if (p == null || p.length == 0) return null;
            if (p[0] == FIRST) {
                want = -1;
                if (p.length < 3) throw new Exception("short first packet");
                int total = (p[1] & 0xFF) << 8 | (p[2] & 0xFF);
                if (total > MAX_SEALED) throw new Exception(total + "-byte message (max " + MAX_SEALED + ")");
                if (total < 28) throw new Exception(total + "-byte message (too short)");
                buf = new byte[total]; have = 0; want = total;
                return add(p, 3);
            }
            if (p[0] == MORE) {
                if (want < 0) throw new Exception("continuation without a start");
                return add(p, 1);
            }
            throw new Exception("unknown packet " + p[0]);
        }
        private byte[] add(byte[] p, int off) throws Exception {
            int n = p.length - off;
            if (have + n > want) { want = -1; throw new Exception("longer than announced"); }
            System.arraycopy(p, off, buf, have, n); have += n;
            if (have < want) return null;
            want = -1;
            return buf;
        }
    }
}
