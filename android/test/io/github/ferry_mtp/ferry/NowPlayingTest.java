package io.github.ferry_mtp.ferry;

import java.util.Arrays;
import java.util.List;
import java.util.Map;

/** Host-side check of NowPlaying (run by build.sh, not packed). The same vectors are in nowPlayingTests() in ferry-harness. */
public final class NowPlayingTest {
    private static int n, failed;
    private static void check(boolean ok, String what) { n++; if (!ok) { failed++; System.out.println("NowPlayingTest FAIL " + what); } }

    private static NowPlaying.Info info(String state, long pos, long at, long dur, String... can) {
        return new NowPlaying.Info("com.example.music", "Music", "Song", "Artist", "Album", state, pos, at, dur, 1f, Arrays.asList(can));
    }

    public static void main(String[] a) {
        // States, as the Mac reads them.
        check(NowPlaying.stateName(NowPlaying.STATE_PLAYING).equals("playing"), "playing");
        check(NowPlaying.stateName(NowPlaying.STATE_FAST_FORWARDING).equals("playing") && NowPlaying.stateName(NowPlaying.STATE_REWINDING).equals("playing"), "ff/rew count as playing");
        check(NowPlaying.stateName(NowPlaying.STATE_PAUSED).equals("paused"), "paused");
        check(NowPlaying.stateName(NowPlaying.STATE_BUFFERING).equals("buffering") && NowPlaying.stateName(NowPlaying.STATE_CONNECTING).equals("buffering"), "buffering");
        check(NowPlaying.stateName(NowPlaying.STATE_STOPPED).equals("stopped") && NowPlaying.stateName(NowPlaying.STATE_ERROR).equals("stopped"), "stopped");
        check(NowPlaying.stateName(NowPlaying.STATE_NONE).equals("none") && NowPlaying.stateName(42).equals("none"), "none / unknown");

        // Actions to what the Mac may offer.
        long all = NowPlaying.ACTION_PLAY | NowPlaying.ACTION_PAUSE | NowPlaying.ACTION_SKIP_TO_NEXT | NowPlaying.ACTION_SKIP_TO_PREVIOUS | NowPlaying.ACTION_SEEK_TO | NowPlaying.ACTION_STOP;
        check(all == 0x137L, "action mask vector 0x137");
        check(NowPlaying.can(all).equals(Arrays.asList("play", "pause", "next", "prev", "seek", "stop")), "all actions, fixed order");
        check(NowPlaying.can(NowPlaying.ACTION_PLAY_PAUSE).equals(Arrays.asList("play", "pause")), "PLAY_PAUSE alone gives both");
        check(NowPlaying.can(0).isEmpty(), "no actions");
        check(NowPlaying.can(NowPlaying.ACTION_SKIP_TO_NEXT).equals(List.of("next")), "next only (a radio app)");

        // Position: moves only while playing, stops at the end.
        NowPlaying.Info p = info("playing", 10_000, 1_000_000, 180_000, "play", "pause");
        check(p.positionAt(1_005_000) == 15_000, "playing: +5 s after 5 s");
        check(p.positionAt(2_000_000) == 180_000, "playing: never past the end");
        check(p.positionAt(999_000) == 9_000, "clock behind: goes back, not below 0");
        NowPlaying.Info q = info("paused", 10_000, 1_000_000, 180_000, "play");
        check(q.positionAt(1_005_000) == 10_000, "paused: stays");
        NowPlaying.Info fast = new NowPlaying.Info("x", "X", "t", "", "", "playing", 0, 0, 0, 2f, List.of());
        check(fast.positionAt(1_000) == 2_000, "rate 2: twice as fast; unknown length: no cap");

        // When to send.
        check(NowPlaying.shouldSend(null, 0, p, 1_000_000), "first one always goes");
        NowPlaying.Info later = info("playing", 15_000, 1_005_000, 180_000, "play", "pause");
        check(!NowPlaying.shouldSend(p, 1_000_000, later, 1_005_000), "same track playing on: nothing to send");
        NowPlaying.Info seek = info("playing", 90_000, 1_005_000, 180_000, "play", "pause");
        check(NowPlaying.shouldSend(p, 1_000_000, seek, 1_005_000), "a seek goes");
        NowPlaying.Info drift = info("playing", 16_500, 1_005_000, 180_000, "play", "pause");
        check(!NowPlaying.shouldSend(p, 1_000_000, drift, 1_005_000), "1.5 s drift: no");
        NowPlaying.Info paused = info("paused", 15_000, 1_005_000, 180_000, "play", "pause");
        check(NowPlaying.shouldSend(p, 1_000_000, paused, 1_005_000), "pause goes");
        NowPlaying.Info other = new NowPlaying.Info("com.example.music", "Music", "Next song", "Artist", "Album", "playing", 0, 1_005_000, 200_000, 1f, List.of("play", "pause"));
        check(NowPlaying.shouldSend(p, 1_000_000, other, 1_005_000), "new track goes");
        NowPlaying.Info fewer = info("playing", 15_000, 1_005_000, 180_000, "pause");
        check(NowPlaying.shouldSend(p, 1_000_000, fewer, 1_005_000), "what it can do changed: goes");
        NowPlaying.Info minute = info("playing", 70_000, 1_060_000, 180_000, "play", "pause");
        check(NowPlaying.shouldSend(p, 1_000_000, minute, 1_060_000), "a minute on: refresh");
        NowPlaying.Info pausedLater = info("paused", 15_000, 1_065_000, 180_000, "play", "pause");
        check(!NowPlaying.shouldSend(paused, 1_005_000, pausedLater, 1_065_000), "paused a minute: no refresh needed");

        // Which session to show.
        check(NowPlaying.pick(List.of()) == -1, "no sessions");
        check(NowPlaying.pick(List.of(q, p)) == 1, "the playing one wins over a newer paused one");
        check(NowPlaying.pick(List.of(q, paused)) == 0, "none playing: the newest");

        // Commands from the Mac.
        NowPlaying.Info full = info("playing", 10_000, 1_000_000, 180_000, "play", "pause", "next", "prev", "seek");
        check(NowPlaying.command("toggle", 0, full).toString().equals("pause"), "toggle while playing: pause");
        check(NowPlaying.command("toggle", 0, info("paused", 0, 0, 0, "play")).toString().equals("play"), "toggle while paused: play");
        check(NowPlaying.command("toggle", 0, info("playing", 0, 0, 0, "next")) == null, "toggle the player can't do: nothing");
        check(NowPlaying.command("next", 0, full).toString().equals("next"), "next");
        check(NowPlaying.command("prev", 0, info("playing", 0, 0, 0, "next")) == null, "prev the player can't do: nothing");
        check(NowPlaying.command("seek", 500_000, full).toString().equals("seek 180000"), "seek past the end: clamped");
        check(NowPlaying.command("seek", 42_000, full).toString().equals("seek 42000"), "seek");
        check(NowPlaying.command("seek", -1, full) == null, "negative seek: nothing");
        check(NowPlaying.command("seek", 10, info("playing", 0, 0, 0, "play")) == null, "seek on a player that can't: nothing");
        check(NowPlaying.command("launch_missiles", 0, full) == null, "unknown command: nothing");
        check(NowPlaying.command("play", 0, NowPlaying.Info.NONE) == null, "nothing playing: nothing");
        check(NowPlaying.command(null, 0, full) == null, "no command: nothing");

        // The message.
        Map<String, Object> m = NowPlaying.fields(full);
        check(String.join(",", m.keySet()).equals("t,state,app,pkg,title,artist,album,pos,at,dur,rate,can"), "field order " + m.keySet());
        check(NowPlaying.fields(NowPlaying.Info.NONE).toString().equals("{t=now_playing, state=none}"), "nothing playing: just the state");
        StringBuilder longTitle = new StringBuilder(); for (int i = 0; i < 300; i++) longTitle.append('a');
        String c = NowPlaying.clip(longTitle.toString());
        check(c.length() == 200 && c.endsWith("…"), "long titles clipped to 200");
        check(new NowPlaying.Info(null, null, null, null, null, "paused", -5, 0, -1, 1f, List.of()).title.isEmpty(), "nulls are empty, negatives 0");

        System.out.println("NowPlayingTest: " + (n - failed) + "/" + n + " passed");
        System.exit(failed == 0 ? 0 : 1);
    }
}
