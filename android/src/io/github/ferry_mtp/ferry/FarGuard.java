package io.github.ferry_mtp.ferry;

/**
 * P3.4 / P3.5 rule, the phone's half (the Mac's is Sources/LinkCore/FarGuard.swift, same cases): Phone Screen and
 * files over 20 MB stay on local links (cable, Wi-Fi, the phone's own network). Far apart they may use a direct path
 * only when the person turned on "Phone Screen and Big Files over Mobile Data" on the Mac (the phone learns it in the
 * Mac's "relay" message, field bigOverData); never the relay. Pure: checked by FarGuardTest on the build machine.
 */
final class FarGuard {
    private FarGuard() {}

    /** Files above this size are "big" (decimal MB, as the Mac's transfer bar shows sizes). */
    static final long BIG_FILE_BYTES = 20_000_000L;
    /** Pref (SharedPreferences "link") holding the Mac's opt-in. */
    static final String PREF = "macBigOverData";

    static final int ALLOW = 0, RELAY = 1, RELAY_SETTING_ON = 2, SETTING_OFF = 3;

    /** ALLOW, or why big things may not go on a link of this kind (Link.kind(): usb, wifi, relay, direct). */
    static int why(String kind, boolean overData) {
        if ("relay".equals(kind)) return overData ? RELAY_SETTING_ON : RELAY;
        if ("direct".equals(kind)) return overData ? ALLOW : SETTING_OFF;
        return ALLOW;
    }

    static int screen(String kind, boolean overData) { return why(kind, overData); }

    /**
     * A file to the Mac. An unknown size (negative: some apps don't say) is treated as big far apart, since it could be
     * anything; on a local link it always goes.
     */
    static int file(String kind, boolean overData, long bytes) {
        if (bytes >= 0 && bytes <= BIG_FILE_BYTES) return ALLOW;
        return why(kind, overData);
    }

    /** The phone's notification for a share that was not sent: {title, text}. */
    static String[] fileNote(String name, long bytes, int why) {
        String size = bytes >= 0 ? String.format(java.util.Locale.ROOT, " (%.1f MB)", bytes / 1e6) : "";
        String text = "Files over 20 MB go to your Mac only when your phone is near it (same Wi-Fi or the cable), never through the far-apart relay. Share it again then.";
        if (why == RELAY_SETTING_ON) text += " It can also go once a direct path to the Mac forms.";
        else if (why == RELAY || why == SETTING_OFF)
            text += " To send big files over mobile data, turn on “Phone Screen and Big Files over Mobile Data” in Ferry's menu on your Mac.";
        return new String[]{"Not sent: " + name + size, text};
    }

    /** The "why" field of photo_refused (the Mac's FarGuard.why(wire:) reads it). */
    static String wireName(int why) {
        return why == RELAY ? "relay" : why == RELAY_SETTING_ON ? "relay_on" : why == SETTING_OFF ? "setting_off" : "";
    }

    /** The phone's "This screen" tile far apart: one line, said on the phone. */
    static String screenToast(int why) {
        String s = "Phone Screen works when your phone is near your Mac (same Wi-Fi or the cable).";
        if (why == RELAY || why == SETTING_OFF) s += " To use it far apart, turn on \u201cPhone Screen and Big Files over Mobile Data\u201d on the Mac.";
        return s;
    }

    /** P5.3: the phone's status line once linked (starts with "Connected": MainActivity keys on it). */
    static String connectedLine(String mac, String kind, boolean overData) {
        if ("relay".equals(kind)) return "Connected to " + mac + " far apart. Phone Screen and big files wait until you're near (same Wi-Fi or the cable).";
        if ("direct".equals(kind)) return overData ? "Connected to " + mac + " far apart, directly. Phone Screen and big files use mobile data."
                : "Connected to " + mac + " far apart, directly. Phone Screen and big files wait until you're near, or turn on \u201cPhone Screen and Big Files over Mobile Data\u201d on the Mac.";
        return "Connected to " + mac;
    }

    /** P5.3: the line under "Not connected" on Ferry's screen (paired). */
    static String notConnectedDetail(boolean bluetooth) {
        return "Reconnects on its own when the Mac is on the same Wi-Fi or the cable is plugged in."
                + (bluetooth ? " Meanwhile Ring and Clipboard can still go over Bluetooth." : "");
    }

    /** The reason sent with mirror_state off when the phone itself holds Phone Screen. */
    static final String SCREEN_REASON = "waits until you're near";
}
