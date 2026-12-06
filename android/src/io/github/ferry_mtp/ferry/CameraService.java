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
    static final int FPS = 30;
    private int W = 1920, H = 1080, bitrate = 10_000_000;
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
            Integer so = cm.getCameraCharacteristics(id).get(CameraCharacteristics.SENSOR_ORIENTATION);
            sensorRotation = so == null ? 0 : so;
            // Full HD when this camera can stream it to the encoder, else 720p.
            android.hardware.camera2.params.StreamConfigurationMap map = cm.getCameraCharacteristics(id).get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP);
            boolean fhd = false;
            if (map != null) for (android.util.Size z : map.getOutputSizes(MediaCodec.class)) if (z.getWidth() == 1920 && z.getHeight() == 1080) fhd = true;
            if (!fhd) { W = 1280; H = 720; bitrate = 5_000_000; }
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
            cm.openCamera(id, getMainExecutor(), new CameraDevice.StateCallback() {
                @Override public void onOpened(CameraDevice d) { camera = d; startSession(d, in); }
                @Override public void onDisconnected(CameraDevice d) { reason = "camera taken by another app"; stopSelf(); }
                @Override public void onError(CameraDevice d, int e) { reason = "camera error " + e; stopSelf(); }
            });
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
                        if (zoom > 0) r.set(CaptureRequest.CONTROL_ZOOM_RATIO, zoom);
                        r.set(CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE, CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE_ON);
                        s.setRepeatingRequest(r.build(), null, bg);
                        Log.i(TAG, "camera: streaming " + W + "x" + H + " sensor " + sensorRotation + (front ? " front" : " back"));
                        send(LinkService.json("camera_state").put2("state", "on").put2("rot", sensorRotation).put2("front", front)
                                .put2("cam", camera.getId()).put2("zoom", (double) zoom).put2("w", W).put2("h", H));
                    } catch (Exception e) { reason = "capture failed: " + e.getMessage(); stopSelf(); }
                }
                @Override public void onConfigureFailed(CameraCaptureSession s) { reason = "camera session failed"; stopSelf(); }
            }));
        } catch (Exception e) { reason = "camera session failed: " + e.getMessage(); stopSelf(); }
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

    private void send(LinkService.JSONX m) { LinkService s = LinkService.instance; if (s != null) s.send(m); }

    @Override public void onDestroy() {
        instance = null;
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
