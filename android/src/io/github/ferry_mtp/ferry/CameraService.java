package io.github.ferry_mtp.ferry;

import android.app.Notification;
import android.app.PendingIntent;
import android.app.Service;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.hardware.camera2.CameraCaptureSession;
import android.hardware.camera2.CameraCharacteristics;
import android.hardware.camera2.CameraDevice;
import android.hardware.camera2.CameraManager;
import android.hardware.camera2.CaptureRequest;
import android.hardware.camera2.params.OutputConfiguration;
import android.hardware.camera2.params.SessionConfiguration;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.util.Log;
import android.util.Range;
import android.view.Surface;
import java.nio.ByteBuffer;
import java.util.Collections;

/**
 * The phone as a webcam for the Mac: Camera2 → MediaCodec H.264 (surface input) → link video frames flagged 0x04.
 * Same transport as the screen mirror; the Mac shows it in its own window.
 */
public class CameraService extends Service {
    static final String TAG = LinkService.TAG;
    static volatile CameraService instance;
    /** What the Mac asked for: 720 or 1080 lines, 30 or 60 fps (60 only where this camera can). */
    static volatile int wantRes = 1080, wantFps = 30;
    private int FPS = 30;
    private int W = 1920, H = 1080, bitrate = 10_000_000;
    // Live controls, applied to the repeating request without restarting anything.
    private CaptureRequest.Builder req;
    private CameraCharacteristics chars;
    private boolean torch, aeLock;
    private volatile int gen;               // each open() of the camera; callbacks of an older one are ignored
    private int ev;
    private android.hardware.camera2.params.MeteringRectangle[] focusAt;
    private String camId;
    private float zoom;
    private HandlerThread thread;
    private Handler bg;
    private CameraDevice camera;
    private CameraCaptureSession session;
    private MediaCodec codec;
    private volatile boolean draining;
    private volatile byte[] config;
    private String reason = "stopped";
    private int sensorRotation;
    private boolean front;

    @Override public IBinder onBind(Intent i) { return null; }

    @Override public int onStartCommand(Intent i, int flags, int startId) {
        if (i != null && "stop".equals(i.getAction())) { reason = "stopped on phone"; stopSelf(); return START_NOT_STICKY; }
        if (instance != null) return START_NOT_STICKY;
        instance = this;
        front = i != null && i.getBooleanExtra("front", false);
        camId = i == null ? null : i.getStringExtra("cam");
        zoom = i == null ? 0 : i.getFloatExtra("zoom", 0);
        PendingIntent stop = PendingIntent.getService(this, 6, new Intent(this, CameraService.class).setAction("stop"), PendingIntent.FLAG_IMMUTABLE);
        startForeground(5, new Notification.Builder(this, LinkService.CH_LINK).setSmallIcon(android.R.drawable.ic_menu_camera)
                .setContentTitle("Your Mac is using this phone's camera").setOngoing(true)
                .addAction(new Notification.Action.Builder(null, "Stop", stop).build()).build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA);
        thread = new HandlerThread("camera"); thread.start(); bg = new Handler(thread.getLooper());
        bg.post(this::open);
        return START_NOT_STICKY;
    }

