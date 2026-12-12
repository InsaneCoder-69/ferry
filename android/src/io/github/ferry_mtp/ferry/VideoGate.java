package io.github.ferry_mtp.ferry;

/**
 * P3.5 Phone Screen over a direct path: a live picture must not queue.
 *
 * DirectStream's write returns at once while its 1 MB buffer has room (about 1.6 s of 5 Mbit/s video), so when the
 * path carried less than the encoder made, frames waited there: 166 ms median and 888 ms p95 frame age on 2026-12-12,
 * against 50–60 ms on Wi-Fi. Before each screen frame the gate reads how long the stream's oldest unsent byte has
 * waited (DirectStream.queueDelayMs):
 * <ul>
 * <li>past HIGH_MS it starts dropping frames, and says so once (MirrorService lowers the bitrate);</li>
 * <li>it keeps dropping until the queue is back under LOW_MS and a keyframe comes, asking the encoder for one at most
 * every ASK_EVERY_MS meanwhile, so the Mac's decoder never gets a frame whose reference was dropped;</li>
 * <li>a keyframe that ends the drops (and the stream's first) may take up to twice HIGH_MS to go before the next
 * episode, until the queue is first back under LOW_MS: it is several times a frame's size, and judging it by HIGH_MS
 * started the drops again on a path just fast enough;</li>
 * <li>the stream header (flags 1) always goes.</li>
 * </ul>
 * Pure (the caller passes the queue age and a clock), so DirectStreamTest drives it over a real stream.
 */
final class VideoGate {
    /** What to do with one frame. */
    static final int SEND = 0, DROP = 1, DROP_SLOW_DOWN = 2, DROP_ASK_KEY = 3;
    static final long HIGH_MS = 150, LOW_MS = 50, ASK_EVERY_MS = 300;

    private boolean dropping, settling = true;
    private long askedAt;
    private boolean asked;
    /** Frames dropped, and drop episodes (each began with DROP_SLOW_DOWN), since this link began. */
    int dropped, episodes;

    /** {@code flags} as sendVideo's (1 header, 2 keyframe, else a frame); {@code nowMs} any monotonic clock. */
    synchronized int decide(int flags, long queuedMs, long nowMs) {
        int kind = flags & 3;
        if (kind == 1) return SEND;
        if (!dropping) {
            if (queuedMs <= LOW_MS) settling = false;
            if (queuedMs <= (settling ? 2 * HIGH_MS : HIGH_MS)) return SEND;
            dropping = true; episodes++; dropped++; asked = false;
            return DROP_SLOW_DOWN;
        }
        if (queuedMs <= LOW_MS) {
            if (kind == 2) { dropping = false; settling = true; return SEND; }
            dropped++;
            if (!asked || nowMs - askedAt >= ASK_EVERY_MS) { asked = true; askedAt = nowMs; return DROP_ASK_KEY; }
            return DROP;
        }
        dropped++;
        return DROP;
    }

    synchronized boolean dropping() { return dropping; }
}
