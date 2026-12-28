package io.github.ferry_mtp.ferry;

/** Host-side check of CableWatch (run by build.sh, not packed). */
public final class CableWatchTest {
    private static int n, failed;
    private static void check(boolean ok, String what) {
        n++;
        if (!ok) { failed++; System.out.println("CableWatchTest FAIL " + what); }
    }

    public static void main(String[] a) {
        // Normal case (no local pause): Mac silent for > 3 s drops immediately.
        check(!CableWatch.shouldDrop(true, true, 5_000, 2_000, 0), "exactly 3 s silent: keep");
        check(CableWatch.shouldDrop(true, true, 5_001, 2_000, 0), ">3 s silent with no pause: drop");
        check(!CableWatch.shouldDrop(false, true, 50_000, 1_000, 0), "not on cable: ignore");
        check(!CableWatch.shouldDrop(true, false, 50_000, 1_000, 0), "slow-ping Mac: fast check ignores");

        // Local process freeze (e.g. 32 s late): do NOT drop immediately on wake.
        long wake = 40_000;
        long grace = CableWatch.nextGraceUntil(0, wake, 32_300);
        check(grace == wake + CableWatch.GRACE_MS, "32 s pause sets grace window");
        check(!CableWatch.shouldDrop(true, true, wake, 6_000, grace), "right after unfreeze: do not blame Mac");
        check(!CableWatch.shouldDrop(true, true, wake + 3_499, 6_000, grace), "inside grace window: still wait");
        // If Mac pings drained during grace, lastRx advances and cable stays up.
        check(!CableWatch.shouldDrop(true, true, wake + 3_500, wake + 3_000, grace), "Mac answered during grace: stay up");
        // If Mac genuinely went dead while we were frozen, drop once grace expires.
        check(CableWatch.shouldDrop(true, true, wake + 3_500, 6_000, grace), "Mac still silent after grace: drop");

        // Small scheduling jitter (< 2 s) must not extend grace.
        check(CableWatch.nextGraceUntil(10_000, 12_000, 500) == 10_000, "small jitter leaves grace unchanged");
        // Overlapping pause never shortens an existing grace window.
        check(CableWatch.nextGraceUntil(50_000, 48_000, 2_500) == 51_500, "later pause extends grace");
        check(CableWatch.nextGraceUntil(55_000, 48_000, 2_500) == 55_000, "earlier pause never shortens grace");

        // Slow-ping 35 s fallback also honors freeze grace.
        check(!CableWatch.shouldDropSlow(true, wake, 1_000, grace), "35 s fallback waits out freeze grace");
        check(CableWatch.shouldDropSlow(true, wake + CableWatch.GRACE_MS, 1_000, grace), "35 s fallback drops after grace");
        check(!CableWatch.shouldDropSlow(true, wake + CableWatch.GRACE_MS, wake + 1_000, grace), "35 s fallback keeps live Mac");
        check(!CableWatch.shouldDropSlow(false, 90_000, 1_000, 0), "slow fallback ignores non-USB");

        System.out.println("CableWatchTest: " + n + " checks, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
