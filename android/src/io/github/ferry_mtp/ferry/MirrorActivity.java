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
        MediaProjectionManager m = getSystemService(MediaProjectionManager.class);
        // Whole screen only: the Mac maps clicks onto the full display, so a single-app capture would misplace them.
        Intent ask = android.os.Build.VERSION.SDK_INT >= 34
                ? m.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
                : m.createScreenCaptureIntent();
        FerryInput.expectConsentUntil = android.os.SystemClock.uptimeMillis() + 15_000;   // the control service presses Start
        startActivityForResult(ask, 1);
        Log.i(LinkService.TAG, "mirror: asking for consent");
    }

    @Override protected void onDestroy() { if (asking == this) asking = null; super.onDestroy(); }

    @Override protected void onActivityResult(int req, int result, Intent data) {
        FerryInput.expectConsentUntil = 0;
        Log.i(LinkService.TAG, "mirror: consent result " + result);
        if (result == RESULT_OK && data != null) {
            startForegroundService(new Intent(this, MirrorService.class).putExtra("code", result).putExtra("data", data));
        } else {
            Log.i(LinkService.TAG, "mirror: declined on the phone");
            LinkService s = LinkService.instance;
            if (s != null) s.send(LinkService.json("mirror_state").put2("state", "off").put2("reason", "declined"));
        }
        finish();
    }
}
