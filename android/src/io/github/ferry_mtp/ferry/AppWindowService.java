package io.github.ferry_mtp.ferry;

import android.app.ActivityOptions;
import android.content.Context;
import android.content.Intent;
import android.hardware.display.DisplayManager;
import android.hardware.display.VirtualDisplay;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaFormat;
import android.os.Handler;
import android.os.HandlerThread;
import android.util.Log;
import android.view.Surface;
import java.nio.ByteBuffer;
import java.util.LinkedHashMap;
import java.util.Map;

/**
 * Manages up to 2 concurrent per-app VirtualDisplay H.264 streams for floating Mac windows.
 * Strictly lazy: zero VirtualDisplays, MediaCodecs, or HandlerThreads exist until an app is opened.
 * Falls back gracefully with `"os_blocked"` if the Android version/OEM refuses secondary-display launch.
 */
final class AppWindowService {
    static final int MAX_WINDOWS = 2;
    private static final String TAG = "FerryAppStream";

    interface Sink {
        void onState(String pkg, int slotIndex, String state, int displayId, int width, int height, String reason);
        void onFrame(String pkg, int slotIndex, byte flags, long ptsUs, byte[] annexB);
    }

    private static final class StreamSlot {
        final String pkg;
        final int slotIndex;
        final int width;
        final int height;
        VirtualDisplay vd;
        MediaCodec codec;
        Surface surface;
        HandlerThread thread;
        volatile boolean running = true;

        StreamSlot(String pkg, int slotIndex, int width, int height) {
            this.pkg = pkg;
            this.slotIndex = slotIndex;
            this.width = width;
            this.height = height;
        }

        void release() {
            running = false;
            HandlerThread t = thread;
            thread = null;
            if (t != null) {
                t.quitSafely();
                // Wait for drainLoop to exit dequeueOutputBuffer before releasing codec/surface natively.
                if (t != Thread.currentThread()) {
                    try { t.join(350); } catch (InterruptedException ignored) { Thread.currentThread().interrupt(); }
                }
            }
            try { if (vd != null) { if (vd.getDisplay() != null) FerryInput.clearDisplayTouch(vd.getDisplay().getDisplayId()); vd.release(); } } catch (Throwable ignored) {}
            try { if (codec != null) { codec.stop(); codec.release(); } } catch (Throwable ignored) {}
            try { if (surface != null) surface.release(); } catch (Throwable ignored) {}
            vd = null; codec = null; surface = null;
        }
    }

    private final Context ctx;
    private final Sink sink;
    private final Map<String, StreamSlot> slots = new LinkedHashMap<>();

    AppWindowService(Context ctx, Sink sink) {
        this.ctx = ctx.getApplicationContext();
        this.sink = sink;
    }

    synchronized int activeCount() { return slots.size(); }

    synchronized int displayIdFor(String pkg) {
        StreamSlot slot = slots.get(pkg);
        if (slot == null || slot.vd == null || slot.vd.getDisplay() == null) return -1;
        return slot.vd.getDisplay().getDisplayId();
    }

    synchronized int[] dimsFor(String pkg) {
        StreamSlot slot = slots.get(pkg);
        return slot == null ? null : new int[]{slot.width, slot.height};
    }

    private int allocateSlotIndexLocked() {
        boolean[] used = new boolean[MAX_WINDOWS];
        for (StreamSlot s : slots.values()) {
            if (s.slotIndex >= 0 && s.slotIndex < MAX_WINDOWS) used[s.slotIndex] = true;
        }
        for (int i = 0; i < MAX_WINDOWS; i++) if (!used[i]) return i;
        return -1;
    }

