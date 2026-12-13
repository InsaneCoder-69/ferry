package io.github.ferry_mtp.ferry;

import java.util.List;

/** Host-side check of Transfers (run by build.sh, not packed). Same cancel vectors as the Mac's TransferCancelTests. */
public final class TransfersTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("TransfersTest FAIL " + what); } }

    public static void main(String[] a) {
        // What a received file_cancel asks (malformed ones are ignored).
        check(Transfers.kind(true, null, 0, null) == Transfers.ALL, "all");
        check(Transfers.kind(false, "to_mac", 77, "r-1") == Transfers.ONE, "one, every field");
        check(Transfers.kind(false, null, 0, "r-1") == Transfers.ONE, "rid only");
        check(Transfers.kind(false, "to_phone", 5, "") == Transfers.ONE, "id only");
        check(Transfers.kind(false, null, 0, "") == Transfers.NONE, "neither id nor rid: ignored");
        check(Transfers.kind(false, null, -3, null) == Transfers.NONE, "negative id: ignored");
        check(Transfers.kind(false, "sideways", 5, null) == Transfers.NONE, "unknown direction: ignored");
        check(Transfers.kind(false, null, 0x1_0000_0000L, null) == Transfers.NONE, "id past 32 bits: ignored");

        // Which transfer a cancel names.
        check(Transfers.matches("to_mac", 9, "r", true, 9, null), "same id");
        check(Transfers.matches("to_mac", 9, "r", true, 10, "r"), "same rid, a later try with a new id");
        check(!Transfers.matches("to_phone", 9, "r", true, 9, "r"), "other direction: not this one");
        check(!Transfers.matches("to_mac", 9, "r", true, 10, "q"), "unknown id and rid: ignored");
        check(!Transfers.matches("to_mac", 9, "r", true, 10, null), "no rid to compare");
        check(Transfers.matches(null, 0, "r", false, 1, "r"), "no direction: either way");
        check(!Transfers.matches("to_mac", 0, null, true, 0, null), "a waiting send (no id yet) is not id 0");
        check(Transfers.matches("to_phone", 0xF000_0001L, null, false, 0xF000_0001, null), "ids past 2^31 compare unsigned");

        // A cancelled rid is never resumed: kept 20 min, lookups don't consume it.
        Transfers t = new Transfers();
        long t0 = 1_000_000;
        check(!t.buried("a", t0), "unknown");
        t.bury("a", t0);
        check(t.buried("a", t0) && t.buried("a", t0 + 60_000), "asked twice: still cancelled");
        check(t.buried("a", t0 + 15 * 60_000 + 1), "past the 15 min a half file waits");
        check(!t.buried("a", t0 + 20 * 60_000 + 1), "forgotten after 20 min");
        t.bury(null, t0); t.bury("", t0);
        check(!t.buried(null, t0) && !t.buried("", t0), "no rid: nothing kept");

        // The list the transfers view shows, and matching against it.
        Transfers b = new Transfers();
        String k1 = b.newSendKey(), k2 = b.newSendKey();
        check(!k1.equals(k2) && k1.startsWith("s:"), "send keys are unique");
        Transfers.Item up = b.start(k1, "a.mov", true, 40_000_000, "wifi", 0);
        up.wireId = 42; up.rid = "ru";
        Transfers.Item down = b.start("r:7", "b.pdf", false, 2_000_000, "usb", 0);
        down.wireId = 7; down.rid = "rd";
        check(b.busy() && b.list().size() == 2 && b.list().get(0) == up, "both listed, in order");
        List<Transfers.Item> m = b.matching("to_mac", 42, null);
        check(m.size() == 1 && m.get(0) == up, "cancel of the phone's send by id");
        check(b.matching("to_phone", 0, "rd").size() == 1, "cancel of the Mac's send by rid");
        check(b.matching("to_phone", 42, null).isEmpty(), "right id, wrong way");
        check(b.matching(null, 0, "zz").isEmpty(), "unknown: nothing");
        check(b.end(k1) == up && b.end(k1) == null && b.list().size() == 1, "end once; again is nothing");

        // Speed over the last few seconds, not since the start.
        Transfers s = new Transfers();
        Transfers.Item it = s.start("r:1", "x", false, 100_000_000, "wifi", 0);
        check(s.speed(it, 100) == 0, "nothing to measure yet");
        for (long ms = 250; ms <= 10_000; ms += 250) s.progress(it, ms <= 5000 ? ms * 1000 : 5_000_000 + (ms - 5000) * 4000, ms);
        long v = s.speed(it, 10_000);         // 1 MB/s for 5 s, then 4 MB/s: the last 3 s say 4 MB/s
        check(v >= 3_900_000 && v <= 4_100_000, "recent speed " + v);
        long stalled = s.speed(it, 16_000);   // nothing for 6 s: falls well below
        check(stalled < 2_500_000, "a stall slows the number " + stalled);
        s.restart(it, 30_000_000, 20_000);
        check(it.done == 30_000_000 && s.speed(it, 20_100) == 0, "a resume starts the speed over, at its offset");

        // The second line.
        Transfers.Item w = new Transfers().start("s:9", "y", true, 3_000_000, "usb", 0);
        w.done = 1_500_000;
        check(Transfers.line(w, 2_000_000).equals("1.5 MB of 3.0 MB · 2.0 MB/s · over USB cable"), Transfers.line(w, 2_000_000));
        check(Transfers.line(w, 0).equals("1.5 MB of 3.0 MB · over USB cable"), Transfers.line(w, 0));
        w.waiting = true;
        check(Transfers.line(w, 0).startsWith("Waiting for the Mac"), "waiting between tries");
        check(Transfers.percent(w) == 50, "percent");
        w.total = -1; check(Transfers.percent(w) == -1, "unknown size");
        check(Transfers.linkName("relay").contains("relay") && Transfers.linkName("direct").contains("direct") && Transfers.linkName(null).equals("Wi-Fi"), "link names");

        System.out.println("TransfersTest: " + n + " checks, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
