package io.github.ferry_mtp.ferry;

import android.content.ComponentName;
import android.content.Context;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.graphics.Canvas;
import android.graphics.drawable.BitmapDrawable;
import android.graphics.drawable.Drawable;
import android.graphics.drawable.Icon;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSession;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;
import android.util.Base64;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONArray;

/**
 * Media controls: reads the phone's media sessions (allowed by the notification access Ferry already has, nothing new to
 * grant) and tells the Mac what plays; carries the Mac's play/pause, next, previous and seek back to that player.
 * The decisions are in NowPlaying (host-tested); this class only talks to Android.
 */
final class MediaBridge {
    private MediaBridge() {}

    private static final Handler main = new Handler(Looper.getMainLooper());
    private static final ExecutorService artExec = Executors.newSingleThreadExecutor(r -> {
        Thread t = new Thread(r, "ferry-media-art");
        t.setDaemon(true);
        return t;
    });
    private static final long[] ART_RETRY_MS = {1200, 2500, 4000};
    private static final int MAX_ART_URI_BYTES = 2 * 1024 * 1024;
    private static final int MAX_ART_JPEG_BYTES = 18_000;

    private static MediaSessionManager msm;
    private static MediaSessionManager.OnActiveSessionsChangedListener listener;
    private static final List<MediaController> watched = new ArrayList<>();
    private static MediaController shown;
    private static NowPlaying.Info last;
    private static long lastSentAt;
    private static String lastArtTrack;
    private static String lastArtB64 = "";
    private static int artTries;
    private static boolean artInFlight;
    private static long artLastTryAt;
    private static Runnable pendingRetry;
    private static boolean missLogged;

    private static final MediaController.Callback cb = new MediaController.Callback() {
        @Override public void onPlaybackStateChanged(PlaybackState state) { update(false); }
        @Override public void onMetadataChanged(MediaMetadata metadata) { update(false); }
        @Override public void onSessionDestroyed() { main.post(() -> update(false)); }
    };

    /** Called when notification access connects. */
    static void start(NotifListener l) {
        main.post(() -> {
            try {
                msm = l.getSystemService(MediaSessionManager.class);
                ComponentName me = new ComponentName(l, NotifListener.class);
                listener = MediaBridge::watch;
                msm.addOnActiveSessionsChangedListener(listener, me, main);
                watch(msm.getActiveSessions(me));
            } catch (Throwable t) { FerryInput.log("media: can't read the phone's players (" + t.getClass().getSimpleName() + ")"); }
        });
    }

    static void stop() {
        main.post(() -> {
            cancelRetry();
            try { if (msm != null && listener != null) msm.removeOnActiveSessionsChangedListener(listener); } catch (Throwable ignored) { }
            for (MediaController c : watched) try { c.unregisterCallback(cb); } catch (Throwable ignored) { }
            watched.clear(); shown = null; listener = null; msm = null;
            lastArtTrack = null; lastArtB64 = ""; artTries = 0; artInFlight = false; missLogged = false;
        });
    }

    private static void cancelRetry() {
        if (pendingRetry != null) { main.removeCallbacks(pendingRetry); pendingRetry = null; }
    }

    private static void watch(List<MediaController> now) {
        for (MediaController c : watched) try { c.unregisterCallback(cb); } catch (Throwable ignored) { }
        watched.clear();
        if (now != null) for (MediaController c : now) { try { c.registerCallback(cb, main); watched.add(c); } catch (Throwable ignored) { } }
        update(false);
    }

