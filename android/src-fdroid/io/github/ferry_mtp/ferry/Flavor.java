package io.github.ferry_mtp.ferry;

/** The fdroid build (P3.9): no Google code; push is UnifiedPush only. */
final class Flavor {
    private Flavor() {}
    static final String NAME = "fdroid";
    static boolean startFcm(android.content.Context c) { return false; }
}
