package io.github.ferry_mtp.ferry;

import java.util.ArrayList;
import java.util.List;

/** Host-side check of BatteryGap (run by build.sh, not packed). The timeline below is the same one ferry-harness feeds
 *  to the Mac's HeldBack (HeldBackTests.swift): what the phone sends, and so when the Mac holds requests. */
public final class BatteryGapTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("BatteryGapTest FAIL " + what); } }

    /** The 12-13 13:10-13:13 gap, as the phone saw it: seconds from the session start → allowed? */
    static final int[][] SEEN = {{0, 0}, {10, 0}, {20, 0}, {30, 0}, {60, 0}, {90, 0}, {120, 0}, {150, 1}, {160, 1}};
    /** What goes to the Mac (seconds, allowed, flipped): the session's first check and the change only. */
    static final int[][] SENT = {{0, 0, 1}, {150, 1, 0}};

    public static void main(String[] a) {
        check(BatteryGap.flipped(true, false) && !BatteryGap.flipped(true, true) && !BatteryGap.flipped(false, false), "flip = was allowed, optimised now");

        check(BatteryGap.recheckMs(0) == 10_000 && BatteryGap.recheckMs(119_999) == 10_000, "first 2 min: every 10 s");
        check(BatteryGap.recheckMs(120_000) == 30_000 && BatteryGap.recheckMs(899_999) == 30_000, "then every 30 s");
        check(BatteryGap.recheckMs(900_000) == -1, "stops after 15 min");

        Boolean last = null; List<int[]> sent = new ArrayList<>();
        for (int[] s : SEEN) {
            boolean allowed = s[1] == 1;
            if (BatteryGap.tellMac(last, allowed)) { sent.add(new int[]{s[0], s[1], BatteryGap.flipped(true, allowed) ? 1 : 0}); last = allowed; }
        }
        check(sent.size() == SENT.length, "messages to the Mac: " + sent.size());
        for (int i = 0; i < Math.min(sent.size(), SENT.length); i++)
            check(java.util.Arrays.equals(sent.get(i), SENT[i]), "message " + i + ": " + java.util.Arrays.toString(sent.get(i)));

        check(BatteryGap.restoreBlocker(true, true, true, true, true, false, 1_000_000, 0).isEmpty(), "unlocked, control on: open the prompt now");
        check(BatteryGap.restoreBlocker(false, true, true, true, true, false, 1_000_000, 0).equals("not flipped"), "not flipped");
        check(BatteryGap.restoreBlocker(true, false, true, true, true, false, 1_000_000, 0).startsWith("control switch off"), "no helper to press Allow");
        check(BatteryGap.restoreBlocker(true, true, false, true, true, false, 1_000_000, 0).equals("auto-answer off"), "auto-answer off");
        check(BatteryGap.restoreBlocker(true, true, true, false, true, false, 1_000_000, 0).equals("phone locked"), "locked");
        check(BatteryGap.restoreBlocker(true, true, true, true, false, false, 1_000_000, 0).equals("phone locked"), "screen off");
        check(BatteryGap.restoreBlocker(true, true, true, true, true, true, 1_000_000, 0).equals("in a call"), "call");
        check(BatteryGap.restoreBlocker(true, true, true, true, true, false, 59_999, 1).equals("asked under a minute ago"), "a minute apart");
        check(BatteryGap.restoreBlocker(true, true, true, true, true, false, 60_000, 2).isEmpty(), "third try allowed");
        check(BatteryGap.restoreBlocker(true, true, true, true, true, false, 60_000, 3).equals("asked 3 times already"), "at most 3");

        System.out.println("BatteryGapTest: " + (n - failed) + " checks passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
