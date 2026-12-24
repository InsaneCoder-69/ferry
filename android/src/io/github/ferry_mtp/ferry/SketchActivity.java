package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.Color;
import android.graphics.Paint;
import android.graphics.Path;
import android.graphics.drawable.GradientDrawable;
import android.os.Bundle;
import android.util.Base64;
import android.util.Log;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.WindowManager;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.io.ByteArrayOutputStream;
import java.io.File;
import java.util.ArrayList;
import java.util.List;

/**
 * Continuity Sketch / Markup activity.
 * Smooth quadratic Bézier pen & highlighter, 5 color swatches, undo/clear, M3Theme top bar with pill Send button,
 * and automatic screen brightness lift when opened over a dimmed Phone Screen session.
 * Strictly light on RAM: cache temp file (no Binder TransactionTooLargeException), ONE downsampled Bitmap recycled
 * in onDestroy(), and max 500 strokes.
 */
public class SketchActivity extends Activity {
    private static final String TAG = "FerrySketch";
    static final String EXTRA_BASE_PNG = "base_png";
    static final String EXTRA_BASE_PATH = "base_path";
    private static final int MAX_BASE_DIM = 1280;
    private static final int MAX_STROKES = 500;

    private static final int[] SWATCH_COLORS = {
        Color.parseColor("#EF4444"), // Red
        Color.parseColor("#3B82F6"), // Blue
        Color.parseColor("#10B981"), // Green
        Color.parseColor("#F59E0B"), // Amber / Highlighter
        Color.parseColor("#111827")  // Ink
    };

    private SketchView sketchView;
    private Bitmap baseBitmap;
    private File tempBaseFile;
    private int selectedColor = SWATCH_COLORS[0];
    private boolean highlighter = false;
    private final List<View> swatchViews = new ArrayList<>();
    private TextView penChip, hiChip;
    private float dp;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        dp = getResources().getDisplayMetrics().density;

        // If Phone Screen dimmed the backlight, bring the user's brightness right back so markup is crisp & readable.
        MirrorService.restoreBrightnessForSketch(this);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        WindowManager.LayoutParams wlp = getWindow().getAttributes();
        wlp.screenBrightness = WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE;
        getWindow().setAttributes(wlp);

        String path = getIntent().getStringExtra(EXTRA_BASE_PATH);
        if (path != null && !path.isEmpty()) {
            try {
                File f = new File(path).getCanonicalFile();
                File cache = getCacheDir().getCanonicalFile();
                if (f.getPath().startsWith(cache.getPath() + File.separator) && f.isFile() && f.length() <= 4 * 1024 * 1024) {
                    tempBaseFile = f;
                    baseBitmap = decodeBounded(f);
                }
            } catch (Throwable ignored) {}
        }
        if (baseBitmap == null) {
            byte[] raw = getIntent().getByteArrayExtra(EXTRA_BASE_PNG);
            if (raw != null && raw.length > 0 && raw.length <= 256 * 1024) {
                baseBitmap = BitmapFactory.decodeByteArray(raw, 0, raw.length);
            }
        }

        int surface = M3Theme.surface(this);
        int card = M3Theme.surfaceCard(this);
        int text = M3Theme.onSurface(this);
        int accent = M3Theme.accent(this);

        LinearLayout root = new LinearLayout(this);
        root.setOrientation(LinearLayout.VERTICAL);
        root.setBackgroundColor(surface);
        root.setFitsSystemWindows(true);

        // Top action bar: Cancel · Markup · Send pill
        LinearLayout top = new LinearLayout(this);
        top.setOrientation(LinearLayout.HORIZONTAL);
        top.setGravity(Gravity.CENTER_VERTICAL);
        top.setBackgroundColor(card);
        top.setPadding(dp(14), dp(10), dp(14), dp(10));

