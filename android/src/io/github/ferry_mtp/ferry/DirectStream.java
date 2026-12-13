package io.github.ferry_mtp.ferry;

import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.SocketException;
import java.net.SocketTimeoutException;
import java.nio.ByteBuffer;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.Executors;
import java.util.concurrent.ScheduledExecutorService;
import java.util.concurrent.TimeUnit;
import javax.crypto.Cipher;
import javax.crypto.spec.GCMParameterSpec;
import javax.crypto.spec.SecretKeySpec;

/**
 * P3.5 part 2: a reliable, ordered, sealed byte stream over the punched {@link DirectPath} socket, byte-compatible with
 * Sources/LinkCore/DirectStream.swift (docs/P3.5-DIRECT.md, "DirectStream"). Datagram: 0xFE ‖ packet number (u64,
 * never reused) ‖ AES-256-GCM(key, nonce = 4 zero bytes ‖ packet number, aad = first 9 bytes, plain) ‖ tag; plain =
 * kind (1 data, 2 ack, 3 ping, 4 close, 5 close ack) ‖ ackNext (u32) ‖ sack (u64) ‖ window (u16) [‖ segment (u32) ‖ payload ≤ 1,150].
 * Keys HKDF(punch secret, "ferry-direct-data-m2p" / "-p2m"). Selective acks, retransmission (3 later sends acked, a
 * later one acked and this one late, a tail probe, or the timeout), AIMD window (× 0.7 once per loss round, at least 4),
 * the receiver's window, a ping after 15 s without sending, a clean close. Plain java.* only.
 * {@link #socket()} gives the Socket that {@link Link#openDirect} runs the usual handshake over.
 */
final class DirectStream {
    static final byte MAGIC = (byte) 0xFE, DATA = 1, ACK = 2, PING = 3, CLOSE = 4, CLOSE_ACK = 5;
    static final int MAX_PAYLOAD = 1150, MAX_SIZE = 1200, HEADER = 9, PLAIN_HEADER = 15, TAG = 16;
    static final int SEND_CAP = 1 << 20, RCV_CAP = 2048, MAX_INFLIGHT = 1024;
    static final long KEEPALIVE_MS = 15_000, SILENT_MS = 45_000, STUCK_MS = 20_000;
    private long silentMs = SILENT_MS, stuckMs = STUCK_MS;
    /** Test only: shorter dead limits than the defaults above. */
    synchronized void setLimits(long silentMs, long stuckMs) { this.silentMs = silentMs; this.stuckMs = stuckMs; }

    // ------------------------------------------------------------------------------------------------ datagram codec
    static final class Parsed {
        final byte kind; final long pn; final int ackNext; final long sack; final int window, segment; final byte[] payload;
        Parsed(byte kind, long pn, int ackNext, long sack, int window, int segment, byte[] payload) {
            this.kind = kind; this.pn = pn; this.ackNext = ackNext; this.sack = sack; this.window = window; this.segment = segment; this.payload = payload;
        }
    }

    /** {m2p, p2m} data keys. */
    static byte[][] keys(byte[] punchSecret) throws Exception {
        return new byte[][]{LinkCrypto.hkdf(punchSecret, "ferry-direct-data-m2p"), LinkCrypto.hkdf(punchSecret, "ferry-direct-data-p2m")};
    }

    static byte[] seal(byte kind, long pn, int ackNext, long sack, int window, int segment, byte[] payload, int off, int len, SecretKeySpec key) throws Exception {
        boolean data = kind == DATA;
        ByteBuffer plain = ByteBuffer.allocate(PLAIN_HEADER + (data ? 4 + len : 0));
        plain.put(kind).putInt(ackNext).putLong(sack).putShort((short) window);
        if (data) { plain.putInt(segment); plain.put(payload, off, len); }
        byte[] head = ByteBuffer.allocate(HEADER).put(MAGIC).putLong(pn).array();
        Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
        c.init(Cipher.ENCRYPT_MODE, key, new GCMParameterSpec(128, nonce(pn)));
        c.updateAAD(head);
        return LinkCrypto.concat(head, c.doFinal(plain.array()));
    }

    static Parsed open(byte[] d, int n, SecretKeySpec key) {
        if (n < HEADER + PLAIN_HEADER + TAG || n > MAX_SIZE || d[0] != MAGIC) return null;
        long pn = ByteBuffer.wrap(d, 1, 8).getLong();
        byte[] p;
        try {
            Cipher c = Cipher.getInstance("AES/GCM/NoPadding");
            c.init(Cipher.DECRYPT_MODE, key, new GCMParameterSpec(128, nonce(pn)));
            c.updateAAD(d, 0, HEADER);
            p = c.doFinal(d, HEADER, n - HEADER);
        } catch (Exception e) { return null; }
        byte kind = p[0];
        if (kind < DATA || kind > CLOSE_ACK) return null;
        if (kind == DATA ? p.length < PLAIN_HEADER + 4 : p.length != PLAIN_HEADER) return null;
        ByteBuffer b = ByteBuffer.wrap(p, 1, p.length - 1);
        int ackNext = b.getInt(); long sack = b.getLong(); int window = b.getShort() & 0xffff;
        int seg = kind == DATA ? b.getInt() : 0;
        byte[] payload = kind == DATA ? java.util.Arrays.copyOfRange(p, PLAIN_HEADER + 4, p.length) : new byte[0];
        return new Parsed(kind, pn, ackNext, sack, window, seg, payload);
    }

    private static byte[] nonce(long pn) { return ByteBuffer.allocate(12).putInt(0).putLong(pn).array(); }

