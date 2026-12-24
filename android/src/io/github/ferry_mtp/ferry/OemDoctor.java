package io.github.ferry_mtp.ferry;

import android.app.ActivityManager;
import android.app.NotificationManager;
import android.content.ComponentName;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Build;
import android.os.PowerManager;
import android.provider.Settings;
import java.util.Locale;

/**
 * OEM-agnostic background health & setup doctor for Android.
 * Works across Pixel/Stock, Samsung, OnePlus/OPPO/realme, Xiaomi/Redmi/POCO,
 * vivo/iQOO, Huawei/Honor, Asus, Nothing, and Motorola.
 */
final class OemDoctor {
    private OemDoctor() {}

    static String manufacturerLabel() {
        String m = Build.MANUFACTURER == null ? "Android" : Build.MANUFACTURER.trim();
        if (m.isEmpty()) return "Android";
        return m.substring(0, 1).toUpperCase(Locale.ROOT) + m.substring(1);
    }

    static String brandKey() {
        String m = (Build.MANUFACTURER == null ? "" : Build.MANUFACTURER).toLowerCase(Locale.ROOT);
        String b = (Build.BRAND == null ? "" : Build.BRAND).toLowerCase(Locale.ROOT);
        return m + " " + b;
    }

    static String guidance() {
        String k = brandKey();
        if (k.contains("oneplus") || k.contains("oppo") || k.contains("realme")) {
            return "ColorOS / OxygenOS / Realme UI may freeze background apps even with battery optimization off.\n"
                    + "• App info → Battery usage → Allow background activity & Allow auto-launch.\n"
                    + "• In Recents, tap ⋮ on Ferry → Lock so Swipe-All doesn't stop it.\n"
                    + "• Turn off Sleep standby optimization if the link drops overnight.";
        }
        if (k.contains("xiaomi") || k.contains("redmi") || k.contains("poco")) {
            return "MIUI / HyperOS aggressively closes background services.\n"
                    + "• Turn on Autostart for Ferry.\n"
                    + "• Battery saver → No restrictions.\n"
                    + "• Lock Ferry in Recents so clearing apps won't stop it.";
        }
        if (k.contains("samsung")) {
            return "One UI puts idle apps to deep sleep.\n"
                    + "• App info → Battery → Unrestricted.\n"
                    + "• Device Care → Battery → Background usage limits → Never sleeping apps → add Ferry.";
        }
        if (k.contains("vivo") || k.contains("iqoo")) {
            return "Funtouch / OriginOS restricts background launches by default.\n"
                    + "• Enable Autostart / Background launch for Ferry.\n"
                    + "• Battery → Background power consumption → High background power usage.";
        }
        if (k.contains("huawei") || k.contains("honor")) {
            return "EMUI / MagicOS stops background apps unless managed manually.\n"
                    + "• Battery → App launch → Ferry → turn off Manage automatically.\n"
                    + "• Enable Auto-launch, Secondary launch, and Run in background.";
        }
        if (k.contains("asus")) {
            return "ZenUI / ROG phones limit background auto-start.\n"
                    + "• Auto-start Manager → allow Ferry.\n"
                    + "• App info → Battery → Unrestricted.";
        }
        if (k.contains("nothing")) {
            return "Nothing OS keeps standard Android battery controls.\n"
                    + "• App info → Battery → Unrestricted.\n"
                    + "• Keep Adaptive Battery from restricting Ferry if you notice long sleep delays.";
        }
        if (k.contains("motorola")) {
            return "Motorola phones usually follow stock Android.\n"
                    + "• App info → Battery → Unrestricted.\n"
                    + "• Disable Background restriction if enabled.";
        }
        return "Standard Android settings:\n"
                + "• App info → Battery → Unrestricted.\n"
                + "• Make sure Background restriction is off so Ferry stays reachable while the screen is off.";
    }

