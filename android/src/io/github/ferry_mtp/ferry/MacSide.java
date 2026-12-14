package io.github.ferry_mtp.ferry;

/**
 * The phone's side of features that used to go one way only (owner, 12-14): ring the Mac, play, pause and skip what
 * plays on the Mac, and the Mac's battery. Pure; LinkService and MainActivity do the sending and showing.
 * The Mac's half is Sources/LinkCore/MacSide.swift; the same vectors are in test/.../MacSideTest.java.
 */
final class MacSide {
    private MacSide() {}

    static final int RING_SECONDS = 30;

    /** The only media commands the phone sends; the Mac refuses anything else too. */
    static boolean mediaCmdOk(String cmd) {
        return "play_pause".equals(cmd) || "next".equals(cmd) || "previous".equals(cmd);
    }

    /** What the phone says after a media command: nothing when it worked (the music itself shows it). */
    static String mediaResultText(boolean ok, String why) {
        if (ok) return null;
        if ("nothing_else_playing".equals(why)) return "Nothing else is playing on your Mac (only this phone's music)";
        if ("needs_accessibility".equals(why)) return "On the Mac, turn on Ferry in Privacy & Security > Accessibility to control its media";
        return "Your Mac couldn't do that";
    }

    /** -1 when unknown: the line stays hidden. */
    static int pct(Object v) {
        if (!(v instanceof Number)) return -1;
        double d = ((Number) v).doubleValue();
        if (Double.isNaN(d)) return -1;
        return (int) Math.max(0, Math.min(100, Math.round(d)));
    }

    static String batteryLine(int pct, boolean charging) {
        if (pct < 0) return null;
        return "Mac battery " + pct + "%" + (charging ? ", charging" : "");
    }

    /** Warns once when the Mac gets low and isn't charging; again only after it charged or climbed back over 20%. */
    static final class LowWarn {
        static final int LOW = 15, REARM = 20;
        private boolean warned;
        boolean shouldWarn(int pct, boolean charging) {
            if (pct < 0) return false;
            if (charging || pct > REARM) { warned = false; return false; }
            if (pct <= LOW && !warned) { warned = true; return true; }
            return false;
        }
    }
}
