package io.github.ferry_mtp.ferry;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.net.SocketTimeoutException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.concurrent.atomic.AtomicReference;
import javax.crypto.spec.SecretKeySpec;

/**
 * P3.5 part 2: same vectors as directStreamTests() in Sources/ferry-harness/DirectStreamTests.swift (key derivations
 * from Python; AES-GCM bytes from the Mac's CryptoKit, checked here independently with JCE), the relay's class-1 notes,
 * the STUN server pick, and DirectStream over loopback with loss and reordering (multi-MB, SHA-256). No network.
 */
public class DirectStreamTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("DirectStreamTest FAIL " + what); } }
    static byte[] h(String s) { return LinkCrypto.hex(s); }
    static String hx(byte[] b) { return RelayToken.hex(b); }
    static byte[] seq(int from, int count) { byte[] b = new byte[count]; for (int i = 0; i < count; i++) b[i] = (byte) (from + i); return b; }
    static InetSocketAddress at(String ip, int port) { return DirectPath.socketAddress(DirectPath.parseIp(ip), port); }
    static String sha(byte[] d) throws Exception { return hx(MessageDigest.getInstance("SHA-256").digest(d)); }
    static byte[] ascii(String s) { return s.getBytes(StandardCharsets.UTF_8); }

    public static void main(String[] a) throws Exception {
        byte[] ikm = seq(0x40, 64), nonce12 = seq(0xc0, 12);
        byte[] offerJson = ascii("{\"c\":[\"h 192.0.2.7 50000\"],\"n\":\"a0a1a2a3a4a5a6a7a8a9aaabacadaeaf\",\"v\":1}");
        byte[] ps = DirectPath.Probe.punchSecret(seq(1, 32), seq(0xa0, 16), seq(0xb0, 16));

        // --- notes ----------------------------------------------------------------------------------------------
        byte[][] k = DirectNote.keys(ikm);
        check(hx(k[0]).equals("ee00adc587816f32126e7f4c65f42228de666d64c8d4b41515215bf7303c5d83"), "note m2p key");
        check(hx(k[1]).equals("ea104a50f77b265ea38ac739e4b0181faeac8d32399f59070bd02caca3e6ec7f"), "note p2m key");
        byte[] offer = DirectNote.seal(offerJson, DirectNote.OFFER, k[0], nonce12);
        check(hx(offer).equals("0101c0c1c2c3c4c5c6c7c8c9cacb85bf06cb20ce56b55f8e03fe9defada2dc69fa6858e0be9cb06e389f23e25d5d902591becd8d155d4bf4b73522b780ce8bc230744fafc00595b44814bb11e3340bec3f4261adbdf3805a5e5be6ca07f0e57079d6425f53ef"), "offer bytes = the Mac's");
        byte[] answer = DirectNote.seal(ascii("{}"), DirectNote.ANSWER, k[1], nonce12);
        check(hx(answer).equals("0102c0c1c2c3c4c5c6c7c8c9cacbf1ca81a68c1ea3b58f82f8bb23c7a54c5feb"), "answer bytes = the Mac's");
        check(Arrays.equals(DirectNote.open(offer, DirectNote.OFFER, k[0]), offerJson), "offer opens");
        check(DirectNote.open(offer, DirectNote.ANSWER, k[0]) == null, "wrong kind refused");
        check(DirectNote.open(offer, DirectNote.OFFER, k[1]) == null, "other direction's key refused");
        check(DirectNote.open(offer, DirectNote.OFFER, DirectNote.keys(new byte[64])[0]) == null, "another session's key refused");
        byte[] t = offer.clone(); t[1] = DirectNote.ANSWER;
        check(DirectNote.open(t, DirectNote.ANSWER, k[0]) == null, "kind byte is authenticated");
        check(DirectNote.seal(new byte[3000], DirectNote.OFFER, k[0], null) == null, "over 2 KB refused");

        // --- relay class 1 ----------------------------------------------------------------------------------------
        relayNotes();

        // --- note JSON (the Mac writes it with sorted keys; the phone's writer gives the same bytes) ------------------
        DirectPath.Candidates oc = new DirectPath.Candidates(seq(0xa0, 16), java.util.Collections.singletonList(new DirectPath.Candidate('h', at("192.0.2.7", 50000))));
        check(Arrays.equals(DirectNote.json(oc, null), offerJson), "offer JSON = the Mac's bytes");
        Object[] po = DirectNote.parse(offerJson);
        check(po != null && po[0].equals(oc) && po[1] == null, "offer parses");
        Object[] pr = DirectNote.parse(DirectNote.json(oc, seq(0xee, 16)));
        check(pr != null && Arrays.equals((byte[]) pr[1], seq(0xee, 16)), "answer's re parses");
        check(DirectNote.parse(ascii("{\"c\":[\"h 192.0.2.7 1\"],\"n\":\"a0a1a2a3a4a5a6a7a8a9aaabacadaeaf\",\"v\":1,\"x\":\"a\\\"b\"}")) == null, "escapes refused");
        check(DirectNote.parse(ascii("{\"c\":[],\"n\":\"a0\",\"v\":1}")) == null && DirectNote.parse(ascii("[]")) == null && DirectNote.parse(ascii("{\"v\":1}")) == null, "bad shapes refused");
        check(DirectNote.parse(ascii(" { \"v\" : 1 , \"n\" : \"a0a1a2a3a4a5a6a7a8a9aaabacadaeaf\" , \"c\" : [ ] } ")) != null, "spaces allowed");

        // --- the phone's attempt against a hand-made Mac side (loopback) ----------------------------------------
        attempt();

        // --- STUN pick (same list as the Mac) ---------------------------------------------------------------------
        List<InetAddress> list = new ArrayList<>();
        for (String s : new String[]{"2001:db8::1", "192.0.2.10", "192.0.2.11"}) list.add(InetAddress.getByAddress(DirectPath.parseIp(s)));
        check(at("192.0.2.10", 3478).equals(DirectPath.pickStun(list, 3478)), "first IPv4");
        check(at("2001:db8::1", 3478).equals(DirectPath.pickStun(list.subList(0, 1), 3478)), "IPv6 only: the first");
        check(DirectPath.pickStun(new ArrayList<>(), 3478) == null, "none");

        // --- datagrams ------------------------------------------------------------------------------------------
        byte[][] dk = DirectStream.keys(ps);
        check(hx(dk[0]).equals("1a678d560284648330a762109228af522164ab3942a6f93de1f11b515ab4681f"), "data m2p key");
        check(hx(dk[1]).equals("ae16ac4691a3fb7f350436bcf7cd1c04c91389b526a992ba4eb96c67bfbd953f"), "data p2m key");
        SecretKeySpec km = new SecretKeySpec(dk[0], "AES"), kp = new SecretKeySpec(dk[1], "AES");
        byte[] hello = ascii("hello");
        byte[] data = DirectStream.seal(DirectStream.DATA, 5, 3, 5, 2048, 7, hello, 0, 5, km);
        check(hx(data).equals("fe00000000000000051f479d4a15160802a9d1c1f01a758f69d3749dbd1652ead6ccc4d12143426a38583412deb1926e73"), "data datagram = the Mac's");
        byte[] ack = DirectStream.seal(DirectStream.ACK, 0x0102030405060708L, 0xfffffffe, 0x8000000000000001L, 0, 0, new byte[0], 0, 0, kp);
        check(hx(ack).equals("fe010203040506070813c49f3f4b4d85f32c150b96b079fe098025029ef9be042535cdd8bbd58295"), "ack datagram = the Mac's");
        DirectStream.Parsed pd = DirectStream.open(data, data.length, km);
        check(pd != null && pd.kind == DirectStream.DATA && pd.pn == 5 && pd.ackNext == 3 && pd.sack == 5 && pd.window == 2048 && pd.segment == 7 && Arrays.equals(pd.payload, hello), "data opens");
        DirectStream.Parsed pa = DirectStream.open(ack, ack.length, kp);
        check(pa != null && pa.kind == DirectStream.ACK && pa.ackNext == 0xfffffffe && pa.sack == 0x8000000000000001L && pa.window == 0, "ack opens");
        check(DirectStream.open(data, data.length, kp) == null, "other direction's key refused");
        t = data.clone(); t[8] ^= 1;
        check(DirectStream.open(t, t.length, km) == null, "packet number is authenticated");
        byte[] full = DirectStream.seal(DirectStream.DATA, -1L, 0, -1L, 0xffff, 0, new byte[DirectStream.MAX_PAYLOAD], 0, DirectStream.MAX_PAYLOAD, km);
        check(full.length <= 1200 && !DirectPath.Stun.isStun(full, full.length), "a full datagram is " + full.length + " ≤ 1,200 bytes, not STUN");

        // --- the stream over loopback -------------------------------------------------------------------------
        DirectStream[] p = pair(new DirectStream.Shim(0.15, 0.2, 20, 12345));
        byte[] x = rnd(3 << 20, 7), y = rnd(3 << 20, 8);
        long t0 = System.nanoTime();
        byte[][] got = both(p[0], x, p[1], y, 60_000);
        check(got[1] != null && sha(got[1]).equals(sha(x)), "Mac → phone 3 MB with 15 % loss, 20 % reordering: SHA-256 equal");
        check(got[0] != null && sha(got[0]).equals(sha(y)), "phone → Mac 3 MB: SHA-256 equal");
        check(p[0].dropped > 0 && p[0].retransmits > 0 && p[1].retransmits > 0, "losses repaired (dropped " + p[0].dropped + ", resent " + p[0].retransmits + "/" + p[1].retransmits + ")");
        check(p[0].maxDatagram <= 1200 && p[1].maxDatagram <= 1200, "no datagram over 1,200 bytes (" + p[0].maxDatagram + ")");
        check(p[0].rejected == 0 && p[1].rejected == 0, "nothing failed to open");
        System.out.println(String.format("     DirectStreamTest: 6 MB with 15 %% loss in %.1f s", (System.nanoTime() - t0) / 1e9));
        // A clean close on a clean path here; the close under loss (acked and resent) is checked just below.
        p[0].setShim(null);
        p[0].close();
        check(waitFor(5000, p[1]::isDead) && "direct: closed by the other side".equals(p[1].deadWhy()), "clean close reaches the other side: " + p[1].deadWhy());
        check(p[1].socket().getInputStream().read() == -1, "a read after the end: -1");

        // The close is acknowledged (twin of the Mac's test): 300 closes at 10 % loss, every one heard, no hang.
        // A hang is a close never heard. The bound is generous on purpose: the close is resent ~18 times over 1.5 s and the
        // receiver's socket keeps every copy queued, so a slow answer only means a starved receive thread (12-13: one
        // "hang" at 3 s with two test runs under full CPU load). Slow ones are counted and printed, not failed.
        // 25 at a time (12-15; one by one until then): the same 300 independent closes, each its own pair and seed.
        int hangs = 0, acked = 0, slow = 0; long slowest = 0;
        for (int batch = 0; batch < 12; batch++) {
            DirectStream[][] cs = new DirectStream[25][];
            for (int j = 0; j < 25; j++) cs[j] = pair(new DirectStream.Shim(0.1, 0, 0, 1000 + batch * 25 + j));
            long c0 = System.nanoTime();
            for (DirectStream[] c : cs) c[0].close();
            for (DirectStream[] c : cs) {
                if (!waitFor(15000, c[1]::isDead)) hangs++;
                long ms = (System.nanoTime() - c0) / 1_000_000; slowest = Math.max(slowest, ms); if (ms > 3000) slow++;
            }
            for (DirectStream[] c : cs) {
                waitFor(2000, () -> !c[0].closeState().equals("waiting"));
                if (c[0].closeState().equals("acked")) acked++;
                c[1].close();
            }
        }
        check(hangs == 0, "every close heard by the other side (" + hangs + " hangs of 300)");
        System.out.println("     DirectStreamTest: closes heard, slowest " + slowest + " ms, " + slow + " over 3 s (load)");
        check(acked >= 297, "the closer saw the ack " + acked + " times of 300");
        // Twin of the Mac's: a close while a full window is in flight at 10 % loss is heard within 3 s.
        // The 5 runs go at once (12-15), each its own pair and seed.
        int midHeard = 0;
        DirectStream[][] mids = new DirectStream[5][];
        for (int i = 0; i < 5; i++) {
            DirectStream[] c = pair(new DirectStream.Shim(0.1, 0, 0, 4400 + i, 20));
            mids[i] = c;
            final DirectStream cm = c[0], cp = c[1];
            Thread w = new Thread(() -> { try { byte[] b = new byte[64 << 10]; for (int kk = 0; kk < 64; kk++) cm.socket().getOutputStream().write(b); } catch (Exception e) { } });
            w.setDaemon(true); w.start();
            Thread r = new Thread(() -> { try { byte[] b = new byte[65536]; java.io.InputStream in = cp.socket().getInputStream(); while (in.read(b) >= 0) { } } catch (Exception e) { } });
            r.setDaemon(true); r.start();
        }
        Thread.sleep(300);
        for (DirectStream[] c : mids) c[0].close();
        long m0 = System.nanoTime();
        for (DirectStream[] c : mids) if (waitFor(Math.max(1, 3000 - (System.nanoTime() - m0) / 1_000_000), c[1]::isDead)) midHeard++;
        for (DirectStream[] c : mids) c[1].close();
        check(midHeard == 5, "a close mid-transfer at 10 % loss heard within 3 s (" + midHeard + " of 5)");
        // An older peer that never acks: the closer gives up quietly after about 1.5 s.
        DirectStream[] old = pair(null);
        old[1].setShim(new DirectStream.Shim(1, 0, 0, 5));
        long tc = System.nanoTime();
        old[0].close();
        check(waitFor(3000, old[1]::isDead), "the older peer still hears the close");
        check(waitFor(3000, () -> old[0].closeState().equals("gave up")) && System.nanoTime() - tc < 2_500_000_000L, "the closer stops after about 1.5 s: " + old[0].closeState());
        check("closed".equals(old[0].deadWhy()), "its own end is the plain close: " + old[0].deadWhy());

        // Socket face: Link's framing (writeInt, write, flush), read timeout, null address; 8 MB at 1 % loss.
        DirectStream[] q = pair(new DirectStream.Shim(0.01, 0, 0, 4242));
        Socket ms = q[0].socket(), phs = q[1].socket();
        check(phs.getInetAddress() == null, "no address (never saved as the Mac's)");
        DataOutputStream o = new DataOutputStream(ms.getOutputStream());
        o.writeInt(5); o.write(hello);
        phs.setSoTimeout(300);
        DataInputStream in = new DataInputStream(phs.getInputStream());
        boolean timedOut = false;
        try { in.readInt(); } catch (SocketTimeoutException e) { timedOut = true; }
        check(timedOut, "nothing before flush(): the read times out");
        o.flush();
        phs.setSoTimeout(10_000);   // a failure bound only (a pass takes ms): 3 s timed out once with 30 test JVMs at once (12-15)
        int len = in.readInt(); byte[] b5 = new byte[len]; in.readFully(b5);
        check(len == 5 && Arrays.equals(b5, hello), "one frame after flush()");
        byte[] big = rnd(8 << 20, 9);
        long t1 = System.nanoTime();
        byte[][] g2 = both(q[0], big, q[1], new byte[0], 30_000);
        check(g2[1] != null && sha(g2[1]).equals(sha(big)), "8 MB with 1 % loss: SHA-256 equal");
        System.out.println(String.format("     DirectStreamTest: 8 MB with 1 %% loss in %.1f s", (System.nanoTime() - t1) / 1e9));
        // Back-pressure: with nobody reading, writes stop once the reader's window and the 1 MB buffer are full.
        AtomicReference<Integer> written = new AtomicReference<>(0);
        Thread w = new Thread(() -> { try { for (int i = 0; i < 10; i++) { q[1].write(new byte[512 * 1024], 0, 512 * 1024); written.set(i + 1); } } catch (Exception ignored) { } });
        w.setDaemon(true); w.start();
        Thread.sleep(800);
        check(written.get() < 10, "writes wait while nobody reads (" + written.get() + " of 10)");
        byte[] sink = new byte[65536]; long total = 0; ms.setSoTimeout(5000);
        while (total < 10L * 512 * 1024) { int r = ms.getInputStream().read(sink); if (r < 0) break; total += r; }
        w.join(5000);
        check(written.get() == 10 && total == 10L * 512 * 1024, "reading lets every write through");
        q[0].close(); q[1].close();

        // Speed at heavy loss (decision 5): 2 MB each way at 15 % loss with 20 % reordering within 5 s (6–10 s before
        // the loss-recovery work, about 1.5–2 s after; the bound is loose).
        DirectStream[] h = pair(new DirectStream.Shim(0.15, 0.2, 20, 1515));
        byte[] hx = rnd(2 << 20, 15), hy = rnd(2 << 20, 16);
        long th = System.nanoTime();
        byte[][] hg = both(h[0], hx, h[1], hy, 20_000);
        double hs = (System.nanoTime() - th) / 1e9;
        check(hg[1] != null && sha(hg[1]).equals(sha(hx)) && hg[0] != null && sha(hg[0]).equals(sha(hy)), "heavy loss: both arrived, SHA-256 equal");
        check(hs < 5, String.format("2 MB each way at 15 %% loss in %.1f s (< 5 s)", hs));
        h[0].setShim(null); h[1].setShim(null); h[0].close(); h[1].close();

        // A close right after the last write still delivers it (bounded linger), then ends; a write after it fails.
        DirectStream[] r = pair(new DirectStream.Shim(0.1, 0.1, 10, 777));
        byte[] tail = rnd(600 << 10, 11);
        OutputStream ro = r[0].socket().getOutputStream();
        ro.write(tail); ro.flush();
        r[0].close();
        boolean refused = false;
        try { r[0].write(new byte[1], 0, 1); } catch (java.net.SocketException e) { refused = true; }
        Socket rs2 = r[1].socket(); rs2.setSoTimeout(5000);
        byte[] gotTail = new byte[tail.length];
        new DataInputStream(rs2.getInputStream()).readFully(gotTail);
        check(Arrays.equals(gotTail, tail), "600 KB written just before close() arrive whole at 10 % loss");
        check(rs2.getInputStream().read() == -1 && waitFor(3000, r[1]::isDead), "then the other side reads the end");
        check(refused, "a write after close() fails");

        vanishAndReplay();
        smallMessages();
        phoneScreen();

        if (bad > 0) { System.out.println("DirectStreamTest: " + bad + " of " + n + " failed"); System.exit(1); }
        System.out.println("DirectStreamTest: " + n + " checks passed (matches the Mac's vectors)");
    }

    /** The test plays the Mac with the primitives; DirectAttempt plays the phone, then both talk over the stream. */
    static void attempt() throws Exception {
        byte[] lt = seq(5, 32);
        byte[][] nk = DirectNote.keys(seq(3, 64));
        DirectPath mp = new DirectPath(DirectPath.ROLE_MAC, 0);
        DirectPath.Candidates mc = new DirectPath.Candidates(seq(0xa0, 16), java.util.Collections.singletonList(new DirectPath.Candidate('h', at("127.0.0.1", mp.localPort()))));
        byte[] offer = DirectNote.seal(DirectNote.json(mc, null), DirectNote.OFFER, nk[0], null);
        AtomicReference<byte[]> ans = new AtomicReference<>();
        DirectAttempt a = new DirectAttempt(lt, nk[1], nk[0], ans::set, null, 0, Arrays.asList("::1", "127.0.0.1"), 2000);
        AtomicReference<DirectStream> phone = new AtomicReference<>();
        long t0 = System.nanoTime();
        Thread th = new Thread(() -> { try { phone.set(a.answer(offer)); } catch (Exception e) { System.out.println("attempt: " + e); } });
        th.start();
        check(waitFor(3000, () -> ans.get() != null), "the answer note was sent");
        byte[] aj = DirectNote.open(ans.get(), DirectNote.ANSWER, nk[1]);
        Object[] ap = aj == null ? null : DirectNote.parse(aj);
        check(ap != null && Arrays.equals((byte[]) ap[1], mc.nonce), "the answer opens and echoes the offer's nonce");
        if (ap == null) return;
        DirectPath.Candidates theirs = (DirectPath.Candidates) ap[0];
        check(theirs.list.size() == 2, "the phone offered its two candidates");
        byte[] ps = DirectPath.Probe.punchSecret(lt, mc.nonce, theirs.nonce);
        DirectStream mac = new DirectStream(mp, ps, DirectPath.ROLE_MAC, null, 0);      // armed: the phone dials once it wins
        DirectPath.Win mw = mp.punch(theirs.addresses(), ps, 2000, 100);
        th.join(10_000);
        check(phone.get() != null && mw != null, "both sides won");
        System.out.println(String.format("     DirectStreamTest: offer → path in %.2f s", (System.nanoTime() - t0) / 1e9));
        if (phone.get() == null) return;
        Socket ps2 = phone.get().socket(), ms2 = mac.socket();
        ps2.getOutputStream().write(ascii("hello mac")); ps2.getOutputStream().flush();
        ms2.setSoTimeout(10_000);
        byte[] nine = new byte[9]; new DataInputStream(ms2.getInputStream()).readFully(nine);
        check(new String(nine, StandardCharsets.UTF_8).equals("hello mac"), "the phone's first bytes reach the Mac (no Mac address needed before)");
        ms2.getOutputStream().write(ascii("hi")); ms2.getOutputStream().flush();
        ps2.setSoTimeout(10_000);
        byte[] two = new byte[2]; new DataInputStream(ps2.getInputStream()).readFully(two);
        check(new String(two, StandardCharsets.UTF_8).equals("hi"), "and the Mac answers on the address they came from");
        phone.get().close(); mac.close();
        DirectAttempt bad = new DirectAttempt(lt, nk[1], DirectNote.keys(seq(4, 64))[0], b -> { }, null, 0, Arrays.asList("127.0.0.1"), 300);
        check(bad.answer(offer) == null && "the offer did not open".equals(bad.why), "another session's offer is refused: " + bad.why);
    }

    static byte[] rnd(int len, long seed) { byte[] b = new byte[len]; new Random(seed).nextBytes(b); return b; }

    static boolean waitFor(long ms, java.util.function.BooleanSupplier c) throws InterruptedException {
        long end = System.currentTimeMillis() + ms;
        while (!c.getAsBoolean() && System.currentTimeMillis() < end) Thread.sleep(10);
        return c.getAsBoolean();
    }

    /** A Mac-role and a phone-role stream on loopback (each knows the other's port: no punch needed). */
    static DirectStream[] pair(DirectStream.Shim shim) throws Exception {
        byte[] ps = DirectPath.Probe.punchSecret(seq(1, 32), seq(0xa0, 16), seq(0xb0, 16));
        DirectPath pm = new DirectPath(DirectPath.ROLE_MAC, 0), pp = new DirectPath(DirectPath.ROLE_PHONE, 0);
        DirectStream m = new DirectStream(pm, ps, DirectPath.ROLE_MAC, at("127.0.0.1", pp.localPort()), 1);
        DirectStream p = new DirectStream(pp, ps, DirectPath.ROLE_PHONE, at("127.0.0.1", pm.localPort()), 1);
        if (shim != null) { m.setShim(shim); p.setShim(new DirectStream.Shim(shim.drop, shim.delay, shim.maxDelayMs, shim.rng + 99, shim.latencyMs)); }
        return new DirectStream[]{m, p};
    }

    /** a sends x while b sends y, each through its Socket face; returns {what a read, what b read} or nulls on timeout. */
    static byte[][] both(DirectStream sa, byte[] x, DirectStream sb, byte[] y, long timeoutMs) throws Exception {
        byte[][] out = new byte[2][];
        Thread[] ts = {
            writer(sa, x), writer(sb, y), reader(sa, y.length, out, 0), reader(sb, x.length, out, 1)
        };
        for (Thread th : ts) th.start();
        long end = System.currentTimeMillis() + timeoutMs;
        for (Thread th : ts) th.join(Math.max(1, end - System.currentTimeMillis()));
        return out;
    }
    static Thread writer(DirectStream s, byte[] d) {
        Thread t = new Thread(() -> {
            try { OutputStream o = s.socket().getOutputStream(); for (int off = 0; off < d.length; off += 256 * 1024) { o.write(d, off, Math.min(256 * 1024, d.length - off)); o.flush(); } }
            catch (Exception ignored) { }
        });
        t.setDaemon(true); return t;
    }
    static Thread reader(DirectStream s, int len, byte[][] out, int slot) {
        Thread t = new Thread(() -> {
            try {
                Socket so = s.socket(); so.setSoTimeout(30_000);
                byte[] b = new byte[len]; new DataInputStream(so.getInputStream()).readFully(b); out[slot] = b;
            } catch (Exception ignored) { }
        });
        t.setDaemon(true); return t;
    }

    /** A peer that vanishes mid-transfer is dead within the stuck limit; replayed old datagrams don't keep a dead path. */
    static void vanishAndReplay() throws Exception {
        DirectStream[] v = pair(null);
        v[0].setLimits(10_000, 2_000);
        byte[][] g = both(v[0], rnd(64 << 10, 21), v[1], new byte[0], 5_000);
        check(g[1] != null, "flowing before the cut");
        v[1].path.close();
        long t0 = System.nanoTime();
        v[0].write(new byte[256 << 10], 0, 256 << 10);
        waitFor(6000, v[0]::isDead);
        double secs = (System.nanoTime() - t0) / 1e9;
        System.out.println(String.format("     DirectStreamTest: dead %.2f s after the cut (limit 2 s)", secs));
        check("direct: data not acknowledged for 2 s".equals(v[0].deadWhy()), "vanished peer: " + v[0].deadWhy());
        check(secs < 2.4, String.format("within the stuck limit plus a tick (%.2f s)", secs));
        v[1].close();

        byte[] ps = DirectPath.Probe.punchSecret(seq(1, 32), seq(0xa0, 16), seq(0xb0, 16));
        DirectStream[] r = pair(null);
        r[0].setLimits(1_500, 10_000);
        byte[][] g2 = both(r[0], new byte[0], r[1], rnd(32 << 10, 23), 5_000);
        check(g2[0] != null, "some traffic first");
        r[1].path.close();
        SecretKeySpec kp = new SecretKeySpec(DirectStream.keys(ps)[1], "AES");
        List<byte[]> old = new ArrayList<>();
        for (int i = 0; i < 4; i++) old.add(DirectStream.seal(DirectStream.ACK, i, 0, 0, 0, 0, new byte[0], 0, 0, kp));
        DirectPath attacker = new DirectPath(DirectPath.ROLE_PHONE, 0);
        InetSocketAddress to = at("127.0.0.1", r[0].path.localPort());
        long t1 = System.nanoTime();
        while (!r[0].isDead() && System.nanoTime() - t1 < 4_000_000_000L) {
            for (byte[] d : old) attacker.send(d, to);
            Thread.sleep(50);
        }
        attacker.close();
        double secs2 = (System.nanoTime() - t1) / 1e9;
        check("direct: no answer for 1 s".equals(r[0].deadWhy()), "dead despite replays: " + r[0].deadWhy());
        check(secs2 < 2.2, String.format("within the silent limit plus a tick (%.2f s)", secs2));
        check(r[0].rejected == 0, "replays open and are ignored");
        r[1].close();
    }

    /** 1,000 small writes each way, interleaved, with 5 % loss: both arrive whole and in order. */
    static void smallMessages() throws Exception {
        DirectStream[] s = pair(new DirectStream.Shim(0.05, 0.1, 10, 31));
        java.io.ByteArrayOutputStream a = new java.io.ByteArrayOutputStream(), b = new java.io.ByteArrayOutputStream();
        for (int i = 0; i < 1000; i++) {
            byte[] x = rnd(1 + (i * 37) % 200, 1000 + i), y = rnd(1 + (i * 53) % 200, 5000 + i);
            a.write(x); b.write(y);
            s[0].write(x, 0, x.length); s[1].write(y, 0, y.length);
        }
        byte[][] out = new byte[2][];
        Thread r0 = reader(s[0], b.size(), out, 0), r1 = reader(s[1], a.size(), out, 1);
        r0.start(); r1.start(); r0.join(15_000); r1.join(15_000);
        check(out[1] != null && Arrays.equals(out[1], a.toByteArray()), "1,000 small writes Mac → phone in order");
        check(out[0] != null && Arrays.equals(out[0], b.toByteArray()), "1,000 small writes phone → Mac in order");
        s[0].setShim(null);
        s[0].close();
        check(waitFor(5000, s[1]::isDead) && "direct: closed by the other side".equals(s[1].deadWhy()), "clean close after: " + s[1].deadWhy());
    }

    /** VideoGate's rules, then Phone Screen over a direct stream as LinkService sends it (2026-12-12 live, a clean path:
     *  166 ms median, 888 ms p95 frame age against Wi-Fi's 50–60 ms). */
    static void phoneScreen() throws Exception {
        VideoGate g = new VideoGate();
        check(g.decide(0, 10, 0) == VideoGate.SEND && g.decide(2, 150, 10) == VideoGate.SEND, "gate: a queue up to 150 ms sends");
        check(g.decide(0, 151, 20) == VideoGate.SEND_PAUSE && g.paused() && g.dropping() && g.episodes == 1,
                "gate: past 150 ms the frame still goes and the encoder is paused (0.4.207), once");
        check(g.decide(0, 400, 25) == VideoGate.SEND, "gate: frames made before the pause took hold still go");
        check(!g.poll(100) && g.paused(), "gate: still paused while the queue is over 50 ms");
        check(g.poll(40) && !g.paused() && !g.dropping(), "gate: resumed once the queue is under 50 ms, with no keyframe needed");
        check(g.decide(0, 200, 40) == VideoGate.SEND_PAUSE && g.episodes == 2, "gate: once the queue was short, 150 ms again");
        check(g.decide(1, 900, 45) == VideoGate.SEND, "gate: the stream header always goes");
        check(g.decide(0, 700, 50) == VideoGate.DROP_SLOW_DOWN && g.dropping() && !g.paused(),
                "gate: an encoder that ignores the pause (queue past 600 ms): the old drops take over");
        check(g.decide(2, 100, 60) == VideoGate.DROP, "gate: a keyframe while the queue is still long is dropped too");
        check(g.decide(0, 40, 70) == VideoGate.DROP_ASK_KEY && g.decide(0, 40, 100) == VideoGate.DROP && g.decide(0, 40, 380) == VideoGate.DROP_ASK_KEY,
                "gate: once the queue is short it asks for a keyframe, at most every 300 ms");
        check(g.decide(2, 40, 390) == VideoGate.SEND && !g.dropping() && g.decide(0, 290, 400) == VideoGate.SEND,
                "gate: the keyframe ends the drops; while it goes, up to 300 ms is allowed");
        check(g.dropped == 5 && g.episodes == 2, "gate: counts (" + g.dropped + " dropped, " + g.episodes + " episodes)");
        VideoGate h = new VideoGate();
        check(h.decide(0, 400, 0) == VideoGate.SEND_PAUSE && h.poll(700) && h.dropping() && !h.paused(),
                "gate: a queue past 600 ms while paused resumes the encoder and drops to a keyframe");

        // queueDelayMs: how long the oldest unsent byte has waited, 0 once all has gone (as the Mac's queueDelay).
        DirectStream[] w = pair(new DirectStream.Shim(0, 0, 0, 5, 20));
        check(w[1].queueDelayMs() == 0, "queue: 0 before any write");
        w[1].write(new byte[1 << 20], 0, 1 << 20);
        Thread.sleep(100);
        long qd = w[1].queueDelayMs();
        check(qd > 50 && qd < 1000, "queue: 1 MB at a 40 ms round trip still queued after 0.1 s (" + qd + " ms)");
        Thread drainer = reader(w[0], 1 << 20, new byte[2][], 0);
        drainer.start();
        check(waitFor(10_000, () -> w[1].queueDelayMs() == 0), "queue: 0 once every byte has gone");
        w[0].close(); w[1].close();

        // The screen: clean, 1 % loss, and 2 % of datagrams 0–150 ms late (Wi-Fi), each with the punch's 1 ms as the
        // first round trip (late datagrams then set off resend storms that never measured a round trip again).
        String[] names = {"clean", "1 % loss", "2 % of datagrams 0–150 ms late"};
        DirectStream.Shim[] shims = {new DirectStream.Shim(0, 0, 0, 4300, 20), new DirectStream.Shim(0.01, 0, 0, 4301, 20), new DirectStream.Shim(0, 0.02, 150, 4302, 20)};
        for (int k = 0; k < 3; k++) {
            DirectStream[] v = pair(shims[k]);
            long[] r = screen(v[1], v[0], 2000);      // 84 frames (5 s until 12-15): the same median, p95 and drop bars
            String what = String.format("Phone Screen 42 fps, about 5 Mbit/s, 20 ms each way, %s: frame age %d ms median, %d ms p95 (%d of %d frames dropped)",
                    names[k], r[0], r[1], r[3], r[2]);
            System.out.println("     DirectStreamTest: " + what);
            // Loose bounds (the old stream took seconds); the late case more, as each late datagram holds the frames behind it.
            // Wall-clock bars hold on real hardware (kit/localci.sh, strict). GitHub's shared runners are slower and busier
            // (12-14: half the frames dropped there by the gate, none here), so there: 4× the time, and frames still go.
            boolean ci = "true".equals(System.getenv("GITHUB_ACTIONS"));
            int sl = ci ? 4 : 1;
            check(k < 2 ? r[0] < 120 * sl && r[1] < 300 * sl : r[0] < 250 * sl && r[1] < 600 * sl, what);
            check(ci ? r[2] - r[3] > r[2] / 4 : r[2] - r[3] > r[2] / 2, "most frames go (" + r[3] + " of " + r[2] + " dropped)");
            v[0].setShim(null); v[1].setShim(null); v[0].close(); v[1].close();
        }
    }

    /**
     * A phone-like screen stream from tx to rx for ms: 42 fps, a 120 KB keyframe first and whenever asked, other frames
     * 2–27 KB (about 5 Mbit/s), each through VideoGate as LinkService.sendVideo does (a slow-down scales all frames by
     * 0.7, as MirrorService.slowDown the bitrate). Returns {median and p95 frame age in ms, frames made, frames dropped}.
     */
    static long[] screen(DirectStream tx, DirectStream rx, long ms) throws Exception {
        List<Long> ages = java.util.Collections.synchronizedList(new ArrayList<>());
        Thread rd = new Thread(() -> {
            try {
                rx.socket().setSoTimeout(1000);       // the end of the run: 1 s of quiet (3 s until 12-15)
                DataInputStream in = new DataInputStream(rx.socket().getInputStream());
                while (true) { int n = in.readInt(); long t = in.readLong(); in.readFully(new byte[n - 8]); ages.add((System.nanoTime() - t) / 1_000_000); }
            } catch (Exception ignored) { }
        });
        rd.setDaemon(true); rd.start();
        DataOutputStream o = new DataOutputStream(tx.socket().getOutputStream());
        VideoGate g = new VideoGate();
        Random r = new Random(7);
        double scale = 1; boolean key = true; int frames = 0, pausedTicks = 0; long slot = 0;
        long t0 = System.nanoTime();
        while (System.nanoTime() - t0 < ms * 1_000_000L) {
            int size = (int) ((key ? 120_000 : 2_000 + r.nextInt(25_000)) * scale);
            int d = g.decide(key ? 2 : 0, tx.queueDelayMs(), System.nanoTime() / 1_000_000);
            if (d == VideoGate.SEND || d == VideoGate.SEND_PAUSE) { o.writeInt(size + 8); o.writeLong(System.nanoTime()); o.write(new byte[size]); o.flush(); }
            if (d == VideoGate.DROP_SLOW_DOWN || d == VideoGate.SEND_PAUSE) scale = Math.max(0.25, scale * 0.7);
            // Paused (MirrorService.pauseInput): the encoder makes nothing until the gate says go (polled every 20 ms).
            if (d == VideoGate.SEND_PAUSE) while (!g.poll(tx.queueDelayMs()) && System.nanoTime() - t0 < ms * 1_000_000L) { Thread.sleep(20); pausedTicks++; }
            if (d == VideoGate.SEND_PAUSE) slot = (System.nanoTime() - t0) * 42 / 1_000_000_000L;    // frames not made while paused
            key = d == VideoGate.DROP_ASK_KEY;                          // the encoder's next frame is then a keyframe
            frames++; slot++;
            long left = t0 + slot * 1_000_000_000L / 42 - System.nanoTime();
            if (left > 0) Thread.sleep(left / 1_000_000, (int) (left % 1_000_000));
        }
        rd.join(2000);
        List<Long> v = new ArrayList<>(ages);
        java.util.Collections.sort(v);
        // Frames not made while paused count as not shown: the Mac sees made − dropped.
        long missed = slot - frames;
        if (v.isEmpty()) return new long[]{9999, 9999, slot, g.dropped + missed};
        return new long[]{v.get(v.size() / 2), v.get(Math.min(v.size() - 1, v.size() * 95 / 100)), slot, g.dropped + missed};
    }

    /** RelaySocket against a minimal stand-in relay: class-1 notes both ways stay out of the link's bytes. */
    static void relayNotes() throws Exception {
        byte[] secret = seq(1, 32);
        ServerSocket ss = new ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"));
        AtomicReference<Throwable> err = new AtomicReference<>();
        Map<String, Object> seen = new java.util.concurrent.ConcurrentHashMap<>();
        Thread server = new Thread(() -> {
            try (Socket s = ss.accept()) {
                DataInputStream in = new DataInputStream(s.getInputStream());
                OutputStream o = s.getOutputStream();
                Map<String, String> h = RelaySocketTest.readRequest(in);
                o.write(ascii("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "
                        + RelaySocket.acceptFor(h.get("sec-websocket-key")) + "\r\n\r\n"));
                o.flush();
                RelaySocketTest.F f = RelaySocketTest.readFrame(in);          // the phone's note
                seen.put("note", f.p);
                RelaySocketTest.sendFrame(o, 0x2, true, RelaySocketTest.cat((byte) 1, ascii("offer")));
                RelaySocketTest.sendFrame(o, 0x1, true, ascii("busy:address"));
                RelaySocketTest.sendFrame(o, 0x2, true, RelaySocketTest.cat((byte) 2, ascii("link")));
                RelaySocketTest.readFrame(in);                               // wait for the client's close
            } catch (Throwable t) { err.set(t); }
        }, "test-relay-notes");
        server.start();
        RelaySocket rs = RelaySocket.connect("ws://127.0.0.1:" + ss.getLocalPort() + "/", secret, "phone", 3000);
        AtomicReference<byte[]> note = new AtomicReference<>();
        AtomicReference<Boolean> refused = new AtomicReference<>(false);
        rs.onNote = note::set;
        rs.onNoteRefused = () -> refused.set(true);
        rs.sendNote(ascii("answer"));
        rs.setSoTimeout(10_000);
        byte[] four = new byte[4];
        new DataInputStream(rs.getInputStream()).readFully(four);
        check(new String(four, StandardCharsets.UTF_8).equals("link"), "link bytes only in the stream");
        check(note.get() != null && new String(note.get(), StandardCharsets.UTF_8).equals("offer"), "the note went to onNote");
        check(refused.get(), "busy:address reported, the socket stays open");
        byte[] sent = (byte[]) seen.get("note");
        check(sent != null && sent[0] == 1 && new String(sent, 1, sent.length - 1, StandardCharsets.UTF_8).equals("answer"), "sent as one class-1 message");
        rs.close();
        server.join(10_000);
        check(err.get() == null, "stand-in relay: " + err.get());
        ss.close();
    }
}
