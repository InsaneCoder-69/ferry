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
        check(!CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "io.github.ferry_mtp.ferry", null, "Copied to clipboard", null, null, null), "Ferry's own package ignored");
        check(!CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "", null, "Sent to Mac by Ferry: copied", null, null, null), "Ferry's own words when pkg unknown");
        check(CopySignal.looksLikeCopy(CopySignal.NOTIFICATION, "com.app", null, "Copied \"ferry\"", null, null, null), "copying the word ferry from another app still counts");
        check(click("Copy image") && click("Copy selection") && click("Copy share link") && click("Copy path") && click("Copy!"), "expanded copy labels");
        check(!click("Copy file") && !click("Copy to folder"), "non-clipboard copy labels rejected");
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

        // Overlay redraw suppression vs back-to-back copies after a user click.
        check(CopySignal.shouldAcceptOverlay(1_000, 0, 0, 0), "first overlay accepted");
        check(!CopySignal.shouldAcceptOverlay(6_200, 200, 350, 0), "single-copy overlay redraw at 6 s suppressed");
        check(CopySignal.shouldAcceptOverlay(3_100, 200, 350, 3_000), "second copy after user click within 10 s accepted");
        check(CopySignal.shouldAcceptOverlay(10_500, 200, 350, 0), "overlay after 10 s accepted");
        check(!CopySignal.shouldSuppressForMacClip(CopySignal.CLICKED, 500), "explicit Copy tap not dropped right after Mac clip");
        check(CopySignal.shouldSuppressForMacClip(CopySignal.CONTENT, 500), "overlay right after Mac clip suppressed");
        check(!CopySignal.shouldSuppressForMacClip(CopySignal.CONTENT, 3_000), "overlay after 2.5 s allowed");

        // OEM System UI overlay ids and persisted syncAt guard.
        check(CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.oplus.systemui", null, "", null, "com.oplus.systemui:id/clipboard_popup_ui", null), "OEM overlay id");
        check(CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.android.systemui", null, "Copied text", null, null, null), "System UI content copied text");
        CopySignal.resetForTest();
        CopySignal.loadSyncAt(100_000, 10_000);
        check(CopySignal.isNew(20_000), "future saved syncAt ignored");
        CopySignal.loadSyncAt(9_000, 10_000);
        check(!CopySignal.isNew(8_000) && CopySignal.isNew(9_500), "valid saved syncAt restored");

        // ClipState: seq-matched receipts, handover promotion, and remote clearing.
        CopySignal.ClipState cs = new CopySignal.ClipState();
        CopySignal.ClipState.SendPlan p1 = cs.onLocalText("one", true, true, 1_000);
        CopySignal.ClipState.SendPlan p2 = cs.onLocalText("two", true, true, 2_000);
        check(p1 != null && p2 != null && p2.seq > p1.seq, "ClipState monotonic seq");
        check(!cs.onConfirm(p1.seq, 3, true), "ClipState ignores stale seq receipt");
        check(cs.onLocalText("two", true, true, 2_500) == null, "ClipState dedupes in-flight auto duplicate");
        check(cs.onLinkClosed(3_000) != null && cs.hasHeld(), "ClipState promotes unconfirmed on close/handover");
        String[] skip = {null};
        CopySignal.ClipState.SendPlan retry = cs.takeHeld(4_000, skip);
        check(retry != null && "two".equals(retry.text) && retry.seq > p2.seq, "ClipState resends held with fresh seq");
        check(cs.onConfirm(retry.seq, 3, true), "ClipState confirms retry");
        check(cs.onLocalText("two", true, true, 5_000) == null, "ClipState dedupes confirmed auto duplicate");
        check(cs.onLocalText("two", false, true, 5_100) != null, "ClipState allows manual resend");
        cs.onRemote("from mac", 6_000);
        check(cs.onLocalText("three", true, false, 5_500) == null && cs.takeHeld(7_000, skip) == null, "ClipState drops held older than Mac copy");

        // Cut actions, camelCase copy ids, multilingual copy buttons, and OEM/keyboard coverage.
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "Cut", null, null, "Copy", "Cut"), "Cut button triggers sync");
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", null, "com.app:id/action_cut", null, null), "action_cut id triggers sync");
        check(!CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "Shortcut", null, "com.app:id/shortcut_btn", "Copy", "Cut"), "shortcut rejected");
        check(CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", null, "com.app:id/btnCopy", null, null)
                && CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", null, "com.app:id/copyButton", null, null)
                && CopySignal.looksLikeCopy(CopySignal.CLICKED, "com.app", null, "", null, "com.app:id/btn_copy_to_clipboard", null, null), "camelCase and copy_to_clipboard ids");
        check(click("कॉपी करें") && click("Copiar enlace") && click("Copier") && click("Link kopieren"), "multilingual copy labels");
        check(CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.samsung.android.app.clipboardedge", null, "Clipboard", null, null, null), "Samsung clipboard edge");
        check(CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.vivo.clipboard", null, "Copied text", null, null, null), "vivo clipboard");
        check(CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.miui.systemui", null, "", null, "com.miui.systemui:id/clipboard_ui", null), "Xiaomi overlay id");
        check(!CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.google.android.inputmethod.latin", null, "hello world", null, null, null), "Gboard typing ignored");
        check(!CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.samsung.android.honeyboard", null, "typing text", null, null, null), "Samsung Keyboard typing ignored");
        check(CopySignal.looksLikeCopy(CopySignal.CONTENT, "com.google.android.inputmethod.latin", null, "Copied to clipboard", null, null, null), "Gboard copy chip accepted");

        // BLE confirmation clears heldText only when seq (or legacy length) matches, preventing stale same-length acks from dropping newer copies.
        CopySignal.ClipState bleCs = new CopySignal.ClipState();
        check(bleCs.onLocalText("test", true, false, 1_000) == null && bleCs.hasHeld(), "offline text held for BLE");
        long s1 = bleCs.heldSeq();
        check(bleCs.onLocalText("abcd", true, false, 1_100) == null && bleCs.heldSeq() > s1, "second offline text replaces with higher seq");
        long s2 = bleCs.heldSeq();
        check(!bleCs.onConfirm(s1, 4, true, true) && bleCs.hasHeld(), "stale same-length BLE ack does not clear newer heldText");
        check(!bleCs.onConfirm(s2, 4, true, false) && bleCs.hasHeld(), "non-BLE ack does not clear heldText");
        check(bleCs.onConfirm(s2, 4, true, true) && !bleCs.hasHeld(), "matching BLE seq ack clears heldText");
        check(bleCs.onLocalText("abcd", true, true, 2_000) == null, "BLE-confirmed copy deduped on reconnect");
        check(bleCs.onLocalText("newer", true, false, 2_100) == null && bleCs.heldPlanFor("abcd") == null && bleCs.heldPlanFor("newer") != null,
                "heldPlanFor prevents deduped re-copy from reusing an older held seq");

        System.out.println("CopySignalTest: " + (n - failed) + " of " + n + " checks passed");
        if (failed > 0) System.exit(1);
    }
}
