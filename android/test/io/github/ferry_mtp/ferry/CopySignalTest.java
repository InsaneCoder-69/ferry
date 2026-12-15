package io.github.ferry_mtp.ferry;

/** CopySignal: which accessibility events mean a copy (phone clipboard to the Mac, automatically). */
public class CopySignalTest {
    static int failed, n;
    static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("FAIL " + what); } }
    static boolean click(String text) { return CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", "android.widget.Button", text, null, null, "Copy"); }

    public static void main(String[] a) {
        // Taps on a Copy button or menu item.
        check(click("Copy"), "the text toolbar's Copy");
        check(click("Copy link") && click("Copy text") && click("copy to clipboard") && click("Copy UPI ID"), "Copy menu items");
        check(!click("Copyright 2026") && !click("Copy of report.pdf") && !click("Cancel") && !click(""), "not a copy");
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "Kopieren", null, null, "Kopieren"), "the phone's own word for Copy");
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", "Copy", null, "Copy"), "an icon button: the tapped view says Copy");
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.whatsapp", null, "", null, "com.whatsapp:id/menuitem_copy", "Copy"), "a view id naming copy");
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", null, "com.app:id/action_copy", null)
                && CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", null, "com.app:id/copy_link", null), "more copy ids");
        check(!CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", null, "com.app:id/copyright_text", null)
                && !CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", null, "com.app:id/send", null), "ids that are not copy");
        check(!CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "Share", "Copy", null, "Copy"), "the event's own text wins over the view's");

        // Android 13+ clipboard overlay, whatever its text (a preview can be long).
        String longPreview = "Copied. " + "lorem ipsum ".repeat(30);
        check(CopySignal.looksLikeCopy(CopySignal.WINDOW_STATE, "com.android.systemui", "com.android.systemui.clipboardoverlay.ClipboardOverlayView", "", null, null, null), "overlay by class");
        check(CopySignal.looksLikeCopy(CopySignal.WINDOW_STATE, "com.android.systemui", "android.widget.FrameLayout", longPreview, null, null, null), "overlay with a long preview");
        check(!CopySignal.looksLikeCopy(CopySignal.WINDOW_STATE, "com.android.systemui", "android.widget.FrameLayout", "Notification shade", null, null, null), "other System UI windows");

        // Toasts and app windows.
        check(CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "com.app", "android.widget.Toast$TN", "Copied to clipboard", null, null, null), "the toast");
        check(CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "com.app", null, "Link copied", null, null, null), "Link copied");
        check(CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "com.app", null, "कॉपी किया गया", null, null, null), "Hindi");
        check(CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "com.app", null, "Copiado al portapapeles", null, null, null), "Spanish");
        check(!CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "com.app", null, "Sent to Mac by Ferry: copied", null, null, null), "Ferry's own words");
        check(!CopySignal.looksLikeCopy(CopySignal.WINDOW_STATE, "com.app", null, longPreview, null, null, null), "an app's long page text");
        check(!CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "com.app", null, "New message", null, null, null), "an ordinary toast");
        check(!CopySignal.looksLikeCopy(2048, "com.app", null, "Copied", null, null, null), "other event types");

        // Seen on the Android 16 emulator, 12-15: the text toolbar's Copy has the same text and description, and the
        // overlay's window event is bare while its view is "clipboard_ui". Both were missed before.
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.google.android.contacts", "android.widget.LinearLayout", "Copy Copy", null, null, "Copy"), "Copy said twice (text + description)");
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "Copy link Copy link", null, null, "Copy"), "Copy link said twice");
        check(!CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "Copy Cut", null, null, "Copy"), "two different words are not doubled");
        check(CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.android.systemui", "android.view.ViewGroup", "Clipboard", null, "com.android.systemui:id/clipboard_ui", null), "the overlay's view");
        check(CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.android.systemui", null, "", null, "com.android.systemui:id/clipboard_overlay_view", null), "a maker's overlay id");
        check(!CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.android.systemui", null, "", null, "com.android.systemui:id/notification_panel", null), "other System UI views");
        check(!CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.app", null, "Clipboard", null, "com.app:id/clipboard_ui", null), "an app's own clipboard view");

        // Which copy is newest: the Mac's copy landing on the phone at t=100 means an older phone copy (t=90) isn't sent
        // when Ferry opens, and a newer one (t=120) is, once.
        CopySignal.resetForTest();
        check(CopySignal.isNew(90), "nothing synced yet: any copy is new");
        CopySignal.synced(100);
        check(!CopySignal.isNew(90) && !CopySignal.isNew(100), "older than the Mac's copy: not sent");
        check(CopySignal.isNew(120), "a newer phone copy goes");
        CopySignal.synced(120);
        check(!CopySignal.isNew(120), "and only once");
        CopySignal.synced(110);
        check(!CopySignal.isNew(115), "the newest time only moves forward");
        check(CopySignal.isNew(0), "an app that set no time: treated as new, as before");

        check(CopySignal.recent(1_000, 61_000, 600_000) && !CopySignal.recent(1_000, 700_000, 600_000), "catch-up: only a recent copy");
        check(!CopySignal.recent(0, 5_000, 600_000) && !CopySignal.recent(9_000, 5_000, 600_000), "no time, or a time from before a restart: not recent");

        // A copy made while apart, sent when the Mac is back.
        check(CopySignal.heldClipSkip(1_000, 61_000, 0) == null, "held copy goes when the Mac is back");
        check(CopySignal.heldClipSkip(1_000, 1_000 + 31 * 60_000L, 0) != null, "held copy older than 30 min stays");
        check(CopySignal.heldClipSkip(1_000, 5_000, 2_000) != null && CopySignal.heldClipSkip(3_000, 5_000, 2_000) == null, "a newer Mac copy wins; an older one doesn't");
        System.out.println("CopySignalTest: " + (n - failed) + " of " + n + " checks passed");
        if (failed > 0) System.exit(1);
    }
}
