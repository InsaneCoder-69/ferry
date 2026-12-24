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
    static final int MAX_SIDE = 1920;
    /** 12-12 (owner: "a low grade screen recording"): 6 Mbit/s blurred moving text. Nearby links get 16, the internet relay 4. */
    static int bitrateFor(String kind) { return far(kind) ? 4_000_000 : 16_000_000; }
    static final int FAR_MAX_SIDE = 1280;
    static boolean far(String kind) { return "relay".equals(kind) || "direct".equals(kind); }
    /** Far apart Phone Screen starts here, not at the 4 Mbit/s ceiling: a mobile uplink often carries 1-2 Mbit/s, and
     *  starting high stalled the picture for seconds (12-13 16:42: 3.7 s behind, 3 fps). The quiet 10 s ramp (×1.25)
     *  takes a good path up to the ceiling. */
    static final int FAR_START = 1_500_000;
    /** The rate the far path last settled at (VideoGate's drops and the quiet ramp): an encoder restart (rotation, a
     *  new size) starts there, not back at the top (12-13 16:43: a restart went back to 4 Mbit/s and stalled again). */
    static volatile int farLearned = 0;
    private void learn() { if (far(bitrateKind)) farLearned = bitrate; }
    private int startRate(MediaCodec c, String kind) {
        return clampBitrate(c, far(kind) ? (farLearned > 0 ? farLearned : FAR_START) : bitrateFor(kind));
    }
    /** The Mac's screen refresh (it says so in mirror_start): 60 on most Macs, 120 on ProMotion ones. */
    static volatile int macFps = 60;
    /** 12-13: the codecs the Mac decodes in hardware (mirror_start "codecs"; set on every mirror_start, so an old Mac
     *  without the field gets H.264 only, never a list left from a newer one). */
    static volatile java.util.List<String> macCodecs = java.util.Collections.singletonList("avc");
    static java.util.List<String> codecsFrom(org.json.JSONArray a) {
        java.util.List<String> l = new java.util.ArrayList<>();
        if (a != null) for (int i = 0; i < a.length(); i++) l.add(a.optString(i));
        if (!l.contains("avc")) l.add("avc");
        return l;
    }

    private final Handler main = new Handler(Looper.getMainLooper());
    private MediaProjection projection;
    private VirtualDisplay vd;
    private MediaCodec codec;
    private Thread drain;
    private volatile boolean draining;
    private volatile byte[] config;          // SPS+PPS of the current stream, resent when the Mac asks for a keyframe
    private int w, h, rot = -1;
    /** The picture wanted at the display's size (the encoded w x h can be smaller if the encoder can't run it fast). */
    private int ww, wh;
    /** Mime of the running encoder (H.264 or H.265): its capability tables are read for that type. */
    private volatile String mime = MediaFormat.MIMETYPE_VIDEO_AVC;
    /** 12-13: the HEVC encoder fell behind once in this share: H.264 from then on (lighter on every phone). */
    private boolean hevcBehind;
    private boolean stopping, paused;
    /** Sharing a live picture right now (not paused or stopping). */
    static boolean streaming() { MirrorService m = instance; return m != null && !m.paused && !m.stopping && m.projection != null; }
    /** Exposes the active MediaProjection to AudioCaptureService so Phone Audio reuses it with ZERO second prompt. */
    static MediaProjection activeProjection() {
        MirrorService m = instance;
        return (m != null && !m.stopping && m.projection != null) ? m.projection : null;
    }
    /** Brings brightness back right away when Sketch/Markup opens during a dimmed Phone Screen session. */
    static void restoreBrightnessForSketch(android.content.Context c) {
        MirrorService m = instance;
        if (m != null) m.userHere = true;
        restoreBrightness(c);
    }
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
            stopReason = "the phone couldn't start sharing its screen; try again";
            stopSelf();
        }
        return START_NOT_STICKY;
    }

    /** (Re)starts the encoder at the display's current size and rotation. Called at start and on every display change. */
    /** Frames per second the encoder is fed; lowered by drainLoop while frames wait in the encoder. */
    private volatile float fpsCap = 120;
    private int bitrate;
    private String bitrateKind = "";
    private int gateEpisodes;             // VideoGate episodes seen at the last 10 s log

    /** The Mac's screen and the phone's own screen, whichever is lower (30 to 120). */
    private static int screensFps(Display d) {
        float phone = d.getRefreshRate();
        for (Display.Mode m : d.getSupportedModes()) phone = Math.max(phone, m.getRefreshRate());
        return Math.max(30, Math.min(Math.min(macFps, 120), Math.round(phone)));
    }

    /** Frames per second to aim for: the Mac's screen, the phone's own screen and the encoder at this size, whichever is lowest. */
    private int targetFps(Display d, MediaCodec c) {
        int t = screensFps(d);
        // Above 60 only if the encoder says it can at this size (its tables are often too modest, so never below 60:
        // 60 ran well on every phone tried; the drain loop lowers it if frames queue).
        if (t > 60) try {
            android.util.Range<Double> r = c.getCodecInfo().getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC)
                    .getVideoCapabilities().getSupportedFrameRatesFor(w, h);
            t = (int) Math.max(60, Math.min(t, Math.floor(r.getUpper())));
        } catch (Exception ignored) { t = 60; }
        return t;
    }

    private int clampBitrate(MediaCodec c, int want) {
        try {
            return c.getCodecInfo().getCapabilitiesForType(mime).getVideoCapabilities().getBitrateRange().clamp(want);
        } catch (Exception e) { return want; }
    }

    private void reconfigureIfNeeded() {
        if (projection == null || stopping || paused) return;
        Display d = getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY);
        Point p = new Point();
        d.getRealSize(p);
        int r = d.getRotation();
        // Far apart (mobile data) a smaller picture: at 1920 tall the encoder took 28-52 ms a frame (20-35 fps at best)
        // and each recovery keyframe filled a ~1.5 Mbit/s uplink for half a second (12-13 16:58). At 1280 it encodes
        // ~2.3x fewer pixels, keyframes shrink with it, and the Mac scales it up.
        LinkService lsz = LinkService.instance;
        int side = far(lsz != null ? lsz.linkKind() : "wifi") ? FAR_MAX_SIDE : MAX_SIDE;
        float s = Math.min(1f, (float) side / Math.max(p.x, p.y));
        int nw = Math.round(p.x * s / 8) * 8, nh = Math.round(p.y * s / 8) * 8;
        if (nw == ww && nh == wh && r == rot && codec != null) return;
        stopEncoder();
        ww = nw; wh = nh; rot = r;
        try {
            LinkService ls = LinkService.instance;
            bitrateKind = ls != null ? ls.linkKind() : "wifi";
            // 12-13: the encoder picked from what this phone's encoders say they can do (EncoderPick); one that
            // won't configure or start moves on to the next, and the last resort is H.264 by type, as before.
            java.util.List<String> mac = new java.util.ArrayList<>(macCodecs);
            if (hevcBehind) mac.remove("hevc");
            java.util.List<EncoderPick.Choice> tries;
            try { tries = EncoderPick.rank(encoders(), mac, nw, nh, screensFps(d), far(bitrateKind)); }
            catch (Exception e) { tries = java.util.Collections.emptyList(); FerryInput.log("mirror: couldn't read the encoder list: " + e); }
            Surface in = null;
            int fps = 0;
            String picked = null;
            for (EncoderPick.Choice ch : tries) {
                MediaCodec c = null;
                try {
                    c = MediaCodec.createByCodecName(ch.enc.name);
                    w = ch.w; h = ch.h; mime = ch.enc.mime; fps = ch.fps;
                    in = startCodec(c, ch.fps, ch.mode, ch.lowLatency);
                    codec = c;
                    picked = ch.toString();
                    break;
                } catch (Exception e) {
                    FerryInput.log("mirror: " + ch.enc.name + " (" + ch.codec() + ") didn't start (" + e + "), trying the next encoder");
                    if (c != null) try { c.release(); } catch (Exception ignored) { }
                    in = null;
                }
            }
            if (codec == null) {
                // Last resort, exactly as before 12-13: H.264 by type at the wanted size, Android's default mode.
                w = nw; h = nh; mime = MediaFormat.MIMETYPE_VIDEO_AVC;
                codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
                fps = targetFps(d, codec);
                in = startCodec(codec, fps, null, false);
                picked = codec.getName() + " (avc, by type) " + w + "x" + h + " @" + fps + " fps: "
                        + (tries.isEmpty() ? "no encoder listed" : "none of " + tries.size() + " picked encoders started");
            }
            FerryInput.log("mirror: encoder " + picked);
            int dpi = getResources().getDisplayMetrics().densityDpi;
            if (vd == null) vd = projection.createVirtualDisplay("Ferry mirror", w, h, dpi, DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, in, null, null);
            else { vd.resize(w, h, dpi); vd.setSurface(in); }
            MediaCodec c = codec;
            draining = true;
            drain = new Thread(() -> drainLoop(c), "mirror-drain");
            drain.start();
            FerryInput.log("mirror: encoding " + w + "x" + h + " rotation " + rot + ", up to " + fps + " fps (Mac screen " + macFps
                    + " Hz), " + bitrate / 1_000_000 + " Mbit/s over " + bitrateKind);
            FerryInput.recheckCover();      // the Mac clears its "panel open" note on a new picture: say it again if still open
            // 12-13 "codec"/"enc": for the Mac's log only; it reads the codec from the stream header (this message can
            // arrive after the first frames, and an old phone never sends it).
            send(LinkService.json("mirror_state").put2("state", "on").put2("w", w).put2("h", h).put2("rot", rot)
                    .put2("ctl", FerryInput.on()).put2("codec", MediaFormat.MIMETYPE_VIDEO_HEVC.equals(mime) ? "hevc" : "avc")
                    .put2("enc", codec.getName()));
        } catch (Exception e) {
            Log.w(TAG, "mirror: encoder failed", e);
            stopReason = "the phone's video stopped; try again";
            stopSelf();
        }
    }

    /**
     * Configures and starts {@code c} at w x h (the encoder's mime in {@link #mime}) and returns its input surface. With
     * mode null and no low latency the format is exactly the one used before 12-13. Releases nothing: the caller does.
     */
    private Surface startCodec(MediaCodec c, int fps, String mode, boolean lowLatency) throws java.io.IOException {
        if (fpsCap > fps) fpsCap = fps;
        bitrate = startRate(c, bitrateKind);
        MediaFormat f = MediaFormat.createVideoFormat(mime, w, h);
        f.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
        f.setInteger(MediaFormat.KEY_BIT_RATE, bitrate);
        f.setInteger(MediaFormat.KEY_FRAME_RATE, fps);
        f.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 10);
        f.setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000);   // a still screen still refreshes the Mac
        f.setInteger(MediaFormat.KEY_PRIORITY, 0);                         // realtime
        f.setInteger(MediaFormat.KEY_LATENCY, 1);
        // 12-13: far apart CBR (an even rate a 1-2 Mbit/s uplink can carry, no bursts that queue); nearby VBR (still
        // screens cost almost nothing, moving ones get the bits). Only where the encoder says it has the mode.
        if ("CBR".equals(mode)) f.setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR);
        else if ("VBR".equals(mode)) f.setInteger(MediaFormat.KEY_BITRATE_MODE, MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR);
        if (lowLatency) f.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);       // FEATURE_LowLatency: no frame held back
        // Measured 2026-12-10: nearly all of a frame's delay is spent waiting inside the encoder (send ≈ 0 ms), because
        // the screen (up to 120 Hz) feeds it faster than it encodes. Frames past this cap are dropped before encoding,
        // so the picture stays current instead of queueing; the cap drops further if the encoder still falls behind.
        f.setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, fpsCap);
        c.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
        Surface in = c.createInputSurface();
        try { c.start(); } catch (RuntimeException e) { in.release(); throw e; }
        return in;
    }

    /** 12-13: this phone's H.264 / H.265 encoders as EncoderPick reads them (surface input only, no aliases). */
    static java.util.List<EncoderPick.Enc> encoders() {
        java.util.List<EncoderPick.Enc> out = new java.util.ArrayList<>();
        for (MediaCodecInfo info : new android.media.MediaCodecList(android.media.MediaCodecList.REGULAR_CODECS).getCodecInfos()) {
            if (!info.isEncoder() || info.isAlias()) continue;
            for (String type : info.getSupportedTypes()) {
                String t = type.toLowerCase(java.util.Locale.ROOT);
                if (!t.equals(EncoderPick.AVC) && !t.equals(EncoderPick.HEVC)) continue;
                try {
                    MediaCodecInfo.CodecCapabilities cc = info.getCapabilitiesForType(type);
                    boolean surface = false;
                    for (int cf : cc.colorFormats) surface |= cf == MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface;
                    MediaCodecInfo.VideoCapabilities vc = cc.getVideoCapabilities();
                    MediaCodecInfo.EncoderCapabilities ec = cc.getEncoderCapabilities();
                    if (!surface || vc == null || ec == null) continue;
                    out.add(new EncoderPick.Enc(info.getName(), t, info.isHardwareAccelerated() && !info.isSoftwareOnly())
                            .modes(ec.isBitrateModeSupported(MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_CBR),
                                   ec.isBitrateModeSupported(MediaCodecInfo.EncoderCapabilities.BITRATE_MODE_VBR),
                                   cc.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency))
                            .caps(new EncoderPick.Caps() {
                                public boolean ok(int w, int h, double fps) {
                                    return fps <= 0 ? vc.isSizeSupported(w, h) : vc.areSizeAndRateSupported(w, h, fps);
                                }
                                public double maxFps(int w, int h) {
                                    try { return vc.getSupportedFrameRatesFor(w, h).getUpper(); } catch (Exception e) { return 0; }
                                }
                            }));
                } catch (Exception ignored) { }      // one odd encoder doesn't stop the others being read
            }
        }
        return out;
    }

    private void drainLoop(MediaCodec c) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        long frames = 0, bytes = 0, keys = 0, keyBytes = 0, t0 = System.nanoTime();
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
            if (flags == 2) { keys++; keyBytes += data.length; }
            if (now - t0 > 10_000_000_000L) {
                double fps = frames / ((now - t0) / 1e9);
                FerryInput.log(String.format(java.util.Locale.US, "mirror: encoder made %.0f fps (cap %.0f), %.2f Mbit/s (target %.2f), %d keyframes %d KB, %d pauses; encode %s; send %s",
                        fps, fpsCap, bytes * 8 / ((now - t0) / 1e9) / 1e6, bitrate / 1e6, keys, keyBytes / 1024, pauses, spread(enc, n), spread(wr, n)), false);
                keys = 0; keyBytes = 0; pauses = 0;
                // Frames queueing in the encoder: feed it fewer, at about what it managed. Judged only while the screen
                // moves (a still screen sends little, and its repeat frames say nothing about speed), never in the
                // warm-up, and only on a real backlog: measured 2026-12-10, a realme GT 6T runs 32-57 ms with no backlog
                // (35 ms to the Mac), the emulator's software encoder 492 ms.
                double mbit = bytes * 8 / ((now - t0) / 1e9) / 1e6;
                if (!warmup && n > 20 && fpsCap > 15 && mbit >= 1.5) {
                    long[] v = java.util.Arrays.copyOf(enc, n); java.util.Arrays.sort(v);
                    long med = v[n / 2] / 1000, p95 = v[n * 95 / 100] / 1000;
                    if (med > 80 && p95 > 150 && MediaFormat.MIMETYPE_VIDEO_HEVC.equals(mime)) {
                        // 12-13: H.265 costs the encoder more than H.264; its tables don't say how fast it really is.
                        // First step down is to H.264 at the same feed, for the rest of this share.
                        FerryInput.log("mirror: the HEVC encoder fell behind (" + med + " ms median, " + p95 + " ms p95): H.264 from now on");
                        main.post(() -> { hevcBehind = true; ww = 0; reconfigureIfNeeded(); });
                    } else if (med > 80 && p95 > 150) {
                        fpsCap = Math.max(15, Math.round(Math.min(fpsCap, fps) * 0.8f));
                        FerryInput.log("mirror: the encoder fell behind (" + med + " ms median, " + p95 + " ms p95): feeding it " + Math.round(fpsCap) + " fps");
                        main.post(() -> { ww = 0; reconfigureIfNeeded(); });
                    }
                }
                LinkService ls = LinkService.instance;
                String kind = ls != null ? ls.linkKind() : bitrateKind;
                Link dl = ls != null ? ls.currentLink() : null;
                if (dl != null && dl.direct != null) {
                    // P3.5: how the direct path did, and the bitrate back up (× 1.25 a quiet 10 s) after VideoGate's drops.
                    int ep = dl.gate.episodes, full = clampBitrate(c, bitrateFor("direct"));
                    FerryInput.log("mirror: direct: " + dl.direct.summary() + "; " + dl.gate.dropped + " frames dropped in " + ep + " queue episodes", false);
                    int pathUp = (int) (dl.direct.deliveredBps() * 0.8);
                    if (bitrate < full && "direct".equals(bitrateKind) && !dl.gate.dropping() && (ep == gateEpisodes || pathUp > bitrate)) {
                        // Quiet 10 s: × 1.25, or straight to 0.8 of what the path delivered when that is more (0.4.207);
                        // with pauses, still up to that 0.8 (0.4.209).
                        int want = Math.min(full, ep == gateEpisodes ? Math.max((int) (bitrate * 1.25), pathUp) : pathUp);
                        Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, want);
                        try { c.setParameters(p); bitrate = want; learn(); FerryInput.log("mirror: direct path quiet: " + want / 1000 + " kbit/s"); } catch (Exception ignored) { }
                    }
                    gateEpisodes = ep;
                }
                if (!kind.equals(bitrateKind) && far(kind) != far(bitrateKind)) {
                    // Between local and far apart the picture size changes too: a new encoder at the new size.
                    FerryInput.log("mirror: now over " + kind + ": new picture size");
                    bitrateKind = kind;
                    main.post(() -> { ww = 0; reconfigureIfNeeded(); });
                } else if (!kind.equals(bitrateKind)) {
                    int want = startRate(c, kind);
                    Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, want);
                    try { c.setParameters(p); bitrate = want; FerryInput.log("mirror: now over " + kind + ": " + want / 1000 + " kbit/s"); } catch (Exception ignored) { }
                    bitrateKind = kind;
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

    /** Over a direct path the lowest bitrate VideoGate's drops take the encoder to. */
    static final int MIN_DIRECT_BITRATE = 300_000;   // 12-13 live: a mobile uplink gave Phone Screen ~0.4 Mbit/s
    private long slowedAt;

    /** VideoGate: frames queued on the direct path for {@code queuedMs}: × 0.7 the bitrate (at most once a second, not
     *  under 0.3 Mbit/s). Runs on the drain thread (sendVideo's caller). The 10 s log raises it again while no drops come. */
    void slowDown(long queuedMs) {
        MediaCodec c = codec;
        long t = android.os.SystemClock.elapsedRealtime();
        if (c == null || t - slowedAt < 1000) return;
        slowedAt = t;
        int want = Math.max(MIN_DIRECT_BITRATE, (int) (bitrate * 0.7));
        if (want >= bitrate) return;
        Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, want);
        try { c.setParameters(p); bitrate = want; learn(); FerryInput.log("mirror: frames queued " + queuedMs + " ms on the direct path: dropping to a keyframe, " + want / 1000 + " kbit/s"); }
        catch (Exception ignored) { }
    }

    /** VideoGate's first answer to a queue (12-13, 0.4.207): suspend the encoder's input until the queue is short, so no
     *  frame is dropped and no keyframe is needed after; the bitrate goes to 3/4 of what the path delivers. Drain thread. */
    void pauseInput(Link l, long queuedMs) {
        MediaCodec c = codec;
        if (c == null) return;
        suspend(c, true);
        long t = android.os.SystemClock.elapsedRealtime();
        DirectStream ds = l.direct;
        double path = ds != null ? ds.deliveredBps() : 0;
        if (t - slowedAt >= 1000) {
            slowedAt = t;
            // Only when the target is over what the path carries (0.4.209): the pause alone rides out a delay spike. 12-13
            // 17:47 the owner: "earlier on it was nice, later it ruined the quality": every spike cut 15 % and only a
            // quiet 10 s raised it, so a jittery mobile path ratcheted the picture down to the 300 kbit/s floor.
            int want = Math.max(MIN_DIRECT_BITRATE, path > 0 ? (bitrate > path * 0.9 ? (int) (path * 0.9) : bitrate) : (int) (bitrate * 0.85));
            if (want < bitrate) {
                Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, want);
                try { c.setParameters(p); bitrate = want; learn(); } catch (Exception ignored) { }
            }
        }
        pauses++;
        FerryInput.log("mirror: frames queued " + queuedMs + " ms on the direct path (it delivers ~" + Math.round(path / 1000)
                + " kbit/s): encoder paused, " + bitrate / 1000 + " kbit/s", false);
        main.postDelayed(() -> pollGate(l), 20);
    }
    private int pauses;

    private void pollGate(Link l) {
        MediaCodec c = codec;
        DirectStream ds = l.direct;
        if (c == null || ds == null || l.gate.poll(ds.queueDelayMs())) { if (c != null) suspend(c, false); return; }
        main.postDelayed(() -> pollGate(l), 20);
    }

    private static void suspend(MediaCodec c, boolean on) {
        Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_SUSPEND, on ? 1 : 0);
        try { c.setParameters(p); } catch (Exception ignored) { }
    }

    /** VideoGate: the queue is short again: a keyframe, so the picture resumes (the header is still the Mac's). */
    void requestSyncFrame() {
        MediaCodec m = codec;
        if (m == null) return;
        Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0);
        try { m.setParameters(p); } catch (Exception ignored) { }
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
        // Kept warm so a dropped link picks up again at once; let go of the capture after a minute.
        main.removeCallbacks(idleStop);
        main.postDelayed(idleStop, 60_000);
    }
    // 12-12 (owner): closing on the Mac ends sharing at once (LinkService: mirror_stop → stop). Only a dropped link
    // pauses, so a Wi-Fi ↔ cable switch carries on; if the Mac doesn't come back for it in a minute, sharing ends.
    private final Runnable idleStop = () -> { if (paused && !stopping) stop("the Mac didn't come back for 1 minute"); };

    /** True when it was paused and is now streaming again. */
    boolean resume() {
        if (!paused) return false;
        paused = false;
        main.removeCallbacks(idleStop);
        userHere = false;
        ww = wh = 0;
        hevcBehind = false;           // a new viewing tries the best encoder again
        fpsCap = 120;                 // each viewing starts at full speed (capped to the target in reconfigure); a slow start earlier doesn't stick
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
        // 12-12 CMF: dimming needs Android's "Modify system settings" for Ferry, and no step ever asked for it, so a
        // new phone stayed bright. Ask once, when it is first needed: Ferry flips it itself when its control switch is
        // on; otherwise one quiet notification. It dims within 3 s of the switch going on.
        android.content.SharedPreferences pr = LinkService.prefs(this);
        if (!pr.getBoolean("writeSettingsAsked", false)) {
            pr.edit().putBoolean("writeSettingsAsked", true).apply();
            if (FerryInput.on()) { FerryInput.log("mirror: asking Android to let Ferry dim the screen (its switch, pressed by Ferry)"); FerryInput.allowWriteSettings(this); }
            else {
                FerryInput.log("mirror: can't dim the screen yet; a notification asks for \"Modify system settings\"");
                Intent go = new Intent(android.provider.Settings.ACTION_MANAGE_WRITE_SETTINGS, android.net.Uri.parse("package:" + getPackageName()));
                PendingIntent pi = PendingIntent.getActivity(this, 115, go, PendingIntent.FLAG_IMMUTABLE);
                getSystemService(android.app.NotificationManager.class).notify(115, new Notification.Builder(this, LinkService.CH_EVENTS)
                        .setSmallIcon(android.R.drawable.ic_menu_slideshow).setContentTitle("Keep this screen dark while your Mac shows it")
                        .setContentText("Tap, then turn on \"Modify system settings\" for Ferry").setContentIntent(pi).setAutoCancel(true).build());
            }
        }
        main.postDelayed(() -> { if (!paused && !stopping && !userHere && android.provider.Settings.System.canWrite(this)) dim(); }, 3000);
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
        AudioCaptureService.stopIfReusingProjection();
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
