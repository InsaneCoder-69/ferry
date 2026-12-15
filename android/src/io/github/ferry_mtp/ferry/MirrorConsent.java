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
}
