package io.github.ferry_mtp.ferry;

import android.app.ActivityManager;
import android.app.ApplicationExitInfo;
import android.content.Context;
import android.content.SharedPreferences;
import java.text.SimpleDateFormat;
import java.util.Date;
import java.util.List;
import java.util.Locale;

/**
 * Why the phone app's last process ended, told to the Mac at the next session: Android's own exit record (crash,
 * force-stop, low memory, update...) plus the stack of a crash in Ferry's code. A crash or force-stop also takes the
 * control service down, so this is how a "control service off" gets explained.
 */
final class Crashes {
    private static boolean started;
    private static String pending;            // said once per process, at the first session
    private static SharedPreferences prefs;

    static synchronized void start(Context c) {
        if (started) return;
        started = true;
        prefs = c.getSharedPreferences("crash", Context.MODE_PRIVATE);
        StringBuilder b = new StringBuilder();
        try {
            List<ApplicationExitInfo> l = c.getSystemService(ActivityManager.class).getHistoricalProcessExitReasons(c.getPackageName(), 0, 3);
            SimpleDateFormat f = new SimpleDateFormat("dd MMM HH:mm:ss", Locale.US);
            for (ApplicationExitInfo e : l) {
                b.append(b.length() == 0 ? "app restarted; earlier ends: " : "; ").append(f.format(new Date(e.getTimestamp()))).append(' ').append(reason(e.getReason()));
                String d = e.getDescription();
                if (d != null && !d.isEmpty()) b.append(" (").append(d.length() > 100 ? d.substring(0, 100) : d).append(')');
            }
        } catch (Exception ignored) { }
        String crash = prefs.getString("stack", null);
        if (crash != null) { b.append(b.length() > 0 ? "; " : "").append("Ferry's crash: ").append(crash); prefs.edit().remove("stack").commit(); }
        pending = b.length() > 0 ? b.toString() : null;
        final Thread.UncaughtExceptionHandler prev = Thread.getDefaultUncaughtExceptionHandler();
        Thread.setDefaultUncaughtExceptionHandler((t, ex) -> {
            try { prefs.edit().putString("stack", describe(t, ex)).commit(); } catch (Throwable ignored) { }
            if (prev != null) prev.uncaughtException(t, ex);
        });
    }

    /** At the first session after this process started. */
    static synchronized void report() {
        if (pending == null) return;
        FerryInput.log(pending);
        pending = null;
    }

    static String describe(Thread t, Throwable ex) {
        StringBuilder b = new StringBuilder(t.getName()).append(": ").append(ex);
        StackTraceElement[] st = ex.getStackTrace();
        for (int i = 0; i < Math.min(6, st.length); i++) b.append(" at ").append(st[i]);
        Throwable cause = ex.getCause();
        if (cause != null && cause != ex) b.append(" caused by ").append(cause);
        return b.length() > 900 ? b.substring(0, 900) : b.toString();
    }

    static String reason(int r) {
        switch (r) {
            case ApplicationExitInfo.REASON_CRASH: return "crashed";
            case ApplicationExitInfo.REASON_CRASH_NATIVE: return "crashed (native)";
            case ApplicationExitInfo.REASON_ANR: return "stopped responding (ANR)";
            case ApplicationExitInfo.REASON_USER_REQUESTED: return "force-stopped (cleared from Recents, Force stop, or the phone's cleaner)";
            case ApplicationExitInfo.REASON_USER_STOPPED: return "stopped by the person";
            case ApplicationExitInfo.REASON_LOW_MEMORY: return "closed by Android for memory";
            case ApplicationExitInfo.REASON_EXCESSIVE_RESOURCE_USAGE: return "closed by Android for battery use";
            case ApplicationExitInfo.REASON_SIGNALED: return "killed by the system (signal)";
            case ApplicationExitInfo.REASON_PERMISSION_CHANGE: return "a permission changed";
            case ApplicationExitInfo.REASON_DEPENDENCY_DIED: return "a dependency died";
            case ApplicationExitInfo.REASON_PACKAGE_UPDATED: return "updated";
            case ApplicationExitInfo.REASON_PACKAGE_STATE_CHANGE: return "package state changed";
            case ApplicationExitInfo.REASON_EXIT_SELF: return "exited";
            case ApplicationExitInfo.REASON_INITIALIZATION_FAILURE: return "failed to start";
            case ApplicationExitInfo.REASON_FREEZER: return "frozen by Android";
            case ApplicationExitInfo.REASON_OTHER: return "other system reason";
            default: return "reason " + r;
        }
    }
}
