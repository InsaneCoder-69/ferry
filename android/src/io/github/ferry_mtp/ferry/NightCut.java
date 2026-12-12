package io.github.ferry_mtp.ferry;

/**
 * The "night standby" hint (MASTER-PLAN P1.1, 3.25 c), evidence-gated: a hint only after the phone really cut its own
 * network at night. Pure Java (host-tested by NightCutTest); LinkService feeds it events and keeps its state in prefs.
 *
 * A cut counts when the default network is lost or blocked between 22:00 and 08:00 local time, with the screen off
 * and the phone idle (screen off for at least 5 min), and it lasts 10 min or more (until the network is back or the
 * next link). Only the latest one is kept; it goes to the Mac once on the next link, then is cleared.
 */
final class NightCut {
    static final long IDLE_MS = 5 * 60_000L, MIN_MS = 10 * 60_000L;

    /** A cut under way: when it began (wall clock ms), 0 = none. */
    long startedAt;
    boolean startDoze;
    /** The latest finished cut, waiting for the next link: at (ms), minutes, Doze. at == 0: none. */
    long reportAt; int reportMin; boolean reportDoze;

    static boolean night(int hour) { return hour >= 22 || hour < 8; }

    /** The network went (lost or blocked). hour: local hour now; screenOffFor: ms the screen has been off (-1: on). */
    void lost(long now, int hour, long screenOffFor, boolean doze) {
        if (startedAt != 0) return;                                // already under way: keep the first moment
        if (!night(hour) || screenOffFor < IDLE_MS) return;        // daytime, screen on, or not idle yet
        startedAt = now; startDoze = doze;
    }

    /** The network is back, or a link came up. True when this ended a cut that counts (then a report is waiting). */
    boolean ended(long now) {
        long at = startedAt; startedAt = 0;
        if (at == 0 || now - at < MIN_MS) return false;
        reportAt = at; reportMin = (int) ((now - at) / 60_000L); reportDoze = startDoze;
        return true;
    }

    /** The waiting report, once: {at, min, doze(0/1)}, or null. Clears it. */
    long[] take() {
        if (reportAt == 0) return null;
        long[] r = { reportAt, reportMin, reportDoze ? 1 : 0 };
        reportAt = 0; reportMin = 0; reportDoze = false;
        return r;
    }

    // ---- wording by maker (Build.MANUFACTURER), shared with the Mac's text

    static String family(String maker) {
        String m = maker == null ? "" : maker.toLowerCase(java.util.Locale.ROOT);
        if (m.contains("realme") || m.contains("oppo") || m.contains("oneplus")) return "oplus";
        if (m.contains("xiaomi") || m.contains("redmi") || m.contains("poco")) return "xiaomi";
        return "other";
    }

    /** The setting to turn off, in the phone's own words. */
    static String setting(String maker) {
        switch (family(maker)) {
            case "oplus": return "“Sleep standby optimisation” (Battery → More settings)";
            case "xiaomi": return "the battery saver's night setting (Battery)";
            default: return "the battery or sleep setting that cuts the network at night";
        }
    }

    /** The phone's one line under setup. */
    static String phoneLine(String maker, int startHour, int startMinute, int min) {
        String when = String.format(java.util.Locale.ROOT, "%02d:%02d", startHour, startMinute);
        String what = family(maker).equals("other") ? "Your phone cut its network at night" : "Your phone turned off its network at night";
        return what + " (from " + when + " for " + min + " min), so your Mac lost it. Turn off " + setting(maker) + ".";
    }

    /** Settings screens to try in order (package/activity); then the battery page, then Settings. */
    static String[] components(String maker) {
        switch (family(maker)) {
            case "oplus": return new String[]{
                    "com.oplus.battery/com.oplus.powermanager.fuelgaue.PowerUsageModelActivity",
                    "com.coloros.oppoguardelf/com.coloros.powermanager.fuelgaue.PowerUsageModelActivity",
                    "com.coloros.oppoguardelf/com.coloros.powermanager.fuelgaue.PowerConsumptionActivity"};
            case "xiaomi": return new String[]{"com.miui.securitycenter/com.miui.powercenter.PowerSettings"};
            default: return new String[0];
        }
    }
}
