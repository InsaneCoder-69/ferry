package io.github.ferry_mtp.ferry;

import android.content.ComponentName;
import android.content.Context;
import android.graphics.Bitmap;
import android.media.MediaMetadata;
import android.media.session.MediaController;
import android.media.session.MediaSessionManager;
import android.media.session.PlaybackState;
import android.os.Handler;
import android.os.Looper;
import android.util.Base64;
import java.io.ByteArrayOutputStream;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import org.json.JSONArray;

/**
 * Media controls: reads the phone's media sessions (allowed by the notification access Ferry already has, nothing new to
 * grant) and tells the Mac what plays; carries the Mac's play/pause, next, previous and seek back to that player.
 * The decisions are in NowPlaying (host-tested); this class only talks to Android.
 */
final class MediaBridge {
    private MediaBridge() {}

    private static final Handler main = new Handler(Looper.getMainLooper());
    private static MediaSessionManager msm;
    private static MediaSessionManager.OnActiveSessionsChangedListener listener;
    private static final List<MediaController> watched = new ArrayList<>();
    private static MediaController shown;
    private static NowPlaying.Info last;
    private static long lastSentAt;
    private static String lastArtTrack;
    private static String lastArtB64 = "";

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
            try { if (msm != null && listener != null) msm.removeOnActiveSessionsChangedListener(listener); } catch (Throwable ignored) { }
            for (MediaController c : watched) try { c.unregisterCallback(cb); } catch (Throwable ignored) { }
            watched.clear(); shown = null; listener = null; msm = null;
        });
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
        if (!force && !NowPlaying.shouldSend(last, lastSentAt, next, now)) return;
        String track = next.pkg + "\u0000" + next.title + "\u0000" + next.artist + "\u0000" + next.album;
        boolean sendArt = false;
        if ("none".equals(next.state) || "stopped".equals(next.state)) {
            lastArtTrack = null; lastArtB64 = "";
        } else if (force || !track.equals(lastArtTrack)) {
            if (!track.equals(lastArtTrack)) {
                lastArtTrack = track;
                lastArtB64 = artworkB64(shown == null ? null : shown.getMetadata());
            }
            sendArt = true;
        }
        last = next; lastSentAt = now;
        if (s == null) return;
        LinkService.JSONX m = LinkService.json("now_playing");
        for (Map.Entry<String, Object> e : NowPlaying.fields(next).entrySet()) {
            if (e.getKey().equals("t")) continue;
            Object v = e.getValue();
            m.put2(e.getKey(), v instanceof List ? new JSONArray((List<?>) v) : v);
        }
        if (sendArt) m.put2("art", lastArtB64);
        s.send(m);
    }

    /** Small JPEG thumbnail (<=256 px, <=18 KB raw / <=24 KB base64) sent only when the track changes. */
    private static String artworkB64(MediaMetadata md) {
        if (md == null) return "";
        try {
            Bitmap bm = md.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART);
            if (bm == null) bm = md.getBitmap(MediaMetadata.METADATA_KEY_ART);
            if (bm == null) bm = md.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON);
            if (bm == null || bm.isRecycled() || bm.getWidth() <= 0 || bm.getHeight() <= 0) return "";
            int w = bm.getWidth(), h = bm.getHeight(), maxDim = Math.max(w, h);
            Bitmap scaled = bm;
            if (maxDim > 256) {
                float scale = 256f / maxDim;
                scaled = Bitmap.createScaledBitmap(bm, Math.max(1, Math.round(w * scale)), Math.max(1, Math.round(h * scale)), true);
            }
            byte[] jpeg = compressArt(scaled, 75);
            if (jpeg.length > 18_000) jpeg = compressArt(scaled, 52);
            if (jpeg.length > 18_000 && maxDim > 160) {
                float s2 = 160f / Math.max(scaled.getWidth(), scaled.getHeight());
                Bitmap tiny = Bitmap.createScaledBitmap(scaled, Math.max(1, Math.round(scaled.getWidth() * s2)),
                        Math.max(1, Math.round(scaled.getHeight() * s2)), true);
                if (scaled != bm) scaled.recycle();
                scaled = tiny;
                jpeg = compressArt(scaled, 50);
            }
            if (scaled != bm) scaled.recycle();
            if (jpeg.length == 0 || jpeg.length > 18_000) return "";
            return Base64.encodeToString(jpeg, Base64.NO_WRAP);
        } catch (Throwable ignored) {
            return "";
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
