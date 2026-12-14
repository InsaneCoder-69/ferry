package io.github.ferry_mtp.ferry;

/** MacSide: the phone rings, controls and reads the Mac (the vectors match Sources/ferry-harness MacSideTests). */
public class MacSideTest {
    static int failed, n;
    static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("FAIL " + what); } }

    public static void main(String[] a) {
        check(MacSide.mediaCmdOk("play_pause") && MacSide.mediaCmdOk("next") && MacSide.mediaCmdOk("previous"), "the three commands");
        check(!MacSide.mediaCmdOk("volume_up") && !MacSide.mediaCmdOk("") && !MacSide.mediaCmdOk(null), "nothing else");
        check(MacSide.mediaResultText(true, "") == null, "no message when it worked");
        check(MacSide.mediaResultText(false, "nothing_else_playing").contains("Nothing else"), "the echo case is explained");
        check(MacSide.mediaResultText(false, "needs_accessibility").contains("Accessibility"), "the permission case is explained");
        check(MacSide.mediaResultText(false, "x") != null, "any other failure says something");

        check(MacSide.pct(54) == 54 && MacSide.pct(54.4) == 54 && MacSide.pct(54.6) == 55, "percent");
        check(MacSide.pct(-3) == 0 && MacSide.pct(140) == 100, "clamped");
        check(MacSide.pct(null) == -1 && MacSide.pct("54") == -1 && MacSide.pct(Double.NaN) == -1, "unknown stays hidden");
        check("Mac battery 54%".equals(MacSide.batteryLine(54, false)), "line");
        check("Mac battery 9%, charging".equals(MacSide.batteryLine(9, true)), "line charging");
        check(MacSide.batteryLine(-1, false) == null, "no line when unknown");

        MacSide.LowWarn w = new MacSide.LowWarn();
        check(!w.shouldWarn(40, false) && !w.shouldWarn(16, false), "not low yet");
        check(w.shouldWarn(15, false), "low: warn");
        check(!w.shouldWarn(14, false) && !w.shouldWarn(5, false), "only once");
        check(!w.shouldWarn(5, true), "charging: no warning");
        check(w.shouldWarn(14, false), "unplugged again while low: warn again");
        check(!w.shouldWarn(18, false) && !w.shouldWarn(15, false), "18% is not over 20%: no re-arm");
        check(!w.shouldWarn(21, false) && w.shouldWarn(15, false), "back over 20%, then low again");
        check(!w.shouldWarn(-1, false), "unknown never warns");

        System.out.println("MacSideTest: " + (n - failed) + "/" + n + " passed");
        if (failed > 0) System.exit(1);
    }
}