    static String healthReport(Context c) {
        PowerManager pm = c.getSystemService(PowerManager.class);
        ActivityManager am = c.getSystemService(ActivityManager.class);
        NotificationManager nm = c.getSystemService(NotificationManager.class);
        boolean batteryOk = pm != null && pm.isIgnoringBatteryOptimizations(c.getPackageName());
        boolean bgRestricted = am != null && Build.VERSION.SDK_INT >= 28 && am.isBackgroundRestricted();
        boolean notifOk = nm != null && nm.isNotificationListenerAccessGranted(new ComponentName(c, NotifListener.class));
        boolean inputOk = FerryInput.on();
        boolean payPaused = FerryInput.pausedForPayment(c);
        boolean companionOk = Companion.mine(c) != null;
        String push = Push.kind(c);

        StringBuilder sb = new StringBuilder();
        sb.append("Device: ").append(manufacturerLabel()).append(" ").append(Build.MODEL)
                .append(" (Android ").append(Build.VERSION.RELEASE).append(")\n\n");
        sb.append(mark(batteryOk)).append(" Battery optimization: ").append(batteryOk ? "Unrestricted" : "Optimized (may delay wakes)").append('\n');
        sb.append(mark(!bgRestricted)).append(" Background limit: ").append(bgRestricted ? "Restricted! Fix in App info → Battery" : "Allowed").append('\n');
        sb.append(mark(notifOk)).append(" Notification access: ").append(notifOk ? "On" : "Off").append('\n');
        sb.append(mark(inputOk)).append(" Control service: ").append(inputOk ? "On" : payPaused ? "Paused for payment" : "Off").append('\n');
        sb.append(mark(companionOk)).append(" Companion presence: ").append(companionOk ? "Associated" : "Not associated").append('\n');
        sb.append(mark(!push.isEmpty())).append(" Far-apart wake push: ").append(push.isEmpty() ? "None configured" : push).append("\n\n");
        sb.append(guidance());
        return sb.toString();
    }

    /**
     * 5-step guided onboarding checklist explaining Android 13-16 friction points BEFORE system dialogs appear:
     * Restricted Settings, Notification Access, OEM Auto-launch/Battery, Accessibility/Payment Pause, and USB/adb exemption.
     */
    static String onboardingChecklist(Context c) {
        PowerManager pm = c.getSystemService(PowerManager.class);
        NotificationManager nm = c.getSystemService(NotificationManager.class);
        boolean batteryOk = pm != null && pm.isIgnoringBatteryOptimizations(c.getPackageName());
        boolean notifOk = nm != null && nm.isNotificationListenerAccessGranted(new ComponentName(c, NotifListener.class));
        boolean inputOk = FerryInput.on();
        boolean payPaused = FerryInput.pausedForPayment(c);
        return c.getString(R.string.onboarding_title) + "\n\n"
                + "• " + c.getString(R.string.step_restricted) + "\n"
                + mark(notifOk) + " " + c.getString(R.string.step_notif) + "\n"
                + mark(batteryOk) + " " + c.getString(R.string.step_battery) + "\n"
                + mark(inputOk) + " " + c.getString(R.string.step_control) + (payPaused ? " [Paused for payment]" : "") + "\n"
                + "• " + c.getString(R.string.step_usb);
    }

    private static String mark(boolean ok) { return ok ? "✓" : "!"; }

    /** Best OEM-specific background/autostart intent if available, else Ferry's App info screen. */
    static Intent bestIntent(Context c) {
        String[][] screens = {
                {"com.oplus.battery", "com.oplus.startupapp.view.StartupAppListActivity"},
                {"com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"},
                {"com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"},
                {"com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"},
                {"com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"},
                {"com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"},
                {"com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"},
                {"com.hihonor.systemmanager", "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"},
                {"com.samsung.android.lool", "com.samsung.android.sm.battery.ui.BatteryActivity"},
        };
        for (String[] s : screens) {
            Intent i = new Intent().setComponent(new ComponentName(s[0], s[1])).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            if (i.resolveActivity(c.getPackageManager()) != null) return i;
        }
        return new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:" + c.getPackageName()))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
    }
}
