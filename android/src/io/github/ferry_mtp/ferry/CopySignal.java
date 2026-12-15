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

    static final int CLICKED = 1, WINDOW_STATE = 32, NOTIFICATION = 64, CONTENT = 2048;   // AccessibilityEvent's own values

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
        String s = undouble(norm(text)), src = undouble(norm(srcText));
        String p = pkg == null ? "" : pkg, c = cls == null ? "" : cls.toLowerCase(Locale.ROOT);
        if (type == CLICKED) {
            return isCopyLabel(s, copyWord) || (s.isEmpty() && isCopyLabel(src, copyWord)) || isCopyId(viewId);
        }
        if (type == WINDOW_STATE && p.equals("com.android.systemui")
                && (c.contains("clipboard") || s.contains("clipboard") || hasCopied(s))) return true;   // Android 13+ overlay
        // Android 13+ overlay as it lays out: its window event often carries no text or class (seen on Android 16),
        // but its view is System UI's "clipboard_ui" (described "Clipboard").
        if (type == CONTENT && p.equals("com.android.systemui")) return isClipboardUiId(viewId) || s.equals("clipboard");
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

    /** System UI's clipboard overlay view: "com.android.systemui:id/clipboard_ui" (and makers' near names). */
    static boolean isClipboardUiId(String viewId) {
        if (viewId == null || !viewId.startsWith("com.android.systemui:id/")) return false;
        return viewId.substring(24).toLowerCase(Locale.ROOT).matches("clipboard(_overlay)?(_ui|_view|_container)?");
    }

    /** A view whose text and description are the same word arrives as "copy copy" (Android 16's text toolbar):
     *  one of the two is enough. */
    static String undouble(String s) {
        int h = s.length() / 2;
        if (s.length() % 2 == 1 && s.charAt(h) == ' ' && s.substring(0, h).equals(s.substring(h + 1))) return s.substring(0, h);
        return s;
    }

    static boolean hasCopied(String s) {
        for (String w : COPIED) if (s.contains(w)) return true;
        return false;
    }

    private static String norm(String s) {
        return s == null ? "" : s.trim().replaceAll("\\s+", " ").toLowerCase(Locale.ROOT);
    }

    // ---------------------------------------------------------------- which copy is the newest

    /** Wall-clock ms of the newest copy sent to or received from the Mac (ClipDescription.getTimestamp is
     *  System.currentTimeMillis, not elapsedRealtime: 12-15 fix, the catch-up never sent before). */
    private static long syncAt;
    static synchronized void synced(long stamp) { if (stamp > syncAt) syncAt = stamp; }
    /** An automatic send goes only for a copy newer than that; a copy stamped 0 (no time) counts as new. */
    static synchronized boolean isNew(long stamp) { return stamp <= 0 || stamp > syncAt; }
    /** Made within maxAgeMs before now (both System.currentTimeMillis); a copy with no time is not "recent". */
    static boolean recent(long stamp, long now, long maxAgeMs) { return stamp > 0 && stamp <= now && now - stamp <= maxAgeMs; }
    static synchronized void resetForTest() { syncAt = 0; }

    /** A phone copy held while there was no link (uptime ms): why it is not sent once the Mac is back, or null to send.
     *  Older than 30 min: stale. A Mac copy that reached the phone after it: the newest copy wins, as on the Mac. */
    static String heldClipSkip(long heldAt, long now, long macClipAt) {
        if (now - heldAt > 30 * 60_000L) return "older than 30 min";
        if (macClipAt > heldAt) return "the Mac copied something newer";
        return null;
    }
}
