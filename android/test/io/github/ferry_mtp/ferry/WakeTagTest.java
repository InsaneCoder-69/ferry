package io.github.ferry_mtp.ferry;

/** Same vectors as wakeTagTests() in Sources/ferry-harness (computed independently with Python's hmac). */
public class WakeTagTest {
    public static void main(String[] a) throws Exception {
        byte[] k = new byte[32];
        for (int i = 0; i < 32; i++) k[i] = (byte) (i + 1);
        byte[] na = new byte[8]; for (int i = 0; i < 8; i++) na[i] = (byte) (0xa0 + i);
        byte[] nz = new byte[8];
        int bad = 0, n = 0;
        Object[][] v = {
            {WakeTag.tag(k, false, 59000000L, na), "ea30156a978fe905"},
            {WakeTag.tag(k, true, 59000000L, na), "e784634e075885dd"},
            {WakeTag.tag(k, false, -3L, nz), "cbe4723f162d5bc2"},
        };
        for (Object[] x : v) { n++; if (!x[0].equals(x[1])) { bad++; System.out.println("WakeTagTest FAIL vector got " + x[0] + " want " + x[1]); } }
        long now = 59000000L * 30_000L + 5_000L;
        java.util.List<byte[]> ks = java.util.Collections.singletonList(k);
        WakeTag.Wake plain = WakeTag.parse("ferry-wake a0a1a2a3a4a5a6a7 ea30156a978fe905");
        WakeTag.Wake priv = WakeTag.parse("ferry-wake privnet a0a1a2a3a4a5a6a7 e784634e075885dd");
        WakeTag.Wake swapped = WakeTag.parse("ferry-wake privnet a0a1a2a3a4a5a6a7 ea30156a978fe905");
        Object[][] c = {
            {"plain parsed", plain != null && !plain.privnet && plain.nonceHex.equals("a0a1a2a3a4a5a6a7")},
            {"privnet parsed", priv != null && priv.privnet},
            {"bare wake: none", WakeTag.parse("ferry-wake") == null},
            {"bare privnet wake: none", WakeTag.parse("ferry-wake privnet") == null},
            {"v1 wake (tag only): none", WakeTag.parse("ferry-wake 7e2db8b7faa0a055") == null},
            {"plain verifies", WakeTag.ok(plain, ks, now)},
            {"privnet verifies", WakeTag.ok(priv, ks, now)},
            {"plain tag replayed as privnet refused", !WakeTag.ok(swapped, ks, now)},
            {"5 min later ok", WakeTag.ok(plain, ks, now + 300_000)},
            {"6 min later refused", !WakeTag.ok(plain, ks, now + 360_000)},
            {"wrong secret refused", !WakeTag.ok(plain, java.util.Collections.singletonList(new byte[32]), now)},
            {"null refused", !WakeTag.ok(null, ks, now)},
        };
        for (Object[] x : c) { n++; if (!(Boolean) x[1]) { bad++; System.out.println("WakeTagTest FAIL " + x[0]); } }
        if (bad > 0) { System.out.println("WakeTagTest: " + bad + " of " + n + " failed"); System.exit(1); }
        System.out.println("WakeTagTest: " + n + " checks passed (matches the Mac's vectors)");
    }
}
