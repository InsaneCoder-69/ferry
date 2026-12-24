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
        check(MirrorConsent.isFerryPromptText("Ferry"), "exact app name matches");
        check(MirrorConsent.isFerryPromptText("Allow Ferry to access photos and videos?"), "permission sentence matches");
        check(MirrorConsent.isFerryPromptText("Start recording or casting with Ferry?"), "screen-share sentence matches");
        check(MirrorConsent.isFerryPromptText("Let Ferry always run in background?"), "battery sentence matches");
        check(MirrorConsent.isFerryPromptText("¿Permitir que Ferry acceda a tus fotos?"), "Spanish dialog matches");
        check(MirrorConsent.isFerryPromptText("Ferry erlauben, auf Dateien zuzugreifen?"), "German dialog matches");
        check(MirrorConsent.isFerryPromptText("Autoriser Ferry à accéder aux photos ?"), "French dialog matches");
        check(MirrorConsent.isFerryPromptText("क्या Ferry को फ़ोटो देखने की अनुमति दें?"), "Hindi dialog matches");
        check(!MirrorConsent.isFerryPromptText("Ferry Wallpapers"), "spoofed capitalized suffix rejected");
        check(!MirrorConsent.isFerryPromptText("Allow Ferry Pro to access camera?"), "spoofed Pro suffix rejected");
        check(!MirrorConsent.isFerryPromptText("MyFerry"), "prefix lookalike rejected");
        check(!MirrorConsent.isFerryPromptText("FerryApp"), "concatenated lookalike rejected");
        check(!MirrorConsent.isFerryPromptText("Ferry app wants permission"), "Ferry app lookalike rejected");
        check(!MirrorConsent.isFerryPromptText(""), "empty rejected");
        System.out.println("MirrorConsentTest: " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
