package io.github.ferry_mtp.ferry;

/** Host-side check of PrivNetRules (run by build.sh, not packed). */
public final class PrivNetRulesTest {
    private static int failed;
    private static void check(boolean ok, String what) { if (!ok) { failed++; System.out.println("FAIL " + what); } }

    public static void main(String[] a) {
        long t = 1_000_000;
        check(PrivNetRules.stopReason(t, t, false, false, 0) == null, "fresh: keep");
        check(PrivNetRules.stopReason(t + 119_999, t, false, false, 0) == null, "just under 2 min without word: keep");
        check("idle".equals(PrivNetRules.stopReason(t + 120_000, t, false, false, 0)), "2 min without word: idle");
        check("idle".equals(PrivNetRules.stopReason(t + 120_000, t, true, true, 0)), "idle even with a session (the Mac stopped asking)");
        check(PrivNetRules.stopReason(t + 9_999, t, true, false, t) == null, "the Mac's link just dropped: wait for it");
        check("mac_left".equals(PrivNetRules.stopReason(t + 10_000, t, true, false, t)), "gone 10 s: the Mac left");
        check(PrivNetRules.stopReason(t + 20_000, t, true, true, t) == null, "came back: keep");
        check(PrivNetRules.stopReason(t + 20_000, t, false, false, t) == null, "never had a session: only idle counts");

        check("no_channel".equals(PrivNetRules.failWhy(1, false)), "1");
        check("generic".equals(PrivNetRules.failWhy(2, false)), "2");
        check("incompatible".equals(PrivNetRules.failWhy(3, true)), "3 with the phone's own hotspot on");
        check("background".equals(PrivNetRules.failWhy(3, false)), "3 otherwise: not in the foreground");
        check("disallowed".equals(PrivNetRules.failWhy(4, false)), "4");
        check("generic".equals(PrivNetRules.failWhy(99, false)), "unknown");

        check("wpa2".equals(PrivNetRules.security(1)) && "wpa3-transition".equals(PrivNetRules.security(2)) && "wpa3".equals(PrivNetRules.security(3)), "security names");
        check("2.4".equals(PrivNetRules.band(1)) && "2.4+5".equals(PrivNetRules.band(3)) && "5+6".equals(PrivNetRules.band(6)) && "any".equals(PrivNetRules.band(0)), "bands");

        check("AndroidShare_1234".equals(PrivNetRules.ssidName("AndroidShare_1234".getBytes(java.nio.charset.StandardCharsets.UTF_8))), "plain name");
        check("Pat\u2019s".equals(PrivNetRules.ssidName("Pat\u2019s".getBytes(java.nio.charset.StandardCharsets.UTF_8))), "UTF-8 name");
        check(PrivNetRules.ssidName(new byte[]{(byte) 0xC3, (byte) 0x28}) == null, "not UTF-8: null");
        check(PrivNetRules.ssidName(new byte[0]) == null && PrivNetRules.ssidName(null) == null, "empty: null");

        check(PrivNetRules.joinable("A", "pw123456", "wpa2"), "wpa2 with a passphrase");
        check(!PrivNetRules.joinable("A", null, "wpa2") && !PrivNetRules.joinable("A", "", "wpa3"), "no passphrase");
        check(PrivNetRules.joinable("A", null, "open"), "open");
        check(!PrivNetRules.joinable(null, "pw", "wpa2"), "no name");
        check(!PrivNetRules.joinable("A", null, "owe"), "OWE: nothing a Mac can be told");

        check("ask".equals(PrivNetRules.notifRegain(false, false, false, true)), "notifications off the first time: ask once");
        check(!"ask".equals(PrivNetRules.notifRegain(true, true, false, true)), "off again after Ferry got it back: never again");
        check(!"ask".equals(PrivNetRules.notifRegain(true, false, false, true)), "asked once, still off: never again");
        check(!"ask".equals(PrivNetRules.notifRegain(false, false, true, true)), "refused: never again");
        check(!"ask".equals(PrivNetRules.notifRegain(false, false, false, false)), "no helper to press Allow: wait for Ferry's screen");
        check(PrivNetRules.stopIsForThisRound(42, 42), "stop for this round: stop");
        check(!PrivNetRules.stopIsForThisRound(41, 42), "late stop from the round before (Bluetooth): ignore");
        check(PrivNetRules.stopIsForThisRound(0, 42), "older Mac sends no rd: every stop counts");
        check(PrivNetRules.stopIsForThisRound(41, 0), "round started by an older Mac: every stop counts");
        if (failed > 0) { System.out.println("PrivNetRulesTest: " + failed + " failed"); System.exit(1); }
        System.out.println("PrivNetRulesTest: ok");
    }
}
