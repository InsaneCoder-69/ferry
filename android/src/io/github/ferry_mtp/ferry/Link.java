package io.github.ferry_mtp.ferry;

import android.util.Base64;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;
import java.security.KeyPair;
import java.util.Arrays;
import org.json.JSONObject;

/** One authenticated session with the Mac (phone side of docs/LINK-PROTOCOL.md). Blocking; run on a worker thread. */
final class Link {
    interface Listener {
        void onMessage(JSONObject m);
        void onChunk(int fileId, byte[] data, int off, int len);
    }

    static final int PORT = 47130;
    private Socket sock;
    private android.os.ParcelFileDescriptor usb;
    private DataInputStream in;
    private DataOutputStream out;
    private java.io.FileOutputStream usbOut;
    /** True when this link runs over the USB cable. */
    boolean overUsb;
    volatile long lastRx = android.os.SystemClock.elapsedRealtime();
    final long born = android.os.SystemClock.elapsedRealtime();
    /** The Mac's address on a Wi-Fi link, else null. */
    java.net.InetAddress peer() { Socket s = sock; return s == null ? null : s.getInetAddress(); }
    /** The Mac pings this link about every second (a cable link from a Mac that does): silence then means it is dead. */
    volatile boolean fastPings;
    private long lastPing;
    private LinkCrypto.FrameCipher tx, rx;
    volatile boolean closed;
    String macId, macName;
    /** Set after a successful pairing: the long-term secret to store. */
    byte[] newSecret;

    /** Connects and runs the handshake. Pair mode when {@code code} is set, resume mode when {@code lt} is set. */
    void open(String host, String phoneId, String phoneName, String code, byte[] lt) throws Exception {
        sock = new Socket();
        sock.connect(new InetSocketAddress(host, PORT), 2500);
        sock.setTcpNoDelay(true);
        sock.setSoTimeout(0);
        in = new DataInputStream(sock.getInputStream());
        out = new DataOutputStream(sock.getOutputStream());
        handshake(phoneId, phoneName, code, lt);
    }

    /** The same handshake over the USB accessory pipes (resume mode only). */
    void openUsb(android.os.ParcelFileDescriptor pfd, String phoneId, String phoneName, byte[] lt) throws Exception {
        usb = pfd; overUsb = true;
        in = new DataInputStream(new UsbIn(new java.io.FileInputStream(pfd.getFileDescriptor())));
        usbOut = new java.io.FileOutputStream(pfd.getFileDescriptor());
        handshake(phoneId, phoneName, null, lt);
    }

    /** AOA reads must always ask for a whole bulk buffer (a shorter read can lose the rest of a packet). */
    private static final class UsbIn extends java.io.InputStream {
        private final java.io.FileInputStream f; private final byte[] b = new byte[262144]; private int pos, end;
        UsbIn(java.io.FileInputStream f) { this.f = f; }
        private boolean fill() throws IOException { while (pos >= end) { int n = f.read(b, 0, b.length); if (n < 0) return false; pos = 0; end = n; } return true; }
        @Override public int read() throws IOException { return fill() ? (b[pos++] & 0xFF) : -1; }
        @Override public int read(byte[] d, int off, int len) throws IOException {
            if (len == 0) return 0;
            if (!fill()) return -1;
            int n = Math.min(len, end - pos); System.arraycopy(b, pos, d, off, n); pos += n; return n;
        }
    }

    private void handshake(String phoneId, String phoneName, String code, byte[] lt) throws Exception {

        // On the cable the Mac may reopen its end while we wait (it says so with a zero-length frame): its new reader may
        // never have seen our hello, so send the same hello again (same key: an answer to either copy is valid, and the
        // Mac skips a repeated copy) instead of waiting for an answer that can't come.
        KeyPair eph = LinkCrypto.newEphemeral();
        byte[] ekPhone = LinkCrypto.rawPublic(eph);
        byte[] helloBytes = new JSONObject()
                .put("v", 1).put("mode", code != null ? "pair" : "resume")
                .put("id", phoneId).put("name", phoneName)
                .put("ek", Base64.encodeToString(code != null ? LinkCrypto.mask(ekPhone, code, "pw-p2m") : ekPhone, Base64.NO_WRAP))
                .toString().getBytes(StandardCharsets.UTF_8);
        byte[] first;
        int restarts = 0;
        long sentAt = 0;
        while (true) {
            // A burst of zero frames (the Mac clearing a stale session) is one reopen: re-send at most every 300 ms.
            long now = android.os.SystemClock.elapsedRealtime();
            if (now - sentAt >= 300) {
                if (++restarts > 8) throw new IOException("the Mac keeps reopening the cable");
                writeFrame(helloBytes); sentAt = now;
            }
            if (sock != null) sock.setSoTimeout(8000);
            first = readFrame();
            if (first != REOPENED) break;
        }
        JSONObject r = new JSONObject(new String(first, StandardCharsets.UTF_8));
        if (r.has("err")) throw new Exception(r.getString("err"));
        byte[] ekMac = Base64.decode(r.getString("ek"), Base64.DEFAULT);
        if (ekMac.length != 32) throw new Exception("bad Mac key");
        if (code != null) ekMac = LinkCrypto.unmask(ekMac, code, "pw-m2p");
        byte[] dh = LinkCrypto.dh(eph, ekMac);
        byte[] ikm = code != null ? LinkCrypto.concat(dh, code.getBytes(StandardCharsets.UTF_8)) : LinkCrypto.concat(lt, dh);
        byte[] kAuth = LinkCrypto.hkdf(ikm, "auth");
        byte[] t = LinkCrypto.concat(ekPhone, ekMac);
        if (!LinkCrypto.equal(Base64.decode(r.getString("auth"), Base64.DEFAULT), LinkCrypto.auth(kAuth, "mac", t)))
            throw new Exception(code != null ? "wrong code" : "Mac failed authentication");
        writeFrame(new JSONObject().put("auth", Base64.encodeToString(LinkCrypto.auth(kAuth, "phone", t), Base64.NO_WRAP))
                .toString().getBytes(StandardCharsets.UTF_8));
        tx = new LinkCrypto.FrameCipher(LinkCrypto.hkdf(ikm, "p2m"));
        rx = new LinkCrypto.FrameCipher(LinkCrypto.hkdf(ikm, "m2p"));
        if (code != null) newSecret = LinkCrypto.hkdf(ikm, "lt");
        macId = r.getString("id");
        macName = r.optString("name", "Mac");
        if (sock != null) sock.setSoTimeout(30_000);   // the Mac pings every 10 s; a dead Mac is noticed within 30 s
    }

