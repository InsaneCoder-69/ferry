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
 * kind (1 data, 2 ack, 3 ping, 4 close) ‖ ackNext (u32) ‖ sack (u64) ‖ window (u16) [‖ segment (u32) ‖ payload ≤ 1,150].
 * Keys HKDF(punch secret, "ferry-direct-data-m2p" / "-p2m"). Selective acks, retransmission (3 later sends acked, or
 * the timeout), AIMD window, the receiver's window, a ping after 15 s without sending, a clean close. Plain java.* only.
 * {@link #socket()} gives the Socket that {@link Link#openDirect} runs the usual handshake over.
 */
final class DirectStream {
    static final byte MAGIC = (byte) 0xFE, DATA = 1, ACK = 2, PING = 3, CLOSE = 4;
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
        if (kind < DATA || kind > CLOSE) return null;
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
        final double drop, delay; final long maxDelayMs; long rng;
        Shim(double drop, double delay, long maxDelayMs, long seed) { this.drop = drop; this.delay = delay; this.maxDelayMs = maxDelayMs; this.rng = seed == 0 ? 1 : seed; }
        double next() { rng ^= rng << 13; rng ^= rng >>> 7; rng ^= rng << 17; return (rng >>> 11) / (double) (1L << 53); }
    }
    int sent, retransmits, dropped, received, rejected, maxDatagram;

    private static final class Seg {
        final byte[] data; long lastTx, order; int sends = 1; final long firstTx;
        Seg(byte[] d, long t, long o) { data = d; lastTx = t; order = o; firstTx = t; }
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
    private final Map<Integer, byte[]> ooo = new HashMap<>();
    private long order, maxAckedOrder, recoveryOrder, pn, maxPn = -1;
    private double cwnd = 16, ssthresh = MAX_INFLIGHT, srtt = -1, rttvar, rto = 0.5;
    private long lastSent, lastHeard;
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
        path.setOnOther((d, from) -> { if (d.length > 0 && d[0] == MAGIC) handle(d, from); });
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
            if (shim.next() < shim.delay) {
                long ms = (long) (shim.next() * shim.maxDelayMs);
                delayer.schedule(() -> { path.send(d, to); }, ms, TimeUnit.MILLISECONDS);
                return;
            }
        }
        path.send(d, to);
    }

    private void fill() {
        int limit = Math.min((int) cwnd, MAX_INFLIGHT);
        while (inflight.size() < limit && unsent.size() > 0 && Integer.compareUnsigned(nextSeg - peerAckNext, peerWindow) < 0) {
            byte[] p = unsent.take(MAX_PAYLOAD);
            order++;
            inflight.put(nextSeg, new Seg(p, now(), order));
            transmit(DATA, nextSeg, p);
            nextSeg++;
        }
        busy = true;
        notifyAll();
    }

    private void retransmit(int s, Seg seg) {
        order++;
        seg.order = order; seg.lastTx = now(); seg.sends++;
        retransmits++;
        transmit(DATA, s, seg.data);
    }

    private void lossEvent(long segOrder) {
        if (segOrder <= recoveryOrder) return;
        cwnd = Math.max(cwnd / 2, 2); ssthresh = cwnd; recoveryOrder = order;
    }

    // ---- receiving
    private synchronized void handle(byte[] d, InetSocketAddress from) {
        if (deadWhy != null) return;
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
            case CLOSE: fail("direct: closed by the other side", false); return;
            default: break;
        }
        fill();
    }

    private void onAck(Parsed p, boolean fresh) {
        if (Integer.compareUnsigned(p.ackNext - peerAckNext, 0x8000_0000) >= 0) return;     // stale or replayed
        if (p.ackNext != peerAckNext || fresh) peerWindow = p.window;
        peerAckNext = p.ackNext;
        long t = now();
        List<Integer> acked = new ArrayList<>();
        for (int s : inflight.keySet()) {
            int rel = s - p.ackNext;
            if (rel < 0) acked.add(s);
            else if (rel >= 1 && rel <= 64 && (p.sack & (1L << (rel - 1))) != 0) acked.add(s);
        }
        for (int s : acked) {
            Seg seg = inflight.remove(s);
            if (seg == null) continue;
            if (seg.sends == 1) sample((t - seg.lastTx) / 1e9);
            maxAckedOrder = Math.max(maxAckedOrder, seg.order);
            cwnd += cwnd < ssthresh ? 1 : 1 / cwnd;
            cwnd = Math.min(cwnd, MAX_INFLIGHT);
        }
        if (!acked.isEmpty()) {
            for (Map.Entry<Integer, Seg> e : new ArrayList<>(inflight.entrySet()))
                if (e.getValue().order + 3 <= maxAckedOrder) { lossEvent(e.getValue().order); retransmit(e.getKey(), e.getValue()); }
        }
        notifyAll();                                    // writers waiting for room
    }

    private void sample(double r) {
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
                try { wait(busy ? 10 : 1000); } catch (InterruptedException e) { return; }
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
        boolean timedOut = false;
        // Lost: unacked past the timeout, or a later send was acked and this one is a round trip and a quarter late.
        double late = (srtt < 0 ? rto : srtt) * 1.25 + 0.002;
        for (Map.Entry<Integer, Seg> e : new ArrayList<>(inflight.entrySet())) {
            Seg seg = e.getValue();
            double age = (t - seg.lastTx) / 1e9;
            if (age > rto) {
                lossEvent(seg.order); retransmit(e.getKey(), seg); timedOut = true;
            } else if (seg.order < maxAckedOrder && age > late) {
                lossEvent(seg.order); retransmit(e.getKey(), seg);
            }
        }
        if (timedOut) rto = Math.min(rto * 2, 3);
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
        notifyAll();
        ScheduledExecutorService dl = delayer;
        new Thread(() -> {
            try { Thread.sleep(50); } catch (InterruptedException ignored) { }   // let delayed test datagrams go first
            if (dl != null) dl.shutdownNow();
            path.close();
        }, "ferry-direct-close").start();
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