    synchronized void openApp(String pkg, String activity, int width, int height, int dpi) {
        if (pkg == null || pkg.isEmpty()) return;
        if (slots.containsKey(pkg)) {
            StreamSlot existing = slots.get(pkg);
            int id = (existing.vd != null && existing.vd.getDisplay() != null) ? existing.vd.getDisplay().getDisplayId() : -1;
            sink.onState(pkg, existing.slotIndex, "live", id, existing.width, existing.height, "");
            return;
        }
        int slotIndex = allocateSlotIndexLocked();
        if (slotIndex < 0) {
            sink.onState(pkg, -1, "fallback", -1, 0, 0, "limit_reached");
            return;
        }
        int w = Math.max(320, Math.min(width, 1280)) & ~1;
        int h = Math.max(480, Math.min(height, 1920)) & ~1;
        int density = Math.max(120, Math.min(dpi, 480));
        StreamSlot slot = new StreamSlot(pkg, slotIndex, w, h);
        try {
            DisplayManager dm = ctx.getSystemService(DisplayManager.class);
            if (dm == null) { sink.onState(pkg, -1, "fallback", -1, 0, 0, "no_display_manager"); return; }

            MediaFormat fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h);
            fmt.setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface);
            fmt.setInteger(MediaFormat.KEY_BIT_RATE, 2_500_000);
            fmt.setInteger(MediaFormat.KEY_FRAME_RATE, 30);
            fmt.setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2);

            slot.codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            slot.codec.configure(fmt, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE);
            slot.surface = slot.codec.createInputSurface();
            slot.codec.start();

            // Do NOT pass VIRTUAL_DISPLAY_FLAG_PUBLIC (requires MediaProjection / system permission on Android 14-16).
            int vdFlags = DisplayManager.VIRTUAL_DISPLAY_FLAG_OWN_CONTENT_ONLY
                    | DisplayManager.VIRTUAL_DISPLAY_FLAG_PRESENTATION;
            slot.vd = dm.createVirtualDisplay("Ferry-" + pkg, w, h, density, slot.surface, vdFlags);
            if (slot.vd == null || slot.vd.getDisplay() == null) {
                slot.release();
                sink.onState(pkg, -1, "fallback", -1, 0, 0, "os_blocked:null_display");
                return;
            }
            int displayId = slot.vd.getDisplay().getDisplayId();
            Intent launch;
            if (activity != null && !activity.isEmpty()) {
                launch = new Intent(Intent.ACTION_MAIN);
                launch.addCategory(Intent.CATEGORY_LAUNCHER);
                launch.setClassName(pkg, activity);
            } else {
                launch = ctx.getPackageManager().getLaunchIntentForPackage(pkg);
            }
            if (launch == null) {
                slot.release();
                sink.onState(pkg, -1, "fallback", -1, 0, 0, "app_not_launchable");
                return;
            }
            launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_MULTIPLE_TASK);
            ActivityOptions opts = ActivityOptions.makeBasic();
            opts.setLaunchDisplayId(displayId);
            ctx.startActivity(launch, opts.toBundle());

            slot.thread = new HandlerThread("ferry-appwin-" + pkg);
            slot.thread.start();
            new Handler(slot.thread.getLooper()).post(() -> drainLoop(slot));
            slots.put(pkg, slot);
            sink.onState(pkg, slotIndex, "live", displayId, w, h, "");
            Log.i(TAG, "appstream: opened display=" + displayId + " slot=" + slotIndex + " (" + w + "x" + h + ")");
        } catch (Throwable t) {
            slot.release();
            String msg = t.getClass().getSimpleName() + (t.getMessage() == null ? "" : ": " + t.getMessage().replaceAll("\\s+", " "));
            if (msg.length() > 140) msg = msg.substring(0, 140);
            Log.w(TAG, "appstream: fallback (" + msg + ")");
            sink.onState(pkg, -1, "fallback", -1, 0, 0, msg);
        }
    }

    private void drainLoop(StreamSlot slot) {
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        while (slot.running && slot.codec != null) {
            try {
                int idx = slot.codec.dequeueOutputBuffer(info, 20_000);
                if (idx >= 0) {
                    ByteBuffer buf = slot.codec.getOutputBuffer(idx);
                    if (buf != null && info.size > 0) {
                        byte[] bytes = new byte[info.size];
                        buf.position(info.offset);
                        buf.limit(info.offset + info.size);
                        buf.get(bytes);
                        byte flags = 0;
                        if ((info.flags & MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0) flags |= 1;
                        if ((info.flags & MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0) flags |= 2;
                        sink.onFrame(slot.pkg, slot.slotIndex, flags, info.presentationTimeUs, bytes);
                    }
                    slot.codec.releaseOutputBuffer(idx, false);
                }
            } catch (Throwable ignored) {
                break;
            }
        }
    }

    synchronized void closeApp(String pkg) {
        StreamSlot slot = slots.remove(pkg);
        if (slot != null) {
            slot.release();
            sink.onState(pkg, slot.slotIndex, "closed", -1, 0, 0, "");
            Log.i(TAG, "appstream: closed");
        }
    }

    synchronized void closeAll() {
        for (Map.Entry<String, StreamSlot> e : slots.entrySet()) {
            StreamSlot s = e.getValue();
            s.release();
            sink.onState(e.getKey(), s.slotIndex, "closed", -1, 0, 0, "");
        }
        slots.clear();
    }
}
