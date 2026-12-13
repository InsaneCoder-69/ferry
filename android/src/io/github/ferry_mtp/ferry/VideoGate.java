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
 * 12-13 (0.4.207): the first answer to a queue is now a pause, not drops. Dropped frames broke the encoder's reference
 * chain, so each episode ended with a keyframe several times a frame's size, which on a ~1 Mbit/s mobile uplink filled
 * the queue again: 17 episodes in 40 s, 10-22 fps on the Mac. Now, past HIGH_MS, the frame still goes and the encoder's
 * input is suspended (MirrorService.pauseInput, PARAMETER_KEY_SUSPEND); poll() resumes it once the queue is under LOW_MS.
 * Frames made after a pause still reference the last one sent, so no keyframe is needed. Only if the queue keeps growing
 * past HARD_MS while paused (an encoder that ignores the suspend) does the old drop-to-a-keyframe rule take over.
 * Pure (the caller passes the queue age and a clock), so DirectStreamTest drives it over a real stream.
 */
final class VideoGate {
    /** What to do with one frame. */
    static final int SEND = 0, DROP = 1, DROP_SLOW_DOWN = 2, DROP_ASK_KEY = 3, SEND_PAUSE = 4;
    static final long HIGH_MS = 150, LOW_MS = 50, ASK_EVERY_MS = 300, HARD_MS = 600;

    private boolean dropping, paused, settling = true;
    private long askedAt;
    private boolean asked;
    /** Frames dropped, and drop episodes (each began with DROP_SLOW_DOWN), since this link began. */
    int dropped, episodes;

    /** {@code flags} as sendVideo's (1 header, 2 keyframe, else a frame); {@code nowMs} any monotonic clock. */
    synchronized int decide(int flags, long queuedMs, long nowMs) {
        int kind = flags & 3;
        if (kind == 1) return SEND;
        if (paused) {
            if (queuedMs <= HARD_MS) return SEND;     // made before the pause took hold: it still references the last one
            paused = false; dropping = true; dropped++; asked = false;
            return DROP_SLOW_DOWN;
        }
        if (!dropping) {
            if (queuedMs <= LOW_MS) settling = false;
            if (queuedMs <= (settling ? 2 * HIGH_MS : HIGH_MS)) return SEND;
            paused = true; episodes++;
            return SEND_PAUSE;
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

    /** While paused, every ~20 ms: true when the encoder should run again (the queue is short, or the pause failed and
     *  frames are being dropped instead). */
    synchronized boolean poll(long queuedMs) {
        if (!paused) return true;
        if (queuedMs <= LOW_MS) { paused = false; settling = false; return true; }
        if (queuedMs > HARD_MS) { paused = false; dropping = true; asked = false; return true; }
        return false;
    }

    synchronized boolean paused() { return paused; }
    synchronized boolean dropping() { return dropping || paused; }
}