    // ------------------------------------------------------------------------------------------------ the stream
    /** Test only: drop and delay (reorder) datagrams this side sends. */
    static final class Shim {
        final double drop, delay; final long maxDelayMs, latencyMs; long rng;
        Shim(double drop, double delay, long maxDelayMs, long seed) { this(drop, delay, maxDelayMs, seed, 0); }
        /** {@code latencyMs}: added to every datagram that isn't dropped (a path's one-way delay), before any reordering delay. */
        Shim(double drop, double delay, long maxDelayMs, long seed, long latencyMs) { this.drop = drop; this.delay = delay; this.maxDelayMs = maxDelayMs; this.latencyMs = latencyMs; this.rng = seed == 0 ? 1 : seed; }
        double next() { rng ^= rng << 13; rng ^= rng >>> 7; rng ^= rng << 17; return (rng >>> 11) / (double) (1L << 53); }
    }
    /** sendErrors: datagrams the socket refused (e.g. its buffer full): lost before the path. */
    int sent, retransmits, dropped, received, rejected, maxDatagram, sendErrors;

    private static final class Seg {
        final byte[] data; long lastTx, order; int sends = 1; final long firstTx, firstOrder;
        long deliveredAtSend;                           // segments delivered when this one was sent (delivery rate)
        boolean appLimited;                             // sent with nothing else waiting and room left: the app, not the path, set the pace
        Seg(byte[] d, long t, long o) { data = d; lastTx = t; order = o; firstTx = t; firstOrder = o; }
    }

    final DirectPath path;
    private final SecretKeySpec tx, rx;
    private InetSocketAddress peer;
    private Shim shim;
    private ScheduledExecutorService delayer;
    private String deadWhy;
    private final ChunkQueue unsent = new ChunkQueue(), readBuf = new ChunkQueue();
    private int nextSeg, peerAckNext, peerWindow = 64, rcvNext, ackPending, lastAdvertised = RCV_CAP;
    private final Map<Integer, Seg> inflight = new HashMap<>();
    private long hsRoundEnd;
    private double hsLastMin = Double.MAX_VALUE, hsCurMin = Double.MAX_VALUE;
    private int hsSamples;
    private final java.util.Set<Integer> lost = new java.util.HashSet<>();   // in flight, marked lost, waiting for the window
    private final Map<Integer, byte[]> ooo = new HashMap<>();
    private long order, maxAckedOrder, recoveryOrder, pn, maxPn = -1;
    private double cwnd = 16, ssthresh = MAX_INFLIGHT, srtt = -1, rttvar, rto = 0.5;
    private long lastSent, lastHeard;
    // Loss recovery (RFC 6298 backoff, RFC 8985 RACK-TLP style), as the Mac's DirectTransport: the timeout doubles at
    // most once per timeout period and resets when an ack newly acknowledges data; a tail probe resends the oldest
    // unacked segment when nothing has been acknowledged or sent for a probe timeout.
    private int backoff, probes;
    // Pacing: each window's sends spread over the smoothed round trip (twice the window a round trip in slow start,
    // 1.25 times after), from a bucket of at most 16 segments or 10 ms of sends, as the Mac's.
    private double paceTokens;
    private long paceAt, paceWakeNs;
    static final double PACE_SLOW_START_GAIN = 2.0, PACE_GAIN = 1.25, PACE_BURST = 16, PACE_SPAN = 0.01;
    private long lastBackoffAt, lastProgressAt, lastDataTx;
    static final int MAX_PROBES = 2;
    /** The window after a loss round (CUBIC's 0.7, not half) and its floor, as the Mac's. */
    static final double LOSS_BETA = 0.7, MIN_WINDOW = 4;
    /** The cut for a loss without a queue (the smoothed round trip within max(min RTT / 2, 10 ms) of the minimum). */
    static final double RADIO_LOSS_BETA = 0.9, QUEUE_SIGNAL = 0.01;
    /** The last window cut: the segment that set it off and the window before, to take back if that resend was spurious. */
    private boolean hasUndo;
    private int undoSeg;
    private double undoCwnd, undoSsthresh;
    // Reordering (RFC 8985 6.2), as the Mac's: once a segment sent once is acknowledged after a later send, the time
    // rule waits the lateness seen (used up to srtt, kept up to 0.25 s, halved every 10 s) and the three-later-acks
    // rule stops counting.
    private double minRtt = -1, reoWnd;
    // The delay cap, as the Mac's (12-13 live: Phone Screen over mobile data had a ~0.4 Mbit/s uplink with a deep
    // buffer, and the loss-based window kept that buffer ~1 s full). Once srtt passes twice the minimum, in flight is
    // held to about twice what the path delivers in a minimum round trip (BBR's inflight cap), until srtt is back under
    // 1.5 times: the queue then waits here, where VideoGate drops frames. The minimum expires: with no sample within 1.25
    // times it for 10 s, a probe holds in flight at 4 for an srtt and a minimum (at most 2 s) and takes the least sample.
    private long delivered, rateMaxAt, minRttAt, probeUntil;
    private double rateMax, probeMin = Double.MAX_VALUE;
    private boolean delayCapped;
    static final long RATE_LIFE_MS = 3000, MIN_RTT_LIFE_MS = 10_000;
    static final int PROBE_WINDOW = 4;
    static final double CAP_QUEUE = 0.03, CAP_MIN_RTT = 0.02;
    /** The cap on segments in flight, or 0 for none. */
    private int delayCap() {
        if (probeUntil != 0) return PROBE_WINDOW;
        if (srtt <= 0 || minRtt <= 0 || rateMax <= 0) return 0;
        // A queue: twice the minimum and at least 30 ms over it (jitter alone on a sub-millisecond path read as one).
        if (srtt > 2 * minRtt && srtt - minRtt > CAP_QUEUE) delayCapped = true;
        else if (srtt < 1.5 * minRtt || srtt - minRtt < CAP_QUEUE / 2) delayCapped = false;
        // Never under 1.25 x what the path delivers in the current round trip (12-13 17:31, mobile data: srtt swings
        // 2-5x the minimum with no queue of ours, the cap held 5-12 segments in flight, throughput fell under the
        // measured rate, the next maximum was lower still: 1 Mbit/s down to 0.13). Capped sends can't lower the maximum.
        return delayCapped ? Math.max((int) MIN_WINDOW, (int) Math.ceil(Math.max(2 * rateMax * Math.max(minRtt, CAP_MIN_RTT), 1.25 * rateMax * srtt))) : 0;
    }
    private boolean reorderSeen;
    private long reoDecayAt;
    static final double MAX_REORDER = 0.25;
    static final long REORDER_HALF_LIFE_MS = 10_000;
    private boolean busy = true;
    private final Thread ticker;
    private final Sock sock = new Sock();

