package io.github.ferry_mtp.ferry;

/** Host-side check of PhoneLane (run by build.sh, not packed): the ask rule, the question (same vectors as the Mac's
 *  PhoneLaneTests), the path the Mac pulls from, and what lane_done means. */
public final class PhoneLaneTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("PhoneLaneTest FAIL " + what); } }

    public static void main(String[] a) {
        // When to ask.
        check(PhoneLane.shouldAsk(50_000_000, "usb", false, false, "", false), "50 MB on the cable: ask");
        check(!PhoneLane.shouldAsk(49_999_999, "usb", false, false, "", false), "under 50 MB: no question");
        check(!PhoneLane.shouldAsk(-1, "usb", false, false, "", false), "unknown size: no question");
        for (String k : new String[]{"wifi", "direct", "relay", ""}) check(!PhoneLane.shouldAsk(900_000_000, k, false, false, "", false), k + ": not the cable");
        check(!PhoneLane.shouldAsk(900_000_000, "usb", true, false, "", false), "clipboard file: never");
        check(!PhoneLane.shouldAsk(900_000_000, "usb", false, true, "", false), "Recent Photos (the Mac asked): never");
        check(!PhoneLane.shouldAsk(900_000_000, "usb", false, false, "phone locked", false), "can't reach file mode now: no question");
        check(PhoneLane.shouldAsk(900_000_000, "usb", false, false, null, false), "no blocker known: ask");
        check(!PhoneLane.shouldAsk(900_000_000, "usb", false, false, "", true), "another transfer running: no question");
        check(PhoneLane.ASK_MIN_BYTES == 50_000_000L, "same threshold as the Mac's askMinBytes");

        // The question, word for word the Mac's (PhoneLaneTests.swift).
        String[] q = PhoneLane.question(1_073_741_824L, 1, "MacBook Air", true);
        check(q[0].equals("Send 1.1 GB to MacBook Air over the cable?"), q[0]);
        check(q[1].equals("Fast lane: about 40 MB/s, about 27 s. While it copies, everything else (clipboard, notifications, Phone Screen, control) moves to Wi-Fi and keeps working, then comes back to the cable.\n\n"
                + "Cable link: about 15 MB/s, about 72 s. Everything stays on the cable and keeps working."), q[1]);
        q = PhoneLane.question(3_000_000_000L, 1, "", false);
        check(q[0].equals("Send 3.0 GB to your Mac over the cable?"), q[0]);
        check(q[1].startsWith("Fast lane: about 40 MB/s, about 75 s. While it copies, everything else (clipboard, notifications, Phone Screen, control) pauses, because the phone and this Mac share no Wi-Fi;"), q[1]);
        check(q[1].endsWith("Cable link: about 15 MB/s, about 3 min. Everything stays on the cable and keeps working."), q[1]);
        q = PhoneLane.question(52_000_000L, 1, "Mac", true);
        check(q[0].equals("Send 0.1 GB to Mac over the cable?") && q[1].contains("about 2 s") && q[1].contains("about 4 s"), q[0] + " " + q[1]);
        check(PhoneLane.question(3_000_000_000L, 3, "Mac", true)[0].equals("Send 3 files, 3.0 GB to Mac over the cable?"), "several files");

        // Where the Mac finds it in file mode.
        check("/Download/a.mkv".equals(PhoneLane.mtpPath("external_primary", "Download/", "a.mkv", null)), "MediaStore Download");
        check("/DCIM/Camera/VID_1.mp4".equals(PhoneLane.mtpPath("external_primary", "DCIM/Camera/", "VID_1.mp4", null)), "camera video");
        check("/Movies/x.mp4".equals(PhoneLane.mtpPath("external_primary", "Movies", "x.mp4", null)), "relative path without its slash");
        check(PhoneLane.mtpPath("1234-abcd", "DCIM/", "a.jpg", null) == null, "SD card: copied first");
        check(PhoneLane.mtpPath("external_primary", "Android/media/com.whatsapp/", "v.mp4", null) == null, "Android/ is hidden in file mode: copied first");
        check(PhoneLane.mtpPath(null, null, "a.mkv", null) == null, "another app's file (no path): copied first");
        check("/Download/sub/a.zip".equals(PhoneLane.mtpPath(null, null, "a.zip", "primary:Download/sub/a.zip")), "Files app document id");
        check(PhoneLane.mtpPath(null, null, "a", "1234-ABCD:Download/a") == null, "SD card document: copied first");
        check(PhoneLane.mtpPath(null, null, "a", "primary:Android/data/x/a") == null, "Android/data document: copied first");
        check(PhoneLane.mtpPath("external_primary", "Download/../", "a", null) == null, "never a .. path");
        check(PhoneLane.mtpPath("external_primary", "Download/", "a\\b", null) == null, "never a backslash");
        check(PhoneLane.COPY_DIR.equals("Download/Ferry/"), "staging folder");

        // lane_done.
        check(PhoneLane.finished("ok") == Boolean.TRUE && PhoneLane.finished("cancelled") == Boolean.TRUE, "ok / cancelled: done");
        check(PhoneLane.finished("running") == null, "running: wait");
        check(PhoneLane.finished("failed") == Boolean.FALSE && PhoneLane.finished("unknown") == Boolean.FALSE && PhoneLane.finished(null) == Boolean.FALSE, "else: cable link");
        check(PhoneLane.waitMs(1_000_000_000L) == 240_000 + 200_000, "1 GB: 4 min + 200 s at 5 MB/s");

        System.out.println("PhoneLaneTest: " + (n - failed) + " checks passed, " + failed + " failed");
        if (failed > 0) System.exit(1);
    }
}
