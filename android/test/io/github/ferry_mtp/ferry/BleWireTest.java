package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;

/**
 * Host-side check (run by build.sh, never packed): the phone's Bluetooth side channel matches the Mac byte for byte.
 * Same vector as "BLE side channel" in Sources/ferry-harness (keys from Python's hmac/hashlib, sealed frames from
 * CryptoKit), plus framing, the 4 KB cap and replay rejection.
 */
public final class BleWireTest {
    static int bad, n;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.err.println("BleWireTest FAIL: " + what); } }
    static String hex(byte[] b) { StringBuilder s = new StringBuilder(); for (byte x : b) s.append(String.format("%02x", x)); return s.toString(); }
    static byte[] range(int a, int b) { byte[] r = new byte[b - a]; for (int i = a; i < b; i++) r[i - a] = (byte) i; return r; }
    static byte[] utf8(String s) { return s.getBytes(StandardCharsets.UTF_8); }
    static boolean throwsOn(java.util.concurrent.Callable<?> c) { try { c.call(); return false; } catch (Exception e) { return true; } }

    public static void main(String[] a) throws Exception {
        byte[] lt = range(0, 32), ps = range(0x40, 0x50), ms = range(0x50, 0x60);
        check(hex(BleWire.key(lt)).equals("16f5c4122cbdbd245192ded1c4785fad755c63645f7051dc3e4d0dc7181e4b37"), "K");
        check(BleWire.want(lt, 1_984_000).toString().equals("7a1f0005-fc6e-6163-f04e-2d760b7048de"), "want token");
        java.util.UUID[] u = BleWire.uuids(lt, 1_984_000);
        check(u[0].toString().equals("7a1f0002-7dd6-9580-5896-e3bdc750d89c") && u[1].toString().equals("7a1f0003-7dd6-9580-5896-e3bdc750d89c")
                && u[2].toString().equals("7a1f0004-7dd6-9580-5896-e3bdc750d89c"), "service and characteristic UUIDs");
        BleWire.Session phone = new BleWire.Session(lt, ps, ms, false), mac = new BleWire.Session(lt, ps, ms, true);
        byte[] ring = phone.seal(utf8("{\"t\":\"ring\"}")), wake = mac.seal(utf8("{\"t\":\"wake\"}"));
        check(hex(ring).equals("00000000000000000000000098e0ba7999a374709b79c9a0b87a209f221851cfd86c5bbca9233910"), "phone's first frame " + hex(ring));
        check(hex(wake).equals("000000000000000000000000f93449acbdb5324eaee2ef61841983519726f734a948407e26a79839"), "Mac's first frame " + hex(wake));
        check(new String(mac.open(ring), StandardCharsets.UTF_8).equals("{\"t\":\"ring\"}"), "Mac opens");
        check(hex(BleWire.parseHello(BleWire.hello(ps))).equals(hex(ps)) && BleWire.hello(ps).length == 18, "hello");
        check(BleWire.parseHello(new byte[]{1, 2}) == null, "bad hello");

        // Framing over several MTUs, up to the 4 KB cap.
        for (int size : new int[]{20, 23, 182, 244, 509})
            for (int len : new int[]{0, 1, 17, 600, BleWire.MAX_MESSAGE}) {
                BleWire.Session p = new BleWire.Session(lt, ps, ms, false), m = new BleWire.Session(lt, ps, ms, true);
                byte[] msg = new byte[len]; new java.util.Random(len + size).nextBytes(msg);
                byte[] sealed = p.seal(msg), got = null;
                BleWire.Reassembler r = new BleWire.Reassembler();
                java.util.List<byte[]> pk = BleWire.packets(sealed, size);
                boolean fit = true;
                for (byte[] x : pk) { fit &= x.length <= size; byte[] o = r.feed(x); if (o != null) got = o; }
                check(fit && got != null && java.util.Arrays.equals(m.open(got), msg), len + " bytes over " + size);
            }
        check(new BleWire.Session(lt, ps, ms, false).seal(new byte[BleWire.MAX_MESSAGE + 1]) == null, "over 4 KB refused");
        BleWire.Reassembler r = new BleWire.Reassembler();
        check(throwsOn(() -> r.feed(new byte[]{2, 0x10, 0x1D, 0})), "4125 announced refused");
        check(throwsOn(() -> r.feed(new byte[]{3, 1})), "continuation without start refused");

        // Replays and other connections.
        BleWire.Session p = new BleWire.Session(lt, ps, ms, false), m = new BleWire.Session(lt, ps, ms, true);
        byte[] f0 = p.seal(utf8("{}")), f1 = p.seal(utf8("{}")), f2 = p.seal(utf8("{}"));
        m.open(f0);
        check(throwsOn(() -> m.open(f0)), "replay rejected");
        check(throwsOn(() -> m.open(f2)), "gap rejected");
        m.open(f1); m.open(f2);
        BleWire.Session other = new BleWire.Session(lt, ps, new byte[16], true);
        check(throwsOn(() -> other.open(f0)), "other connection rejected");
        // Bench 12-14: a frame that fails to open (forged, another connection's, tampered) must not use up the counter:
        // the real frame with that number still opens after it.
        BleWire.Session p5 = new BleWire.Session(lt, ps, ms, false), m5 = new BleWire.Session(lt, ps, ms, true);
        byte[] real = p5.seal(utf8("{\"t\":\"clip\"}")), forged = real.clone(); forged[forged.length - 1] ^= 1;
        check(throwsOn(() -> m5.open(forged)), "forged frame rejected");
        check(!throwsOn(() -> m5.open(real)), "the real frame still opens after a forged one with its number");
        check(throwsOn(() -> m5.open(f0)) && !throwsOn(() -> m5.open(p5.seal(utf8("{}")))), "another connection's frame changes nothing either");
        if (bad > 0) System.exit(1);
        System.out.println("BleWireTest: " + n + " checks passed (matches the Mac's vector)");
    }
}
