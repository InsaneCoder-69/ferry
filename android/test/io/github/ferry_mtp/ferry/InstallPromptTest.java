package io.github.ferry_mtp.ferry;

import java.util.Arrays;
import java.util.List;

/** Ferry's self-update presses only a plain Update/Install on Android's own installer; never past a warning or scan. */
public class InstallPromptTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("InstallPromptTest FAIL " + what); } }
    static List<String> l(String... s) { return Arrays.asList(s); }
    static String d(boolean android, List<String> texts, List<String> buttons) { return InstallPrompt.decide(android, texts, buttons).toString(); }

    public static void main(String[] a) {
        String AI = "com.google.android.packageinstaller";
        check(InstallPrompt.androidInstaller(AI) && InstallPrompt.androidInstaller("com.android.packageinstaller"), "Android's installers");
        check(!InstallPrompt.androidInstaller("com.oplus.stdsp") && !InstallPrompt.androidInstaller("com.miui.guardprovider")
                && !InstallPrompt.androidInstaller("com.evil.packageinstaller.fake"), "maker scans and look-alikes are not Android's installer");

        // Android's plain confirmation: pressed.
        check(d(true, l("Ferry", "Do you want to update this app?", "Cancel", "Update"), l("Cancel", "Update")).equals("PRESS Update"), "plain Update pressed");
        check(d(true, l("Ferry", "Do you want to install this app?", "Cancel", "Install"), l("Cancel", "Install")).equals("PRESS Install"), "plain Install pressed");
        check(d(true, l("Ferry", "Install"), l("  install ")).equals("PRESS Install"), "case and spaces");

        // Play Protect: never pressed.
        check(d(true, l("Ferry", "Blocked by Play Protect", "This app can request access to sensitive data", "Got it", "More details"),
                l("Got it", "More details")).equals("WARN"), "Play Protect block: warn");
        check(d(true, l("Ferry", "Unsafe app blocked", "Install anyway", "OK"), l("OK", "Install anyway")).equals("WARN"), "Install anyway never pressed");
        check(d(true, l("Ferry", "Update anyway", "Don't update"), l("Update anyway", "Don't update")).equals("WARN"), "Update anyway never pressed");
        check(d(true, l("Send app for scan?", "Ferry", "Scan app", "Don't send"), l("Scan app", "Don't send")).equals("WARN"), "scan request: warn");
        check(d(true, l("Ferry"), l("Install anyway")).equals("WARN"), "a button alone saying anyway is a warning");

        // A maker's security scan: the person decides, even with a plain-looking button.
        check(d(false, l("Ferry", "Security scan", "Continue installation"), l("Continue installation")).equals("WARN"), "ColorOS scan: warn");
        check(d(false, l("Ferry", "No risks found", "Install"), l("Install")).equals("WARN"), "maker screen never pressed, even Install");
        check(d(false, l("Ferry", "Scanning…"), l()).equals("WARN"), "maker screen while scanning: warn");

        // Nothing to press yet on Android's own installer.
        check(d(true, l("Ferry", "Installing…"), l()).equals("NONE"), "installing: nothing");
        check(d(true, l("Ferry", "Continue"), l("Continue")).equals("NONE"), "plain Continue is not pressed any more");
        check(InstallPrompt.isWarning(l("THIS APP MAY HARM YOUR DEVICE")), "warnings matched case-insensitively");
        check(!InstallPrompt.isWarning(l("Ferry", "Update", "Cancel", null)), "a plain screen is no warning (nulls ignored)");

        System.out.println("InstallPromptTest: " + (n - bad) + " of " + n + " checks passed");
        System.exit(bad == 0 ? 0 : 1);
    }
}
