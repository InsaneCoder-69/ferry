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

    /** Cable: misaligned leftover bytes (a cut frame's tail) before the Mac's reply are scanned past, within 64 KB. */
    static void cableResync(Random r, byte[] reply) throws Exception {
        java.io.ByteArrayOutputStream o = new java.io.ByteArrayOutputStream();
        byte[] junk = new byte[3000]; r.nextBytes(junk);
        for (int i = 0; i < junk.length; i++) if (junk[i] == '{') junk[i] = 0;   // no accidental frame start in the junk
        junk[0] = (byte) 0x7f;                                                    // read as a length: 2 GB, impossible
        o.write(junk);
        o.write(java.nio.ByteBuffer.allocate(4).putInt(reply.length).array()); o.write(reply);
        o.write(new byte[]{0, 0, 0, 5, 'a', 'f', 't', 'e', 'r'});                // what follows stays framed
        java.io.DataInputStream in = new java.io.DataInputStream(new java.io.ByteArrayInputStream(o.toByteArray()));
        int bad = in.readInt();
        byte[] got = null;
        try { got = Link.resyncFrame(in, bad, 64 << 10); } catch (java.io.IOException e) { System.out.println("  resync: " + e.getMessage()); }
        check(got != null && java.util.Arrays.equals(got, reply), "the reply found behind 3,000 misaligned bytes");
        check(got != null && in.readInt() == 5, "the stream stays framed after it");
        byte[] all = new byte[70 << 10];                                          // nothing plausible within 64 KB: fail
        java.io.DataInputStream in2 = new java.io.DataInputStream(new java.io.ByteArrayInputStream(all));
        boolean failed = false;
        try { Link.resyncFrame(in2, -1, 64 << 10); } catch (java.io.IOException e) { failed = e.getMessage().startsWith("bad length"); }
        check(failed, "gives up after 64 KB with 'bad length'");
    }

    /** A burst of reopens inside 300 ms of the hello gives exactly one re-send, when the 300 ms end (not never). */
    static void helloResend() throws Exception {
        java.util.concurrent.atomic.AtomicInteger sent = new java.util.concurrent.atomic.AtomicInteger();
        Link.HelloResend h = new Link.HelloResend(300, sent::incrementAndGet);
        long t0 = System.nanoTime() / 1_000_000;
        h.sendIfDue(t0);
        check(sent.get() == 1, "first hello at once");
        for (int i = 0; i < 5; i++) h.reopened(t0 + 50 + i);                     // a burst of zero frames, 50 ms in
        h.sendIfDue(t0 + 60);
        check(sent.get() == 1, "no re-send inside the 300 ms");
        Thread.sleep(500);
        check(sent.get() == 2, "one re-send when the 300 ms end, with nothing else read (" + sent.get() + ")");
        h.sendIfDue(t0 + 700);
        check(sent.get() == 2, "nothing pending after it");
        h.reopened(t0 + 1000);                                                    // a later reopen: the caller sends now
        check(h.sendIfDue(t0 + 1000) == 3 && sent.get() == 3, "a reopen after the gap re-sends at once");
        Link.HelloResend lim = new Link.HelloResend(0, () -> { });
        int c = 0; for (int i = 0; i < 9; i++) { lim.reopened(i); c = lim.sendIfDue(i); }
        check(c > 8, "a ninth send is refused (the caller gives up)");
        h.stop();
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
        cableResync(r, reply);
        helloResend();
        System.out.println("LeftoverFrameTest: " + (n - bad) + " checks passed, " + bad + " failed");
        if (bad > 0) System.exit(1);
    }
}
