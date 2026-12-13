package io.github.ferry_mtp.ferry;

/** Host-side check of PresenceState (run by build.sh, not packed). */
public final class PresenceStateTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("PresenceStateTest FAIL " + what); } }

    public static void main(String[] a) {
        check(PresenceState.why(true, true, true) == null, "all fine: on");
        check("bluetooth off".equals(PresenceState.why(true, false, false)), "Bluetooth off");
        check("permission".equals(PresenceState.why(false, false, false)), "permission first");
        check("cannot advertise".equals(PresenceState.why(true, true, false)), "no advertiser");
        check(PresenceState.phoneLine(null) == null, "no line when on");
        check(PresenceState.phoneLine("bluetooth off").startsWith("Walk-away lock needs Bluetooth on"), "the phone's Bluetooth line");
        check(PresenceState.phoneLine("weird") != null, "unknown reason: still a line");
        check(PresenceState.restartOnBluetoothOn(true, true), "Bluetooth on with a token and a link: restart");
        check(!PresenceState.restartOnBluetoothOn(false, true) && !PresenceState.restartOnBluetoothOn(true, false), "no token or no link: nothing");
        System.out.println("PresenceStateTest: " + n + " checks, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
