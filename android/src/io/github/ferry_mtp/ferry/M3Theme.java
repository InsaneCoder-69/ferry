package io.github.ferry_mtp.ferry;

import android.content.Context;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.drawable.GradientDrawable;
import android.os.Build;
import android.provider.Settings;
import android.view.View;

/**
 * Pure-Java Material 3 Expressive styling helper (zero Compose, zero Kotlin, zero AndroidX).
 * Uses Android 12+/13+ system dynamic colors when available, with a cohesive fallback palette for light/dark themes,
 * tonal rounded cards, pill shapes, TalkBack heading markers, and animator-duration-scale-aware motion.
 */
final class M3Theme {
    private M3Theme() {}

    static boolean isDark(Context c) {
        int mode = c.getResources().getConfiguration().uiMode & Configuration.UI_MODE_NIGHT_MASK;
        return mode == Configuration.UI_MODE_NIGHT_YES;
    }

    static int accent(Context c) {
        if (Build.VERSION.SDK_INT >= 31) {
            int id = isDark(c) ? android.R.color.system_accent1_200 : android.R.color.system_accent1_600;
            try { return c.getColor(id); } catch (Throwable ignored) {}
        }
        return isDark(c) ? Color.parseColor("#A8C7FA") : Color.parseColor("#1B6EF3");
    }

    static int surface(Context c) {
        if (Build.VERSION.SDK_INT >= 31) {
            int id = isDark(c) ? android.R.color.system_neutral1_900 : android.R.color.system_neutral1_50;
            try { return c.getColor(id); } catch (Throwable ignored) {}
        }
        return isDark(c) ? Color.parseColor("#111318") : Color.parseColor("#F8F9FA");
    }

    static int surfaceCard(Context c) {
        if (Build.VERSION.SDK_INT >= 31) {
            int id = isDark(c) ? android.R.color.system_neutral2_800 : android.R.color.system_neutral2_100;
            try { return c.getColor(id); } catch (Throwable ignored) {}
        }
        return isDark(c) ? Color.parseColor("#1E222A") : Color.parseColor("#ECEFF4");
    }

    static int onSurface(Context c) {
        return isDark(c) ? Color.parseColor("#E3E6EC") : Color.parseColor("#191C20");
    }

    static int onSurfaceMuted(Context c) {
        return isDark(c) ? Color.parseColor("#A8B0BC") : Color.parseColor("#545B66");
    }

    static GradientDrawable cardBackground(Context c, float radiusDp) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(surfaceCard(c));
        d.setCornerRadius(dp(c, radiusDp));
        return d;
    }

    static GradientDrawable pillBackground(Context c, int color) {
        GradientDrawable d = new GradientDrawable();
        d.setColor(color);
        d.setCornerRadius(dp(c, 999f));
        return d;
    }

    static float dp(Context c, float v) {
        return v * c.getResources().getDisplayMetrics().density;
    }

    /** Respects system accessibility "Remove animations" / Animator duration scale. */
    static long motionDurationMs(Context c, long baseMs) {
        try {
            float scale = Settings.Global.getFloat(c.getContentResolver(), Settings.Global.ANIMATOR_DURATION_SCALE, 1f);
            if (scale <= 0f) return 0L;
            return Math.max(0L, Math.round(baseMs * scale));
        } catch (Throwable ignored) {
            return baseMs;
        }
    }

    static void markHeading(View v) {
        v.setAccessibilityHeading(true);
    }
}