    /** {@code role}: this side (DirectPath.ROLE_PHONE in the app). {@code peer}: the address this side won on. */
    DirectStream(DirectPath path, byte[] punchSecret, byte role, InetSocketAddress peer, long rttMs) throws Exception {
        this.path = path;
        byte[][] k = keys(punchSecret);
        tx = new SecretKeySpec(role == DirectPath.ROLE_MAC ? k[0] : k[1], "AES");
        rx = new SecretKeySpec(role == DirectPath.ROLE_MAC ? k[1] : k[0], "AES");
        this.peer = peer;
        if (rttMs > 0) { srtt = rttMs / 1000.0; rttvar = srtt / 2; rto = Math.max(0.2, srtt * 3); }
        lastHeard = lastSent = now();
        lastBackoffAt = lastProgressAt = lastDataTx = paceAt = lastHeard;      // nanoTime's origin is arbitrary: never compare with 0
        path.setOnOther((d, from) -> { if (d.length > 0 && d[0] == MAGIC) { rxAt = now(); handle(d, from); } });
        ticker = new Thread(this::tickLoop, "ferry-direct-stream");
        ticker.setDaemon(true);
        ticker.start();
    }

    synchronized void setShim(Shim s) {
        shim = s;
        if (s != null && delayer == null) delayer = Executors.newSingleThreadScheduledExecutor(r -> { Thread t = new Thread(r, "ferry-direct-delay"); t.setDaemon(true); return t; });
    }

    /** The Socket Link runs over: reads honour setSoTimeout, writes are buffered until flush(), getInetAddress() is null. */
    Socket socket() { return sock; }
    synchronized boolean isDead() { return deadWhy != null; }

    /** How long the oldest byte written has waited to go out (0 when all of it has gone): the queue signal Phone Screen
     *  drops frames on (VideoGate), since write returns at once while the 1 MB buffer has room. As the Mac's queueDelay. */
    synchronized long queueDelayMs() { pruneMarks(); long[] m = marks.peekFirst(); return m == null ? 0 : (now() - m[1]) / 1_000_000; }
    private long handedIn, takenOut;                                  // bytes written; bytes cut into segments
    private final ArrayDeque<long[]> marks = new ArrayDeque<>();      // {handedIn after a write, when}
    private void pruneMarks() { while (!marks.isEmpty() && marks.peekFirst()[0] <= takenOut) marks.pollFirst(); }

    // Diagnostics for the 10 s log, as the Mac's (12-13 live: Phone Screen over mobile data read srtt ~1 s while a file
    // just after read 90 ms). "most in 20 ms": the most segments one 20 ms stretch of acks covered. A slow bottleneck
    // before the peer spaces the acks out at its rate (1–2 per 20 ms at 0.5 Mbit/s) however bursty the sends; acks held
    // late (the path back, or a busy end) still come a frame's burst at a time. "wait": a datagram's longest wait for
    // this stream's lock; "send": the longest socket send.
    private final List<Double> diagAll = new ArrayList<>();
    private long diagWait, diagSend, diagSince = System.nanoTime(), rxAt, diagBurstAt;
    private int diagAcked, diagBurst, diagBurstMax;

    /** One line for the phone's mirror log, then the diagnostics start over: "rtt 12 ms (min 4), window 40, resent 3 of
     *  5120, send errors 0, queue 0 ms; rtt samples 44 ms median (300), acked 30/s, most in 20 ms 13, wait max 1 ms,
     *  send max 0 ms". */
    /** What the path delivered at best lately (BBR's delivery-rate maximum, ~3 s), in bits a second; 0 before a sample. */
    synchronized double deliveredBps() { return rateMax * MAX_PAYLOAD * 8; }

    synchronized String summary() {
        long t = now();
        double span = Math.max((t - diagSince) / 1e9, 0.001);
        String line = String.format(java.util.Locale.US, "rtt %.0f ms (min %.0f), window %.0f, resent %d of %d, send errors %d, queue %d ms; "
                        + "rtt samples %s median (%d), acked %.0f/s, most in 20 ms %d, wait max %d ms, send max %d ms",
                Math.max(srtt, 0) * 1000, Math.max(minRtt, 0) * 1000, cwnd, retransmits, sent, sendErrors, queueDelayMs(),
                median(diagAll), diagAll.size(), diagAcked / span, diagBurstMax, diagWait / 1_000_000, diagSend / 1_000_000);
        diagAll.clear(); diagWait = 0; diagSend = 0; diagAcked = 0; diagBurstMax = 0; diagSince = t;
        return line;
    }
    private static String median(List<Double> v) {
        if (v.isEmpty()) return "-";
        List<Double> c = new ArrayList<>(v); java.util.Collections.sort(c);
        return String.format(java.util.Locale.US, "%.0f ms", c.get(c.size() / 2) * 1000);
    }
    synchronized String deadWhy() { return deadWhy; }

