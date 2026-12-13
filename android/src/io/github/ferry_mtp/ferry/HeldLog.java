package io.github.ferry_mtp.ferry;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;

/**
 * The phone's log lines the Mac hasn't surely got yet (pure Java, host-tested by HeldLogTest).
 *
 * Lines logged with no link wait here ("HH:mm:ss text"). At a session they are flushed into it, but they stay in this
 * store until the session is known to have reached the Mac: the Mac sent its first message, or the session lasted
 * 10 s. A session that dies first (the Mac turning it away right after the handshake, "reject: unknown phone") puts
 * them back at the front, in order, with their own times. Lines sent live during such a session are kept the same way.
 * At most CAP lines in all; the oldest go first.
 */
final class HeldLog {
    static final int CAP = 60;
    private final ArrayDeque<String> held = new ArrayDeque<>();
    /** The session the pending lines went into (null: none) and those lines, oldest first. */
    private Object session;
    private final ArrayList<String> pending = new ArrayList<>();

    /** A line with no link (or as one dies). */
    synchronized void hold(String timed) { held.add(timed); trim(); }

    /** The held lines for a new session, oldest first; they stay pending until confirm or died. */
    synchronized List<String> flush(Object s) {
        if (session != s) { requeueLocked(); session = s; }
        List<String> out = new ArrayList<>(held);
        pending.addAll(held); held.clear();
        return out;
    }

    /** A line sent live into session s: kept until s is confirmed. */
    synchronized void sentLive(Object s, String timed) {
        if (session != s) { requeueLocked(); session = s; }
        pending.add(timed);
        while (pending.size() > CAP) pending.remove(0);
    }

    /** s reached the Mac: its lines are safe. */
    synchronized void confirm(Object s) { if (session == s) { pending.clear(); session = null; } }
    /** True while s still has lines waiting on it (not confirmed yet). */
    synchronized boolean unconfirmed(Object s) { return session == s; }

    /** s ended: if it was never confirmed, its lines go back to the front. */
    synchronized void died(Object s) { if (session == s) requeueLocked(); }

    private void requeueLocked() {
        for (int i = pending.size() - 1; i >= 0; i--) held.addFirst(pending.get(i));
        pending.clear(); session = null;
        trim();
    }
    private void trim() { while (held.size() > CAP) held.pollFirst(); }

    synchronized int size() { return held.size(); }
    synchronized List<String> peek() { return new ArrayList<>(held); }
}
