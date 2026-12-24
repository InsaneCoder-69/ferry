package io.github.ferry_mtp.ferry;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.SocketException;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.Collections;
import java.util.Locale;

/**
 * The phone's side of the relay (P3.4; docs/LINK-PROTOCOL.md, "Relay auth" and "Relay frames and the free tier"):
 * a minimal RFC 6455 WebSocket client to {@code <base>/v1/room/<room id>}, authenticated with the pair's relay token.
 * Its streams carry the link's own bytes, so {@link Link#openRelay} runs the usual handshake over it. Each message
 * sent is one binary WebSocket message: class byte 2 (mailbox) then at most 64 KB − 1 bytes of link data; the class
 * byte of incoming messages is dropped. It extends Socket so Link can hold, time out and close it like a TCP socket;
 * {@link #getInetAddress()} is null, so the relay's address is never taken for the Mac's.
 */
final class RelaySocket extends Socket {
    static final String BUSY = "far apart is busy today; nearby works";
    static final int MAX_MESSAGE = 64 * 1024;
    static final byte CLASS_WAKE = 0;
    static final byte CLASS_MAILBOX = 2;
    /** P3.5: class 1 (address) carries one sealed DirectNote, never link bytes. */
    static final byte CLASS_ADDRESS = 1;
    /** P3.5: a class-1 message from the Mac (a DirectNote), on the link's reader thread: hand it off at once. */
    volatile java.util.function.Consumer<byte[]> onNote;
    /** P3.5: the relay shed a class-1 message ({@code busy:address}): only the direct attempt is lost. */
    volatile Runnable onNoteRefused;
    static final int BUSY_CODE = 4429;
    private static final String GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
    private static final int MAX_INCOMING = 1 << 20;
    /** How often the phone pings the relay (the tests shorten it). */
    static long pingMs = 25_000;

    private final Socket raw;
    private final DataInputStream rin;
    private final OutputStream rout;
    private final SecureRandom rnd = new SecureRandom();
    private final Object writeLock = new Object();
    private volatile boolean closed;
    private final In in = new In();
    private final Out out = new Out();

    /**
     * Connects to the relay at {@code base} (ws:// for tests, wss:// in use; a path prefix is allowed), opens the room
     * for {@code secret} as {@code side} ("phone"), and checks the server's handshake answer. Throws on any refusal.
     */
    static RelaySocket connect(String base, byte[] secret, String side, int timeoutMs) throws Exception {
        java.net.URI u = new java.net.URI(base);
        String scheme = u.getScheme() == null ? "" : u.getScheme().toLowerCase(Locale.ROOT);
        boolean tls = scheme.equals("wss") || scheme.equals("https");
        if (!tls && !scheme.equals("ws") && !scheme.equals("http")) throw new IOException("relay address must be wss://");
        String host = u.getHost();
        int port = u.getPort() > 0 ? u.getPort() : (tls ? 443 : 80);
        String prefix = u.getRawPath() == null ? "" : u.getRawPath().replaceAll("/+$", "");
        String path = prefix + "/v1/room/" + RelayToken.roomId(secret);
        Socket s = new Socket();
        try {
            s.connect(new InetSocketAddress(host, port), timeoutMs);
            s.setTcpNoDelay(true);
            s.setSoTimeout(timeoutMs);
            if (tls) {
                javax.net.ssl.SSLSocket ss = (javax.net.ssl.SSLSocket)
                        ((javax.net.ssl.SSLSocketFactory) javax.net.ssl.SSLSocketFactory.getDefault()).createSocket(s, host, port, true);
                // A bare SSLSocket checks the certificate chain but not the name: ask for the HTTPS name check and SNI.
                javax.net.ssl.SSLParameters p = ss.getSSLParameters();
                p.setEndpointIdentificationAlgorithm("HTTPS");
                p.setServerNames(Collections.singletonList(new javax.net.ssl.SNIHostName(host)));
                ss.setSSLParameters(p);
                ss.startHandshake();
                s = ss;
            }
            String hostHeader = (u.getPort() > 0) ? host + ":" + port : host;
            return new RelaySocket(s, hostHeader, path, RelayToken.authHeader(secret), side);
        } catch (Exception e) {
            try { s.close(); } catch (IOException ignored) { }
            throw e;
        }
    }

