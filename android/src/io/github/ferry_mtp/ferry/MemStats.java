package io.github.ferry_mtp.ferry;

import android.os.Debug;
import java.util.Locale;

/**
 * Zero-overhead-when-idle memory snapshot helper for diagnostics (`memstats`).
 * Only queries Runtime / Debug counters when explicitly invoked.
 */
final class MemStats {
    private MemStats() {}

    static String snapshot() {
        Runtime rt = Runtime.getRuntime();
        long javaUsed = rt.totalMemory() - rt.freeMemory();
        long javaMax = rt.maxMemory();
        long nativeAlloc = 0;
        long totalPssKb = 0;
        try {
            nativeAlloc = Debug.getNativeHeapAllocatedSize();
            Debug.MemoryInfo mi = new Debug.MemoryInfo();
            Debug.getMemoryInfo(mi);
            totalPssKb = mi.getTotalPss();
        } catch (Throwable ignored) {}
        return String.format(Locale.US,
                "memstats: java=%.1f/%.1f MB native=%.1f MB pss=%.1f MB",
                javaUsed / (1024.0 * 1024.0),
                javaMax / (1024.0 * 1024.0),
                nativeAlloc / (1024.0 * 1024.0),
                totalPssKb / 1024.0);
    }
}
