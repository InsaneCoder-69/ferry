package io.github.ferry_mtp.ferry;

import android.content.Context;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.content.pm.ResolveInfo;
import android.graphics.Bitmap;
import android.graphics.Canvas;
import android.graphics.drawable.Drawable;
import android.util.Base64;
import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.Collections;
import java.util.Comparator;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.json.JSONArray;
import org.json.JSONObject;

/**
 * Lazy launchable app catalog + strictly bounded LRU PNG icon cache (max 32 icons, 48x48, max 192 KB total).
 * Immediately recycles every temporary Bitmap after encoding. Pure-logic IconCache is host-tested by AppCatalogTest.
 */
final class AppCatalog {
    static final int MAX_ICON_COUNT = 32;
    static final int MAX_ICON_BYTES = 192 * 1024;
    static final int MAX_SINGLE_ICON_BYTES = 16 * 1024;
    static final int ICON_PX = 48;

    private static final IconCache ICON_CACHE = new IconCache(MAX_ICON_COUNT, MAX_ICON_BYTES);

    private AppCatalog() {}

    static JSONArray listApps(Context ctx) {
        PackageManager pm = ctx.getPackageManager();
        String self = ctx.getPackageName();
        Intent main = new Intent(Intent.ACTION_MAIN);
        main.addCategory(Intent.CATEGORY_LAUNCHER);
        List<ResolveInfo> infos = pm.queryIntentActivities(main, 0);
        List<String[]> rows = new ArrayList<>();
        if (infos != null) {
            for (ResolveInfo ri : infos) {
                if (ri.activityInfo == null) continue;
                String pkg = ri.activityInfo.packageName;
                if (pkg == null || pkg.equals(self)) continue;
                CharSequence cs = ri.loadLabel(pm);
                String label = cs == null ? pkg : cs.toString().trim();
                rows.add(new String[]{pkg, label, ri.activityInfo.name == null ? "" : ri.activityInfo.name});
            }
        }
        Collections.sort(rows, Comparator.comparing(r -> r[1].toLowerCase(java.util.Locale.ROOT)));
        JSONArray arr = new JSONArray();
        int cap = Math.min(rows.size(), 250);
        for (int i = 0; i < cap; i++) {
            String[] r = rows.get(i);
            JSONObject o = new JSONObject();
            try { o.put("pkg", r[0]).put("label", r[1]).put("act", r[2]); } catch (Exception ignored) {}
            arr.put(o);
        }
        return arr;
    }

    static byte[] iconPng(Context ctx, String pkg) {
        if (pkg == null || pkg.isEmpty()) return null;
        synchronized (ICON_CACHE) {
            byte[] hit = ICON_CACHE.get(pkg);
            if (hit != null) return hit;
        }
        Bitmap bmp = null;
        try {
            Drawable d = ctx.getPackageManager().getApplicationIcon(pkg);
            bmp = Bitmap.createBitmap(ICON_PX, ICON_PX, Bitmap.Config.ARGB_8888);
            Canvas c = new Canvas(bmp);
            d.setBounds(0, 0, ICON_PX, ICON_PX);
            d.draw(c);
            ByteArrayOutputStream out = new ByteArrayOutputStream(2048);
            bmp.compress(Bitmap.CompressFormat.PNG, 90, out);
            byte[] png = out.toByteArray();
            if (png.length <= MAX_SINGLE_ICON_BYTES) {
                synchronized (ICON_CACHE) { ICON_CACHE.put(pkg, png); }
            }
            return png;
        } catch (Throwable ignored) {
            return null;
        } finally {
            if (bmp != null && !bmp.isRecycled()) bmp.recycle();
        }
    }

    static String iconBase64(Context ctx, String pkg) {
        byte[] png = iconPng(ctx, pkg);
        return png == null ? "" : Base64.encodeToString(png, Base64.NO_WRAP);
    }

    static void clearCache() {
        synchronized (ICON_CACHE) { ICON_CACHE.clear(); }
    }

    static final class IconCache {
        final int maxCount;
        final int maxBytes;
        private final LinkedHashMap<String, byte[]> map = new LinkedHashMap<>(16, 0.75f, true);
        int totalBytes;

        IconCache(int maxCount, int maxBytes) {
            this.maxCount = Math.max(1, maxCount);
            this.maxBytes = Math.max(1, maxBytes);
        }

        int size() { return map.size(); }

        byte[] get(String pkg) { return map.get(pkg); }

        boolean put(String pkg, byte[] png) {
            if (pkg == null || pkg.isEmpty() || png == null || png.length == 0
                    || png.length > MAX_SINGLE_ICON_BYTES || png.length > maxBytes) return false;
            byte[] prev = map.remove(pkg);
            if (prev != null) totalBytes -= prev.length;
            Iterator<Map.Entry<String, byte[]>> it = map.entrySet().iterator();
            while ((map.size() >= maxCount || totalBytes + png.length > maxBytes) && it.hasNext()) {
                Map.Entry<String, byte[]> old = it.next();
                totalBytes -= old.getValue().length;
                it.remove();
            }
            map.put(pkg, png);
            totalBytes += png.length;
            return true;
        }

        void clear() {
            map.clear();
            totalBytes = 0;
        }
    }
}
