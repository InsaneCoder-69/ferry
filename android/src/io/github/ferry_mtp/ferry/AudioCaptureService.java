package io.github.ferry_mtp.ferry;

import android.app.Notification;
import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.media.projection.MediaProjection;
import android.media.projection.MediaProjectionManager;
import android.os.Build;
import android.os.IBinder;
import android.util.Log;

/**
 * Foreground service hosting opt-in AudioBridge (phone playback capture OR wireless phone mic).
 * Reuses MirrorService's active MediaProjection when mirroring is already live so the user gets ZERO second
 * consent prompt! Android 14+ (targetSdk 36) requires mediaProjection / microphone foregroundServiceType.
 * Zero memory allocated when stopped; tears down cleanly in onDestroy().
 */
public class AudioCaptureService extends Service {
    private static final String TAG = "FerryAudioSvc";
    private static final int NOTIF_ID = 4;
    static final String EXTRA_MODE = "mode";
    static final String EXTRA_SR = "sr";
    static final String EXTRA_CODEC = "codec";
    static final String EXTRA_REUSE_PROJECTION = "reuse_projection";
    static volatile AudioCaptureService instance;

    private AudioBridge bridge;
    private MediaProjection projection;
    private boolean ownsProjection;
    private String activeMode = "";

    static void stopActive(Context ctx) {
        AudioCaptureService s = instance;
        if (s != null) s.stopSelf();
        else {
            try { ctx.stopService(new Intent(ctx, AudioCaptureService.class)); } catch (Throwable ignored) {}
        }
    }

    /** Called by MirrorService.onDestroy() so a reused projection stops cleanly before Mirror releases it. */
    static void stopIfReusingProjection() {
        AudioCaptureService s = instance;
        if (s != null && !s.ownsProjection && "playback".equals(s.activeMode)) {
            s.stopSelf();
        }
    }

    @Override
    public IBinder onBind(Intent intent) { return null; }

    @Override
    public int onStartCommand(Intent intent, int flags, int startId) {
        instance = this;
        if (intent == null) { stopSelf(); return START_NOT_STICKY; }
        String mode = intent.getStringExtra(EXTRA_MODE);
        if (mode == null) mode = "mic";
        activeMode = mode;
        int sr = intent.getIntExtra(EXTRA_SR, 48000);
        int codec = intent.getIntExtra(EXTRA_CODEC, AudioBridge.CODEC_PCM16_MONO);
        boolean playback = "playback".equals(mode);
        boolean reuse = playback && intent.getBooleanExtra(EXTRA_REUSE_PROJECTION, false);

        Notification notif = new Notification.Builder(this, LinkService.CH_LINK)
                .setSmallIcon(R.drawable.ic_ferry)
                .setContentTitle(playback ? "Sharing phone audio with Mac" : "Using phone as Mac microphone")
                .setContentText(codec == AudioBridge.CODEC_PCM16_MONO ? "Hi-Fi 48 kHz · Tap Stop on Mac to end" : "Tap Stop in Ferry on the Mac to end")
                .setOngoing(true)
                .build();
        try {
            if (Build.VERSION.SDK_INT >= 34) {
                int fgsType = playback ? ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
                        : ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE;
                startForeground(NOTIF_ID, notif, fgsType);
            } else {
                startForeground(NOTIF_ID, notif);
            }
        } catch (Throwable t) {
            Log.w(TAG, "startForeground failed: " + t.getClass().getSimpleName());
            report("error", mode, "fgs_blocked");
            stopSelf();
            return START_NOT_STICKY;
        }

        tearDown();
        bridge = new AudioBridge();
        boolean ok;
        if (playback) {
            if (reuse) {
                MediaProjection shared = MirrorService.activeProjection();
                if (shared == null) {
                    report("error", mode, "needs_media_projection");
                    stopSelf();
                    return START_NOT_STICKY;
                }
                projection = shared;
                ownsProjection = false;
            } else {
                int code = intent.getIntExtra("code", 0);
                Intent data = intent.getParcelableExtra("data", Intent.class);
                MediaProjectionManager mpm = getSystemService(MediaProjectionManager.class);
                if (mpm == null || data == null) {
                    report("error", mode, "declined");
                    stopSelf();
                    return START_NOT_STICKY;
                }
                projection = mpm.getMediaProjection(code, data);
                if (projection == null) {
                    report("error", mode, "declined");
                    stopSelf();
                    return START_NOT_STICKY;
                }
                ownsProjection = true;
                projection.registerCallback(new MediaProjection.Callback() {
                    @Override public void onStop() { stopSelf(); }
                }, null);
            }
            ok = bridge.startPlaybackCapture(projection, sr, codec, pkt -> {
                LinkService ls = LinkService.instance;
                if (ls != null) ls.sendChunkNow(LinkService.V2_AUDIO_CHUNK_ID, pkt, pkt.length);
            });
        } else {
            ok = bridge.startMic(sr, codec, pkt -> {
                LinkService ls = LinkService.instance;
                if (ls != null) ls.sendChunkNow(LinkService.V2_AUDIO_CHUNK_ID, pkt, pkt.length);
            });
        }
        report(ok ? "running" : "error", mode, ok ? "" : "init_failed");
        if (!ok) stopSelf();
        return START_NOT_STICKY;
    }

    private void report(String state, String mode, String reason) {
        LinkService ls = LinkService.instance;
        if (ls != null) {
            ls.send(LinkService.json("audio_state").put2("state", state).put2("mode", mode).put2("reason", reason));
        }
    }

    private void tearDown() {
        if (bridge != null) { bridge.stop(); bridge = null; }
        if (projection != null) {
            if (ownsProjection) {
                try { projection.stop(); } catch (Throwable ignored) {}
            }
            projection = null;
            ownsProjection = false;
        }
    }

    @Override
    public void onDestroy() {
        tearDown();
        if (instance == this) instance = null;
        report("stopped", "", "");
        super.onDestroy();
    }
}
