package io.github.ferry_mtp.ferry;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Media controls (plan, "Next: media controls and Now Playing"): what plays on the phone shows on the Mac, and the Mac's
 * play/pause, next, previous and seek (menu bar, media keys, Control Center) reach the phone's player. Pure logic for
 * the host tests (NowPlayingTest); NotifListener reads Android's media sessions and LinkService carries the messages.
 *
 * Wire format, phone to Mac: {"t":"now_playing","state":"playing"|"paused"|"buffering"|"stopped"|"none", "app", "pkg",
 * "title", "artist", "album", "pos" (ms at "at"), "at" (phone epoch ms), "dur" (ms, 0 unknown), "rate", "can": [...]}.
 * Mac to phone: {"t":"media","cmd":"play"|"pause"|"toggle"|"next"|"prev"|"seek"|"stop","pos":ms}.
 * The same vectors are in Sources/ferry-harness/NowPlayingTests.swift.
 */
final class NowPlaying {
    private NowPlaying() {}

    // android.media.session.PlaybackState values, copied so the host tests need no Android classes.
    static final int STATE_NONE = 0, STATE_STOPPED = 1, STATE_PAUSED = 2, STATE_PLAYING = 3, STATE_FAST_FORWARDING = 4,
            STATE_REWINDING = 5, STATE_BUFFERING = 6, STATE_ERROR = 7, STATE_CONNECTING = 8;
    static final long ACTION_STOP = 1L, ACTION_PAUSE = 1L << 1, ACTION_PLAY = 1L << 2, ACTION_SKIP_TO_PREVIOUS = 1L << 4,
            ACTION_SKIP_TO_NEXT = 1L << 5, ACTION_SEEK_TO = 1L << 8, ACTION_PLAY_PAUSE = 1L << 9;

    /** One snapshot of a player. */
    static final class Info {
        final String pkg, app, title, artist, album, state;
        final long pos, at, dur; final float rate; final List<String> can;
        Info(String pkg, String app, String title, String artist, String album, String state, long pos, long at, long dur, float rate, List<String> can) {
            this.pkg = s(pkg); this.app = s(app); this.title = clip(s(title)); this.artist = clip(s(artist)); this.album = clip(s(album));
            this.state = state; this.pos = Math.max(0, pos); this.at = at; this.dur = Math.max(0, dur); this.rate = rate; this.can = can;
        }
        static final Info NONE = new Info("", "", "", "", "", "none", 0, 0, 0, 0f, new ArrayList<>());
        boolean playing() { return "playing".equals(state); }
        /** Where the track is at wall-clock time now (ms), moving only while playing. */
        long positionAt(long now) {
            long p = playing() ? pos + (long) ((now - at) * (rate == 0 ? 1f : rate)) : pos;
            if (dur > 0) p = Math.min(p, dur);
            return Math.max(0, p);
        }
        /** The parts that make a new message worth sending (not the position). */
        String key() { return pkg + "\u0000" + title + "\u0000" + artist + "\u0000" + album + "\u0000" + state + "\u0000" + dur + "\u0000" + can + "\u0000" + rate; }
    }

    private static String s(String v) { return v == null ? "" : v; }
    /** Titles come from any app: keep them to a sane length for a menu and a notification. */
    static String clip(String v) { return v.length() <= 200 ? v : v.substring(0, 199) + "…"; }

    static String stateName(int st) {
        switch (st) {
            case STATE_PLAYING: case STATE_FAST_FORWARDING: case STATE_REWINDING: return "playing";
            case STATE_PAUSED: return "paused";
            case STATE_BUFFERING: case STATE_CONNECTING: return "buffering";
            case STATE_STOPPED: case STATE_ERROR: return "stopped";
            default: return "none";
        }
    }

    /** What the Mac may offer, from the player's own action flags. */
    static List<String> can(long actions) {
        List<String> c = new ArrayList<>();
        if ((actions & (ACTION_PLAY | ACTION_PLAY_PAUSE)) != 0) c.add("play");
        if ((actions & (ACTION_PAUSE | ACTION_PLAY_PAUSE)) != 0) c.add("pause");
        if ((actions & ACTION_SKIP_TO_NEXT) != 0) c.add("next");
        if ((actions & ACTION_SKIP_TO_PREVIOUS) != 0) c.add("prev");
        if ((actions & ACTION_SEEK_TO) != 0) c.add("seek");
        if ((actions & ACTION_STOP) != 0) c.add("stop");
        return c;
    }

    /** The message's fields, in a stable order. */
    static Map<String, Object> fields(Info i) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("t", "now_playing");
        m.put("state", i.state);
        if ("none".equals(i.state)) return m;
        m.put("app", i.app); m.put("pkg", i.pkg);
        m.put("title", i.title); m.put("artist", i.artist); m.put("album", i.album);
        m.put("pos", i.pos); m.put("at", i.at); m.put("dur", i.dur); m.put("rate", (double) i.rate);
        m.put("can", new ArrayList<>(i.can));
        return m;
    }

    /** Of several sessions, the one to show: the first playing one, else the first (Android lists the most recent first). */
    static int pick(List<Info> sessions) {
        for (int k = 0; k < sessions.size(); k++) if (sessions.get(k).playing()) return k;
        return sessions.isEmpty() ? -1 : 0;
    }

    /** Position moves by itself while playing; a message is due only when something changed or the player jumped. */
    static final long JUMP_MS = 2_000, REFRESH_MS = 60_000;
    static boolean shouldSend(Info last, long lastSentAt, Info next, long now) {
        if (last == null) return true;
        if (!last.key().equals(next.key())) return true;
        if (Math.abs(last.positionAt(next.at) - next.pos) > JUMP_MS) return true;    // a seek, or the player drifted
        return next.playing() && now - lastSentAt >= REFRESH_MS;
    }

    /** A command from the Mac, checked: null when it isn't one, or the player can't do it. */
    static final class Command {
        final String cmd; final long pos;
        Command(String cmd, long pos) { this.cmd = cmd; this.pos = pos; }
        @Override public String toString() { return "seek".equals(cmd) ? cmd + " " + pos : cmd; }
    }
    static Command command(String cmd, long pos, Info now) {
        if (cmd == null || now == null || "none".equals(now.state)) return null;
        switch (cmd) {
            case "toggle": {
                String c = now.playing() ? "pause" : "play";
                return now.can.contains(c) ? new Command(c, 0) : null;
            }
            case "play": case "pause": case "next": case "prev": case "stop":
                return now.can.contains(cmd) ? new Command(cmd, 0) : null;
            case "seek":
                if (!now.can.contains("seek") || pos < 0) return null;
                return new Command("seek", now.dur > 0 ? Math.min(pos, now.dur) : pos);
            default: return null;
        }
    }
}
