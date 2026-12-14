package io.github.ferry_mtp.ferry;

import java.util.Locale;

/**
 * Whether an accessibility event means "something was just copied on the phone" (then Ferry reads the clipboard and
 * sends it to the Mac). Android 10+ lets only the focused app or the keyboard read the clipboard, and tells nobody
 * else about a copy, so Ferry watches for the copy itself. Pure logic, so it is tested on its own (CopySignalTest).
 *
 * Signals, in order: a tap on a Copy button or menu item (its text, its description, the tapped view's own text or
 * description, or a view id that names copying), Android 13+'s clipboard overlay (System UI), and a "Copied" toast or
 * window from the app. Text is read only to match these words; nothing is kept.
 */
final class CopySignal {
    private CopySignal() {}

    static final int CLICKED = 1, WINDOW_STATE = 32, NOTIFICATION = 64;   // AccessibilityEvent's own values

    /** "copied" in the languages Ferry's people use most; an app's toast says this after its own Copy button. */
    private static final String[] COPIED = { "copied", "copy done", "कॉपी किया", "कॉपी हो", "copiado", "copié", "copiato",
            "kopiert", "disalin", "skopiowano", "скопировано", "已复制", "コピーしました" };

    /**
     * @param type the event type; pkg its package; cls its class name (may be null)
     * @param text the event's text and content description, joined with spaces
     * @param srcText the tapped view's own text and content description (for a tap whose event carries none), or null
     * @param viewId the tapped view's id ("pkg:id/name"), or null
     * @param copyWord the phone's own word for Copy (android.R.string.copy), or null
     */
    static boolean looksLikeCopy(int type, String pkg, String cls, String text, String srcText, String viewId, String copyWord) {
        String s = norm(text), src = norm(srcText);
        String p = pkg == null ? "" : pkg, c = cls == null ? "" : cls.toLowerCase(Locale.ROOT);
        if (type == CLICKED) {
            return isCopyLabel(s, copyWord) || (s.isEmpty() && isCopyLabel(src, copyWord)) || isCopyId(viewId);
        }
        if (type == WINDOW_STATE && p.equals("com.android.systemui")
                && (c.contains("clipboard") || s.contains("clipboard") || hasCopied(s))) return true;   // Android 13+ overlay
        if (type == NOTIFICATION || type == WINDOW_STATE) {
            if (s.isEmpty() || s.length() > 120 || s.contains("ferry")) return false;   // long text: a page, not a "Copied"
            return hasCopied(s);
        }
        return false;
    }

    static boolean isCopyLabel(String s, String copyWord) {
        if (s.isEmpty() || s.length() > 40) return false;
        String w = copyWord == null ? "" : copyWord.trim().toLowerCase(Locale.ROOT);
        if (!w.isEmpty() && s.equals(w)) return true;
        // "Copy", "Copy link", "Copy text", "Copy to clipboard"; never "Copyright" or "Copy of report.pdf" (a file name)
        if (s.equals("copy")) return true;
        if (!s.startsWith("copy ")) return false;
        String rest = s.substring(5);
        return rest.matches("(link|text|message|code|address|url|number|to clipboard|link address|link text|all|email|email address|phone number|otp|upi id)");
    }

    /** A view id whose name says copy: "com.whatsapp:id/menuitem_copy", ":id/action_copy", ":id/copy_link". */
    static boolean isCopyId(String viewId) {
        if (viewId == null) return false;
        int i = viewId.indexOf(":id/");
        String n = (i >= 0 ? viewId.substring(i + 4) : viewId).toLowerCase(Locale.ROOT);
        return n.matches("(.*_)?copy(_[a-z]+)?") && !n.contains("copyright");
    }

    static boolean hasCopied(String s) {
        for (String w : COPIED) if (s.contains(w)) return true;
        return false;
    }

    private static String norm(String s) {
        return s == null ? "" : s.trim().replaceAll("\\s+", " ").toLowerCase(Locale.ROOT);
    }

    // ---------------------------------------------------------------- which copy is the newest

    /** elapsedRealtime of the newest copy sent to or received from the Mac (Android stamps each copy with that clock). */
    private static long syncAt;
    static synchronized void synced(long stamp) { if (stamp > syncAt) syncAt = stamp; }
    /** An automatic send goes only for a copy newer than that; a copy stamped 0 (no time) counts as new. */
    static synchronized boolean isNew(long stamp) { return stamp <= 0 || stamp > syncAt; }
    /** Made within maxAgeMs before now (both elapsedRealtime); a copy with no time is not "recent". */
    static boolean recent(long stamp, long now, long maxAgeMs) { return stamp > 0 && stamp <= now && now - stamp <= maxAgeMs; }
    static synchronized void resetForTest() { syncAt = 0; }
}