    /** Queues bytes; blocks while the send buffer holds 1 MB or more (back-pressure). */
    void write(byte[] b, int off, int len) throws IOException {
        synchronized (this) {
            while (deadWhy == null && unsent.size() >= SEND_CAP) {
                try { wait(100); } catch (InterruptedException e) { throw new IOException("interrupted"); }
            }
            if (deadWhy != null) throw new SocketException(deadWhy);
            if (closingUntil != 0) throw new SocketException("closed");
            unsent.add(java.util.Arrays.copyOfRange(b, off, off + len));
            handedIn += len; marks.add(new long[]{handedIn, now()});
            fill();
            notifyAll();
        }
    }

    /** Up to len bytes; blocks until some arrive, the stream ends (-1 after the buffer is read) or timeoutMs (0 = none). */
    int read(byte[] b, int off, int len, int timeoutMs) throws IOException {
        synchronized (this) {
            long until = timeoutMs > 0 ? System.nanoTime() + timeoutMs * 1_000_000L : 0;
            while (readBuf.size() == 0) {
                if (deadWhy != null || closingUntil != 0) return -1;
                long left = until == 0 ? 0 : (until - System.nanoTime()) / 1_000_000L;
                if (until != 0 && left <= 0) throw new SocketTimeoutException("direct: read timed out");
                try { wait(until == 0 ? 1000 : Math.max(1, left)); } catch (InterruptedException e) { throw new IOException("interrupted"); }
            }
            int n = readBuf.take(b, off, len);
            if (lastAdvertised < RCV_CAP / 4 && window() >= RCV_CAP / 2) transmit(ACK, 0, null);   // room again: say so
            return n;
        }
    }

    /** Clean close: bytes already written are still delivered (for at most LINGER_MS, as TCP does on close), then
     *  the peer hears a close (three times) and the socket closes. Reads on this side end at once. */
    void close() {
        synchronized (this) {
            if (deadWhy != null || closingUntil != 0) return;
            if (peer != null && (unsent.size() > 0 || !inflight.isEmpty())) {
                closingUntil = now() + LINGER_MS * 1_000_000L; busy = true; notifyAll();
            } else fail("closed", true);
        }
    }
    static final int LINGER_MS = 1500;
    private long closingUntil;

    // ---- sending (all under the lock)
    private void transmit(byte kind, int segment, byte[] payload) {
        byte[] d;
        try {
            d = seal(kind, pn, rcvNext, sackBits(), Math.min(window(), 0xffff), segment, payload == null ? new byte[0] : payload, 0, payload == null ? 0 : payload.length, tx);
        } catch (Exception e) { return; }
        pn++;
        ackPending = 0;
        lastAdvertised = window();
        lastSent = now();
        sent++; maxDatagram = Math.max(maxDatagram, d.length);
        InetSocketAddress to = peer;
        if (to == null) { dropped++; return; }
        if (shim != null) {
            if (shim.next() < shim.drop) { dropped++; return; }
            long ms = shim.latencyMs;
            if (shim.next() < shim.delay) ms += (long) (shim.next() * shim.maxDelayMs);
            if (ms > 0) {
                delayer.schedule(() -> { if (!path.send(d, to)) synchronized (this) { sendErrors++; } }, ms, TimeUnit.MILLISECONDS);
                return;
            }
        }
        long t0 = now();
        if (!path.send(d, to)) sendErrors++;
        diagSend = Math.max(diagSend, now() - t0);
    }

    private void fill() {
        int limit = Math.min((int) cwnd, MAX_INFLIGHT);
        int cap = delayCap();
        if (cap > 0) limit = Math.min(limit, cap);
        // Paced only with more waiting than a window: a file's bursts overflow a queue; a screen frame waited for the
        // bucket (as the Mac's).
        double rate = unsent.size() > (long) cwnd * MAX_PAYLOAD ? paceRate() : 0;
        long tNow = now();
        if (rate > 0) paceTokens = Math.min(paceTokens + rate * (tNow - paceAt) / 1e9, Math.max(PACE_BURST, rate * PACE_SPAN));
        paceAt = tNow;
        boolean paced = false;
        // Segments marked lost go again first, oldest first, as the window has room (RFC 6675's pipe), as the Mac's.
        if (!lost.isEmpty()) {
            List<Integer> l = new ArrayList<>(lost);
            l.sort((x, y) -> Integer.compareUnsigned(x - peerAckNext, y - peerAckNext));
            // The hole at the cumulative ack goes at once, whatever the window (fast retransmit, RFC 5681 3.2): segments
            // past the 64 SACK bits are counted in flight though the peer has them (as the Mac's).
            for (int s : l) {
                if (s != peerAckNext && inflight.size() - lost.size() >= limit) break;
                if (s != peerAckNext && rate > 0 && paceTokens < 1) { paced = true; break; }
                lost.remove(s);
                Seg seg = inflight.get(s);
                if (seg != null) { retransmit(s, seg); if (rate > 0) paceTokens -= 1; }
            }
        }
        while (inflight.size() - lost.size() < limit && unsent.size() > 0 && Integer.compareUnsigned(nextSeg - peerAckNext, peerWindow) < 0) {
            if (rate > 0) { if (paceTokens < 1) { paced = true; break; } paceTokens -= 1; }
            byte[] p = unsent.take(MAX_PAYLOAD);
            takenOut += p.length;
            order++;
            Seg ns = new Seg(p, now(), order);
            ns.deliveredAtSend = delivered;
            ns.appLimited = (unsent.size() == 0 && inflight.size() + 1 - lost.size() < limit)
                    || (cap > 0 && inflight.size() + 1 - lost.size() >= cap);      // held by the delay cap, not the path
            inflight.put(nextSeg, ns);
            lastDataTx = now();
            transmit(DATA, nextSeg, p);
            nextSeg++;
        }
        // Held by the pacing: the tick loop comes back when the bucket has a segment again (at least 1 ms on).
        paceWakeNs = paced ? tNow + Math.max((long) ((1 - paceTokens) / rate * 1e9), 1_000_000L) : 0;
        pruneMarks();
        busy = true;
        notifyAll();
    }

