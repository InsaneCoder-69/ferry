package io.github.ferry_mtp.ferry;

/**
 * Android asks for consent every time an app captures the screen. That answer is the person's: Ferry presses Start on
 * it only when they turned "Start screen sharing without asking" on in Ferry's phone app (off by default), and only for
 * a few seconds right after the Mac asked. Pure logic for the host tests (MirrorConsentTest).
 */
final class MirrorConsent {
    private MirrorConsent() {}
    static final String PREF = "autoAcceptMirror";
    /** Off until the person turns it on, on the phone. */
    static final boolean DEFAULT = false;
    /** How long after the Mac's request the prompt may be answered for them: long enough for the box to appear. */
    static final long WINDOW_MS = 8_000;

    /** The end of the window to arm when the Mac asks (uptime ms), or 0 = don't arm: the person answers. */
    static long armUntil(boolean autoOn, long nowUptime) { return autoOn ? nowUptime + WINDOW_MS : 0; }

    /** May Ferry press Start now? */
    static boolean mayPress(boolean autoOn, long armedUntil, long nowUptime) { return autoOn && armedUntil > 0 && nowUptime <= armedUntil; }
}
