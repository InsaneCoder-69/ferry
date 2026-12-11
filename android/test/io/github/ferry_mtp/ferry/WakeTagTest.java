package io.github.ferry_mtp.ferry;

/** Same vectors as wakeTagTests() in Sources/ferry-harness (computed independently with Python's hmac). */
public class WakeTagTest {
    public static void main(String[] a) throws Exception {
        byte[] k = new byte[32];
        for (int i = 0; i < 32; i++) k[i] = (byte) (i + 1);
        long[] slots = {59000000L, 0L, -3L};
        String[] want = {"7e2db8b7faa0a055", "8610c13188de53ec", "a8e9ca89cf251d4a"};
        int bad = 0, n = 0;
        for (int i = 0; i < slots.length; i++) {
            n++; String got = WakeTag.tag(k, slots[i]);
            if (!got.equals(want[i])) { bad++; System.out.println("WakeTagTest FAIL slot " + slots[i] + " got " + got); }
        }
        long now = 59000000L * 30_000L + 5_000L;
        String t = WakeTag.tag(k, 59000000L);
        java.util.List<byte[]> ks = java.util.Collections.singletonList(k);
        Object[][] c = {
            {"tag parsed", "7e2db8b7faa0a055".equals(WakeTag.tagOf("ferry-wake " + t))},
            {"privnet tag parsed", t.equals(WakeTag.tagOf("ferry-wake privnet " + t))},
            {"bare wake has no tag", WakeTag.tagOf("ferry-wake") == null},
            {"bare privnet wake has no tag", WakeTag.tagOf("ferry-wake privnet") == null},
            {"current slot ok", WakeTag.ok(t, ks, now)},
            {"one minute later ok", WakeTag.ok(t, ks, now + 60_000)},
            {"two minutes later refused", !WakeTag.ok(t, ks, now + 120_000)},
            {"wrong secret refused", !WakeTag.ok(t, java.util.Collections.singletonList(new byte[32]), now)},
            {"null tag refused", !WakeTag.ok(null, ks, now)},
        };
        for (Object[] x : c) { n++; if (!(Boolean) x[1]) { bad++; System.out.println("WakeTagTest FAIL " + x[0]); } }
        if (bad > 0) { System.out.println("WakeTagTest: " + bad + " of " + n + " failed"); System.exit(1); }
        System.out.println("WakeTagTest: " + n + " checks passed (matches the Mac's vectors)");
    }
}