    private RelaySocket(Socket raw, String host, String path, String token, String side) throws IOException {
        this.raw = raw;
        this.rin = new DataInputStream(new java.io.BufferedInputStream(raw.getInputStream()));
        this.rout = raw.getOutputStream();
        byte[] k = new byte[16];
        rnd.nextBytes(k);
        String key = Base64.getEncoder().encodeToString(k);
        String req = "GET " + path + " HTTP/1.1\r\n"
                + "Host: " + host + "\r\n"
                + "Upgrade: websocket\r\n"
                + "Connection: Upgrade\r\n"
                + "Sec-WebSocket-Key: " + key + "\r\n"
                + "Sec-WebSocket-Version: 13\r\n"
                + "Authorization: Bearer " + token + "\r\n"
                + "Ferry-Side: " + side + "\r\n\r\n";
        rout.write(req.getBytes(StandardCharsets.US_ASCII));
        rout.flush();
        String status = line();
        String accept = null;
        for (String h; !(h = line()).isEmpty(); ) {
            int c = h.indexOf(':');
            if (c > 0 && h.substring(0, c).trim().equalsIgnoreCase("Sec-WebSocket-Accept")) accept = h.substring(c + 1).trim();
        }
        if (!status.startsWith("HTTP/1.1 101")) {
            String code = status.length() >= 12 ? status.substring(9, 12) : status;
            throw new IOException(code.equals("401") ? "relay refused this pair's token" : "relay answered " + code);
        }
        if (accept == null || !accept.equals(acceptFor(key))) throw new IOException("relay handshake: bad Sec-WebSocket-Accept");
        Thread t = new Thread(this::pinger, "relay-ping");
        t.setDaemon(true);
        t.start();
    }

    static String acceptFor(String key) {
        try {
            byte[] d = MessageDigest.getInstance("SHA-1").digest((key + GUID).getBytes(StandardCharsets.US_ASCII));
            return Base64.getEncoder().encodeToString(d);
        } catch (Exception e) { throw new IllegalStateException(e); }
    }

    private String line() throws IOException {
        StringBuilder b = new StringBuilder();
        for (int c; (c = rin.read()) != -1; ) {
            if (c == '\n') { int n = b.length(); if (n > 0 && b.charAt(n - 1) == '\r') b.setLength(n - 1); return b.toString(); }
            if (b.length() > 8192) throw new IOException("relay handshake: header too long");
            b.append((char) c);
        }
        throw new IOException("relay closed during the handshake");
    }

    /** The relay answers a text "ping" without waking the room; this keeps the connection's NAT mapping alive. */
    private void pinger() {
        while (!closed) {
            try { Thread.sleep(pingMs); } catch (InterruptedException e) { return; }
            if (closed) return;
            try { frame(0x1, "ping".getBytes(StandardCharsets.US_ASCII), 0, 4, true); } catch (IOException e) { return; }
        }
    }

    /** Writes one masked frame (clients must mask). */
    private void frame(int opcode, byte[] p, int off, int len, boolean fin) throws IOException {
        byte[] mask = new byte[4];
        rnd.nextBytes(mask);
        ByteArrayOutputStream h = new ByteArrayOutputStream(14 + len);
        h.write((fin ? 0x80 : 0) | opcode);
        if (len < 126) h.write(0x80 | len);
        else if (len < 65536) { h.write(0x80 | 126); h.write(len >>> 8); h.write(len); }
        else { h.write(0x80 | 127); for (int i = 7; i >= 0; i--) h.write((int) ((long) len >>> (8 * i))); }
        h.write(mask, 0, 4);
        for (int i = 0; i < len; i++) h.write(p[off + i] ^ mask[i & 3]);
        synchronized (writeLock) {
            if (closed && opcode != 0x8) throw new SocketException("relay closed");
            rout.write(h.toByteArray());
            rout.flush();
        }
    }

