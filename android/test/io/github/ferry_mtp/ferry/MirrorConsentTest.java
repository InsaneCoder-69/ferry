package io.github.ferry_mtp.ferry;

/** Screen-share consent stays the person's unless they turned auto-start on; then only briefly after the Mac asks. */
public class MirrorConsentTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("MirrorConsentTest FAIL " + what); } }

    public static void main(String[] a) {
        check(MirrorConsent.DEFAULT, "on by default (owner's no-prompts decision)");
        check(MirrorConsent.WINDOW_MS <= 10_000, "window is short (at most 10 s)");
        check(MirrorConsent.armUntil(false, 1_000) == 0, "off: never armed");
        check(MirrorConsent.armUntil(true, 1_000) == 1_000 + MirrorConsent.WINDOW_MS, "on: armed for the window");
        long until = MirrorConsent.armUntil(true, 1_000);
        check(MirrorConsent.mayPress(true, until, 1_500), "on, inside the window: may press");
        check(!MirrorConsent.mayPress(true, until, until + 1), "on, after the window: no");
        check(!MirrorConsent.mayPress(false, until, 1_500), "turned off after arming: no");
        check(!MirrorConsent.mayPress(true, 0, 5), "on but not armed (the Mac didn't ask): no");
        System.out.println("MirrorConsentTest: " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
