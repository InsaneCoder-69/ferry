package io.github.ferry_mtp.ferry;

import android.content.Context;

/**
 * Waking the phone from far away (P3.3, P3.6). One entry point for both builds:
 * - github build: Firebase Cloud Messaging when Google Play services is on the phone and push is configured
 *   (android/push.properties at build time), else UnifiedPush;
 * - fdroid build: UnifiedPush only (no Google code in that APK at all, P3.9).
 * The address the Mac's relay pushes to is stored in the link prefs: "pushToken" (FCM) or "pushEndpoint"
 * (UnifiedPush); LinkService.pushTokenChanged tells the relay. A wake calls LinkService.wakeFromPush.
 */
final class Push {
    private Push() {}

    /** Starts whichever push service this phone can use; safe to call on every service start. */
    static void start(Context c) {
        Context app = c.getApplicationContext();
        if (Flavor.startFcm(app)) return;                            // github build, configured, Play services present
        // Clear an old FCM token only on the F-Droid flavor (never on a transient Play services update/disable).
        if ("fdroid".equals(Flavor.NAME) && SecretBox.get(LinkService.prefs(app), "pushToken") != null) {
            LinkService.prefs(app).edit().remove("pushToken").apply();
            LinkService.pushTokenChanged(app);
        }
        UnifiedPushReceiver.register(app);                           // fdroid, or no Play services, or not configured
    }

    /** "fcm", "unifiedpush" or "" (none yet): which address the relay has for this phone. */
    static String kind(Context c) {
        android.content.SharedPreferences p = LinkService.prefs(c);
        if (SecretBox.get(p, "pushToken") != null) return "fcm";
        if (SecretBox.get(p, "pushEndpoint") != null) return "unifiedpush";
        return "";
    }

}
