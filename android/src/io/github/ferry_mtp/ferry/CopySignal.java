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

    private static final String FERRY_PKG = "io.github.ferry_mtp.ferry";
    private static final String SYSTEMUI_OEM = "(com\\.android|com\\.oplus|com\\.coloros|com\\.miui|com\\.bbk|com\\.huawei|com\\.hihonor)\\.systemui";
    private static final String CLIPBOARD_OEM = "(com\\.samsung\\.android\\.app\\.clipboardedge|com\\.oplus\\.clipboard|com\\.coloros\\.clipboard|com\\.vivo\\.clipboard|com\\.miui\\.phrase)";
    private static final String KEYBOARD_OEM = "(com\\.google\\.android\\.inputmethod\\.latin|com\\.samsung\\.android\\.honeyboard|com\\.sec\\.android\\.inputmethod|com\\.touchtype\\.swiftkey|com\\.sohu\\.inputmethod\\.sogou\\.xiaomi)";
    private static final String COPY_NOUNS = "(link|text|message|message text|code|address|url|number|to clipboard|link address|link text|all|email|email address|phone number|otp|upi id|image|photo|picture|selection|share link|invite link|video link|video url|post link|comment|value|path|username|name|html|markdown|prompt|response|order id|tracking number|coupon|coordinates|id|tweet|chat)";
    private static final java.util.Set<String> COPY_WORDS_I18N = new java.util.HashSet<>(java.util.Arrays.asList(
            "कॉपी करें", "कॉपी", "copiar", "copiar enlace", "copiar texto", "copier", "copier le lien",
            "copia", "kopieren", "link kopieren", "salin", "salin tautan", "kopiuj", "копировать", "复制", "コピー"
    ));

    static boolean isSystemUiOrClipboard(String pkg) {
        if (pkg == null) return false;
        return pkg.matches(SYSTEMUI_OEM) || pkg.matches(CLIPBOARD_OEM);
    }

    static boolean isKeyboardPkg(String pkg) {
        return pkg != null && pkg.matches(KEYBOARD_OEM);
    }

    static boolean looksLikeCopy(int type, String pkg, String cls, String text, String srcText, String viewId, String copyWord) {
        return looksLikeCopy(type, pkg, cls, text, srcText, viewId, copyWord, null);
    }

    /**
     * @param type the event type; pkg its package; cls its class name (may be null)
     * @param text the event's text and content description, joined with spaces
     * @param srcText the tapped view's own text and content description (for a tap whose event carries none), or null
     * @param viewId the tapped view's id ("pkg:id/name"), or null
     * @param copyWord the phone's own word for Copy (android.R.string.copy), or null
     * @param cutWord the phone's own word for Cut (android.R.string.cut), or null
     */
    static boolean looksLikeCopy(int type, String pkg, String cls, String text, String srcText, String viewId, String copyWord, String cutWord) {
        String s = undouble(norm(text)), src = undouble(norm(srcText));
        String p = pkg == null ? "" : pkg, c = cls == null ? "" : cls.toLowerCase(Locale.ROOT);
        if (p.equals(FERRY_PKG)) return false;
        if (type == CLICKED) {
            return isCopyOrCutLabel(s, copyWord, cutWord) || (s.isEmpty() && isCopyOrCutLabel(src, copyWord, cutWord))
                    || isCopyId(viewId) || isCutId(viewId);
        }
        boolean sysUi = isSystemUiOrClipboard(p);
        boolean kb = isKeyboardPkg(p);
        if (type == WINDOW_STATE && sysUi
                && (c.contains("clipboard") || s.contains("clipboard") || hasCopied(s))) return true;   // Android 13+ / OEM overlay
        // Android 13+ overlay as it lays out (and OEM clipboard panels): often carries no text or class, only view id.
        if (type == CONTENT && sysUi) return isClipboardUiId(viewId) || s.equals("clipboard") || (s.length() <= 80 && hasCopied(s));
        // On keyboards (Gboard, Samsung Keyboard, SwiftKey), ignore normal typing completely: only react to explicit clipboard confirmation UI.
        if (type == CONTENT && kb) return isClipboardUiId(viewId) || (s.length() <= 60 && hasCopied(s));
        if (type == NOTIFICATION || type == WINDOW_STATE) {
            if (s.isEmpty() || s.length() > 120) return false;   // long text: a page, not a "Copied"
            // Ignore Ferry's own toasts even if pkg wasn't populated (legacy callers/tests).
            if (p.isEmpty() && s.contains("ferry")) return false;
            return hasCopied(s);
        }
        return false;
    }

    static boolean isCopyOrCutLabel(String s, String copyWord, String cutWord) {
        return isCopyLabel(s, copyWord) || isCutLabel(s, cutWord);
    }

    static boolean isCopyLabel(String s, String copyWord) {
        if (s.isEmpty() || s.length() > 40) return false;
        if (s.endsWith("!")) s = s.substring(0, s.length() - 1).trim();
        String w = copyWord == null ? "" : copyWord.trim().toLowerCase(Locale.ROOT);
        if (!w.isEmpty() && s.equals(w)) return true;
        if (COPY_WORDS_I18N.contains(s)) return true;
        // "Copy", "Copy link", "Copy text", "Copy to clipboard"; never "Copyright" or "Copy of report.pdf" (a file name)
        if (s.equals("copy")) return true;
        if (!s.startsWith("copy ")) return false;
        String rest = s.substring(5);
        return rest.matches(COPY_NOUNS);
    }

    static boolean isCutLabel(String s, String cutWord) {
        if (s.isEmpty() || s.length() > 24) return false;
        if (s.endsWith("!")) s = s.substring(0, s.length() - 1).trim();
        String w = cutWord == null ? "" : cutWord.trim().toLowerCase(Locale.ROOT);
        if (!w.isEmpty() && s.equals(w)) return true;
        return s.equals("cut");
    }

    /** A view id whose name says copy: "com.whatsapp:id/menuitem_copy", ":id/action_copy", ":id/btnCopy", ":id/copyButton". */
    static boolean isCopyId(String viewId) {
        if (viewId == null) return false;
        int i = viewId.indexOf(":id/");
        String n = (i >= 0 ? viewId.substring(i + 4) : viewId).toLowerCase(Locale.ROOT);
        if (n.contains("copyright")) return false;
        return n.matches("(.*_)?copy(_to_clipboard|_[a-z]+)?")
                || n.matches("(btn|ic|menu|action|item|tv|iv)copy(btn|button|icon|link|text|url|code)?")
                || n.matches("copy(btn|button|icon|link|text|url|code)");
    }

    /** A view id whose name says cut (never "shortcut", "cutoff", "execute", or "haircut"). */
    static boolean isCutId(String viewId) {
        if (viewId == null) return false;
        int i = viewId.indexOf(":id/");
        String n = (i >= 0 ? viewId.substring(i + 4) : viewId).toLowerCase(Locale.ROOT);
        if (n.contains("shortcut") || n.contains("cutoff") || n.contains("execute") || n.contains("haircut")) return false;
        return n.matches("(.*_)?cut(_[a-z]+)?");
    }

    /** System UI / OEM / keyboard clipboard overlay view ids. */
    static boolean isClipboardUiId(String viewId) {
        if (viewId == null) return false;
        int i = viewId.indexOf(":id/");
        if (i <= 0) return false;
        String pkg = viewId.substring(0, i);
        if (!isSystemUiOrClipboard(pkg) && !isKeyboardPkg(pkg)) return false;
        return viewId.substring(i + 4).toLowerCase(Locale.ROOT).matches("clipboard(_overlay|_popup|_toast|_chip|_preview)?(_ui|_view|_container|_content)?");
    }

    /**
     * Whether a System UI clipboard overlay event should start a read.
     * Keeps single-copy overlay redraws (seen up to ~6 s later) to one read, while allowing a second copy within 10 s
     * whenever the user clicked inside an app after the previous copy/overlay.
     */
    static boolean shouldAcceptOverlay(long now, long overlaySeenAt, long lastPullAt, long lastUserClickAt) {
        long baseline = Math.max(overlaySeenAt, lastPullAt);
        if (baseline <= 0) return true;
        if (lastUserClickAt > baseline + 500L) return true;
        return now - baseline >= 10_000L;
    }

    /**
     * Ignore System UI's own "Copied" popup/overlay right after Ferry put a Mac copy on the clipboard,
     * but never drop an explicit Copy tap by the user.
     */
    static boolean shouldSuppressForMacClip(int eventType, long sinceMacClipMs) {
        return eventType != CLICKED && sinceMacClipMs >= 0 && sinceMacClipMs < 2500L;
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
    static synchronized long syncAt() { return syncAt; }
    /** Restores persisted syncAt across process restarts while ignoring future timestamps from clock jumps. */
    static synchronized void loadSyncAt(long saved, long now) {
        if (saved > 0 && saved <= now + 60_000L && saved > syncAt) syncAt = saved;
    }
    /** An automatic send goes only for a copy newer than that; a copy stamped 0 (no time) counts as new. */
    static synchronized boolean isNew(long stamp) { return stamp <= 0 || stamp > syncAt; }
    /** Made within maxAgeMs before now (both System.currentTimeMillis); a copy with no time is not "recent". */
    static boolean recent(long stamp, long now, long maxAgeMs) { return stamp > 0 && stamp <= now && now - stamp <= maxAgeMs; }
    static synchronized void resetForTest() { syncAt = 0; }

    /** A phone copy held while there was no link (elapsedRealtime ms): why it is not sent once the Mac is back, or null to send.
     *  Older than 30 min: stale. A Mac copy that reached the phone after it: the newest copy wins, as on the Mac. */
    static String heldClipSkip(long heldAt, long now, long macClipAt) {
        if (now - heldAt > 30 * 60_000L) return "older than 30 min";
        if (macClipAt > heldAt) return "the Mac copied something newer";
        return null;
    }

    /**
     * Pure state machine for phone -> Mac clipboard delivery, confirmation (`clip_ok`), and retry across link drops
     * or handovers (Wi-Fi <-> USB <-> relay <-> direct). All timestamps use monotonic `elapsedRealtime` ms.
     */
    static final class ClipState {
        static final int INLINE_TEXT_LIMIT_BYTES = 1_500_000;
        static final long STALE_WINDOW_MS = 30 * 60_000L;

        static final class SendPlan {
            final long seq;
            final String text;
            SendPlan(long seq, String text) { this.seq = seq; this.text = text; }
        }

        private long nextSeq = 1;
        private long unconfirmedSeq;
        private String unconfirmedText;
        private long unconfirmedAt;
        private long heldSeq;
        private String heldText;
        private long heldAt;
        private String confirmedLast;
        private long macClipAt;

        synchronized long macClipAt() { return macClipAt; }
        synchronized boolean hasHeld() { return heldText != null; }
        synchronized long heldSeq() { return heldSeq; }
        synchronized SendPlan heldPlanFor(String text) {
            return (heldText != null && heldText.equals(text)) ? new SendPlan(heldSeq, heldText) : null;
        }

        synchronized SendPlan onLocalText(String text, boolean auto, boolean connected, long now) {
            if (text == null || text.isEmpty()) return null;
            if (auto && (text.equals(confirmedLast) || text.equals(unconfirmedText))) return null;
            if (!connected) {
                heldSeq = nextSeq++;
                heldText = text;
                heldAt = now;
                unconfirmedText = null;
                unconfirmedSeq = 0;
                return null;
            }
            heldText = null;
            heldSeq = 0;
            long seq = nextSeq++;
            unconfirmedSeq = seq;
            unconfirmedText = text;
            unconfirmedAt = now;
            return new SendPlan(seq, text);
        }

        /** Marks a copy (text or file URI) as applied from the Mac, clearing any older pending phone copy. */
        synchronized void onRemote(String value, long now) {
            confirmedLast = value;
            macClipAt = now;
            heldText = null;
            heldSeq = 0;
            unconfirmedText = null;
            unconfirmedSeq = 0;
        }

        /** Records a `clip_ok` receipt from the Mac; ignores stale receipts for older sequence numbers.
         *  When `fromBle` is true, also clears a matching offline `heldText` so reconnect won't re-send it. */
        synchronized boolean onConfirm(long seq, int len, boolean ok) {
            return onConfirm(seq, len, ok, false);
        }

        synchronized boolean onConfirm(long seq, int len, boolean ok, boolean fromBle) {
            boolean matched = false;
            if (unconfirmedText != null) {
                boolean match = seq > 0 ? (seq == unconfirmedSeq) : (len <= 0 || unconfirmedText.length() == len);
                if (match) {
                    if (ok) confirmedLast = unconfirmedText;
                    unconfirmedText = null;
                    unconfirmedSeq = 0;
                    matched = true;
                }
            }
            if (fromBle && heldText != null) {
                boolean match = seq > 0 ? (seq == heldSeq) : (len <= 0 || heldText.length() == len);
                if (match) {
                    if (ok) confirmedLast = heldText;
                    heldText = null;
                    heldSeq = 0;
                    matched = true;
                }
            }
            return matched;
        }

        /** Moves an unconfirmed copy into `held` when a session closes or is replaced before `clip_ok`. */
        synchronized String onLinkClosed(long now) {
            if (unconfirmedText == null) return null;
            String t = unconfirmedText;
            long at = unconfirmedAt;
            long seq = unconfirmedSeq;
            unconfirmedText = null;
            unconfirmedSeq = 0;
            if (heldText != null || now - at > STALE_WINDOW_MS || macClipAt > at) return null;
            heldText = t;
            heldAt = at;
            heldSeq = seq;
            return t;
        }

        /** Returns the held copy to send (allocating a fresh seq and tracking unconfirmed), or null if stale/superseded. */
        synchronized SendPlan takeHeld(long now, String[] skipReasonOut) {
            if (heldText == null) return null;
            String t = heldText;
            long at = heldAt;
            heldText = null;
            heldSeq = 0;
            String why = heldClipSkip(at, now, macClipAt);
            if (why != null) {
                if (skipReasonOut != null && skipReasonOut.length > 0) skipReasonOut[0] = why;
                return null;
            }
            long seq = nextSeq++;
            unconfirmedSeq = seq;
            unconfirmedText = t;
            unconfirmedAt = now;
            return new SendPlan(seq, t);
        }

        /** Records a file URI sent/received on clipboard so auto sends skip duplicates until a new copy replaces it. */
        synchronized void setConfirmedFile(String uriStr) { confirmedLast = uriStr; }
        synchronized boolean isSameConfirmedFile(String uriStr) { return uriStr != null && uriStr.equals(confirmedLast); }
        synchronized void clearConfirmedIfMatches(String value) { if (value != null && value.equals(confirmedLast)) confirmedLast = null; }
    }
}