    /** Reads frames until a whole data message arrives; answers pings; throws on close or a busy answer. */
    private byte[] message() throws IOException {
        ByteArrayOutputStream msg = null;
        while (true) {
            long dl = dataDeadline;
            if (dl != 0) {
                long left = (dl - System.nanoTime()) / 1_000_000;
                if (left <= 0) throw new java.net.SocketTimeoutException("no answer through the relay in time");
                raw.setSoTimeout((int) Math.min(left, soTimeout > 0 ? soTimeout : Integer.MAX_VALUE));
            }
            int b0 = rin.readUnsignedByte(), b1 = rin.readUnsignedByte();
            boolean fin = (b0 & 0x80) != 0, masked = (b1 & 0x80) != 0;
            int op = b0 & 0x0f;
            long n = b1 & 0x7f;
            if (n == 126) n = rin.readUnsignedShort();
            else if (n == 127) n = rin.readLong();
            if (n < 0 || n > MAX_INCOMING) throw new IOException("relay frame too big");
            byte[] m = new byte[4];
            if (masked) rin.readFully(m);
            byte[] p = new byte[(int) n];
            rin.readFully(p);
            if (masked) for (int i = 0; i < p.length; i++) p[i] ^= m[i & 3];
            switch (op) {
                case 0x9: frame(0xA, p, 0, p.length, true); continue;           // ping → pong
                case 0xA: continue;                                              // pong
                case 0x8: {
                    int code = p.length >= 2 ? ((p[0] & 0xff) << 8) | (p[1] & 0xff) : 1005;
                    String why = p.length > 2 ? new String(p, 2, p.length - 2, StandardCharsets.UTF_8) : "";
                    try { frame(0x8, p, 0, Math.min(p.length, 2), true); } catch (IOException ignored) { }
                    closeQuietly();
                    throw new IOException(code == BUSY_CODE || BUSY.equals(why) ? BUSY : "relay closed (" + code + (why.isEmpty() ? "" : ": " + why) + ")");
                }
                case 0x1: {                                                      // text: "pong" or "busy:<class>"
                    String t = new String(p, StandardCharsets.UTF_8);
                    if (t.equals("busy:address")) { Runnable r = onNoteRefused; if (r != null) r.run(); continue; }   // P3.5
                    if (t.startsWith("busy:")) { closeQuietly(); throw new IOException(BUSY); }
                    continue;
                }
                case 0x2: case 0x0: {
                    if (op == 0x2) msg = new ByteArrayOutputStream();
                    if (msg == null) throw new IOException("relay: continuation without a start");
                    msg.write(p, 0, p.length);
                    if (msg.size() > MAX_INCOMING) throw new IOException("relay message too big");
                    if (!fin) continue;
                    byte[] all = msg.toByteArray();
                    if (all.length < 1) throw new IOException("relay message without a class byte");
                    if (all[0] == CLASS_ADDRESS) {                                // P3.5: a note, not link bytes
                        java.util.function.Consumer<byte[]> f = onNote;
                        if (f != null) f.accept(java.util.Arrays.copyOfRange(all, 1, all.length));
                        msg = null;
                        continue;
                    }
                    return java.util.Arrays.copyOfRange(all, 1, all.length);
                }
                default: throw new IOException("relay: unknown opcode " + op);
            }
        }
    }

    private final class In extends InputStream {
        private byte[] cur = new byte[0];
        private int pos;
        @Override public int read() throws IOException {
            byte[] one = new byte[1];
            return read(one, 0, 1) < 0 ? -1 : one[0] & 0xff;
        }
        @Override public int read(byte[] b, int off, int len) throws IOException {
            if (len == 0) return 0;
            while (pos >= cur.length) {
                if (closed) return -1;
                cur = message(); pos = 0;
            }
            int n = Math.min(len, cur.length - pos);
            System.arraycopy(cur, pos, b, off, n);
            pos += n;
            return n;
        }
        @Override public int available() { return cur.length - pos; }
    }

