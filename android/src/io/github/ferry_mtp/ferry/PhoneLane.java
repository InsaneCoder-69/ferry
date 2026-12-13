package io.github.ferry_mtp.ferry;

/**
 * 12-13 (owner): a big file the phone sends to the Mac over the cable asks, like the Mac's own sends do: fast lane (the
 * Mac pulls it over the phone's file mode, ~40 MB/s; the rest moves to Wi-Fi or pauses) or the cable link (~15 MB/s;
 * everything stays). Nothing is remembered: every share asks. Pure rules (no android.* types), checked on the host by
 * PhoneLaneTest with the same vectors as the Mac's CableCopyTests. LinkService wires them; the protocol is in
 * LinkCore/CableCopy.swift (PhoneLane).
 */
final class PhoneLane {
    private PhoneLane() {}

    /** Same as the Mac's CableCopy.askMinBytes: smaller files go over the cable link with no question (switching the
     *  USB mode and back takes longer than such a copy does). */
    static final long ASK_MIN_BYTES = 50_000_000L;
    static final double FAST_RATE = 40e6, LINK_RATE = 15e6;
    static final String FAST = "Fast lane", LINK = "Cable link";
    /** Where a file the Mac can't reach in file mode is copied first (and removed once the Mac has it). */
    static final String COPY_DIR = "Download/Ferry/";

    /**
     * Whether to ask before a send to the Mac.
     * @param linkKind the link's kind now ("usb" is the cable link); blocker: FerryInput.usbFilesBlocker ("" = the
     *        phone can switch to file mode); clip: a clipboard file; macAsked: the Mac asked for it (Recent Photos);
     *        busy: another transfer runs on the phone (leaving the cable link would cut it).
     */
    static boolean shouldAsk(long size, String linkKind, boolean clip, boolean macAsked, String blocker, boolean busy) {
        return !clip && !macAsked && size >= ASK_MIN_BYTES && "usb".equals(linkKind) && (blocker == null || blocker.isEmpty()) && !busy;
    }

    /** The question's title and text, word for word the Mac's (CableCopy.laneQuestionFromPhone). */
    static String[] question(long size, int files, String mac, boolean sameWifi) {
        String what = files == 1 ? String.format(java.util.Locale.ROOT, "%.1f GB", size / 1e9)
                : String.format(java.util.Locale.ROOT, "%d files, %.1f GB", files, size / 1e9);
        String title = "Send " + what + " to " + (mac == null || mac.isEmpty() ? "your Mac" : mac) + " over the cable?";
        String rest = sameWifi
                ? "everything else (clipboard, notifications, Phone Screen, control) moves to Wi-Fi and keeps working, then comes back to the cable"
                : "everything else (clipboard, notifications, Phone Screen, control) pauses, because the phone and this Mac share no Wi-Fi; it comes back on the cable when the copy ends";
        String text = FAST + ": about 40 MB/s, " + secs(size, FAST_RATE) + ". While it copies, " + rest + ".\n\n"
                + LINK + ": about 15 MB/s, " + secs(size, LINK_RATE) + ". Everything stays on the cable and keeps working.";
        return new String[]{title, text};
    }

    static String secs(long size, double rate) {
        int s = (int) Math.ceil(size / rate);
        return s < 90 ? "about " + Math.max(s, 1) + " s" : "about " + Math.round(s / 60.0) + " min";
    }

    /**
     * The path the Mac walks in the phone's file mode (MTP shows internal storage from its root), or null when the
     * file isn't there as itself and is copied to {@link #COPY_DIR} first.
     * @param volume MediaStore VOLUME_NAME ("external_primary" is internal storage; SD cards have other names);
     * @param relativePath MediaStore RELATIVE_PATH ("Download/", "DCIM/Camera/");
     * @param docId a DocumentsProvider id from com.android.externalstorage.documents ("primary:Download/a.mkv");
     * Android/ is hidden from file mode since Android 11, so never a path there.
     */
    static String mtpPath(String volume, String relativePath, String name, String docId) {
        if (relativePath != null && name != null && !name.isEmpty() && "external_primary".equals(volume)) {
            String r = relativePath.startsWith("/") ? relativePath.substring(1) : relativePath;
            if (!r.isEmpty() && !r.endsWith("/")) r += "/";
            if (plain(r + name) && !r.toLowerCase(java.util.Locale.ROOT).startsWith("android/")) return "/" + r + name;
        }
        if (docId != null && docId.startsWith("primary:")) {
            String r = docId.substring("primary:".length());
            if (plain(r) && !r.isEmpty() && !r.toLowerCase(java.util.Locale.ROOT).startsWith("android/")) return "/" + r;
        }
        return null;
    }

    /** No empty, "." or ".." parts and no backslash: the Mac refuses anything else (PhoneLane.components). */
    static boolean plain(String rel) {
        if (rel.contains("\\")) return false;
        for (String p : rel.split("/", -1)) if (p.isEmpty() || p.equals(".") || p.equals("..")) return false;
        return true;
    }

    /** What the phone does with the Mac's lane_done state: true = done (sent, or the person cancelled on the Mac);
     *  false = send it over the cable link; null = still running, keep waiting. */
    static Boolean finished(String state) {
        if ("ok".equals(state) || "cancelled".equals(state)) return Boolean.TRUE;
        if ("running".equals(state)) return null;
        return Boolean.FALSE;      // failed, unknown (the Mac restarted), anything new
    }

    /** How long the phone waits for the pull before it sends over the cable link itself: the person's tap (2 min), the
     *  switch, the copy at a slow 5 MB/s, and a margin. Counted while no answer comes at all. */
    static long waitMs(long size) { return 120_000 + 60_000 + size / 5_000 + 60_000; }
}
