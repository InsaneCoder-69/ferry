package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.app.Activity;
import android.os.Bundle;

/**
 * MASTER-PLAN P1.13 (b): Ferry's own "Allow notifications" was turned off (a cleaner app, a reset, or the person).
 * Android only lets an activity ask for it, so this invisible one asks once and closes; with the control service on,
 * Ferry's helper presses Allow (the same as every other Ferry permission prompt). LinkService decides when: once per
 * time it went off, never again after the person turned it off a second time.
 */
public class NotifAskActivity extends Activity {
    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == 0) { finish(); return; }
        FerryInput.expectPermission();          // arms the helper's auto-Allow for this one request (SECURITY.md fix 1)
        requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1);
    }
    @Override public void onRequestPermissionsResult(int req, String[] p, int[] r) {
        boolean ok = r.length > 0 && r[0] == 0;
        FerryInput.log("notifications: Ferry's own \"Allow notifications\" " + (ok ? "is back on" : "was refused; Ferry won't ask again by itself"), true);
        if (!ok) LinkService.prefs(this).edit().putBoolean("notifRegainStop", true).apply();
        finish();
    }
}