    /** Segments a second the pacing allows; 0 (unpaced) before any round trip is known. */
    private double paceRate() {
        if (srtt <= 0) return 0;
        // Paced by at most twice the path's minimum round trip: on the realme (2026-12-13) Phone Screen over mobile data
        // measured srtt at about 1 s while the path did 90 ms, and pacing by that capped the stream at 0.6 Mbit/s. The
        // window still bounds what is in flight, so a pacing rate above the true one only lets bursts out a little sooner.
        double rtt = minRtt > 0 ? Math.min(srtt, Math.max(2 * minRtt, 0.02)) : srtt;
        return (cwnd < ssthresh ? PACE_SLOW_START_GAIN : PACE_GAIN) * cwnd / rtt;
    }

    private void retransmit(int s, Seg seg) {
        order++;
        seg.order = order; seg.lastTx = now(); seg.sends++; lastDataTx = seg.lastTx;
        retransmits++;
        transmit(DATA, s, seg.data);
    }

    private void lossEvent(int seg, long segOrder) {
        if (segOrder <= recoveryOrder) return;
        hasUndo = true; undoSeg = seg; undoCwnd = cwnd; undoSsthresh = ssthresh;
        // With the round trip near its minimum no queue is building: more likely radio loss than congestion, a gentle
        // cut (as the Mac's).
        double rtt = srtt < 0 ? rto : srtt, base = minRtt < 0 ? rtt : minRtt;
        double beta = rtt - base > Math.max(base / 2, QUEUE_SIGNAL) ? LOSS_BETA : RADIO_LOSS_BETA;
        cwnd = Math.max(cwnd * beta, MIN_WINDOW); ssthresh = cwnd; recoveryOrder = order;
    }

    // ---- receiving
    private synchronized void handle(byte[] d, InetSocketAddress from) {
        diagWait = Math.max(diagWait, now() - rxAt);
        if (deadWhy != null) { afterEnd(d, from); return; }
        Parsed p = open(d, d.length, rx);
        if (p == null) { rejected++; return; }
        received++;
        // The newest authenticated datagram leads. An older packet number is a late or replayed copy: its acks still
        // count, but it neither proves the peer alive (a replayer could hold a dead path open) nor sets the window.
        boolean fresh = maxPn < 0 || Long.compareUnsigned(p.pn, maxPn) > 0;
        if (fresh) { maxPn = p.pn; peer = from; lastHeard = now(); }
        onAck(p, fresh);
        switch (p.kind) {
            case DATA: onData(p.segment, p.payload); break;
            case PING: transmit(ACK, 0, null); break;
            case CLOSE: transmit(CLOSE_ACK, 0, null); fail("direct: closed by the other side", false); return;
            default: break;
        }
        fill();
    }

