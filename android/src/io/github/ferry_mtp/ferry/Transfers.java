package io.github.ferry_mtp.ferry;

import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;

/**
 * The link file transfers running on this phone (Ferry's transfers view, the notification's Cancel) and the cancel
 * rules of "file_cancel" (docs/LINK-PROTOCOL.md; the Mac's TransferCancel). No Android classes: host-tested by
 * TransfersTest with the same vectors as the Mac's harness. Times are passed in (elapsedRealtime on the phone).
 */
final class Transfers {
    static final String TO_MAC = "to_mac", TO_PHONE = "to_phone";
    /** A cancelled resume id is refused this long: past the 15 min a half file waits, and the 2 min a cut send waits. */
    static final long KEEP_MS = 20 * 60_000L;
    /** Speed is measured over about this much of the latest progress. */
    static final long SPEED_WINDOW_MS = 3000;

    /** One transfer. Sends ("s:N") keep their key across re-sends; receives are "r:<wire id>". */
    static final class Item {
        final String key, name;
        final boolean toMac;
        volatile int wireId;
        volatile String rid, link;
        volatile long total, done;
        /** A send waiting for a link to the Mac (not connected yet, or between tries after the link changed). */
        volatile boolean waiting;
        volatile boolean cancelled;
        private final ArrayDeque<long[]> samples = new ArrayDeque<>();     // {time, bytes}
        Item(String key, String name, boolean toMac) { this.key = key; this.name = name; this.toMac = toMac; }
    }

    private final LinkedHashMap<String, Item> items = new LinkedHashMap<>();
    private final HashMap<String, Long> buried = new HashMap<>();
    private int seq;

    synchronized String newSendKey() { return "s:" + (++seq); }

    synchronized Item start(String key, String name, boolean toMac, long total, String link, long now) {
        Item it = new Item(key, name, toMac);
        it.total = total; it.link = link;
        it.samples.add(new long[]{now, 0});
        items.put(key, it);
        return it;
    }

    /** A new try of a send, or a resume: bytes start at `from` and the speed starts over. */
    synchronized void restart(Item it, long from, long now) {
        it.done = from; it.samples.clear(); it.samples.add(new long[]{now, from});
    }

    /** Cheap enough for every chunk: a speed sample is kept at most every 250 ms. */
    synchronized void progress(Item it, long done, long now) {
        it.done = done;
        long[] last = it.samples.peekLast();
        if (last == null || now - last[0] >= 250) it.samples.add(new long[]{now, done});
        prune(it, now);
    }

    /** Bytes a second over the last few seconds (0 until there is half a second to measure). */
    synchronized long speed(Item it, long now) {
        prune(it, now);
        long[] f = it.samples.peekFirst();
        if (f == null || now - f[0] < 500) return 0;
        return Math.max(0, (it.done - f[1]) * 1000 / (now - f[0]));
    }

    /** Keeps the newest sample at or before the window's start, and everything after it. */
    private static void prune(Item it, long now) {
        while (it.samples.size() > 1) {
            Iterator<long[]> i = it.samples.iterator(); i.next();
            if (i.next()[0] <= now - SPEED_WINDOW_MS) it.samples.removeFirst(); else break;
        }
    }

    synchronized Item get(String key) { return items.get(key); }
    synchronized Item end(String key) { return items.remove(key); }
    synchronized List<Item> list() { return new ArrayList<>(items.values()); }
    synchronized boolean busy() { return !items.isEmpty(); }

    // ---------------------------------------------------------------- cancel rules

    static final int NONE = 0, ONE = 1, ALL = 2;

    /** What a received file_cancel asks: ALL, ONE, or NONE when malformed (then it is ignored). dir null = either way. */
    static int kind(boolean all, String dir, long id, String rid) {
        if (all) return ALL;
        if (dir != null && !dir.equals(TO_MAC) && !dir.equals(TO_PHONE)) return NONE;
        boolean hasId = id > 0 && id <= 0xFFFFFFFFL, hasRid = rid != null && !rid.isEmpty();
        return hasId || hasRid ? ONE : NONE;
    }

    /** Does a cancel for (dir, id, rid) name the transfer flowing toMac with wire id wireId and resume id itemRid? */
    static boolean matches(String dir, long id, String rid, boolean toMac, int wireId, String itemRid) {
        if (dir != null && !dir.equals(toMac ? TO_MAC : TO_PHONE)) return false;
        if (id > 0 && wireId != 0 && id == (wireId & 0xFFFFFFFFL)) return true;
        return rid != null && !rid.isEmpty() && rid.equals(itemRid);
    }

    synchronized List<Item> matching(String dir, long id, String rid) {
        List<Item> r = new ArrayList<>();
        for (Item it : items.values()) if (matches(dir, id, rid, it.toMac, it.wireId, it.rid)) r.add(it);
        return r;
    }

    /** A cancelled resume id: no resume, re-send or late "file" brings it back. Lookups don't consume it. */
    synchronized void bury(String rid, long now) {
        if (rid == null || rid.isEmpty()) return;
        for (Iterator<Map.Entry<String, Long>> i = buried.entrySet().iterator(); i.hasNext(); )
            if (now - i.next().getValue() >= KEEP_MS) i.remove();
        buried.put(rid, now);
    }

    synchronized boolean buried(String rid, long now) {
        if (rid == null || rid.isEmpty()) return false;
        Long t = buried.get(rid);
        return t != null && now - t < KEEP_MS;
    }

    // ---------------------------------------------------------------- words

    static String linkName(String kind) {
        if ("usb".equals(kind)) return "USB cable";
        if ("relay".equals(kind)) return "the relay (far apart)";
        if ("direct".equals(kind)) return "a direct path (far apart)";
        return "Wi-Fi";
    }

    static String mb(long b) {
        if (b >= 1_000_000_000L) return String.format(Locale.ROOT, "%.2f GB", b / 1e9);
        if (b >= 1_000_000L) return String.format(Locale.ROOT, "%.1f MB", b / 1e6);
        return String.format(Locale.ROOT, "%.0f KB", Math.max(b, 0) / 1e3);
    }

    /** The transfers view's second line: "12.3 MB of 40.0 MB · 8.1 MB/s · over Wi-Fi". */
    static String line(Item it, long bytesPerSec) {
        if (it.waiting) return "Waiting for the Mac to connect · " + mb(it.done) + (it.total > 0 ? " of " + mb(it.total) : "");
        String s = mb(it.done) + (it.total > 0 ? " of " + mb(it.total) : "");
        if (bytesPerSec > 0) s += " · " + mb(bytesPerSec) + "/s";
        return s + " · over " + linkName(it.link);
    }

    /** 0..100, or -1 when the size is unknown. */
    static int percent(Item it) {
        return it.total > 0 ? (int) Math.min(100, it.done * 100 / it.total) : -1;
    }
}