    /** Reads until the connection ends. */
    void run(Listener l) throws Exception {
        while (!closed) {
            byte[] f = readFrame();
            if (f == REOPENED) throw new IOException("the Mac reopened the cable");
            byte[] p = rx.open(f);
            if (p.length == 0) continue;
            if (p[0] == 1) {
                JSONObject m = new JSONObject(new String(p, 1, p.length - 1, StandardCharsets.UTF_8));
                if ("ping".equals(m.optString("t"))) {
                    long now = android.os.SystemClock.elapsedRealtime();
                    if (lastPing != 0 && now - lastPing < 2500) fastPings = true;
                    lastPing = now;
                    // lets the Mac see we're here; "now" (the clock video frames are stamped with) lets it time each frame
                    // "seq" echoes the ping's number so the Mac pairs each pong with its own ping (Macs without it send none)
                    JSONObject pong = new JSONObject().put("t", "pong").put("now", System.nanoTime() / 1000);
                    if (m.has("seq")) pong.put("seq", m.optLong("seq"));
                    send(pong);
                }
                else l.onMessage(m);
            } else if (p[0] == 2 && p.length >= 5) {
                l.onChunk(ByteBuffer.wrap(p, 1, 4).getInt(), p, 5, p.length - 5);
            }
        }
    }

    synchronized void send(JSONObject m) throws Exception {
        byte[] j = m.toString().getBytes(StandardCharsets.UTF_8);
        writeFrame(tx.seal(LinkCrypto.concat(new byte[]{1}, j)));
    }

    synchronized void sendChunk(int id, byte[] data, int len) throws Exception {
        byte[] p = new byte[5 + len];
        p[0] = 2;
        ByteBuffer.wrap(p, 1, 4).putInt(id);
        System.arraycopy(data, 0, p, 5, len);
        writeFrame(tx.seal(p));
    }

    /** Type 0x03: a video frame, `u8 flags ‖ u64 ptsUs ‖ H.264 Annex B`. flags: 1 = stream header (SPS/PPS), 2 = keyframe. */
    synchronized void sendVideo(int flags, long pts, byte[] data) throws Exception {
        byte[] p = new byte[10 + data.length];
        p[0] = 3; p[1] = (byte) flags;
        ByteBuffer.wrap(p, 2, 8).putLong(pts);
        System.arraycopy(data, 0, p, 10, data.length);
        writeFrame(tx.seal(p));
    }

    /** A zero-length frame on the cable: the Mac reopened it (a reader from before must stop; a new one skips it). */
    static final byte[] REOPENED = new byte[0];

    private byte[] readFrame() throws IOException {
        int n = in.readInt();
        if (n == 0 && usb != null) return REOPENED;
        if (n <= 0 || n > (2 << 20)) throw new IOException("bad length " + n);
        byte[] b = new byte[n];
        in.readFully(b);
        lastRx = android.os.SystemClock.elapsedRealtime();
        return b;
    }

    private void writeFrame(byte[] body) throws IOException {
        if (usb != null) {
            // One USB transfer per frame. A transfer that is an exact multiple of the packet size has no short packet
            // to end it, so the Mac's read would wait: such a frame goes out as two transfers.
            byte[] all = new byte[4 + body.length];
            ByteBuffer.wrap(all).putInt(body.length);
            System.arraycopy(body, 0, all, 4, body.length);
            if (all.length % 512 == 0) { usbOut.write(all, 0, all.length - 1); usbOut.write(all, all.length - 1, 1); }
            else usbOut.write(all);
            return;
        }
        out.writeInt(body.length);
        out.write(body);
        out.flush();
    }

    void close() {
        closed = true;
        try { if (sock != null) sock.close(); } catch (IOException ignored) { }
        try { if (usb != null) usb.close(); } catch (IOException ignored) { }
    }

    static String hex(byte[] b) { StringBuilder s = new StringBuilder(); for (byte x : Arrays.copyOf(b, 4)) s.append(String.format("%02x", x)); return s.toString(); }
}
