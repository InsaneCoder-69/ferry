package io.github.ferry_mtp.ferry;

import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.List;
import java.util.Random;

/** Relay leftovers: sealed-looking frames held from the old session are skipped until the Mac's reply. */
public class LeftoverFrameTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("FAIL: " + what); } }

    /** Runs the handshake's read loop rule over a frame list; returns the index of the frame taken as the reply. */
    static int firstReply(List<byte[]> frames) {
        int skipped = 0;
        for (int i = 0; i < frames.size(); i++) {
            if (Link.skipLeftover(frames.get(i), skipped)) { skipped++; continue; }
            return i;
        }
        return -1;
    }

    public static void main(String[] a) throws Exception {
        Random r = new Random(7);
        List<byte[]> frames = new ArrayList<>();
        for (int i = 0; i < 40; i++) {                       // sealed-looking: 12-byte counter nonce + random body
            byte[] f = new byte[12 + 16 + r.nextInt(200)];
            r.nextBytes(f);
            for (int k = 0; k < 4; k++) f[k] = 0;
            frames.add(f);
        }
        frames.add(new byte[]{1, 2, 3});                      // short frame
        frames.add("{\"t\":\"x\"}".getBytes(StandardCharsets.UTF_8));
        byte[] reply = "{\"v\":1,\"id\":\"m\",\"ek\":\"AAAA\",\"auth\":\"BBBB\"}".getBytes(StandardCharsets.UTF_8);
        frames.add(reply);
        check(firstReply(frames) == frames.size() - 1, "reply found behind leftovers");
        check(Link.looksLikeReply("{\"err\":\"no\"}".getBytes(StandardCharsets.UTF_8)), "refusal is a reply");
        byte[] stale = "{\"stale\":1}".getBytes(StandardCharsets.UTF_8);       // the Mac's RelayTransport.staleFrame
        check(Link.isStale(stale) && !Link.looksLikeReply(stale) && Link.skipLeftover(stale, 0), "the Mac's stale frame: ends an old session, skipped in a handshake");
        // Bounded: after 1000 skips the next frame is taken (and fails as before).
        List<byte[]> many = new ArrayList<>();
        for (int i = 0; i < 1100; i++) many.add(new byte[30]);
        check(firstReply(many) == 1000, "at most 1000 skipped");
        System.out.println("LeftoverFrameTest: " + (n - bad) + " checks passed, " + bad + " failed");
        if (bad > 0) System.exit(1);
    }
}
