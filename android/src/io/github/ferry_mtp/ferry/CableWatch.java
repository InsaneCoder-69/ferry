package io.github.ferry_mtp.ferry;

/**
 * Decides whether a cable link should be closed for silence, accounting for local process freezes.
 * When Android/OEM freezers pause Ferry's own process, {@code elapsedRealtime() - lastRx} grows even though the Mac kept
 * pinging; {@link #graceUntil} gives the Mac's queued pings a short window to drain after unfreezing before closing.
 */
final class CableWatch {
    /** A local scheduling gap at or above this (ms) starts a post-wake grace window. */
    static final long PAUSE_TRIGGER_MS = 2_000;
    /** Time (ms) allowed after unfreezing for queued Mac pings to arrive before declaring the cable dead. */
    static final long GRACE_MS = 3_500;
    /** Mac pings every 1 s on USB; silence past this (without a local freeze) means the port dropped data. */
    static final long FAST_PING_SILENT_MS = 3_000;
    /** Fallback silence window (ms) for older Macs without 1 s cable pings. */
    static final long SLOW_PING_SILENT_MS = 35_000;

    private CableWatch() {}

    static long nextGraceUntil(long currentGraceUntil, long nowMs, long elGapMs) {
        if (elGapMs < PAUSE_TRIGGER_MS) return currentGraceUntil;
        long candidate = nowMs + GRACE_MS;
        return Math.max(currentGraceUntil, candidate);
    }

    static boolean shouldDrop(boolean onCable, boolean fastPings, long nowMs, long lastRxMs, long graceUntilMs) {
        if (!onCable || !fastPings) return false;
        if (nowMs < graceUntilMs) return false;
        return nowMs - lastRxMs > FAST_PING_SILENT_MS;
    }

    static boolean shouldDropSlow(boolean onCable, long nowMs, long lastRxMs, long graceUntilMs) {
        if (!onCable) return false;
        if (nowMs < graceUntilMs) return false;
        return nowMs - lastRxMs > SLOW_PING_SILENT_MS;
    }
}
