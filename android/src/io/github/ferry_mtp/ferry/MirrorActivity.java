package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.content.Intent;
import android.media.projection.MediaProjectionConfig;
import android.media.projection.MediaProjectionManager;
import android.os.Bundle;
import android.util.Log;

/** Asks Android for permission to capture the screen (required every session), then hands off to MirrorService. */
public class MirrorActivity extends Activity {
    /** One consent prompt at a time: the Mac's request and the notification can both open this. */
    private static MirrorActivity asking;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        if (MirrorService.instance != null || (asking != null && asking != this && !asking.isFinishing())) { finish(); return; }
        asking = this;
        // 12-12 CMF: a cable's keyboard/mouse attaching rebuilt this screen while Android's box was up, and the rebuilt one
        // asked again (two boxes). The manifest keeps it from being rebuilt; if it still is, the first box's answer comes here.
        if (b != null) return;
        MediaProjectionManager m = getSystemService(MediaProjectionManager.class);
        // Whole screen only: the Mac maps clicks onto the full display, so a single-app capture would misplace them.
        Intent ask = android.os.Build.VERSION.SDK_INT >= 34
                ? m.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
                : m.createScreenCaptureIntent();
        FerryInput.expectConsentUntil = android.os.SystemClock.uptimeMillis() + 15_000;   // the control service presses Start
        startActivityForResult(ask, 1);
        FerryInput.log("mirror: asking for consent");
    }

    @Override protected void onDestroy() { if (asking == this) asking = null; super.onDestroy(); }

    @Override protected void onActivityResult(int req, int result, Intent data) {
        FerryInput.expectConsentUntil = 0;
        FerryInput.log("mirror: consent result " + result);
        if (result == RESULT_OK && data != null) {
            startForegroundService(new Intent(this, MirrorService.class).putExtra("code", result).putExtra("data", data));
        } else {
            FerryInput.log("mirror: declined on the phone");
            LinkService s = LinkService.instance;
            if (s != null) s.send(LinkService.json("mirror_state").put2("state", "off").put2("reason", "declined"));
        }
        finish();
    }
}