    /** Collects the link's bytes; flush() sends them as messages of at most MAX_MESSAGE bytes with the class byte. */
    private final class Out extends OutputStream {
        private final ByteArrayOutputStream buf = new ByteArrayOutputStream();
        @Override public void write(int b) { synchronized (buf) { buf.write(b); } }
        @Override public void write(byte[] b, int off, int len) { synchronized (buf) { buf.write(b, off, len); } }
        // Whole flush under one lock: two writer threads must not reorder bytes (review 12-11 #5).
        @Override public synchronized void flush() throws IOException { flush(CLASS_MAILBOX); }
        private synchronized void flush(byte msgClass) throws IOException {
            byte[] all;
            synchronized (buf) { all = buf.toByteArray(); buf.reset(); }
            for (int off = 0; off < all.length; ) {
                int n = Math.min(MAX_MESSAGE - 1, all.length - off);
                byte[] m = new byte[n + 1];
                m[0] = msgClass;
                System.arraycopy(all, off, m, 1, n);
                frame(0x2, m, 0, m.length, true);
                off += n;
            }
        }
        @Override public void close() throws IOException { RelaySocket.this.close(); }
    }

    /** Control/handshake bytes sent as class 0 (shed last on the relay, matching the Mac). */
    void sendControl(byte[] data) throws IOException {
        synchronized (out) {
            out.write(data, 0, data.length);
            out.flush(CLASS_WAKE);
        }
    }

    /** P3.5: one class-1 message carrying a sealed DirectNote (outside the link's byte stream). */
    void sendNote(byte[] note) throws IOException {
        if (note.length >= MAX_MESSAGE) throw new IOException("note too big");
        byte[] m = new byte[note.length + 1];
        m[0] = CLASS_ADDRESS;
        System.arraycopy(note, 0, m, 1, note.length);
        frame(0x2, m, 0, m.length, true);
    }

    @Override public InputStream getInputStream() { return in; }
    @Override public OutputStream getOutputStream() { return out; }
    @Override public void setSoTimeout(int ms) throws SocketException { soTimeout = ms; raw.setSoTimeout(ms); }
    private volatile int soTimeout;

    /**
     * Bench 12-14: a wait for the Mac's bytes that the relay's pongs can't stretch. The read timeout alone restarts with
     * every frame, and the relay answers our keepalive ping every {@link #pingMs}, so a 25 s wait for a Mac that never
     * answered went on for ever. Until {@code nanoDeadline} (System.nanoTime; 0 = off) a read gives up at that time.
     */
    void waitForDataUntil(long nanoDeadline) {
        dataDeadline = nanoDeadline;
        if (nanoDeadline == 0) { try { raw.setSoTimeout(soTimeout); } catch (SocketException ignored) { } }
    }
    private volatile long dataDeadline;
    @Override public int getSoTimeout() throws SocketException { return raw.getSoTimeout(); }
    @Override public void setTcpNoDelay(boolean on) throws SocketException { raw.setTcpNoDelay(on); }
    /** Null: the relay's address must never be taken for the Mac's (LinkService compares wake senders with it). */
    @Override public java.net.InetAddress getInetAddress() { return null; }
    @Override public boolean isConnected() { return raw.isConnected(); }
    @Override public boolean isClosed() { return closed; }

    @Override public void close() throws IOException {
        if (closed) return;
        // Mark closed immediately so readers/pinger stop; sending the close frame catches RuntimeException too
        // (e.g. NetworkOnMainThreadException if close() is ever reached from Android's main thread) and still closes raw.
        closed = true;
        try {
            frame(0x8, new byte[]{0x03, (byte) 0xe8}, 0, 2, true); // 1000
        } catch (IOException | RuntimeException ignored) {
            Thread t = new Thread(() -> {
                try {
                    byte[] mask = new byte[4];
                    rnd.nextBytes(mask);
                    byte[] p = new byte[]{0x03, (byte) 0xe8};
                    byte[] h = new byte[]{ (byte) 0x88, (byte) 0x82, mask[0], mask[1], mask[2], mask[3],
                            (byte) (p[0] ^ mask[0]), (byte) (p[1] ^ mask[1]) };
                    synchronized (writeLock) { rout.write(h); rout.flush(); }
                } catch (IOException | RuntimeException ignored2) { }
                closeQuietly();
            }, "relay-close");
            t.setDaemon(true);
            t.start();
            return;
        }
        closeQuietly();
    }

    private void closeQuietly() {
        closed = true;
        try { raw.close(); } catch (IOException ignored) { }
        try { super.close(); } catch (IOException ignored) { }
    }
}
