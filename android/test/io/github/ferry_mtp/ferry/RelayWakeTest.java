package io.github.ferry_mtp.ferry;

/** Host-side check of RelayWake (run by build.sh, not packed): the same vectors as LinkCore/RelayWake.swift. */
public final class RelayWakeTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("RelayWakeTest FAIL " + what); } }
    private static boolean eq(String a, String b) { return a == null ? b == null : a.equals(b); }

    // Same as RelayWake.keptVectors / addressVectors / httpVectors in Swift.
    static final String[][] KEPT = {{null, "wss://a.example.dev", "wss://a.example.dev"}, {"wss://a.example.dev", "wss://b.example.dev", "wss://a.example.dev"},
            {"wss://a.example.dev", null, "wss://a.example.dev"}, {null, null, null}, {"", "wss://b.example.dev", "wss://b.example.dev"}};
    static final String[][] ADDRESS = {{"wss://a.example.dev", "wss://b.example.dev", "wss://a.example.dev"}, {null, "wss://b.example.dev", "wss://b.example.dev"},
            {"", "", null}, {null, null, null}};
    static final String[][] HTTP = {{"wss://ferry-relay.x.workers.dev", "v1/wake/r1", "https://ferry-relay.x.workers.dev/v1/wake/r1"},
            {"wss://ferry-relay.x.workers.dev/", "v1/push/r1", "https://ferry-relay.x.workers.dev/v1/push/r1"},
            {"ws://192.168.1.5:8787", "v1/wake/r1", "http://192.168.1.5:8787/v1/wake/r1"}, {"https://x.dev", "v1/wake/r1", null}, {"wss://", "v1/wake/r1", null}};

    public static void main(String[] a) {
        for (String[] v : KEPT) check(eq(RelayWake.keptAfterSet(v[0], v[1]), v[2]), "kept " + v[0] + " + " + v[1]);
        for (String[] v : ADDRESS) check(eq(RelayWake.address(v[0], v[1]), v[2]), "address " + v[0] + " / " + v[1]);
        for (String[] v : HTTP) check(eq(RelayWake.http(v[0], v[1]), v[2]), "http " + v[0]);
        java.util.function.Predicate<String> ok = s -> s != null && s.startsWith("wss://") && s.length() > 6;
        check(RelayWake.fromMessage("wss://b.dev", true, "wss://a.dev", ok).equals("wss://a.dev"), "new Mac: the wake field");
        check(RelayWake.fromMessage("wss://b.dev", false, null, ok).equals("wss://b.dev"), "old Mac (no wake field): the room relay, as before");
        check(RelayWake.fromMessage("wss://b.dev", true, "http://evil", ok).equals("wss://b.dev"), "unusable wake: the room relay");
        check(RelayWake.fromMessage("", true, "wss://a.dev", ok).equals("wss://a.dev"), "far apart off still knows the wake relay");
        check(RelayWake.fromMessage("", false, null, ok).isEmpty(), "nothing set");
        System.out.println("RelayWakeTest: " + (n - failed) + " checks passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