    private static NowPlaying.Info info(Context ctx, MediaController c) {
        PlaybackState ps = c.getPlaybackState();
        MediaMetadata md = c.getMetadata();
        String pkg = c.getPackageName();
        String title = md == null ? "" : first(md.getString(MediaMetadata.METADATA_KEY_TITLE), md.getString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE));
        String artist = md == null ? "" : first(md.getString(MediaMetadata.METADATA_KEY_ARTIST), md.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST));
        String album = md == null ? "" : first(md.getString(MediaMetadata.METADATA_KEY_ALBUM), null);
        long dur = md == null ? 0 : md.getLong(MediaMetadata.METADATA_KEY_DURATION);
        int st = ps == null ? NowPlaying.STATE_NONE : ps.getState();
        long pos = ps == null ? 0 : ps.getPosition();
        long upd = ps == null ? 0 : ps.getLastPositionUpdateTime();          // elapsedRealtime of pos
        long at = System.currentTimeMillis() - (upd > 0 ? android.os.SystemClock.elapsedRealtime() - upd : 0);
        float rate = ps == null ? 1f : ps.getPlaybackSpeed();
        String app = pkg;
        try { app = String.valueOf(ctx.getPackageManager().getApplicationLabel(ctx.getPackageManager().getApplicationInfo(pkg, 0))); } catch (Exception ignored) { }
        return new NowPlaying.Info(pkg, app, title, artist, album, NowPlaying.stateName(st), pos, at, dur, rate,
                NowPlaying.can(ps == null ? 0 : ps.getActions()));
    }

    private static String first(String a, String b) { return a != null && !a.isEmpty() ? a : b == null ? "" : b; }

    private static String trackKey(NowPlaying.Info i) {
        return i.pkg + "\u0000" + i.title + "\u0000" + i.artist + "\u0000" + i.album;
    }

    /** Works out what to show and sends it when NowPlaying says it's due (force: a new session with the Mac). */
    static void update(boolean force) {
        if (Looper.myLooper() != Looper.getMainLooper()) { main.post(() -> update(force)); return; }   // watched is main-thread only
        NotifListener l = NotifListener.instance; LinkService s = LinkService.instance;
        if (l == null) return;
        List<NowPlaying.Info> infos = new ArrayList<>();
        for (MediaController c : watched) { try { infos.add(info(l, c)); } catch (Throwable t) { infos.add(NowPlaying.Info.NONE); } }
        int k = NowPlaying.pick(infos);
        shown = k < 0 ? null : watched.get(k);
        NowPlaying.Info next = k < 0 ? NowPlaying.Info.NONE : infos.get(k);
        long now = System.currentTimeMillis();
        boolean stopped = "none".equals(next.state) || "stopped".equals(next.state);
        String track = stopped ? null : trackKey(next);
        boolean trackChanged = stopped ? (lastArtTrack != null) : !track.equals(lastArtTrack);

        if (trackChanged) {
            cancelRetry();
            lastArtTrack = track;
            lastArtB64 = "";
            artTries = 0;
            artLastTryAt = 0;
            missLogged = false;
        }

        boolean shouldSendMeta = force || NowPlaying.shouldSend(last, lastSentAt, next, now);
        if (shouldSendMeta) {
            last = next; lastSentAt = now;
            if (s != null) {
                LinkService.JSONX m = buildMessage(next);
                if (!stopped && !lastArtB64.isEmpty()) m.put2("art", lastArtB64);
                s.send(m);
            }
        }

        // Players commonly emit title/artist first, then load the cover bitmap/notification icon 0.3–3 s later.
        // Retry artwork extraction even when NowPlaying.shouldSend() returns false so late covers always arrive.
        if (!stopped && shown != null && lastArtB64.isEmpty() && !artInFlight
                && (force || artTries == 0 || (artTries <= ART_RETRY_MS.length && now - artLastTryAt >= 700))) {
            if (force && artTries > ART_RETRY_MS.length) artTries = ART_RETRY_MS.length;
            fetchArtAsync(l.getApplicationContext(), shown, track);
        }
    }

    private static LinkService.JSONX buildMessage(NowPlaying.Info next) {
        LinkService.JSONX m = LinkService.json("now_playing");
        for (Map.Entry<String, Object> e : NowPlaying.fields(next).entrySet()) {
            if (e.getKey().equals("t")) continue;
            Object v = e.getValue();
            m.put2(e.getKey(), v instanceof List ? new JSONArray((List<?>) v) : v);
        }
        return m;
    }

    private static void fetchArtAsync(Context ctx, MediaController controller, String track) {
        cancelRetry();
        artInFlight = true;
        artTries++;
        artLastTryAt = System.currentTimeMillis();
        final MediaMetadata md;
        final MediaSession.Token token;
        final String pkg;
        try {
            md = controller.getMetadata();
            token = controller.getSessionToken();
            pkg = controller.getPackageName();
        } catch (Throwable t) {
            artInFlight = false;
            return;
        }
        final int attempt = artTries;
        artExec.execute(() -> {
            String[] res = extractArtwork(ctx, md, token, pkg); // {b64, source, rawBytes}
            main.post(() -> {
                artInFlight = false;
                if (!track.equals(lastArtTrack)) {
                    // Track changed while the previous cover was decoding: start the new track's fetch immediately.
                    if (lastArtTrack != null && lastArtB64.isEmpty() && shown != null && artTries == 0) {
                        fetchArtAsync(ctx, shown, lastArtTrack);
                    }
                    return;
                }
                if (shown == null || last == null) return;
                if (res != null && !res[0].isEmpty()) {
                    lastArtB64 = res[0];
                    LinkService s = LinkService.instance;
                    if (s != null) {
                        LinkService.JSONX m = buildMessage(last);
                        m.put2("art", lastArtB64);
                        s.send(m);
                        FerryInput.log("media: art sent (" + res[1] + ", " + res[2] + " B)");
                    }
                    return;
                }
                if (attempt <= ART_RETRY_MS.length) {
                    long delay = ART_RETRY_MS[attempt - 1];
                    pendingRetry = () -> {
                        pendingRetry = null;
                        if (track.equals(lastArtTrack) && lastArtB64.isEmpty() && shown != null && !artInFlight) {
                            fetchArtAsync(ctx, shown, track);
                        }
                    };
                    main.postDelayed(pendingRetry, delay);
                } else if (!missLogged) {
                    missLogged = true;
                    FerryInput.log("media: art unavailable after " + attempt + " tries");
                }
            });
        });
    }

    /** Tries metadata bitmaps, local content/file/resource URIs, then the active media notification's large icon. */
    private static String[] extractArtwork(Context ctx, MediaMetadata md, MediaSession.Token token, String pkg) {
        if (md != null) {
            Bitmap bm = firstBitmap(md);
            if (bm != null) {
                String[] encoded = encodeBitmap(bm, false, "bitmap");
                if (encoded != null) return encoded;
            }
            for (String key : new String[]{
                    MediaMetadata.METADATA_KEY_ALBUM_ART_URI,
                    MediaMetadata.METADATA_KEY_ART_URI,
                    MediaMetadata.METADATA_KEY_DISPLAY_ICON_URI}) {
                String raw = md.getString(key);
                if (raw == null || raw.isEmpty()) continue;
                Bitmap fromUri = loadLocalUri(ctx, raw);
                if (fromUri != null) {
                    String[] encoded = encodeBitmap(fromUri, true, "uri");
                    if (encoded != null) return encoded;
                }
            }
        }
        Icon icon = NotifListener.mediaArtIcon(token, pkg);
        if (icon != null) {
            Bitmap fromNotif = iconToBitmap(ctx, icon);
            if (fromNotif != null) {
                String[] encoded = encodeBitmap(fromNotif, true, "notif");
                if (encoded != null) return encoded;
            }
        }
        return null;
    }

    private static Bitmap firstBitmap(MediaMetadata md) {
        for (String key : new String[]{
                MediaMetadata.METADATA_KEY_ALBUM_ART,
                MediaMetadata.METADATA_KEY_ART,
                MediaMetadata.METADATA_KEY_DISPLAY_ICON}) {
            try {
                Bitmap bm = md.getBitmap(key);
                if (bm != null && !bm.isRecycled() && bm.getWidth() > 0 && bm.getHeight() > 0) return bm;
            } catch (Throwable ignored) { }
        }
        return null;
    }

    private static Bitmap loadLocalUri(Context ctx, String raw) {
        try {
            Uri uri = Uri.parse(raw);
            String scheme = uri.getScheme() == null ? "" : uri.getScheme().toLowerCase(Locale.ROOT);
            // Never make outbound network requests from the phone's media bridge; streamed covers arrive via notification icon.
            if (!"content".equals(scheme) && !"file".equals(scheme) && !"android.resource".equals(scheme)) return null;
            byte[] data;
            try (InputStream in = ctx.getContentResolver().openInputStream(uri)) {
                if (in == null) return null;
                ByteArrayOutputStream buf = new ByteArrayOutputStream();
                byte[] chunk = new byte[16 * 1024];
                int n, total = 0;
                while ((n = in.read(chunk)) > 0) {
                    total += n;
                    if (total > MAX_ART_URI_BYTES) return null;
                    buf.write(chunk, 0, n);
                }
                data = buf.toByteArray();
            }
            if (data.length == 0) return null;
            BitmapFactory.Options bounds = new BitmapFactory.Options();
            bounds.inJustDecodeBounds = true;
            BitmapFactory.decodeByteArray(data, 0, data.length, bounds);
            int maxDim = Math.max(bounds.outWidth, bounds.outHeight);
            if (maxDim <= 0) return null;
            int sample = 1;
            while (maxDim / sample > 512) sample *= 2;
            BitmapFactory.Options opts = new BitmapFactory.Options();
            opts.inSampleSize = sample;
            opts.inPreferredConfig = Bitmap.Config.ARGB_8888;
            return BitmapFactory.decodeByteArray(data, 0, data.length, opts);
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static Bitmap iconToBitmap(Context ctx, Icon icon) {
        try {
            Drawable d = icon.loadDrawable(ctx);
            if (d == null) return null;
            if (d instanceof BitmapDrawable) {
                Bitmap b = ((BitmapDrawable) d).getBitmap();
                if (b != null && !b.isRecycled() && b.getWidth() > 0 && b.getHeight() > 0) {
                    return b.copy(Bitmap.Config.ARGB_8888, false);
                }
            }
            int w = d.getIntrinsicWidth() > 0 ? Math.min(d.getIntrinsicWidth(), 256) : 256;
            int h = d.getIntrinsicHeight() > 0 ? Math.min(d.getIntrinsicHeight(), 256) : 256;
            Bitmap out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888);
            Canvas canvas = new Canvas(out);
            d.setBounds(0, 0, w, h);
            d.draw(canvas);
            return out;
        } catch (Throwable ignored) {
            return null;
        }
    }

    /** Small JPEG thumbnail (<=256 px, <=18 KB raw / <=24 KB base64) so it fits in one relay frame. */
    private static String[] encodeBitmap(Bitmap src, boolean ownsSrc, String source) {
        Bitmap work = src;
        boolean ownsWork = ownsSrc;
        try {
            if (work == null || work.isRecycled() || work.getWidth() <= 0 || work.getHeight() <= 0) return null;
            // HARDWARE bitmaps cannot be compressed directly on some Android builds.
            if (work.getConfig() == Bitmap.Config.HARDWARE) {
                Bitmap sw = work.copy(Bitmap.Config.ARGB_8888, false);
                if (sw == null) return null;
                if (ownsWork) work.recycle();
                work = sw;
                ownsWork = true;
            }
            int w = work.getWidth(), h = work.getHeight(), maxDim = Math.max(w, h);
            if (maxDim > 256) {
                float scale = 256f / maxDim;
                Bitmap scaled = Bitmap.createScaledBitmap(work, Math.max(1, Math.round(w * scale)), Math.max(1, Math.round(h * scale)), true);
                if (ownsWork && scaled != work) work.recycle();
                ownsWork = scaled != src || ownsSrc;
                work = scaled;
            }
            byte[] jpeg = compressArt(work, 78);
            if (jpeg.length > MAX_ART_JPEG_BYTES) jpeg = compressArt(work, 56);
            if (jpeg.length > MAX_ART_JPEG_BYTES && Math.max(work.getWidth(), work.getHeight()) > 160) {
                float s2 = 160f / Math.max(work.getWidth(), work.getHeight());
                Bitmap tiny = Bitmap.createScaledBitmap(work, Math.max(1, Math.round(work.getWidth() * s2)),
                        Math.max(1, Math.round(work.getHeight() * s2)), true);
                if (ownsWork && tiny != work) work.recycle();
                ownsWork = tiny != src || ownsSrc;
                work = tiny;
                jpeg = compressArt(work, 52);
            }
            if (jpeg.length == 0 || jpeg.length > MAX_ART_JPEG_BYTES) return null;
            return new String[]{Base64.encodeToString(jpeg, Base64.NO_WRAP), source, Integer.toString(jpeg.length)};
        } catch (Throwable ignored) {
            return null;
        } finally {
            if (ownsWork && work != null && !work.isRecycled()) work.recycle();
        }
    }

    private static byte[] compressArt(Bitmap bm, int quality) {
        ByteArrayOutputStream out = new ByteArrayOutputStream();
        bm.compress(Bitmap.CompressFormat.JPEG, quality, out);
        return out.toByteArray();
    }

    /** A command from the Mac: {"t":"media","cmd":...,"pos":ms}. */
    static void command(String cmd, long pos) {
        main.post(() -> {
            MediaController c = shown;
            NowPlaying.Command k = NowPlaying.command(cmd, pos, c == null ? null : last);
            if (c == null || k == null) { FerryInput.log("media: " + cmd + " ignored (nothing playing that can do it)"); return; }
            MediaController.TransportControls t = c.getTransportControls();
            switch (k.cmd) {
                case "play": t.play(); break;
                case "pause": t.pause(); break;
                case "next": t.skipToNext(); break;
                case "prev": t.skipToPrevious(); break;
                case "stop": t.stop(); break;
                case "seek": t.seekTo(k.pos); break;
            }
        });
    }
}
