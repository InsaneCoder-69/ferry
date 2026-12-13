package io.github.ferry_mtp.ferry;

/** Host-side check of CableRoute (run by build.sh, not packed). */
public final class CableRouteTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("CableRouteTest FAIL " + what); } }

    public static void main(String[] a) {
        check(CableRoute.shouldMove("192.168.1.20", false, "192.168.42.7"), "on Wi-Fi: move to the tether");
        check(!CableRoute.shouldMove("192.168.42.7", false, "192.168.42.7"), "already there: stay");
        check(!CableRoute.shouldMove(null, true, "192.168.42.7"), "on the cable accessory: stay");
        check(!CableRoute.shouldMove("192.168.1.20", false, "203.0.113.5"), "never a public address");
        check(!CableRoute.shouldMove("192.168.1.20", false, ""), "no address: stay");
        check(!CableRoute.shouldMove("192.168.1.20", false, "192.168.42"), "malformed: stay");
        check(CableRoute.shouldMove(null, false, "10.0.0.2"), "no session peer known: move");
        check(CableRoute.isPrivateV4("172.16.0.1") && !CableRoute.isPrivateV4("172.32.0.1"), "172.16/12 only");
        System.out.println("CableRouteTest: " + n + " checks, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
