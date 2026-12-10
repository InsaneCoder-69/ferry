package io.github.ferry_mtp.ferry;

import android.app.Notification;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.graphics.Point;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.media.projection.MediaProjection;
import android.media.projection.MediaProjectionManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.IBinder;
import android.os.Looper;
import android.util.Log;
import android.view.Display;
import android.view.Surface;
import java.nio.ByteBuffer;

/**
 * Screen mirror to the Mac: MediaProjection → VirtualDisplay → MediaCodec H.264 (surface input) → link frames of type 0x03.
 * Runs only while the Mac's mirror window is open; Android shows its own "sharing" indicator throughout.
 */
public class MirrorService extends Service {
    static final String TAG = LinkService.TAG;
    static volatile MirrorService instance;
    static final int MAX_SIDE = 1920, BITRATE = 6_000_000;

    private final Handler main = new Handler(Looper.getMainLooper());
    private MediaProjection projection;
    private VirtualDisplay vd;
    private MediaCodec codec;
    private Thread drain;
    private volatile boolean draining;
    private volatile byte[] config;          // SPS+PPS of the current stream, resent when the Mac asks for a keyframe
    private int w, h, rot = -1;
    private boolean stopping, paused;
    /** Sharing a live picture right now (not paused or stopping). */
    static boolean streaming() { MirrorService m = instance; return m != null && !m.paused && !m.stopping && m.projection != null; }
    private android.os.PowerManager.WakeLock wake;
    /** Wi-Fi power saving off while the Mac shows the phone: it adds tens of ms (and jitter) to every frame and touch. */
    private android.net.wifi.WifiManager.WifiLock wifi;
    private String stopReason = "stopped";

    private final DisplayManager.DisplayListener rotation = new DisplayManager.DisplayListener() {
        public void onDisplayAdded(int id) { }
        public void onDisplayRemoved(int id) { }
        public void onDisplayChanged(int id) { if (id == Display.DEFAULT_DISPLAY) main.post(MirrorService.this::reconfigureIfNeeded); }
    };

    @Override public IBinder onBind(Intent i) { return null; }

    @Override public int onStartCommand(Intent i, int flags, int startId) {
        if (i != null && "stop".equals(i.getAction())) { LinkService.macWantsMirror = false; stopReason = "stopped on phone"; stopSelf(); return START_NOT_STICKY; }
        if (i == null || projection != null) return START_NOT_STICKY;
        PendingIntent stop = PendingIntent.getService(this, 4, new Intent(this, MirrorService.class).setAction("stop"), PendingIntent.FLAG_IMMUTABLE);
        startForeground(3, new Notification.Builder(this, LinkService.CH_LINK)
                .setSmallIcon(android.R.drawable.ic_menu_slideshow).setContentTitle("Showing your screen on your Mac")
                .addAction(new Notification.Action.Builder(null, "Stop", stop).build()).setOngoing(true).build(),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION);
        instance = this;
        getSystemService(android.app.NotificationManager.class).cancel(LinkService.MIRROR_ASK);
        try {
            Intent data = i.getParcelableExtra("data", Intent.class);
            projection = getSystemService(MediaProjectionManager.class).getMediaProjection(i.getIntExtra("code", 0), data);
            projection.registerCallback(new MediaProjection.Callback() {
                @Override public void onStop() {
                    // Android ends screen sharing when the phone locks; it comes back by itself once the phone is
                    // unlocked (LinkService restarts it). A stop with the phone awake and unlocked is the user's own Stop.
                    boolean locked = getSystemService(android.app.KeyguardManager.class).isKeyguardLocked()
                            || !getSystemService(android.os.PowerManager.class).isInteractive();
                    FerryInput.log("mirror: projection stopped by Android" + (locked ? " (phone locked)" : ""));
                    stopReason = locked ? "phone locked" : "phone stopped sharing";
                    if (!locked) LinkService.macWantsMirror = false;
                    stopSelf();
                }
            }, main);
            getSystemService(DisplayManager.class).registerDisplayListener(rotation, main);
            reconfigureIfNeeded();
            holdScreen();
        } catch (Exception e) {
            Log.w(TAG, "mirror: start failed", e);
            stopReason = "could not start: " + e.getMessage();
            stopSelf();
        }
        return START_NOT_STICKY;
    }

    /** (Re)starts the encoder at the display's current size and rotation. Called at start and on every display change. */
    /** Frames per second the encoder is fed; lowered by drainLoop while frames wait in the encoder. */
    private volatile float fpsCap = 60;