    private void onAck(Parsed p, boolean fresh) {
        if (Integer.compareUnsigned(p.ackNext - peerAckNext, 0x8000_0000) >= 0) return;     // stale or replayed
        if (p.ackNext != peerAckNext || fresh) peerWindow = p.window;
        int prevAckNext = peerAckNext;
        peerAckNext = p.ackNext;
        long t = now();
        List<Integer> acked = new ArrayList<>();
        boolean sampled = false, acked1 = false;
        long ackedBefore = maxAckedOrder;
        boolean windowUsed = inflight.size() >= cwnd / 2;                // grows only while half of it is in use (RFC 7661)
        for (int s : inflight.keySet()) {
            int rel = s - p.ackNext;
            if (rel < 0) acked.add(s);
            else if (rel >= 1 && rel <= 64 && (p.sack & (1L << (rel - 1))) != 0) acked.add(s);
        }
        for (int s : acked) {
            Seg seg = inflight.remove(s);
            if (seg == null) continue;
            lost.remove(s);
            delivered++;
            // Only a segment the last ack could have reported (within its 64 SACK bits) gives a round trip: one further
            // on may only now be released by a filled hole, its "round trip" carrying the repair time (as the Mac's).
            boolean inReach = Integer.compareUnsigned(s - prevAckNext, 64) <= 0;
            if (seg.sends == 1) {
                acked1 = true;
                double r = (t - seg.lastTx) / 1e9;
                if (inReach) {
                    sample(r); sampled = true;
                    // Delivery rate (BBR's): segments delivered while this one was out, over its round trip.
                    double rs = (delivered - seg.deliveredAtSend) / Math.max(r, 0.001);
                    // A sample from a segment the app sent below the path's pace may raise the maximum but never lower it
                    // (BBR's app-limited rule). 12-13 16:50, Phone Screen over mobile data: the screen's own low rate kept
                    // replacing the maximum every 3 s, the delay cap followed it down, frames queued, the bitrate was cut,
                    // and the next samples were lower still (4 Mbit/s → 0.3 Mbit/s with 0.4% loss).
                    if (rs >= rateMax || (!seg.appLimited && t - rateMaxAt > RATE_LIFE_MS * 1_000_000L)) { rateMax = rs; rateMaxAt = t; }
                    if (diagAll.size() < 5000) diagAll.add(r);    // kept small when no one logs
                    if (cwnd < ssthresh) { hsCurMin = Math.min(hsCurMin, r); hsSamples++; }
                }
                // Acked after a later send: reordered. Only if the last ack could have reported it: one further on was
                // only waiting behind a hole.
                if (seg.order < ackedBefore && inReach) {
                    if (!reorderSeen) { reorderSeen = true; reoDecayAt = t; }
                    reoWnd = Math.min(Math.max(reoWnd, r - Math.max(minRtt, 0)), MAX_REORDER);
                }
            }
            // A resent segment acked sooner than the minimum round trip after the resend (or before any is known) was
            // acked for its first send (RFC 8985 6.2): as the Mac's.
            boolean spurious = seg.sends > 1 && minRtt >= 0 && (t - seg.lastTx) / 1e9 < minRtt;
            if (spurious) {
                // The first send arrived after all: the path was only late. Widen the reordering window a step (a quarter
                // of the min RTT, RFC 8985 6.2) and take back the cut this segment set off (Eifel, F-RTO), as the Mac's.
                reoWnd = Math.min(reoWnd + minRtt / 4, MAX_REORDER);
                if (seg.sends == 2 && inReach) { sample((t - seg.firstTx) / 1e9); sampled = true; }   // acked for its first send: that round trip is known
                if (hasUndo && undoSeg == s) { cwnd = Math.max(cwnd, undoCwnd); ssthresh = Math.max(ssthresh, undoSsthresh); hasUndo = false; }
            }
            boolean forResend = seg.sends == 1 || (minRtt >= 0 && !spurious);
            maxAckedOrder = Math.max(maxAckedOrder, forResend ? seg.order : seg.firstOrder);
            // Slow start grows by at most 50 segments a round trip past 100 (RFC 3742), as the Mac's.
            if (windowUsed) cwnd += cwnd >= ssthresh ? 1 / cwnd : cwnd <= 100 ? 1 : 1.0 / (int) (cwnd / 50);
            cwnd = Math.min(cwnd, MAX_INFLIGHT);
        }
        diagAcked += acked.size();
        if (t - diagBurstAt > 20_000_000L) { diagBurstAt = t; diagBurst = 0; }
        diagBurst += acked.size(); diagBurstMax = Math.max(diagBurstMax, diagBurst);
        if (!acked.isEmpty()) {
            if (sampled || acked1) backoff = 0;        // only for a segment sent once or a valid round trip (RFC 6298 5.7), as the Mac's
            probes = 0; lastProgressAt = t;
            // HyStart++ (RFC 9406, without its conservative phase), as the Mac's.
            if (cwnd < ssthresh && maxAckedOrder >= hsRoundEnd) {
                if (hsSamples >= 8 && hsLastMin < Double.MAX_VALUE && hsCurMin >= hsLastMin + Math.min(Math.max(hsLastMin / 8, 0.004), 0.016)) ssthresh = cwnd;
                hsLastMin = hsCurMin; hsCurMin = Double.MAX_VALUE; hsSamples = 0; hsRoundEnd = order;
            }
            detectLosses(t);
        }
        notifyAll();                                    // writers waiting for room
    }

    /** Lost: three later sends were acknowledged (until the path is seen to reorder), or a later send was and this one
     *  is a round trip and a quarter late, or past the reordering seen. Run on every ack and every tick. */
    private void detectLosses(long t) {
        double rtt = srtt < 0 ? rto : srtt;
        double late = Math.max(rtt * 1.25, Math.max(minRtt, 0) + Math.min(reoWnd, rtt)) + 0.002;   // the window at most srtt (RFC 8985)
        for (Map.Entry<Integer, Seg> e : new ArrayList<>(inflight.entrySet())) {
            Seg seg = e.getValue();
            // Only segments the acks can describe (the hole and the 64 SACK bits after it), as the Mac's.
            if (seg.order < maxAckedOrder && !lost.contains(e.getKey()) && Integer.compareUnsigned(e.getKey() - peerAckNext, 64) <= 0
                    && ((!reorderSeen && seg.order + 3 <= maxAckedOrder) || (t - seg.lastTx) / 1e9 > late)) {
                lossEvent(e.getKey(), seg.order); lost.add(e.getKey());
            }
        }
    }

    /** The retransmit timeout with its backoff (RFC 6298 5.5), at most 3 s. */
    private double rtoNow() { return Math.min(rto * Math.pow(2, backoff), 3); }
    /** The tail probe's timeout: two round trips (RFC 8985 7.2; at least one 10 ms tick), never past the RTO. */
    private double probeTimeout() { return Math.min(Math.max(2 * (srtt < 0 ? rto : srtt), 0.01), rtoNow()); }

    private void sample(double r) {
        long t = now();
        if (probeUntil != 0) probeMin = Math.min(probeMin, r);
        if (minRtt < 0 || r <= minRtt) { minRtt = r; minRttAt = t; }
        else if (r <= minRtt * 1.25) minRttAt = t;                // the minimum still holds
        if (srtt < 0) { srtt = r; rttvar = r / 2; } else { rttvar = 0.75 * rttvar + 0.25 * Math.abs(srtt - r); srtt = 0.875 * srtt + 0.125 * r; }
        rto = Math.min(Math.max(srtt + 4 * rttvar, 0.2), 3);
    }

