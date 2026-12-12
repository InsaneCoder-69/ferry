package io.github.ferry_mtp.ferry;

/** Host-side check of NightCut (run by build.sh, not packed). */
public final class NightCutTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("NightCutTest FAIL " + what); } }
    static final long M = 60_000L, OFF = 30 * M;

    public static void main(String[] a) {
        check(NightCut.night(22) && NightCut.night(0) && NightCut.night(7), "22:00 to 07:59 is night");
        check(!NightCut.night(8) && !NightCut.night(21) && !NightCut.night(12), "08:00 to 21:59 is not");

        NightCut c = new NightCut();
        c.lost(1_000_000, 1, OFF, true);
        check(c.ended(1_000_000 + 45 * M), "45 min at 01:00, screen off: counts");
        long[] r = c.take();
        check(r != null && r[0] == 1_000_000 && r[1] == 45 && r[2] == 1, "report: start, 45 min, Doze");
        check(c.take() == null, "one report, then cleared");

        c.lost(0 + 1, 23, OFF, false); check(!c.ended(1 + 9 * M + 59_000) && c.take() == null, "under 10 min: ignored");
        c.lost(1, 23, OFF, false); check(c.ended(1 + 10 * M), "exactly 10 min counts");
        c.take();
        c.lost(1, 2, -1, false); check(!c.ended(1 + 60 * M), "screen on: ignored");
        c.lost(1, 2, 4 * M, false); check(!c.ended(1 + 60 * M), "screen off under 5 min (not idle): ignored");
        c.lost(1, 14, OFF, false); check(!c.ended(1 + 60 * M), "daytime: ignored");
        c.lost(1, 21, OFF, false); check(!c.ended(1 + 60 * M), "21:59 edge: ignored");
        c.lost(1, 22, OFF, false); check(c.ended(1 + 60 * M), "22:00 edge: counts");
        c.take();
        c.lost(1, 7, OFF, false); check(c.ended(1 + 60 * M), "07:xx edge: counts");
        c.take();
        c.lost(1, 8, OFF, false); check(!c.ended(1 + 60 * M), "08:00 edge: ignored");
        c.lost(1, 3, OFF, false); c.lost(5 * M, 3, OFF, true); c.ended(1 + 20 * M);
        r = c.take(); check(r != null && r[0] == 1 && r[1] == 20 && r[2] == 0, "a second loss mid-cut keeps the first start");
        check(!c.ended(100 * M), "nothing under way: no report");

        check(NightCut.family("realme").equals("oplus") && NightCut.family("OnePlus").equals("oplus") && NightCut.family("OPPO").equals("oplus"), "ColorOS makers");
        check(NightCut.family("Xiaomi").equals("xiaomi") && NightCut.family("POCO").equals("xiaomi"), "Xiaomi makers");
        check(NightCut.family("Google").equals("other") && NightCut.family(null).equals("other"), "others");
        check(NightCut.phoneLine("realme", 0, 58, 105).equals("Your phone turned off its network at night (from 00:58 for 105 min), so your Mac lost it. Turn off “Sleep standby optimisation” (Battery → More settings)."), NightCut.phoneLine("realme", 0, 58, 105));
        check(NightCut.phoneLine("Google", 23, 5, 12).startsWith("Your phone cut its network at night (from 23:05 for 12 min)"), "generic wording");
        check(NightCut.components("Samsung").length == 0 && NightCut.components("realme").length == 3, "intents by maker");

        System.out.println("NightCutTest: " + n + " checks, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