    private void reconfigureIfNeeded() {
        if (projection == null || stopping || paused) return;
        Display d = getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY);
        Point p = new Point();
        d.getRealSize(p);
        int r = d.getRotation();
        float s = Math.min(1f, (float) MAX_SIDE / Math.max(p.x, p.y));
        int nw = Math.round(p.x * s / 8) * 8, nh = Math.round(p.y * s / 8) * 8;
        if (nw == w && nh == h && r == rot && codec != null) return;
        stopEncoder();
        w = nw; h = nh; rot = r;
        try {
            MediaFormat f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h);
            f.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            f.setInteger(MediaFormat.KEY_BIT_RATE, BITRATE);
            f.setInteger(MediaFormat.KEY_FRAME_RATE, 60);
            f.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 10);
            f.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000);   // a still screen still refreshes the Mac
            f.setInteger(MediaFormat.KEY_PRIORITY, 0);                         // realtime
            f.setInteger(MediaFormat.KEY_LATENCY, 1);
            // Measured 2026-12-10: nearly all of a frame's delay is spent waiting inside the encoder (send ≈ 0 ms), because
            // the screen (up to 120 Hz) feeds it faster than it encodes. Frames past this cap are dropped before encoding,
            // so the picture stays current instead of queueing; the cap drops further if the encoder still falls behind.
            f.setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, fpsCap);
            codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            codec.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            Surface in = codec.createInputSurface();
            codec.start();
            int dpi = getResources().getDisplayMetrics().densityDpi;
            if (vd == null) vd = projection.createVirtualDisplay("Ferry mirror", w, h, dpi, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, in, null, null);
            else { vd.resize(w, h, dpi); vd.setSurface(in); }
            MediaCodec c = codec;
            draining = true;
            drain = new Thread(() -> drainLoop(c), "mirror-drain");
            drain.start();
            FerryInput.log("mirror: encoding " + w + "x" + h + " rotation " + rot);
            FerryInput.recheckCover();      // the Mac clears its "panel open" note on a new picture: say it again if still open
            send(LinkService.json("mirror_state").put2("state", "on").put2("w", w).put2("h", h).put2("rot", rot)
                    .put2("ctl", FerryInput.on()));
        } catch (Exception e) {
            Log.w(TAG, "mirror: encoder failed", e);
            stopReason = "encoder failed: " + e.getMessage();
            stopSelf();
        }
    }

    private void drainLoop(MediaCodec c) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long frames = 0, bytes = 0, t0 = System.nanoTime();
        // Where a frame's time goes on the phone: capture→encoder output ("encode"), then the link write ("send").
        long[] enc = new long[1024], wr = new long[1024]; int n = 0;
        boolean warmup = true;            // the first 10 s after a (re)start include the share prompt and the encoder warming up
        while (draining) {
            int idx;
            try { idx = c.dequeueOutputBuffer(info, 100_000); } catch (Exception e) { break; }
            if (idx < 0) continue;
            ByteBuffer b = c.getOutputBuffer(idx);
            byte[] data = new byte[info.size];
            if (b != null) { b.position(info.offset); b.get(data); }
            try { c.releaseOutputBuffer(idx, false); } catch (Exception ignored) { }
            int flags;
            if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) { config = data; flags = 1; }
            else flags = (info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0 ? 2 : 0;
            if (data.length == 0) continue;
            LinkService s = LinkService.instance;
            long out = System.nanoTime();
            if (s == null || !s.sendVideo(flags, info.presentationTimeUs, data)) {
                if (draining) main.post(() -> pause("Mac disconnected"));
                break;
            }
            long now = System.nanoTime();
            if (flags != 1 && n < enc.length) { enc[n] = out / 1000 - info.presentationTimeUs; wr[n] = (now - out) / 1000; n++; }
            frames++; bytes += data.length;
            if (now - t0 > 10_000_000_000L) {
                double fps = frames / ((now - t0) / 1e9);
                FerryInput.log(String.format(java.util.Locale.US, "mirror: phone sent %.0f fps (cap %.0f), %.1f Mbit/s; encode %s; send %s",
                        fps, fpsCap, bytes * 8 / ((now - t0) / 1e9) / 1e6, spread(enc, n), spread(wr, n)), false);
                // Frames queueing in the encoder: feed it fewer, at about what it managed. Judged only while the screen
                // moves (a still screen sends little, and its repeat frames say nothing about speed), never in the
                // warm-up, and only on a real backlog: measured 2026-12-10, a realme GT 6T runs 32-57 ms with no backlog
                // (35 ms to the Mac), the emulator's software encoder 492 ms.
                double mbit = bytes * 8 / ((now - t0) / 1e9) / 1e6;
                if (!warmup && n > 20 && fpsCap > 15 && mbit >= 1.5) {
                    long[] v = java.util.Arrays.copyOf(enc, n); java.util.Arrays.sort(v);
                    long med = v[n / 2] / 1000, p95 = v[n * 95 / 100] / 1000;
                    if (med > 80 && p95 > 150) {
                        fpsCap = Math.max(15, Math.round(Math.min(fpsCap, fps) * 0.8f));
                        FerryInput.log("mirror: the encoder fell behind (" + med + " ms median, " + p95 + " ms p95): feeding it " + Math.round(fpsCap) + " fps");
                        main.post(() -> { w = 0; reconfigureIfNeeded(); });
                    }
                }
                frames = 0; bytes = 0; t0 = now; n = 0; warmup = false;
            }
        }
    }

    /** "12 ms median, 80 ms p95, 140 ms worst" from the first n microsecond values. */
    static String spread(long[] us, int n) {
        if (n == 0) return "no frames";
        long[] v = java.util.Arrays.copyOf(us, n); java.util.Arrays.sort(v);
        return v[n / 2] / 1000 + " ms median, " + v[Math.min(n - 1, n * 95 / 100)] / 1000 + " ms p95, " + v[n - 1] / 1000 + " ms worst";
    }

    /** The Mac lost or dropped frames: send the stream header again and force a keyframe. */
    void requestKeyframe() {
        byte[] c = config;
        LinkService s = LinkService.instance;
        if (c != null && s != null) s.sendVideo(1, 0, c);
        MediaCodec m = codec;
        if (m != null) {
            Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
            try { m.setParameters(p); } catch (Exception ignored) { }
        }
    }

    private void stopEncoder() {
        draining = false;
        if (drain != null) { try { drain.join(500); } catch (InterruptedException ignored) { } drain = null; }
        if (codec != null) {
            try { codec.stop(); } catch (Exception ignored) { }
            codec.release();
            codec = null;
        }
        config = null;
    }

    /**
     * The Mac closed its window (or went away): stop encoding but keep the capture session, so the next time the Mac
     * wants the screen it is there at once, with no new prompt. Android's own "sharing" indicator stays meanwhile.
     */
    static void pause(String why) {
        MirrorService m = instance;
        if (m != null) m.pauseCapture(why);
    }

    private void pauseCapture(String why) {
        if (paused || stopping) return;
        paused = true;
        releaseScreen();
        stopEncoder();
        if (vd != null) vd.setSurface(null);
        FerryInput.log("mirror: paused (" + why + "), capture kept for next time");
        send(LinkService.json("mirror_state").put2("state", "off").put2("reason", why));
        notifyState("Ready to show your screen on your Mac");
        // Kept warm so reopening is instant; after 5 idle minutes let go of the capture completely.
        main.removeCallbacks(idleStop);
        main.postDelayed(idleStop, 5 * 60_000);
    }
    private final Runnable idleStop = () -> { if (paused && !stopping) stop("closed on the Mac for 5 minutes"); };

    /** True when it was paused and is now streaming again. */
    boolean resume() {
        if (!paused) return false;
        paused = false;
        main.removeCallbacks(idleStop);
        userHere = false;
        w = h = 0;
        fpsCap = 60;                  // each viewing starts at full speed; a slow start earlier doesn't stick
        notifyState("Showing your screen on your Mac");
        reconfigureIfNeeded();
        holdScreen();
        return true;
    }

    /**
     * A dark screen captures as black, so while the Mac is showing the phone its screen stays on (dimmed: the backlight
     * only, the picture sent to the Mac is unaffected), and is woken again if it goes off.
     */
    private void holdScreen() {
        if (paused || stopping || projection == null) return;
        android.os.PowerManager pm = getSystemService(android.os.PowerManager.class);
        if (wake != null && wake.isHeld()) wake.release();
        wake = pm.newWakeLock(android.os.PowerManager.SCREEN_DIM_WAKE_LOCK | android.os.PowerManager.ACQUIRE_CAUSES_WAKEUP, "ferry:mirror");
        wake.acquire(6 * 60 * 60 * 1000L);
        if (wifi == null) {
            wifi = getSystemService(android.net.wifi.WifiManager.class).createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "ferry:mirror");
            wifi.setReferenceCounted(false);
        }
        wifi.acquire();
        if (LinkService.prefs(this).getBoolean("darkWhileMirrored", true) && !userHere) { dimmedAt = android.os.SystemClock.uptimeMillis(); dim(); }
        main.postDelayed(() -> {
            if (paused || stopping || pm.isInteractive()) return;
            FerryInput.log("mirror: screen still off, waking it");
            LinkService s = LinkService.instance;
            Intent w = new Intent(this, WakeActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            if (s != null) s.openFromBackground(w, 0); else try { startActivity(w); } catch (Exception ignored) { }
        }, 700);
    }

    // ---- the phone's own screen goes dark while the Mac uses it. Backlight only: the picture sent to the Mac is untouched.

    private void dim() {
        if (android.provider.Settings.System.canWrite(this)) { dimScreen(this); return; }
        if (!android.provider.Settings.System.canWrite(this)) {
            main.postDelayed(() -> { if (!paused && !stopping && android.provider.Settings.System.canWrite(this)) dim(); }, 3000);
            return;
        }
        android.content.SharedPreferences p = LinkService.prefs(this);
        android.content.ContentResolver r = getContentResolver();
        try {
            if (!p.contains("savedBrightness")) {
                p.edit().putInt("savedBrightness", android.provider.Settings.System.getInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS, 128))
                        .putInt("savedBrightnessMode", android.provider.Settings.System.getInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS_MODE, 1)).apply();
            }
            android.provider.Settings.System.putInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS_MODE, 0);
            android.provider.Settings.System.putInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS, 0);
            FerryInput.log("mirror: phone screen dimmed while the Mac uses it");
        } catch (Exception e) { FerryInput.log("mirror: could not dim: " + e); }
    }

    /** Lowest backlight, remembering the user's own setting once (restoreBrightness puts it back). */
    static void dimScreen(android.content.Context c) {
        if (!android.provider.Settings.System.canWrite(c) || !LinkService.prefs(c).getBoolean("darkWhileMirrored", true)) return;
        android.content.SharedPreferences p = LinkService.prefs(c);
        android.content.ContentResolver r = c.getContentResolver();
        try {
            if (!p.contains("savedBrightness"))
                p.edit().putInt("savedBrightness", android.provider.Settings.System.getInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS, 128))
                        .putInt("savedBrightnessMode", android.provider.Settings.System.getInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS_MODE, 1)).apply();
            android.provider.Settings.System.putInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS_MODE, 0);
            android.provider.Settings.System.putInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS, 0);
            FerryInput.log("mirror: phone screen dimmed while the Mac uses it");
        } catch (Exception e) { FerryInput.log("mirror: could not dim: " + e); }
    }

    /** Someone is using the phone with their own hands: give the screen its brightness back until the Mac reopens. */
    private boolean userHere;
    private long dimmedAt;
    static void userIsHere() {
        MirrorService m = instance;
        if (m == null || m.userHere || android.os.SystemClock.uptimeMillis() - m.dimmedAt < 3000) return;
        m.userHere = true;
        m.main.post(() -> { FerryInput.log("mirror: someone is using the phone itself, brightness back to normal"); restoreBrightness(m); });
    }

    static void restoreBrightness(android.content.Context c) {
        android.content.SharedPreferences p = LinkService.prefs(c);
        if (!p.contains("savedBrightness") || !android.provider.Settings.System.canWrite(c)) return;
        android.content.ContentResolver r = c.getContentResolver();
        android.provider.Settings.System.putInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS, p.getInt("savedBrightness", 128));
        android.provider.Settings.System.putInt(r, android.provider.Settings.System.SCREEN_BRIGHTNESS_MODE, p.getInt("savedBrightnessMode", 1));
        p.edit().remove("savedBrightness").remove("savedBrightnessMode").apply();
        FerryInput.log("mirror: phone brightness restored");
    }

    private void releaseScreen() {
        if (wake != null && wake.isHeld()) wake.release();
        wake = null;
        if (wifi != null && wifi.isHeld()) wifi.release();
        restoreBrightness(this);
    }

    void screenWentOff() {
        if (paused || stopping || projection == null) return;
        FerryInput.log("mirror: screen turned off while the Mac shows it, waking it");
        main.postDelayed(this::holdScreen, 300);
    }

    private void notifyState(String title) {
        PendingIntent stop = PendingIntent.getService(this, 4, new Intent(this, MirrorService.class).setAction("stop"), PendingIntent.FLAG_IMMUTABLE);
        getSystemService(android.app.NotificationManager.class).notify(3, new Notification.Builder(this, LinkService.CH_LINK)
                .setSmallIcon(android.R.drawable.ic_menu_slideshow).setContentTitle(title)
                .addAction(new Notification.Action.Builder(null, "Stop", stop).build()).setOngoing(true).build());
    }

    static void stop(String why) {
        MirrorService m = instance;
        if (m != null) { m.stopReason = why; m.stopSelf(); }
    }

    private void send(LinkService.JSONX m) { LinkService s = LinkService.instance; if (s != null) s.send(m); }

    @Override public void onDestroy() {
        stopping = true;
        instance = null;
        releaseScreen();
        getSystemService(DisplayManager.class).unregisterDisplayListener(rotation);
        stopEncoder();
        if (vd != null) { vd.release(); vd = null; }
        if (projection != null) { projection.stop(); projection = null; }
        FerryInput.log("mirror: off (" + stopReason + ")");
        send(LinkService.json("mirror_state").put2("state", "off").put2("reason", stopReason));
        super.onDestroy();
    }
}
