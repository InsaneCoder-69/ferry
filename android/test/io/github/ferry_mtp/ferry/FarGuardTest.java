package io.github.ferry_mtp.ferry;

/** Host-side check of FarGuard (run by build.sh, not packed): the same table as farGuardTests() in ferry-harness. */
public final class FarGuardTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("FarGuardTest FAIL " + what); } }

    public static void main(String[] a) {
        long big = FarGuard.BIG_FILE_BYTES;
        check(big == 20_000_000L, "20 MB, decimal (as the Mac)");
        for (String k : new String[]{"usb", "wifi"}) {
            check(FarGuard.screen(k, false) == FarGuard.ALLOW && FarGuard.screen(k, true) == FarGuard.ALLOW, k + ": screen always");
            check(FarGuard.file(k, false, 5_000_000_000L) == FarGuard.ALLOW && FarGuard.file(k, false, -1) == FarGuard.ALLOW, k + ": any file");
        }
        check(FarGuard.screen("relay", false) == FarGuard.RELAY, "relay screen: no");
        check(FarGuard.screen("relay", true) == FarGuard.RELAY_SETTING_ON, "relay screen with the opt-in: still no");
        check(FarGuard.screen("direct", false) == FarGuard.SETTING_OFF, "direct screen, opt-in off: no");
        check(FarGuard.screen("direct", true) == FarGuard.ALLOW, "direct screen, opt-in on: yes");
        for (String k : new String[]{"relay", "direct"}) {
            check(FarGuard.file(k, false, big) == FarGuard.ALLOW && FarGuard.file(k, false, 0) == FarGuard.ALLOW, k + ": up to 20 MB goes");
            check(FarGuard.file(k, false, big + 1) != FarGuard.ALLOW, k + ": over 20 MB waits");
            check(FarGuard.file(k, false, -1) != FarGuard.ALLOW, k + ": unknown size counts as big far apart (the phone can't tell)");
        }
        check(FarGuard.file("relay", true, big + 1) == FarGuard.RELAY_SETTING_ON, "relay, opt-in on: never");
        check(FarGuard.file("direct", true, big + 1) == FarGuard.ALLOW, "direct, opt-in on: goes");
        check(FarGuard.file("direct", true, -1) == FarGuard.ALLOW, "direct, opt-in on, unknown size: goes");

        String[] f = FarGuard.fileNote("film.mov", 85_300_000L, FarGuard.SETTING_OFF);
        check(f[0].equals("Not sent: film.mov (85.3 MB)"), f[0]);
        check(f[1].contains("turn on “Phone Screen and Big Files over Mobile Data” in Ferry's menu on your Mac"), f[1]);
        String[] r = FarGuard.fileNote("x.bin", -1, FarGuard.RELAY_SETTING_ON);
        check(r[0].equals("Not sent: x.bin") && !r[1].contains("turn on") && r[1].contains("direct path"), r[1]);

        check(FarGuard.screenToast(FarGuard.SETTING_OFF).contains("turn on") && FarGuard.screenToast(FarGuard.RELAY).contains("turn on"), "tile: names the setting when it would help");
        check(FarGuard.screenToast(FarGuard.RELAY_SETTING_ON).equals("Phone Screen works when your phone is near your Mac (same Wi-Fi or the cable)."), "tile: opt-in already on");

        // photo_refused's "why" (the Mac's FarGuard.why(wire:) reads these exact names).
        check("relay".equals(FarGuard.wireName(FarGuard.RELAY)) && "relay_on".equals(FarGuard.wireName(FarGuard.RELAY_SETTING_ON))
                && "setting_off".equals(FarGuard.wireName(FarGuard.SETTING_OFF)) && "".equals(FarGuard.wireName(FarGuard.ALLOW)), "wire names = the Mac's");
        // A Recent Photos pick is a file to the Mac: the same decision.
        check(FarGuard.file("relay", false, 85_300_000L) == FarGuard.RELAY && FarGuard.file("wifi", false, 85_300_000L) == FarGuard.ALLOW, "a big video pick: refused far apart, sent near");

        // P5.3: status lines start with "Connected" (Ferry's screen keys on it) and say what waits far apart.
        for (String k : new String[]{"usb", "wifi", "relay", "direct"})
            check(FarGuard.connectedLine("Mac", k, false).startsWith("Connected to Mac"), "connected line for " + k);
        check(FarGuard.connectedLine("Mac", "wifi", false).equals("Connected to Mac"), "near: just connected");
        check(FarGuard.connectedLine("Mac", "relay", true).contains("wait until you're near"), "relay: what waits");
        check(FarGuard.connectedLine("Mac", "direct", false).contains("Mobile Data") && FarGuard.connectedLine("Mac", "direct", true).contains("use mobile data"), "direct: the setting, or its cost");
        check(FarGuard.notConnectedDetail(true).contains("Bluetooth") && !FarGuard.notConnectedDetail(false).contains("Bluetooth"), "Bluetooth named only with the association");

        if (failed > 0) { System.out.println("FarGuardTest: " + failed + " of " + n + " failed"); System.exit(1); }
        System.out.println("FarGuardTest: " + n + " checks passed (same table as the Mac's)");
    }
}
