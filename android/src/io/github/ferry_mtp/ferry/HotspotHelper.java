package io.github.ferry_mtp.ferry;

import android.app.Notification;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.net.wifi.WifiManager;
import android.provider.Settings;

/**
 * Helpers for the phone-hotspot step. Android does not let normal apps turn the
 * hotspot on, so we ask the user to do it: a notification that opens the
 * hotspot settings screen.
 */
final class HotspotHelper {

    /** Notification id for the "turn on hotspot" prompt. */
    private static final int NOTIFICATION_ID = 104;

    /** The prompt removes itself after this long if the user ignores it. */
    private static final long TIMEOUT_MS = 120_000L;

    private HotspotHelper() {}

    /**
     * Posts a notification asking the user to turn on the hotspot for the given Mac.
     * The caller must create the channel first. Returns silently if notifications
     * are blocked or POST_NOTIFICATIONS has not been granted (API 33+).
     */
    static void promptTurnOn(Context c, String channelId, String macName) {
        NotificationManager nm = c.getSystemService(NotificationManager.class);
        if (nm == null || !nm.areNotificationsEnabled()) {
            return;
        }

        Notification.Builder b = new Notification.Builder(c, channelId)
                .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle("Turn on hotspot for " + macName)
                .setContentText("Tap to open hotspot settings and turn on Hotspot.")
                .setContentIntent(settingsPendingIntent(c))
                .setAutoCancel(true)
                .setCategory(Notification.CATEGORY_STATUS)
                // Deprecated since API 26 but harmless; kept for older heads-up behaviour.
                .setPriority(Notification.PRIORITY_HIGH)
                .setTimeoutAfter(TIMEOUT_MS);

        try {
            nm.notify(NOTIFICATION_ID, b.build());
        } catch (SecurityException e) {
            // POST_NOTIFICATIONS not granted: nothing we can do, so give up quietly.
        }
    }

    /**
     * Best-effort check for whether the Wi-Fi hotspot (soft AP) is on.
     * isWifiApEnabled() is a hidden API, so it is called reflectively. Any failure,
     * including the method being blocked or removed, returns false. Treat false as
     * "off or unknown", not as a certain "off".
     */
    static boolean isHotspotOn(Context c) {
        try {
            WifiManager wm = c.getApplicationContext().getSystemService(WifiManager.class);
            return (Boolean) WifiManager.class.getMethod("isWifiApEnabled").invoke(wm);
        } catch (Throwable t) {
            return false;
        }
    }

    /**
     * Intent that opens the hotspot settings. Prefers the explicit Tethering screen
     * when it resolves on this device, otherwise falls back to the generic wireless
     * settings screen.
     */
    private static PendingIntent settingsPendingIntent(Context c) {
        return PendingIntent.getActivity(c, 0, settingsIntent(c),
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE);
    }

    static Intent settingsIntent(Context c) {
        Intent intent = null;
        try {
            Intent explicit = new Intent().setComponent(new ComponentName(
                    "com.android.settings", "com.android.settings.TetherSettings"));
            if (c.getPackageManager().resolveActivity(explicit, 0) != null) {
                intent = explicit;
            }
        } catch (RuntimeException e) {
            // Resolution failed (e.g. package visibility): use the fallback below.
        }
        if (intent == null) {
            intent = new Intent(Settings.ACTION_WIRELESS_SETTINGS);
        }
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        return intent;
    }
}