    private void onData(int s, byte[] payload) {
        int rel = s - rcvNext;
        if (rel < 0) { transmit(ACK, 0, null); return; }               // a duplicate
        if (rel >= RCV_CAP) return;                                     // beyond our window
        if (!ooo.containsKey(s)) ooo.put(s, payload);
        if (rel != 0) { transmit(ACK, 0, null); return; }              // a gap: tell the sender now
        byte[] d;
        while ((d = ooo.remove(rcvNext)) != null) { readBuf.add(d); rcvNext++; }
        ++ackPending;
        transmit(ACK, 0, null);       // at once: a late ack inflates the round trip and slows the sender's window
        notifyAll();                                                    // readers
    }

    private long sackBits() {
        if (ooo.isEmpty()) return 0;
        long b = 0;
        for (int i = 0; i < 64; i++) if (ooo.containsKey(rcvNext + 1 + i)) b |= 1L << i;
        return b;
    }

    private int window() { return Math.max(0, RCV_CAP - ooo.size() - (readBuf.size() + MAX_PAYLOAD - 1) / MAX_PAYLOAD); }

    // ---- timer
    private void tickLoop() {
        synchronized (this) {
            while (deadWhy == null) {
                long ms = busy ? 10 : 1000;
                if (paceWakeNs != 0) ms = Math.max(1, Math.min(ms, (paceWakeNs - now() + 999_999) / 1_000_000));
                try { wait(ms); } catch (InterruptedException e) { return; }
                if (deadWhy == null) tick();
            }
        }
    }

    private void tick() {
        long t = now();
        if (t - lastHeard > silentMs * 1_000_000L) { fail("direct: no answer for " + silentMs / 1000 + " s", false); return; }
        // Checked every tick, not only when a segment's timeout runs out (with the timeout at 3 s that came up to 3 s late).
        for (Seg seg : inflight.values())
            if (t - seg.firstTx > stuckMs * 1_000_000L) { fail("direct: data not acknowledged for " + stuckMs / 1000 + " s", true); return; }
        if (reorderSeen && t - reoDecayAt > REORDER_HALF_LIFE_MS * 1_000_000L) {
            reoDecayAt = t; reoWnd /= 2;
            if (reoWnd < 0.001) { reoWnd = 0; reorderSeen = false; }
        }
        if (probeUntil != 0) {
            if (t - probeUntil >= 0) { if (probeMin < Double.MAX_VALUE) minRtt = probeMin; minRttAt = t; probeUntil = 0; probeMin = Double.MAX_VALUE; }
        } else if (minRtt > 0 && t - minRttAt > MIN_RTT_LIFE_MS * 1_000_000L && !inflight.isEmpty()) {
            probeUntil = t + (long) (Math.min(Math.max(0.2, (srtt > 0 ? srtt : minRtt) + minRtt), 2) * 1e9); probeMin = Double.MAX_VALUE;
            if (probeUntil == 0) probeUntil = 1;
        }
        detectLosses(t);
        // The retransmit timeout: a segment past it marks everything outstanding lost (resent as the window allows, in
        // fill), and the timeout doubles once per period.
        double limit = rtoNow();
        boolean timedOut = false;
        // The timer restarts with every ack that acknowledges data (RFC 6298 5.3): while acks come, the loss rules
        // repair (as the Mac's).
        if ((t - lastProgressAt) / 1e9 > limit) {
            for (Map.Entry<Integer, Seg> e : new ArrayList<>(inflight.entrySet())) {
                Seg seg = e.getValue();
                if (!lost.contains(e.getKey()) && (t - seg.lastTx) / 1e9 > limit) { lossEvent(e.getKey(), seg.order); timedOut = true; break; }
            }
        }
        if (timedOut) {
            // After a timeout everything outstanding counts as lost (RFC 8985 6.3) and the window starts over (RFC 5681),
            // as the Mac's.
            lost.addAll(inflight.keySet());
            cwnd = MIN_WINDOW;
            if ((t - lastBackoffAt) / 1e9 >= limit) { backoff++; lastBackoffAt = t; }
        }
        // Tail probe: nothing acknowledged or sent for a probe timeout: resend the oldest unacknowledged segment (not a
        // loss: no window cut, no backoff).
        if (!timedOut && lost.isEmpty() && peer != null && probes < MAX_PROBES && !inflight.isEmpty()
                && (t - Math.max(lastProgressAt, lastDataTx)) / 1e9 > probeTimeout()) {
            int best = 0; Seg bs = null;
            for (Map.Entry<Integer, Seg> e : inflight.entrySet())
                if (bs == null || Integer.compareUnsigned(e.getKey() - peerAckNext, best - peerAckNext) < 0) { best = e.getKey(); bs = e.getValue(); }
            probes++; retransmit(best, bs);
        }
        if (ackPending > 0) transmit(ACK, 0, null);
        if (t - lastSent > KEEPALIVE_MS * 1_000_000L) transmit(PING, 0, null);
        else if (peerWindow == 0 && unsent.size() > 0 && t - lastSent > 200_000_000L) transmit(PING, 0, null);   // window probe
        fill();
        if (closingUntil != 0 && ((unsent.size() == 0 && inflight.isEmpty()) || t > closingUntil)) { fail("closed", true); return; }
        busy = !inflight.isEmpty() || unsent.size() > 0 || ackPending > 0;
    }

