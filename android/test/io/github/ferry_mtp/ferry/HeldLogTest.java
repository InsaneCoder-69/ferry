package io.github.ferry_mtp.ferry;

import java.util.List;

/** Host-side check of HeldLog (run by build.sh, not packed). */
public final class HeldLogTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("HeldLogTest FAIL " + what); } }

    public static void main(String[] a) {
        HeldLog h = new HeldLog();
        h.hold("01:00:00 slept"); h.hold("02:00:00 network: lost"); h.hold("07:00:00 reconnect: back");
        Object s1 = new Object();
        List<String> sent = h.flush(s1);
        check(sent.size() == 3 && sent.get(0).equals("01:00:00 slept"), "flushed in order");
        h.sentLive(s1, "07:00:01 setup: ok");
        h.died(s1);                                       // turned away at 1 s
        List<String> back = h.peek();
        check(back.equals(List.of("01:00:00 slept", "02:00:00 network: lost", "07:00:00 reconnect: back", "07:00:01 setup: ok")),
                "a session dead at 1 s re-queues everything, in order, with its times: " + back);

        Object s2 = new Object();
        h.flush(s2); h.sentLive(s2, "07:00:12 live"); h.confirm(s2); h.died(s2);
        check(h.size() == 0, "a session that lasted re-queues nothing");

        h.hold("a"); h.hold("b");
        for (int i = 0; i < 3; i++) {
            Object d = new Object();
            check(h.flush(d).size() == 2 + 2 * i, "dead session " + (i + 1) + " gets every line so far");
            h.sentLive(d, "live" + i);
            h.hold("ended" + i);                          // the "session ended" line, logged as it died
            h.died(d);
        }
        List<String> all = h.peek();
        check(all.equals(List.of("a", "b", "live0", "ended0", "live1", "ended1", "live2", "ended2")),
                "3 dead sessions in a row lose nothing: " + all);
        check(all.containsAll(List.of("a", "b", "live0", "live1", "live2", "ended0", "ended1", "ended2")), "every line there");
        check(all.indexOf("a") == 0 && all.indexOf("b") == 1, "the oldest stay at the front");

        HeldLog c = new HeldLog();
        for (int i = 0; i < 100; i++) c.hold("l" + i);
        check(c.size() == HeldLog.CAP && c.peek().get(0).equals("l40"), "the cap holds (oldest dropped)");
        Object s = new Object();
        c.flush(s);
        for (int i = 0; i < 30; i++) c.hold("m" + i);
        c.died(s);
        check(c.size() == HeldLog.CAP && c.peek().get(c.size() - 1).equals("m29") && c.peek().get(0).equals("l70"), "re-queued plus new: still 60, oldest dropped");

        HeldLog r = new HeldLog();
        Object x = new Object(), y = new Object();
        r.hold("q"); r.flush(x); r.flush(y);              // a new session without the old one's end: x's lines come back first
        r.died(y);
        check(r.peek().equals(List.of("q")), "a session replaced before its end loses nothing and sends no duplicate: " + r.peek());

        System.out.println("HeldLogTest: " + n + " checks, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
