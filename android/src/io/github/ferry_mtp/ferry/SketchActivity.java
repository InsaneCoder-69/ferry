package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.os.Bundle;
import android.util.Base64;
import android.util.Log;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.widget.Button;
import android.widget.LinearLayout;
import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.List;

/**
 * Continuity Sketch / Markup activity. Pure Canvas pen/highlighter/undo/clear over an optional screenshot/image.
 * Strictly light on RAM: holds at most ONE mutable base Bitmap, recycled immediately in onDestroy().
 */
public class SketchActivity extends Activity {
    private static final String TAG = "FerrySketch";
    static final String EXTRA_BASE_PNG = "base_png";

    private SketchView sketchView;
    private Bitmap baseBitmap;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        byte[] raw = getIntent().getByteArrayExtra(EXTRA_BASE_PNG);
        if (raw != null && raw.length > 0 && raw.length <= 2 * 1024 * 1024) {
            baseBitmap = BitmapFactory.decodeByteArray(raw, 0, raw.length);
        }

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(Color.WHITE);

        sketchView = new SketchView(this, baseBitmap);
        LinearLayout.LayoutParams vp = new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f);
        root.addView(sketchView, vp);

        LinearLayout bar = new LinearLayout(this);
        bar.setOrientation(LinearLayout.HORIZONTAL);
        bar.setGravity(Gravity.CENTER_VERTICAL);
        bar.setPadding(24, 16, 24, 24);
        bar.setBackgroundColor(Color.parseColor("#F3F4F6"));

        Button pen = makeBtn("Pen", () -> sketchView.setHighlighter(false));
        Button hi = makeBtn("Highlight", () -> sketchView.setHighlighter(true));
        Button undo = makeBtn("Undo", () -> sketchView.undo());
        Button clear = makeBtn("Clear", () -> sketchView.clearAll());
        Button done = makeBtn("Send to Mac", this::sendAndFinish);
        bar.addView(pen); bar.addView(hi); bar.addView(undo); bar.addView(clear); bar.addView(done);
        root.addView(bar, new LinearLayout.LayoutParams(
                LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT));
        setContentView(root);
        Log.i(TAG, "sketch: opened");
    }

    private Button makeBtn(String title, Runnable action) {
        Button b = new Button(this);
        b.setText(title);
        b.setAllCaps(false);
        b.setOnClickListener(v -> action.run());
        return b;
    }

    private void sendAndFinish() {
        Bitmap out = sketchView.renderFlat();
        try {
            ByteArrayOutputStream bos = new ByteArrayOutputStream(32 * 1024);
            out.compress(Bitmap.CompressFormat.JPEG, 85, bos);
            byte[] jpeg = bos.toByteArray();
            LinkService svc = LinkService.instance;
            if (svc != null && jpeg.length <= 1024 * 1024) {
                svc.send(LinkService.json("sketch_result")
                        .put2("mime", "image/jpeg")
                        .put2("data", Base64.encodeToString(jpeg, Base64.NO_WRAP)));
            }
        } finally {
            if (out != null && out != baseBitmap && !out.isRecycled()) out.recycle();
        }
        finish();
    }

    @Override
    protected void onDestroy() {
        if (baseBitmap != null && !baseBitmap.isRecycled()) {
            baseBitmap.recycle();
            baseBitmap = null;
        }
        Log.i(TAG, "sketch: closed");
        super.onDestroy();
    }

    private static final class Stroke {
        final Path path = new Path();
        final Paint paint;
        Stroke(boolean highlighter) {
            paint = new Paint(Paint.ANTI_ALIAS_FLAG);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeCap(Paint.Cap.ROUND);
            paint.setStrokeJoin(Paint.Join.ROUND);
            if (highlighter) {
                paint.setColor(Color.argb(96, 255, 224, 0));
                paint.setStrokeWidth(28f);
            } else {
                paint.setColor(Color.parseColor("#111827"));
                paint.setStrokeWidth(6f);
            }
        }
    }

    private static final class SketchView extends View {
        private final Bitmap base;
        private final List<Stroke> strokes = new ArrayList<>();
        private Stroke current;
        private boolean highlighter;

        SketchView(Context ctx, Bitmap base) {
            super(ctx);
            this.base = base;
            setContentDescription("Sketch canvas");
        }

        void setHighlighter(boolean on) { highlighter = on; }
        void undo() { if (!strokes.isEmpty()) { strokes.remove(strokes.size() - 1); invalidate(); } }
        void clearAll() { strokes.clear(); current = null; invalidate(); }

        @Override
        public boolean onTouchEvent(MotionEvent e) {
            float x = e.getX(), y = e.getY();
            switch (e.getActionMasked()) {
                case MotionEvent.ACTION_DOWN:
                    current = new Stroke(highlighter);
                    current.path.moveTo(x, y);
                    strokes.add(current);
                    invalidate();
                    return true;
                case MotionEvent.ACTION_MOVE:
                    if (current != null) { current.path.lineTo(x, y); invalidate(); }
                    return true;
                case MotionEvent.ACTION_UP:
                case MotionEvent.ACTION_CANCEL:
                    current = null;
                    invalidate();
                    return true;
            }
            return super.onTouchEvent(e);
        }

        @Override
        protected void onDraw(Canvas canvas) {
            canvas.drawColor(Color.WHITE);
            if (base != null && !base.isRecycled()) {
                float sx = (float) getWidth() / base.getWidth();
                float sy = (float) getHeight() / base.getHeight();
                float s = Math.min(sx, sy);
                float dx = (getWidth() - base.getWidth() * s) / 2f;
                float dy = (getHeight() - base.getHeight() * s) / 2f;
                canvas.save();
                canvas.translate(dx, dy);
                canvas.scale(s, s);
                canvas.drawBitmap(base, 0f, 0f, null);
                canvas.restore();
            }
            for (Stroke st : strokes) canvas.drawPath(st.path, st.paint);
        }

        Bitmap renderFlat() {
            int w = Math.max(1, Math.min(getWidth(), 1280));
            int h = Math.max(1, Math.min(getHeight(), 1280));
            Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
            Canvas c = new Canvas(bmp);
            c.scale((float) w / Math.max(1, getWidth()), (float) h / Math.max(1, getHeight()));
            draw(c);
            return bmp;
        }
    }
}
