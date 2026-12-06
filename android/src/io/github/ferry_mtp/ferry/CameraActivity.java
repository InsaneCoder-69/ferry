package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.util.Log;

/**
 * Starts the camera stream. Android only lets a camera foreground service start while the app is visible,
 * so this invisible activity starts it (asking for the camera permission first if needed) and closes.
 */
public class CameraActivity extends Activity {
    /** One permission request at a time: a second instance would get an empty (cancelled) result. */
    private static boolean asking;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        if (checkSelfPermission(Manifest.permission.CAMERA) == 0) { go(); return; }
        if (asking) { finish(); return; }
        asking = true;
        requestPermissions(new String[]{Manifest.permission.CAMERA}, 1);
    }

    @Override public void onRequestPermissionsResult(int req, String[] p, int[] r) {
        asking = false;
        if (r.length > 0 && r[0] == 0) go();
        else if (r.length == 0) finish();          // the request was cancelled (not a refusal): stay quiet
        else {
            LinkService s = LinkService.instance;
            if (s != null) s.send(LinkService.json("camera_state").put2("state", "off").put2("reason", "camera permission denied"));
            finish();
        }
    }

    private void go() {
        Log.i(LinkService.TAG, "camera: starting");
        startForegroundService(new Intent(this, CameraService.class).putExtra("front", getIntent().getBooleanExtra("front", false))
                .putExtra("cam", getIntent().getStringExtra("cam")).putExtra("zoom", getIntent().getFloatExtra("zoom", 0)));
        finish();
    }
}