        TextView cancel = makeChip("Cancel", Color.TRANSPARENT, text, v -> finish());
        TextView title = new TextView(this);
        title.setText(baseBitmap != null ? "Markup" : "Sketch");
        title.setTextSize(17);
        title.setTextColor(text);
        title.setGravity(Gravity.CENTER);
        title.setTypeface(null, android.graphics.Typeface.BOLD);
        LinearLayout.LayoutParams tp = new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f);

        TextView send = makeChip(getString(R.string.sketch_send), accent, Color.WHITE, v -> sendAndFinish());
        send.setPadding(dp(16), dp(8), dp(16), dp(8));

        top.addView(cancel);
        top.addView(title, tp);
        top.addView(send);
        root.addView(top, new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT));

        // Canvas area
        sketchView = new SketchView(this, baseBitmap);
        sketchView.setBrush(selectedColor, highlighter);
        root.addView(sketchView, new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f));

        // Bottom toolbar: 5 color dots + Pen / Highlight + Undo / Clear
        LinearLayout bottom = new LinearLayout(this);
        bottom.setOrientation(LinearLayout.VERTICAL);
        bottom.setBackgroundColor(card);
        bottom.setPadding(dp(14), dp(10), dp(14), dp(14));

        LinearLayout swatches = new LinearLayout(this);
        swatches.setOrientation(LinearLayout.HORIZONTAL);
        swatches.setGravity(Gravity.CENTER);
        swatchViews.clear();
        for (int c : SWATCH_COLORS) {
            View dot = new View(this);
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(dp(34), dp(34));
            lp.setMargins(dp(8), 0, dp(8), 0);
            dot.setTag(c);
            dot.setOnClickListener(v -> {
                selectedColor = c;
                sketchView.setBrush(selectedColor, highlighter);
                refreshToolUI(accent, text);
            });
            swatches.addView(dot, lp);
            swatchViews.add(dot);
        }
        bottom.addView(swatches);

        LinearLayout tools = new LinearLayout(this);
        tools.setOrientation(LinearLayout.HORIZONTAL);
        tools.setGravity(Gravity.CENTER);
        tools.setPadding(0, dp(10), 0, 0);

        penChip = makeChip("Pen", Color.TRANSPARENT, text, v -> {
            highlighter = false;
            sketchView.setBrush(selectedColor, false);
            refreshToolUI(accent, text);
        });
        hiChip = makeChip("Highlight", Color.TRANSPARENT, text, v -> {
            highlighter = true;
            sketchView.setBrush(selectedColor, true);
            refreshToolUI(accent, text);
        });
        TextView undo = makeChip("Undo", Color.TRANSPARENT, text, v -> sketchView.undo());
        TextView clear = makeChip("Clear", Color.TRANSPARENT, text, v -> sketchView.clearAll());

        LinearLayout.LayoutParams cp = new LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT);
        cp.setMargins(dp(4), 0, dp(4), 0);
        tools.addView(penChip, cp);
        tools.addView(hiChip, cp);
        tools.addView(undo, cp);
        tools.addView(clear, cp);
        bottom.addView(tools);

        root.addView(bottom, new LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT));
        refreshToolUI(accent, text);
        setContentView(root);
        Log.i(TAG, "sketch: opened (hasBase=" + (baseBitmap != null) + ")");
    }

    private int dp(int v) { return Math.round(v * dp); }

    private TextView makeChip(String label, int bgColor, int fgColor, View.OnClickListener onClick) {
        TextView tv = new TextView(this);
        tv.setText(label);
        tv.setTextColor(fgColor);
        tv.setTextSize(14);
        tv.setTypeface(null, android.graphics.Typeface.BOLD);
        tv.setPadding(dp(12), dp(7), dp(12), dp(7));
        GradientDrawable bg = new GradientDrawable();
        bg.setCornerRadius(dp(999));
        bg.setColor(bgColor);
        tv.setBackground(bg);
        tv.setOnClickListener(onClick);
        return tv;
    }

    private void refreshToolUI(int accent, int text) {
        for (View v : swatchViews) {
            int c = (Integer) v.getTag();
            GradientDrawable gd = new GradientDrawable();
            gd.setShape(GradientDrawable.OVAL);
            gd.setColor(c);
            gd.setStroke(c == selectedColor ? dp(3) : dp(1),
                    c == selectedColor ? accent : Color.argb(64, 128, 128, 128));
            v.setBackground(gd);
        }
        GradientDrawable penBg = new GradientDrawable();
        penBg.setCornerRadius(dp(999));
        penBg.setColor(!highlighter ? accent : Color.argb(26, 128, 128, 128));
        penChip.setBackground(penBg);
        penChip.setTextColor(!highlighter ? Color.WHITE : text);

        GradientDrawable hiBg = new GradientDrawable();
        hiBg.setCornerRadius(dp(999));
        hiBg.setColor(highlighter ? accent : Color.argb(26, 128, 128, 128));
        hiChip.setBackground(hiBg);
        hiChip.setTextColor(highlighter ? Color.WHITE : text);
    }

    private static Bitmap decodeBounded(File f) {
        BitmapFactory.Options bounds = new BitmapFactory.Options();
        bounds.inJustDecodeBounds = true;
        BitmapFactory.decodeFile(f.getPath(), bounds);
        int sample = 1;
        while (Math.max(bounds.outWidth / sample, bounds.outHeight / sample) > MAX_BASE_DIM) sample *= 2;
        BitmapFactory.Options opts = new BitmapFactory.Options();
        opts.inSampleSize = sample;
        return BitmapFactory.decodeFile(f.getPath(), opts);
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
        if (sketchView != null) sketchView.base = null;
        if (baseBitmap != null && !baseBitmap.isRecycled()) {
            baseBitmap.recycle();
            baseBitmap = null;
        }
        if (tempBaseFile != null) { tempBaseFile.delete(); tempBaseFile = null; }
        Log.i(TAG, "sketch: closed");
        super.onDestroy();
    }

    private static final class Stroke {
        final Path path = new Path();
        final Paint paint;
        float lastX, lastY;
        Stroke(int color, boolean highlighter, float density) {
            paint = new Paint(Paint.ANTI_ALIAS_FLAG);
            paint.setStyle(Paint.Style.STROKE);
            paint.setStrokeCap(Paint.Cap.ROUND);
            paint.setStrokeJoin(Paint.Join.ROUND);
            if (highlighter) {
                paint.setColor(Color.argb(98, Color.red(color), Color.green(color), Color.blue(color)));
                paint.setStrokeWidth(22f * density);
            } else {
                paint.setColor(color);
                paint.setStrokeWidth(4.5f * density);
            }
        }
    }

    private static final class SketchView extends View {
        Bitmap base;
        private final float density;
        private final List<Stroke> strokes = new ArrayList<>();
        private Stroke current;
        private int color = Color.parseColor("#EF4444");
        private boolean highlighter;

        SketchView(Context ctx, Bitmap base) {
            super(ctx);
            this.base = base;
            this.density = ctx.getResources().getDisplayMetrics().density;
            setContentDescription(ctx.getString(R.string.sketch_title));
        }

        void setBrush(int color, boolean highlighter) {
            this.color = color;
            this.highlighter = highlighter;
        }
        void undo() { if (!strokes.isEmpty()) { strokes.remove(strokes.size() - 1); invalidate(); } }
        void clearAll() { strokes.clear(); current = null; invalidate(); }

        @Override
        public boolean onTouchEvent(MotionEvent e) {
            float x = e.getX(), y = e.getY();
            switch (e.getActionMasked()) {
                case MotionEvent.ACTION_DOWN:
                    if (strokes.size() >= MAX_STROKES) strokes.remove(0);
                    current = new Stroke(color, highlighter, density);
                    current.path.moveTo(x, y);
                    current.lastX = x;
                    current.lastY = y;
                    strokes.add(current);
                    invalidate();
                    return true;
                case MotionEvent.ACTION_MOVE:
                    if (current != null) {
                        float mx = (x + current.lastX) * 0.5f;
                        float my = (y + current.lastY) * 0.5f;
                        current.path.quadTo(current.lastX, current.lastY, mx, my);
                        current.lastX = x;
                        current.lastY = y;
                        invalidate();
                    }
                    return true;
                case MotionEvent.ACTION_UP:
                case MotionEvent.ACTION_CANCEL:
                    if (current != null) {
                        current.path.lineTo(x, y);
                        current = null;
                        invalidate();
                    }
                    return true;
            }
            return super.onTouchEvent(e);
        }

        @Override
        protected void onDraw(Canvas canvas) {
            canvas.drawColor(base != null ? Color.parseColor("#111318") : Color.WHITE);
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
            int vw = Math.max(1, getWidth());
            int vh = Math.max(1, getHeight());
            float scale = Math.min(1f, 1280f / Math.max(vw, vh));
            int w = Math.max(1, Math.round(vw * scale));
            int h = Math.max(1, Math.round(vh * scale));
            Bitmap bmp = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
            Canvas c = new Canvas(bmp);
            c.scale(scale, scale);
            draw(c);
            return bmp;
        }
    }
}
