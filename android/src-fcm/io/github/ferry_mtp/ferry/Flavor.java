package io.github.ferry_mtp.ferry;

import android.content.Context;
import android.content.pm.PackageManager;

/** The github build (P3.9): Firebase Cloud Messaging when configured and Play services is present, else UnifiedPush. */
final class Flavor {
    private Flavor() {}
    static final String NAME = "github";

    static boolean startFcm(Context c) {
        boolean ps = playServices(c);
        if (!ps) FerryInput.log("push: no Google Play services on this phone; Firebase push is off");
        return ps && FcmStart.start(c);
    }

    /** Needs the <queries> entry for com.google.android.gms (fcm-manifest-top.xml) on Android 11+. */
    static boolean playServices(Context c) {
        try { return c.getPackageManager().getApplicationInfo("com.google.android.gms", 0).enabled; }
        catch (PackageManager.NameNotFoundException e) { return false; }
    }
}
