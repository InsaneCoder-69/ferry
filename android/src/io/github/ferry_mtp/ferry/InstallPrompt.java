package io.github.ferry_mtp.ferry;

import java.util.Collection;
import java.util.Locale;

/**
 * Which button, if any, Ferry may press on an install screen while its own self-update runs. Pure logic, so the host
 * tests can check it (InstallPromptTest).
 *
 * Ferry presses only a plain "Update" or "Install" on Android's own package installer. It never presses past a warning:
 * Play Protect ("Install anyway", "Update anyway", "Send app for scan?"), or a phone maker's security scan ("Continue
 * installation" on realme/OPPO/OnePlus, Xiaomi, vivo). Pressing past those made Ferry behave like the malware Play
 * Protect looks for, and the choice is the person's: Ferry shows them a notification instead.
 */
final class InstallPrompt {
    private InstallPrompt() {}

    /** Buttons Ferry may press, in order. Nothing that says "anyway", nothing on a scan screen. */
    static final String[] PLAIN = {"Update", "Install"};

    /** Words that mark a warning or a security scan. Lowercase; matched as substrings of any text on the screen. */
    static final String[] WARNING_WORDS = {
            "play protect", "anyway", "unsafe", "harmful", "risky", "blocked", "scan app", "send app for scan",
            "continue installation", "security scan", "virus", "malware", "not verified", "unverified",
            "could harm", "may harm", "dangerous", "threat", "don't install", "do not install"};

    /** The outcome for one installer window. */
    enum Action { PRESS, WARN, NONE }

    static final class Decision {
        final Action action; final String button;
        Decision(Action a, String b) { action = a; button = b; }
        @Override public String toString() { return action + (button == null ? "" : " " + button); }
    }

    /** True when the screen is a warning or a security scan: no button on it is Ferry's to press. */
    static boolean isWarning(Collection<String> texts) {
        for (String t : texts) {
            if (t == null) continue;
            String l = t.toLowerCase(Locale.ROOT);
            for (String w : WARNING_WORDS) if (l.contains(w)) return true;
        }
        return false;
    }

    /**
     * @param androidInstaller the window belongs to Android's own package installer (not a maker's security app)
     * @param texts every text and content description on the window
     * @param clickable the trimmed texts of the window's enabled, clickable buttons
     */
    static Decision decide(boolean androidInstaller, Collection<String> texts, Collection<String> clickable) {
        if (isWarning(texts) || isWarning(clickable)) return new Decision(Action.WARN, null);
        if (!androidInstaller) return new Decision(Action.WARN, null);     // a maker's scan screen: the person decides
        for (String p : PLAIN) for (String c : clickable) if (c != null && c.trim().equalsIgnoreCase(p)) return new Decision(Action.PRESS, p);
        return new Decision(Action.NONE, null);
    }

    /** Android's own installer: com.android.packageinstaller or com.google.android.packageinstaller. */
    static boolean androidInstaller(String pkg) {
        return "com.android.packageinstaller".equals(pkg) || "com.google.android.packageinstaller".equals(pkg);
    }
}
