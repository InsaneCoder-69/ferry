package io.github.ferry_mtp.ferry;

/**
 * MASTER-PLAN P1.6, 12-13: the gap after Android quietly puts Ferry back to "optimised" (the realme does it on every
 * update, sometimes after idle). Pure rules (no android.* types), host-tested by BatteryGapTest with the same timeline
 * the Mac's HeldBack is checked against (ferry-harness heldBackTests).
 *
 * What the gap is: Ferry is off Android's power-save allowlist, so while the screen is off or the phone idles, Android
 * (Doze's network rule, and makers' own freezers on top) holds the app's network even though its connected-device
 * service still runs; the 13:11-13:13 gap of 12-13 had the 30 s re-checks running and the link up, yet nothing the Mac
 * sent was answered until the allowlist came back. Ferry can't set the mode, but with its control switch on it can open
 * Android's own "Let app always run in background?" prompt and press Allow, as the Mac's "Show on phone" button does.
 * This does it by itself, at once, when the flip is seen and the person could see the prompt.
 */
final class BatteryGap {
    private BatteryGap() {}

    /** A flip: allowed at some point (or asked once), optimised now. */
    static boolean flipped(boolean seenAllowed, boolean allowedNow) { return seenAllowed && !allowedNow; }

    /** Re-check spacing while flipped: every 10 s for the first 2 minutes (most gaps end within that once the prompt
     *  was answered, and the Mac waits on it), then every 30 s up to 15 minutes; -1 = stop looking (the next unlock or
     *  session looks again). One PowerManager call each, on a timer that doesn't wake a sleeping phone. */
    static long recheckMs(long flippedForMs) {
        if (flippedForMs < 120_000) return 10_000;
        if (flippedForMs < 15 * 60_000) return 30_000;
        return -1;
    }

    /** Whether a check goes to the Mac: the first one of a session, and every change. Re-checks that find the same
     *  state stay on the phone (they used to send one message every 30 s for 15 minutes). */
    static boolean tellMac(Boolean lastSent, boolean allowedNow) { return lastSent == null || lastSent != allowedNow; }

    /**
     * Why Ferry won't open Android's battery prompt by itself now ("" = open it). Only where the person could see and
     * use the phone anyway and Ferry's helper answers the prompt; never during a call; at most 3 times a flip, a minute
     * apart (a phone whose prompt doesn't take keeps its Mac line and notification instead).
     */
    static String restoreBlocker(boolean flipped, boolean controlOn, boolean autoAllow, boolean unlocked, boolean interactive,
                                 boolean inCall, long sinceLastAskMs, int asksThisFlip) {
        if (!flipped) return "not flipped";
        if (!controlOn) return "control switch off (the person taps Allow)";
        if (!autoAllow) return "auto-answer off";
        if (!interactive || !unlocked) return "phone locked";
        if (inCall) return "in a call";
        if (asksThisFlip >= 3) return "asked 3 times already";
        if (sinceLastAskMs < 60_000) return "asked under a minute ago";
        return "";
    }
}