    private void fail(String why, boolean tellPeer) {
        if (deadWhy != null) return;
        if (tellPeer && peer != null) for (int i = 0; i < 3; i++) transmit(CLOSE, 0, null);
        deadWhy = why;
        closeWait = tellPeer && peer != null ? CLOSER : ACKER;
        notifyAll();
        new Thread(() -> {
            // The closer resends every CLOSE_RESEND_MS until the ack; the other side keeps its socket that long to ack.
            for (int i = 0; i < CLOSE_ACK_WAIT_MS / CLOSE_RESEND_MS; i++) {
                try { Thread.sleep(CLOSE_RESEND_MS); } catch (InterruptedException ignored) { }
                synchronized (this) { if (pathClosed) return; if (closeWait == CLOSER) transmit(CLOSE, 0, null); }
            }
            endPath();                    // no ack (an older peer, or gone): give up quietly
        }, "ferry-direct-close").start();
    }

    // Close acknowledgement (twin of the Mac's): the closer resends its close every CLOSE_RESEND_MS until the peer's close
    // ack, for at most CLOSE_ACK_WAIT_MS (an older peer never acks: then it just stops). The other side keeps its socket
    // that long and acks every close it hears, so a close lost three times over still arrives.
    static final long CLOSE_ACK_WAIT_MS = 1500, CLOSE_RESEND_MS = 100;
    private static final int CLOSER = 1, ACKER = 2;
    private int closeWait;
    private boolean pathClosed, closeAcked;

    /** After the end: only close and close-ack datagrams matter. */
    private void afterEnd(byte[] d, InetSocketAddress from) {
        if (pathClosed || closeWait == 0) return;
        Parsed p = open(d, d.length, rx);
        if (p == null) return;
        if (closeWait == CLOSER && p.kind == CLOSE_ACK) { received++; closeAcked = true; endPath(); }
        else if (closeWait == ACKER && p.kind == CLOSE) { peer = from; transmit(CLOSE_ACK, 0, null); }
    }

    private synchronized void endPath() {
        if (pathClosed) return;
        pathClosed = true;
        ScheduledExecutorService dl = delayer;
        new Thread(() -> {
            try { Thread.sleep(50); } catch (InterruptedException ignored) { }   // let delayed test datagrams go first
            if (dl != null) dl.shutdownNow();
            path.close();
        }, "ferry-direct-close-path").start();
    }

    /** Test only: "open", "waiting", "acked" or "gave up" (the closer), "done" (the other side). */
    synchronized String closeState() {
        if (closeWait == 0) return "open";
        if (closeWait == ACKER) return pathClosed ? "done" : "waiting";
        return closeAcked ? "acked" : pathClosed ? "gave up" : "waiting";
    }

    private static long now() { return System.nanoTime(); }

    /** A byte queue of chunks: taking from the front never copies what stays. */
    static final class ChunkQueue {
        private final ArrayDeque<byte[]> q = new ArrayDeque<>();
        private int head, size;
        int size() { return size; }
        void add(byte[] d) { if (d.length > 0) { q.add(d); size += d.length; } }
        int take(byte[] b, int off, int len) {
            int n = 0;
            while (n < len && size > 0) {
                byte[] c = q.peekFirst();
                int k = Math.min(c.length - head, len - n);
                System.arraycopy(c, head, b, off + n, k);
                head += k; n += k; size -= k;
                if (head == c.length) { q.pollFirst(); head = 0; }
            }
            return n;
        }
        byte[] take(int max) { byte[] b = new byte[Math.min(max, size)]; take(b, 0, b.length); return b; }
    }

    /** The Socket face for Link: buffered writes sent on flush(), timed reads, no address (never saved as the Mac's). */
    private final class Sock extends Socket {
        private volatile int soTimeout;
        private final java.io.ByteArrayOutputStream wbuf = new java.io.ByteArrayOutputStream();
        private final InputStream in = new InputStream() {
            @Override public int read() throws IOException { byte[] one = new byte[1]; return read(one, 0, 1) < 0 ? -1 : one[0] & 0xff; }
            @Override public int read(byte[] b, int off, int len) throws IOException { return len == 0 ? 0 : DirectStream.this.read(b, off, len, soTimeout); }
            @Override public int available() { synchronized (DirectStream.this) { return readBuf.size(); } }
        };
        private final OutputStream out = new OutputStream() {
            @Override public void write(int b) { synchronized (wbuf) { wbuf.write(b); } }
            @Override public void write(byte[] b, int off, int len) { synchronized (wbuf) { wbuf.write(b, off, len); } }
            @Override public void flush() throws IOException {
                synchronized (wbuf) {                      // one flush at a time keeps two writers' bytes in order
                    byte[] all = wbuf.toByteArray(); wbuf.reset();
                    if (all.length > 0) DirectStream.this.write(all, 0, all.length);
                }
            }
            @Override public void close() throws IOException { try { flush(); } catch (IOException ignored) { } Sock.this.close(); }
        };
        @Override public InputStream getInputStream() { return in; }
        @Override public OutputStream getOutputStream() { return out; }
        @Override public void setSoTimeout(int ms) { soTimeout = ms; }
        @Override public int getSoTimeout() { return soTimeout; }
        @Override public void setTcpNoDelay(boolean on) { }
        @Override public java.net.InetAddress getInetAddress() { return null; }
        @Override public boolean isConnected() { return !isDead(); }
        @Override public boolean isClosed() { return isDead(); }
        @Override public void close() { DirectStream.this.close(); }
    }
}
