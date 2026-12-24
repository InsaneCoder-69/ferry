package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.media.MediaCodec;
import android.media.MediaFormat;
import android.os.Bundle;
import android.util.Log;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.WindowManager;
import java.nio.ByteBuffer;

/**
 * Opt-in Android Tablet Sidecar display activity (off by default).
 * Receives H.264 video from the Mac's CGVirtualDisplay + ScreenCaptureKit encoder onto a fullscreen SurfaceView
 * using hardware MediaCodec, and sends touch/stylus coordinates back. Releases decoder and surface in onDestroy().
 */
public class SidecarActivity extends Activity implements SurfaceHolder.Callback {
    private static final String TAG = "FerrySidecar";
    private SurfaceView surfaceView;
    private MediaCodec decoder;
    private volatile boolean surfaceReady;
    private static volatile SidecarActivity active;

    static SidecarActivity current() { return active; }

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON
                | WindowManager.LayoutParams.FLAG_FULLSCREEN);
        surfaceView = new SurfaceView(this);
        surfaceView.getHolder().addCallback(this);
        surfaceView.setOnTouchListener((v, ev) -> {
            if (ev.getPointerCount() == 0) return true;
            float nx = v.getWidth() > 0 ? Math.max(0f, Math.min(1f, ev.getX() / v.getWidth())) : 0f;
            float ny = v.getHeight() > 0 ? Math.max(0f, Math.min(1f, ev.getY() / v.getHeight())) : 0f;
            int action = ev.getActionMasked();
            boolean stylus = ev.getToolType(0) == MotionEvent.TOOL_TYPE_STYLUS;
            LinkService svc = LinkService.instance;
            if (svc != null && (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_MOVE
                    || action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL)) {
                svc.send(LinkService.json("sidecar_input")
                        .put2("a", action == MotionEvent.ACTION_DOWN ? 0 : action == MotionEvent.ACTION_MOVE ? 1 : 2)
                        .put2("x", nx).put2("y", ny).put2("stylus", stylus));
            }
            return true;
        });
        setContentView(surfaceView);
        active = this;
        Log.i(TAG, "sidecar: opened");
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        surfaceReady = true;
        int w = Math.max(800, Math.min(getIntent().getIntExtra("w", 1920), 2560));
        int h = Math.max(600, Math.min(getIntent().getIntExtra("h", 1200), 1600));
        initDecoder(holder, w, h);
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {}

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        surfaceReady = false;
        releaseDecoder();
    }

    private synchronized void initDecoder(SurfaceHolder holder, int width, int height) {
        releaseDecoder();
        try {
            MediaFormat fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height);
            decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
            decoder.configure(fmt, holder.getSurface(), null, 0);
            decoder.start();
        } catch (Throwable t) {
            Log.w(TAG, "sidecar: decoder init failed (" + t.getClass().getSimpleName() + ")");
            releaseDecoder();
        }
    }

    synchronized void feedFrame(byte[] annexB, long ptsUs, boolean isConfig) {
        if (!surfaceReady || decoder == null || annexB == null || annexB.length == 0) return;
        try {
            int inIdx = decoder.dequeueInputBuffer(0); // non-blocking so the link reader thread never stalls
            if (inIdx >= 0) {
                ByteBuffer buf = decoder.getInputBuffer(inIdx);
                if (buf != null && buf.capacity() >= annexB.length) {
                    buf.clear();
                    buf.put(annexB);
                    decoder.queueInputBuffer(inIdx, 0, annexB.length, ptsUs,
                            isConfig ? MediaCodec.BUFFER_FLAG_CODEC_CONFIG : 0);
                }
            }
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            int outIdx;
            while ((outIdx = decoder.dequeueOutputBuffer(info, 0)) >= 0) {
                decoder.releaseOutputBuffer(outIdx, true);
            }
        } catch (Throwable t) {
            Log.w(TAG, "sidecar: decode error (" + t.getClass().getSimpleName() + ")");
        }
    }

    private synchronized void releaseDecoder() {
        if (decoder != null) {
            try { decoder.stop(); } catch (Throwable ignored) {}
            try { decoder.release(); } catch (Throwable ignored) {}
            decoder = null;
        }
    }

    @Override
    protected void onDestroy() {
        if (active == this) active = null;
        releaseDecoder();
        LinkService svc = LinkService.instance;
        if (svc != null) svc.send(LinkService.json("sidecar_state").put2("state", "closed"));
        Log.i(TAG, "sidecar: closed");
        super.onDestroy();
    }
}
