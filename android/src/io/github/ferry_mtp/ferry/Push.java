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
        // No FCM here (fdroid installed over github, Play services gone): forget an old token, or the relay would keep
        // preferring it and wakes would go nowhere.
        if (LinkService.prefs(app).getString("pushToken", null) != null) {
            LinkService.prefs(app).edit().remove("pushToken").apply();
            LinkService.pushTokenChanged(app);
        }
        UnifiedPushReceiver.register(app);                           // fdroid, or no Play services, or not configured
    }

    /** "fcm", "unifiedpush" or "" (none yet): which address the relay has for this phone. */
    static String kind(Context c) {
        android.content.SharedPreferences p = LinkService.prefs(c);
        if (p.getString("pushToken", null) != null) return "fcm";
        if (p.getString("pushEndpoint", null) != null) return "unifiedpush";
        return "";
    }

}
