package io.github.ferry_mtp.ferry;

/**
 * Android asks for consent every time an app captures the screen. Owner's decision (12-13, restored 12-15): once the
 * one switch ("Ferry: use from Mac") is on, the Mac uses the phone with no prompts, so Ferry presses Start on that box
 * by default, and only for a few seconds right after a paired Mac asked. The person can turn it off on the phone
 * ("Start screen sharing without asking"). Pure logic for the host tests (MirrorConsentTest).
 */
final class MirrorConsent {
    private MirrorConsent() {}
    static final String PREF = "autoAcceptMirror";
    /** On: continuity works by itself. Off on the phone if the person wants to answer Android's box themselves. */
    static final boolean DEFAULT = true;
    /** How long after the Mac's request the prompt may be answered for them: long enough for the box to appear. */
    static final long WINDOW_MS = 8_000;

    /** The end of the window to arm when the Mac asks (uptime ms), or 0 = don't arm: the person answers. */
    static long armUntil(boolean autoOn, long nowUptime) { return autoOn ? nowUptime + WINDOW_MS : 0; }

    /** May Ferry press Start now? */
    static boolean mayPress(boolean autoOn, long armedUntil, long nowUptime) { return autoOn && armedUntil > 0 && nowUptime <= armedUntil; }

    private static final java.util.regex.Pattern FERRY_WORD = java.util.regex.Pattern.compile(
            "(?<![\\p{L}\\p{N}_])Ferry(?![\\p{L}\\p{N}_])");
    // Reject spoofed app names where "Ferry" is followed by another capitalized name word (e.g. "Ferry Wallpapers").
    private static final java.util.regex.Pattern FERRY_SPOOF_NEXT = java.util.regex.Pattern.compile(
            "(?<![\\p{L}\\p{N}_])Ferry\\s+(?:[A-Z][\\p{L}\\p{N}_]+|App|app|Pro|Plus|Lite|Helper|Clone|VPN|Tools)\\b");
    // Allow sentence-ending punctuation or normal dialog words right after "Ferry".
    private static final java.util.regex.Pattern FERRY_DIALOG_NEXT = java.util.regex.Pattern.compile(
            "(?<![\\p{L}\\p{N}_])Ferry(?=$|[\\s.,:;!?\\)'\u2019]|\\s+(?:to|wants|is|will|would|can|may|needs|asked|on|in|for|with|and|or)\\b)");

    /**
     * Checks whether a single text/contentDescription node names the real Ferry app and not a lookalike such as
     * "Ferry Wallpapers", "MyFerry", or "Ferry Pro". Pure logic tested by MirrorConsentTest.
     */
    static boolean isFerryPromptText(String text) {
        if (text == null) return false;
        String t = text.trim();
        if (t.isEmpty()) return false;
        if (t.equals("Ferry")) return true;
        if (!FERRY_WORD.matcher(t).find()) return false;
        if (FERRY_SPOOF_NEXT.matcher(t).find()) return false;
        return FERRY_DIALOG_NEXT.matcher(t).find();
    }
}