    /**
     * Every camera the Mac can pick: each camera Android lists, plus the ultra-wide and 2× of the main back camera
     * when it reaches them by zoom (most phones hide their extra lenses behind one logical camera).
     */
    static org.json.JSONArray list(android.content.Context ctx) {
        org.json.JSONArray out = new org.json.JSONArray();
        try {
            CameraManager cm = ctx.getSystemService(CameraManager.class);
            float refBack = 0;
            int backs = 0, fronts = 0;
            for (String id : cm.getCameraIdList()) {
                CameraCharacteristics ch = cm.getCameraCharacteristics(id);
                Integer facing = ch.get(CameraCharacteristics.LENS_FACING);
                float[] fl = ch.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS);
                float f = fl != null && fl.length > 0 ? fl[0] : 0;
                Range<Float> zr = ch.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE);
                if (facing != null && facing == CameraCharacteristics.LENS_FACING_FRONT) {
                    out.put(entry(id, 0, ++fronts == 1 ? "Front camera" : "Front camera " + fronts, true));
                } else if (facing != null && facing == CameraCharacteristics.LENS_FACING_BACK) {
                    backs++;
                    if (backs == 1) {
                        refBack = f;
                        out.put(entry(id, 0, "Back camera", false));
                        if (zr != null && zr.getLower() < 0.95f)
                            out.put(entry(id, zr.getLower(), String.format(java.util.Locale.US, "Back ultra-wide (%.1f×)", zr.getLower()), false));
                        if (zr != null && zr.getUpper() >= 2f) out.put(entry(id, 2f, "Back 2×", false));
                    } else {
                        String n = refBack > 0 && f > 0 && f < refBack * 0.8f ? "Back ultra-wide"
                                 : refBack > 0 && f > refBack * 1.5f ? "Back telephoto" : "Back camera " + backs;
                        out.put(entry(id, 0, n, false));
                    }
                } else {
                    out.put(entry(id, 0, "External camera", false));
                }
            }
        } catch (Exception e) { Log.w(TAG, "camera list failed", e); }
        return out;
    }

    private static org.json.JSONObject entry(String id, float zoom, String name, boolean front) {
        return new LinkService.JSONX().put2("id", id).put2("zoom", (double) zoom).put2("name", name).put2("front", front);
    }

    private void open() {
        try {
            CameraManager cm = getSystemService(CameraManager.class);
            String id = null;
            if (camId != null) for (String c : cm.getCameraIdList()) if (c.equals(camId)) id = c;
            if (id != null) {
                Integer fc = cm.getCameraCharacteristics(id).get(CameraCharacteristics.LENS_FACING);
                front = fc != null && fc == CameraCharacteristics.LENS_FACING_FRONT;
            }
            if (id == null) for (String c : cm.getCameraIdList()) {
                Integer facing = cm.getCameraCharacteristics(c).get(CameraCharacteristics.LENS_FACING);
                if (facing != null && facing == (front ? CameraCharacteristics.LENS_FACING_FRONT : CameraCharacteristics.LENS_FACING_BACK)) { id = c; break; }
            }
            if (id == null) throw new Exception("no " + (front ? "front" : "back") + " camera");
            camId = id;
            chars = cm.getCameraCharacteristics(id);
            Integer so = chars.get(CameraCharacteristics.SENSOR_ORIENTATION);
            sensorRotation = so == null ? 0 : so;
            // Full HD when this camera can stream it to the encoder, else 720p.
            android.hardware.camera2.params.StreamConfigurationMap map = cm.getCameraCharacteristics(id).get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            boolean fhd = false;
            if (map != null) for (android.util.Size z : map.getOutputSizes(MediaCodec.class)) if (z.getWidth() == 1920 && z.getHeight() == 1080) fhd = true;
            if (fhd && wantRes >= 1080) { W = 1920; H = 1080; bitrate = 10_000_000; } else { W = 1280; H = 720; bitrate = 5_000_000; }
            FPS = wantFps >= 60 && can60(chars, map, W, H) ? 60 : 30;
            if (FPS == 60) bitrate = bitrate * 3 / 2;
            Range<Float> zr = cm.getCameraCharacteristics(id).get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE);
            if (zr != null && zoom > 0) zoom = Math.max(zr.getLower(), Math.min(zr.getUpper(), zoom)); else zoom = 0;
            MediaFormat f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, W, H);
            f.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            f.setInteger(MediaFormat.KEY_BIT_RATE, bitrate);
            f.setInteger(MediaFormat.KEY_FRAME_RATE, FPS);
            f.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 5);
            f.setInteger(MediaFormat.KEY_PRIORITY, 0);
            f.setInteger(MediaFormat.KEY_LATENCY, 1);
            codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            codec.configure(f, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            Surface in = codec.createInputSurface();
            codec.start();
            MediaCodec c = codec;
            draining = true;
            new Thread(() -> drain(c), "camera-drain").start();
            final int g = ++gen;
            cm.openCamera(id, getMainExecutor(), new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice d) { if (g != gen) { d.close(); return; } camera = d; startSession(d, in); }
                @Override public void onDisconnected(CameraDevice d) { if (g != gen) return; bg.post(() -> pause(d.getId())); }
                @Override public void onError(CameraDevice d, int e) {
                    if (g != gen) return;
                    if (e == ERROR_CAMERA_IN_USE || e == ERROR_MAX_CAMERAS_IN_USE || e == ERROR_CAMERA_DISABLED) { bg.post(() -> pause(d.getId())); return; }
                    reason = e == ERROR_CAMERA_DEVICE ? "the phone's camera stopped working; close and open it again" : "the phone's camera service restarted";
                    stopSelf();
                }
            });
        } catch (android.hardware.camera2.CameraAccessException e) {
            if (e.getReason() == android.hardware.camera2.CameraAccessException.CAMERA_IN_USE
                    || e.getReason() == android.hardware.camera2.CameraAccessException.MAX_CAMERAS_IN_USE) { pause(camId != null ? camId : "0"); return; }
            Log.w(TAG, "camera: open failed", e);
            reason = "could not open the camera: " + e.getMessage();
            stopSelf();
        } catch (Exception e) {
            Log.w(TAG, "camera: open failed", e);
            reason = "could not open the camera: " + e.getMessage();
            stopSelf();
        }
    }

    private void startSession(CameraDevice d, Surface target) {
        try {
            d.createCaptureSession(new SessionConfiguration(SessionConfiguration.SESSION_REGULAR,
                    Collections.singletonList(new OutputConfiguration(target)), getMainExecutor(), new CameraCaptureSession.StateCallback() {
                @Override public void onConfigured(CameraCaptureSession s) {
                    session = s;
                    try {
                        CaptureRequest.Builder r = d.createCaptureRequest(CameraDevice.TEMPLATE_RECORD);
                        r.addTarget(target);
                        r.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, new Range<>(FPS, FPS));
                        r.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO);
                        r.set(CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE, CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE_ON);
                        req = r; focusAt = null;
                        applyControls(false);
                        Log.i(TAG, "camera: streaming " + W + "x" + H + "@" + FPS + " sensor " + sensorRotation + (front ? " front" : " back"));
                        sendState();
                    } catch (Exception e) { reason = "capture failed: " + e.getMessage(); stopSelf(); }
                }
                @Override public void onConfigureFailed(CameraCaptureSession s) { reason = "camera session failed"; stopSelf(); }
            }));
        } catch (Exception e) { reason = "camera session failed: " + e.getMessage(); stopSelf(); }
    }

    /** The camera's state and what it can do, so the Mac shows only the controls that work on this camera. */
    private void sendState() {
        CameraCharacteristics ch = chars;
        Range<Float> zr = ch.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE);
        Range<Integer> evr = ch.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_RANGE);
        android.util.Rational step = ch.get(CameraCharacteristics.CONTROL_AE_COMPENSATION_STEP);
        Boolean flash = ch.get(CameraCharacteristics.FLASH_INFO_AVAILABLE);
        Integer afr = ch.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AF);
        android.hardware.camera2.params.StreamConfigurationMap map = ch.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
        send(LinkService.json("camera_state").put2("state", "on").put2("rot", sensorRotation).put2("front", front)
                .put2("cam", camera.getId()).put2("zoom", (double) (zoom > 0 ? zoom : 1f)).put2("w", W).put2("h", H).put2("fps", FPS)
                .put2("zmin", zr == null ? 1.0 : (double) zr.getLower()).put2("zmax", zr == null ? 1.0 : (double) Math.min(zr.getUpper(), 10f))
                .put2("evmin", evr == null ? 0 : evr.getLower()).put2("evmax", evr == null ? 0 : evr.getUpper())
                .put2("evstep", step == null ? 0.0 : step.doubleValue()).put2("ev", ev).put2("aelock", aeLock)
                .put2("torch", torch).put2("hasTorch", flash != null && flash).put2("focus", afr != null && afr > 0)
                .put2("can60", can60(ch, map, 1920, 1080) || can60(ch, map, 1280, 720)));
    }

    private static boolean can60(CameraCharacteristics ch, android.hardware.camera2.params.StreamConfigurationMap map, int w, int h) {
        Range<Integer>[] rs = ch.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES);
        boolean range = false;
        if (rs != null) for (Range<Integer> r : rs) if (r.getLower() == 60 && r.getUpper() == 60) range = true;
        if (!range || map == null) return false;
        try { long d = map.getOutputMinFrameDuration(MediaCodec.class, new android.util.Size(w, h)); return d > 0 && d <= 16_700_000L; }
        catch (Exception e) { return false; }
    }

    /** Pushes zoom, exposure, torch and focus into the running request. triggerFocus starts a one-shot focus at focusAt. */
    private void applyControls(boolean triggerFocus) {
        CaptureRequest.Builder r = req; CameraCaptureSession s = session;
        if (r == null || s == null) return;
        try {
            if (zoom > 0) r.set(CaptureRequest.CONTROL_ZOOM_RATIO, zoom);
            r.set(CaptureRequest.CONTROL_AE_EXPOSURE_COMPENSATION, ev);
            r.set(CaptureRequest.CONTROL_AE_LOCK, aeLock);
            r.set(CaptureRequest.FLASH_MODE, torch ? CaptureRequest.FLASH_MODE_TORCH : CaptureRequest.FLASH_MODE_OFF);
            if (focusAt != null) {
                r.set(CaptureRequest.CONTROL_AF_REGIONS, focusAt);
                Integer aer = chars.get(CameraCharacteristics.CONTROL_MAX_REGIONS_AE);
                if (aer != null && aer > 0) r.set(CaptureRequest.CONTROL_AE_REGIONS, focusAt);
                r.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_AUTO);
            } else {
                r.set(CaptureRequest.CONTROL_AF_REGIONS, null);
                r.set(CaptureRequest.CONTROL_AE_REGIONS, null);
                r.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO);
            }
            r.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_IDLE);
            if (triggerFocus && focusAt != null) {
                s.stopRepeating();
                r.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_CANCEL);
                s.capture(r.build(), null, bg);
                r.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_START);
                s.capture(r.build(), null, bg);
                r.set(CaptureRequest.CONTROL_AF_TRIGGER, CaptureRequest.CONTROL_AF_TRIGGER_IDLE);
            }
            s.setRepeatingRequest(r.build(), null, bg);
        } catch (Exception e) { Log.w(TAG, "camera: control failed: " + e); }
    }

    /**
     * A control from the Mac: zoom (ratio), ev (steps), aelock, torch, focus {x,y} in 0..1 of the streamed picture
     * (sensor orientation, top-left origin) or focus "auto", cam + zoom (switch lens), res + fps (quality).
     */
    void control(org.json.JSONObject m) {
        bg.post(() -> {
            if (m.has("cam") || m.has("res") || m.has("fps")) {
                String nc = m.optString("cam", camera == null ? camId : camera.getId());
                int nr = m.optInt("res", wantRes), nf = m.optInt("fps", wantFps);
                float nz = m.has("cam") ? (float) m.optDouble("zoom", 0) : zoom;
                wantRes = nr; wantFps = nf;
                if (camera != null && nc.equals(camera.getId()) && nr == (H >= 1080 ? 1080 : 720) && (nf >= 60) == (FPS == 60)) {
                    zoom = nz > 0 ? nz : zoom; applyControls(false); sendState(); return;   // same lens, other zoom: no restart
                }
                if (camera == null || !nc.equals(camera.getId())) { torch = false; ev = 0; aeLock = false; }
                camId = nc; zoom = nz;
                reopen();
                return;
            }
            Range<Float> zr = chars == null ? null : chars.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE);
            if (m.has("zoom") && zr != null) zoom = Math.max(zr.getLower(), Math.min(zr.getUpper(), (float) m.optDouble("zoom", 1)));
            if (m.has("ev")) ev = m.optInt("ev", 0);
            if (m.has("aelock")) aeLock = m.optBoolean("aelock");
            if (m.has("torch")) torch = m.optBoolean("torch");
            boolean trig = false;
            Object f = m.opt("focus");
            if ("auto".equals(f)) focusAt = null;
            else if (f instanceof org.json.JSONObject) { focusAt = region(((org.json.JSONObject) f).optDouble("x", .5), ((org.json.JSONObject) f).optDouble("y", .5)); trig = focusAt != null; }
            applyControls(trig);
            if (!m.has("zoom") || m.length() > 2) sendState();   // a zoom drag stays quiet; everything else echoes back
        });
    }

    /** A point of the streamed picture → a metering box on the sensor (the stream is a centred crop of it). */
    private android.hardware.camera2.params.MeteringRectangle[] region(double u, double v) {
        android.graphics.Rect a = chars.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE);
        if (a == null) return null;
        double aw = a.width(), ah = a.height(), r = (double) W / H;
        double cw = aw, ch = ah;
        if (aw / ah > r) cw = ah * r; else ch = aw / r;
        double x = (aw - cw) / 2 + u * cw, y = (ah - ch) / 2 + v * ch;
        int half = (int) (Math.min(aw, ah) / 16);
        int l = (int) Math.max(0, Math.min(aw - 2 * half, x - half)), t = (int) Math.max(0, Math.min(ah - 2 * half, y - half));
        return new android.hardware.camera2.params.MeteringRectangle[]{
                new android.hardware.camera2.params.MeteringRectangle(l, t, 2 * half, 2 * half, android.hardware.camera2.params.MeteringRectangle.METERING_WEIGHT_MAX - 1)};
    }

    private boolean paused;
    private CameraManager.AvailabilityCallback waiting;

    /**
     * Another app on the phone took the camera (Android gives it to the app in front). Wait for it to be free again
     * and carry on by itself, like Continuity Camera; the Mac window stays open and says why it is paused.
     */
    private void pause(String id) {
        if (paused) return;
        paused = true;
        camId = id;
        releaseCamera();
        Log.i(TAG, "camera: paused, " + id + " is in use by another app");
        send(LinkService.json("camera_state").put2("state", "paused").put2("reason", "another app on the phone is using the camera"));
        CameraManager cm = getSystemService(CameraManager.class);
        waiting = new CameraManager.AvailabilityCallback() {
            @Override public void onCameraAvailable(String c) {
                if (!paused || !c.equals(camId)) return;
                bg.postDelayed(() -> {                       // give the other app a moment to finish letting go
                    if (!paused) return;
                    paused = false;
                    try { cm.unregisterAvailabilityCallback(this); } catch (Exception ignored) { }
                    waiting = null;
                    Log.i(TAG, "camera: free again, resuming");
                    open();
                }, 400);
            }
        };
        cm.registerAvailabilityCallback(waiting, bg);
    }

    private void releaseCamera() {
        draining = false;
        try { if (session != null) session.close(); } catch (Exception ignored) { }
        try { if (camera != null) camera.close(); } catch (Exception ignored) { }
        if (codec != null) { try { codec.stop(); } catch (Exception ignored) { } codec.release(); }
        session = null; camera = null; codec = null; req = null; config = null;
    }

    /** Switches lens or quality in place: the service, its notification and the Mac window stay; only the camera restarts. */
    private void reopen() {
        if (paused) {                                       // a lens chosen while paused: wait for that one instead
            paused = false;
            try { getSystemService(CameraManager.class).unregisterAvailabilityCallback(waiting); } catch (Exception ignored) { }
            waiting = null;
        }
        releaseCamera();
        open();
    }

    private void drain(MediaCodec c) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        while (draining) {
            int idx;
            try { idx = c.dequeueOutputBuffer(info, 100_000); } catch (Exception e) { break; }
            if (idx < 0) continue;
            ByteBuffer b = c.getOutputBuffer(idx);
            byte[] data = new byte[info.size];
            if (b != null) { b.position(info.offset); b.get(data); }
            try { c.releaseOutputBuffer(idx, false); } catch (Exception ignored) { }
            int flags = 4;                                      // 4 = camera stream
            if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) { config = data; flags |= 1; }
            else if ((info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0) flags |= 2;
            LinkService s = LinkService.instance;
            if (data.length > 0 && (s == null || !s.sendVideo(flags, info.presentationTimeUs, data))) {
                if (draining) { reason = "Mac disconnected"; new Handler(getMainLooper()).post(this::stopSelf); }
                break;
            }
        }
    }

    void requestKeyframe() {
        byte[] c = config; LinkService s = LinkService.instance;
        if (c != null && s != null) s.sendVideo(5, 0, c);
        MediaCodec m = codec;
        if (m != null) { Bundle p = new Bundle(); p.putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0); try { m.setParameters(p); } catch (Exception ignored) { } }
    }

    static void stop(String why) { CameraService c = instance; if (c != null) { c.reason = why; c.stopSelf(); } }

    /** The privacy switch blocks the camera: the picture is black until the person unblocks it on the phone. */
    static void privacyBlocked() {
        CameraService c = instance;
        if (c != null) c.send(LinkService.json("camera_state").put2("state", "blocked"));
    }

    private void send(LinkService.JSONX m) { LinkService s = LinkService.instance; if (s != null) s.send(m); }

    @Override public void onDestroy() {
        instance = null;
        paused = false;
        if (waiting != null) try { getSystemService(CameraManager.class).unregisterAvailabilityCallback(waiting); } catch (Exception ignored) { }
        draining = false;
        try { if (session != null) session.close(); } catch (Exception ignored) { }
        try { if (camera != null) camera.close(); } catch (Exception ignored) { }
        if (codec != null) { try { codec.stop(); } catch (Exception ignored) { } codec.release(); }
        if (thread != null) thread.quitSafely();
        Log.i(TAG, "camera: off (" + reason + ")");
        send(LinkService.json("camera_state").put2("state", "off").put2("reason", reason));
        super.onDestroy();
    }
}
