package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.app.Activity;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.media.projection.MediaProjection;
import android.media.projection.MediaProjectionConfig;
import android.media.projection.MediaProjectionManager;
import android.os.Build;
import android.os.Bundle;
import android.os.SystemClock;

/**
 * Translucent consent activity for Audio Bridge (opt-in, strictly lazy):
 * - mode="mic": requests RECORD_AUDIO ONLY when the user turns on Wireless Phone Mic.
 * - mode="playback": requests MediaProjection consent for AudioPlaybackCapture (phone audio -> Mac speakers).
 * Hands the result directly to AudioCaptureService (targetSdk 36 foregroundServiceType compliant).
 */
public class AudioCaptureActivity extends Activity {
    static final String EXTRA_MODE = "mode";
    static final String EXTRA_SR = "sr";
    private static final int REQ_MIC = 1;
    private static final int REQ_PROJ = 2;

    private String mode = "mic";
    private int sampleRate = 48000;
    private int codec = AudioBridge.CODEC_PCM16_MONO;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        if (savedInstanceState != null) return;
        mode = getIntent().getStringExtra(EXTRA_MODE);
        if (mode == null) mode = "mic";
        sampleRate = getIntent().getIntExtra(EXTRA_SR, 48000);
        codec = getIntent().getIntExtra(AudioCaptureService.EXTRA_CODEC, AudioBridge.CODEC_PCM16_MONO);

        if ("playback".equals(mode)) {
            MediaProjection shared = MirrorService.activeProjection();
            if (shared != null) {
                Intent si = new Intent(this, AudioCaptureService.class)
                        .putExtra(AudioCaptureService.EXTRA_MODE, "playback")
                        .putExtra(AudioCaptureService.EXTRA_SR, sampleRate)
                        .putExtra(AudioCaptureService.EXTRA_CODEC, codec)
                        .putExtra(AudioCaptureService.EXTRA_REUSE_PROJECTION, true);
                startForegroundService(si);
                finish();
                return;
            }
            MediaProjectionManager m = getSystemService(MediaProjectionManager.class);
            if (m == null) { reportError("unavailable"); finish(); return; }
            Intent ask = Build.VERSION.SDK_INT >= 34
                    ? m.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
                    : m.createScreenCaptureIntent();
            FerryInput.expectConsentUntil = MirrorConsent.armUntil(
                    LinkService.prefs(this).getBoolean(MirrorConsent.PREF, MirrorConsent.DEFAULT),
                    SystemClock.uptimeMillis());
            startActivityForResult(ask, REQ_PROJ);
        } else {
            if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
                startMicService();
                finish();
            } else {
                requestPermissions(new String[]{Manifest.permission.RECORD_AUDIO}, REQ_MIC);
            }
        }
    }

    private void startMicService() {
        Intent si = new Intent(this, AudioCaptureService.class)
                .putExtra(AudioCaptureService.EXTRA_MODE, "mic")
                .putExtra(AudioCaptureService.EXTRA_SR, sampleRate)
                .putExtra(AudioCaptureService.EXTRA_CODEC, codec);
        startForegroundService(si);
    }

    private void reportError(String reason) {
        LinkService s = LinkService.instance;
        if (s != null) {
            s.send(LinkService.json("audio_state").put2("state", "error").put2("mode", mode).put2("reason", reason));
        }
    }

    @Override
    public void onRequestPermissionsResult(int requestCode, String[] permissions, int[] grantResults) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults);
        if (requestCode == REQ_MIC) {
            if (grantResults.length > 0 && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                startMicService();
            } else {
                reportError("mic_permission");
            }
        }
        finish();
    }

    @Override
    protected void onActivityResult(int requestCode, int resultCode, Intent data) {
        FerryInput.expectConsentUntil = 0;
        if (requestCode == REQ_PROJ) {
            if (resultCode == RESULT_OK && data != null) {
                Intent si = new Intent(this, AudioCaptureService.class)
                        .putExtra(AudioCaptureService.EXTRA_MODE, "playback")
                        .putExtra(AudioCaptureService.EXTRA_SR, sampleRate)
                        .putExtra(AudioCaptureService.EXTRA_CODEC, codec)
                        .putExtra("code", resultCode)
                        .putExtra("data", data);
                startForegroundService(si);
            } else {
                reportError("declined");
            }
        }
        finish();
    }
}
