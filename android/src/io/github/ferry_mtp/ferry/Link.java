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
    /** The Mac's port (tests point it elsewhere). */
    int port = PORT;
    private Socket sock;
    private android.os.ParcelFileDescriptor usb;
    private DataInputStream in;
    private DataOutputStream out;
    private java.io.FileOutputStream usbOut;
    /** True when this link runs over the USB cable. */
    boolean overUsb;
    /** True when this link runs through the far-apart relay (P3.4). */
    boolean viaRelay;
    /** True when this link runs over a direct path far apart (P3.5, DirectStream). */
    boolean viaDirect;
    /** The direct stream under this link (null on other links): Phone Screen reads its queue (VideoGate). */
    DirectStream direct;
    /** Phone Screen's frame gate on this link (used over direct only). */
    final VideoGate gate = new VideoGate();
    String kind() { return overUsb ? "usb" : viaRelay ? "relay" : viaDirect ? "direct" : "wifi"; }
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
    /** P3.5: this session's DirectNote keys (send = phone→Mac, receive = Mac→phone), set by the handshake. */
    byte[] noteTx, noteRx;
    /** Device keyring: in resume mode, the other secrets this phone may share with the Mac that answers (tried after lt). */
    Keyring keyring;

    /** Connects and runs the handshake. Pair mode when {@code code} is set, resume mode when {@code lt} is set. */
    void open(String host, String phoneId, String phoneName, String code, byte[] lt) throws Exception {
        sock = new Socket();
        sock.connect(new InetSocketAddress(host, port), 2500);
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

    /**
     * P3.4: the same handshake over the relay (resume mode only; {@link RelaySocket#connect}). The relay socket stands in
     * for the TCP socket, so timeouts and close() work as on Wi-Fi; peer() is null, as on the cable.
     */
    /** How long to wait for the Mac's answer to the hello. Over the relay after a push wake the Mac's room may open
     *  up to 20 s later (the relay holds the hello meanwhile), so that case waits 25 s (12-12: 8 s gave up, 45 s to link). */
    private int helloWaitMs = 8000;

    void openRelay(RelaySocket rs, String phoneId, String phoneName, byte[] lt, int helloWaitMs) throws Exception {
        this.helloWaitMs = helloWaitMs;
        sock = rs;
        viaRelay = true;
        in = new DataInputStream(rs.getInputStream());
        out = new DataOutputStream(rs.getOutputStream());
        handshake(phoneId, phoneName, null, lt);
    }

    /** P3.5: the same handshake over a direct path (resume mode only); peer() is null, as on the relay. */
    void openDirect(DirectStream ds, String phoneId, String phoneName, byte[] lt) throws Exception {
        sock = ds.socket();
        viaDirect = true; direct = ds;
        in = new DataInputStream(sock.getInputStream());
        out = new DataOutputStream(sock.getOutputStream());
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
                // SECURITY fix 4: the real name goes sealed in the auth frame; "nm": 1 asks the Mac to seal its own.
                .put("id", phoneId).put("name", LinkNames.PHONE_PLACEHOLDER).put("nm", 1)
                .put("ek", Base64.encodeToString(code != null ? LinkCrypto.mask(ekPhone, code, "pw-p2m") : ekPhone, Base64.NO_WRAP))
                .toString().getBytes(StandardCharsets.UTF_8);
        byte[] first;
        int skipped = 0;
        // A burst of zero frames (the Mac clearing a stale session) is one reopen: re-send at most every 300 ms. A reopen
        // inside those 300 ms re-sends when they end, from a timer: the cable read has no timeout, so waiting for the
        // next frame there left the Mac waiting for a hello until its own 1.5 s check.
        HelloResend hr = new HelloResend(300, () -> writeFrame(helloBytes));
        // Over the relay the wait for the Mac's answer is a deadline: the relay's pongs restart a plain read timeout.
        if (viaRelay && sock instanceof RelaySocket) ((RelaySocket) sock).waitForDataUntil(System.nanoTime() + helloWaitMs * 1_000_000L);
        try {
        while (true) {
            if (hr.sendIfDue(android.os.SystemClock.elapsedRealtime()) > 8) throw new IOException("the Mac keeps reopening the cable");
            if (sock != null) sock.setSoTimeout(helloWaitMs);
            first = readHandshakeFrame();
            if (first == REOPENED) { hr.reopened(android.os.SystemClock.elapsedRealtime()); continue; }
            // Over the relay, frames the Mac sent on our old session were held for our next socket and come first
            // (12-12: "short frame", 13–20 s to relink, 4 times). They can't be the reply: skip them, at most 1000.
            // The cable too (12-12 18:04, after an update: the new copy read the Mac's old sealed frame as its reply,
            // "JSONException"): there a REOPENED from the Mac still re-sends the hello.
            if ((viaRelay || usb != null) && skipLeftover(first, skipped)) {
                if (skipped++ == 0) FerryInput.log((viaRelay ? "relay" : "usb") + ": skipping a leftover frame before the Mac's reply");
                continue;
            }
            break;
        }
        } finally { hr.stop(); if (viaRelay && sock instanceof RelaySocket) ((RelaySocket) sock).waitForDataUntil(0); }
        JSONObject r = new JSONObject(new String(first, StandardCharsets.UTF_8));
        if (r.has("err")) throw new Exception(r.getString("err"));
        byte[] ekMac = Base64.decode(r.getString("ek"), Base64.DEFAULT);
        if (ekMac.length != 32) throw new Exception("bad Mac key");
        if (code != null) ekMac = LinkCrypto.unmask(ekMac, code, "pw-m2p");
        byte[] dh = LinkCrypto.dh(eph, ekMac);
        byte[] t = LinkCrypto.concat(ekPhone, ekMac);
        byte[] macAuth = Base64.decode(r.getString("auth"), Base64.DEFAULT);
        // Resume: the saved secret first, then any other this phone shares with the Mac that answered (device keyring).
        java.util.List<byte[]> tries = new java.util.ArrayList<>();
        if (code != null) tries.add(LinkCrypto.concat(dh, code.getBytes(StandardCharsets.UTF_8)));
        else {
            if (lt != null && lt.length > 0) tries.add(LinkCrypto.concat(lt, dh));
            if (keyring != null) for (byte[] s : keyring.secretsFor(r.optString("id"))) tries.add(LinkCrypto.concat(s, dh));
        }
        byte[] ikm = null;
        for (byte[] x : tries) if (LinkCrypto.equal(macAuth, LinkCrypto.auth(LinkCrypto.hkdf(x, "auth"), "mac", t))) { ikm = x; break; }
        if (ikm == null) throw new Exception(code != null ? "wrong code" : "Mac failed authentication");
        byte[] kAuth = LinkCrypto.hkdf(ikm, "auth");
        JSONObject m3 = new JSONObject().put("auth", Base64.encodeToString(LinkCrypto.auth(kAuth, "phone", t), Base64.NO_WRAP));
        // A Mac that sealed its name (0.4.146+) reads ours sealed too; an older one would only show it, so it gets none.
        String sealedMac = r.optString("nms", "");
        if (!sealedMac.isEmpty() && phoneName != null && !phoneName.isEmpty())
            m3.put("nms", Base64.encodeToString(LinkNames.seal(phoneName, ikm, t, "name-p2m"), Base64.NO_WRAP));
        writeFrame(m3.toString().getBytes(StandardCharsets.UTF_8));
        tx = new LinkCrypto.FrameCipher(LinkCrypto.hkdf(ikm, "p2m"));
        rx = new LinkCrypto.FrameCipher(LinkCrypto.hkdf(ikm, "m2p"));
        byte[][] nk = DirectNote.keys(ikm); noteRx = nk[0]; noteTx = nk[1];      // P3.5
        if (code != null) newSecret = LinkCrypto.hkdf(ikm, "lt");
        macId = r.getString("id");
        macName = r.optString("name", "Mac");
        if (!sealedMac.isEmpty()) {
            String n = LinkNames.open(Base64.decode(sealedMac, Base64.DEFAULT), ikm, t, "name-m2p");
            if (n != null) macName = n;
        }
        // The Mac pings every 10 s nearby (a dead Mac is noticed within 30 s); through the relay every 5 min, and the
        // relay's own pings (every 25 s) keep that socket reading.
        if (sock != null) sock.setSoTimeout(viaRelay ? 90_000 : 30_000);
    }

    /**
     * Device keyring (docs/LINK-PROTOCOL.md, "Device keyring"): asks the Mac at host to add this phone, no code.
     * onNumber gets the 6-digit number and the Mac's name to show; the Mac's person clicks Add if theirs matches.
     * Returns once added (newSecret, macId, macName set); throws when declined, after 2 minutes, or on a bad answer.
     */
    void join(String host, Keyring kr, java.util.function.BiConsumer<String, String> onNumber) throws Exception {
        sock = new Socket();
        sock.connect(new InetSocketAddress(host, port), 2500);
        sock.setTcpNoDelay(true);
        sock.setSoTimeout(8000);
        in = new DataInputStream(sock.getInputStream());
        out = new DataOutputStream(sock.getOutputStream());
        KeyPair eph = LinkCrypto.newEphemeral();
        byte[] ek = LinkCrypto.rawPublic(eph);
        byte[] hello = new JSONObject().put("v", 1).put("mode", "join").put("id", kr.selfId).put("name", kr.selfName).put("kind", "phone")
                .put("commit", Base64.encodeToString(Keyring.commit(ek, kr.publicKey()), Base64.NO_WRAP)).toString().getBytes(StandardCharsets.UTF_8);
        writeFrame(hello);
        byte[] reply = readFrame();
        JSONObject r = new JSONObject(new String(reply, StandardCharsets.UTF_8));
        if (r.has("err")) throw new Exception(r.getString("err"));
        byte[] ekMac = Base64.decode(r.getString("ek"), Base64.DEFAULT), idkMac = Base64.decode(r.getString("idk"), Base64.DEFAULT);
        if (ekMac.length != 32 || idkMac.length != 32) throw new Exception("bad Mac key");
        // The Mac's key for signed adds (Macs from before signed adds send none). Part of the handshake, so the number covers it.
        byte[] skMac = r.has("sk") ? Base64.decode(r.getString("sk"), Base64.DEFAULT) : new byte[0];
        if (skMac.length != 0 && skMac.length != 32) throw new Exception("bad Mac key");
        byte[] reveal = new JSONObject().put("ek", Base64.encodeToString(ek, Base64.NO_WRAP))
                .put("idk", Base64.encodeToString(kr.publicKey(), Base64.NO_WRAP))
                .put("sk", Base64.encodeToString(kr.signPublicKey(), Base64.NO_WRAP)).toString().getBytes(StandardCharsets.UTF_8);
        writeFrame(reveal);
        byte[][] k = Keyring.joinKeys(LinkCrypto.dh(eph, ekMac), LinkCrypto.concat(hello, reply, reveal));
        tx = new LinkCrypto.FrameCipher(k[0]);
        rx = new LinkCrypto.FrameCipher(k[1]);
        macId = r.getString("id");
        macName = r.optString("name", "Mac");
        onNumber.accept(new String(k[2], StandardCharsets.US_ASCII), macName);
        sock.setSoTimeout(130_000);                     // the Mac gives its person 2 minutes
        Keyring.KList got = null;
        while (true) {
            byte[] p = rx.open(readFrame());
            if (p.length == 0 || p[0] != 1) continue;
            JSONObject m = new JSONObject(new String(p, 1, p.length - 1, StandardCharsets.UTF_8));
            String type = m.optString("t");
            if (type.equals("keyring")) got = Keyring.KList.parse(m.optString("list"));
            else if (type.equals("join_no")) throw new Exception(m.optString("why", "declined"));
            else if (type.equals("join_ok")) {
                // The list must hold both of us with the keys this handshake saw.
                Keyring.Member me = got == null ? null : got.member(kr.selfId), mac = got == null ? null : got.member(macId);
                if (me == null || mac == null || !Arrays.equals(me.key, kr.publicKey()) || !Arrays.equals(mac.key, idkMac)
                        || !Arrays.equals(mac.skey, skMac))
                    throw new Exception("the list from " + macName + " doesn't match");
                kr.merge(got);
                kr.vouch(macId);            // this phone's person compared the number too: the phone signs the Mac's add
                newSecret = kr.homeSecret(macId);
                if (newSecret == null) throw new Exception("no secret for " + macName);
                return;
            }
        }
    }

    /** Reads until the connection ends. */
    void run(Listener l) throws Exception {
        while (!closed) {
            byte[] f = readFrame();
            if (f == REOPENED) throw new IOException("the Mac reopened the cable");
            // Over the relay a plain handshake frame here means the Mac started a new session (its answer to a newer
            // hello, or its refusal): this one is over. Say so instead of a cipher error ("short frame").
            if (viaRelay && looksLikeReply(f)) throw new IOException("the Mac started a new relay session");
            // The Mac's "this session is over" (it got our old session's frames where it waited for a hello): reconnect.
            if (viaRelay && isStale(f)) throw new IOException("the Mac ended this relay session; linking again");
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

    /**
     * Before the handshake: true when frame f cannot be the Mac's answer to our hello (a plain JSON object holding
     * "err", or "ek" and "auth") and fewer than 1000 frames were skipped already. Sealed frames start with a
     * counter nonce (zero bytes), never '{'.
     */
    static boolean skipLeftover(byte[] f, int skippedSoFar) {
        return skippedSoFar < 1000 && !looksLikeReply(f);
    }

    static boolean isStale(byte[] f) {
        return f != null && "{\"stale\":1}".equals(new String(f, StandardCharsets.UTF_8));
    }

    static boolean looksLikeReply(byte[] f) {
        if (f == null || f.length < 2 || f[0] != '{' || f[f.length - 1] != '}') return false;
        String s = new String(f, StandardCharsets.UTF_8);
        return s.contains("\"err\"") || (s.contains("\"ek\"") && s.contains("\"auth\""));
    }

    /**
     * When to (re)send the hello: at once, then after each reopen, at most once per {@code gapMs}. A reopen inside the
     * gap schedules one re-send at its end (more reopens meanwhile join it), so a read that has no timeout can't leave
     * the hello unsent. Sends are counted (the caller gives up after 8). Pure java.* (host-tested in LeftoverFrameTest).
     */
    static final class HelloResend {
        interface Sender { void send() throws IOException; }
        private final long gapMs; private final Sender sender;
        private long sentAt = Long.MIN_VALUE / 2; private boolean pending = true, timerArmed, stopped; private int sends;
        HelloResend(long gapMs, Sender sender) { this.gapMs = gapMs; this.sender = sender; }

        /** Sends if a send is pending and the gap has passed; returns the number of sends so far. */
        synchronized int sendIfDue(long now) throws IOException {
            if (pending && !stopped && now - sentAt >= gapMs) {
                if (sends >= 8) return sends + 1;            // the 9th would be one too many: the caller gives up
                pending = false; sentAt = now; sends++;
                sender.send();
            }
            return sends;
        }

        /** The Mac reopened its end: re-send now if the gap allows (the caller's next sendIfDue), else at its end. */
        synchronized void reopened(long now) {
            pending = true;
            long wait = sentAt + gapMs - now;
            if (wait <= 0 || timerArmed || stopped) return;
            timerArmed = true;
            Thread t = new Thread(() -> {
                try { Thread.sleep(wait); } catch (InterruptedException e) { return; }
                synchronized (this) {
                    timerArmed = false;
                    try { sendIfDue(sentAt + gapMs); } catch (IOException ignored) { }   // a failed write shows up on the read
                }
            }, "ferry-hello-resend");
            t.setDaemon(true); t.start();
        }

        synchronized int sends() { return sends; }
        synchronized void stop() { stopped = true; }
    }

    /**
     * readFrame for the handshake. On the cable an impossible length here is the misaligned tail of the Mac's old
     * session (cut mid-frame): look for the reply's start byte by byte, as the Mac does for our hello, instead of failing.
     */
    private byte[] readHandshakeFrame() throws IOException {
        if (usb == null) return readFrame();
        int n = in.readInt();
        if (n == 0) return REOPENED;
        if (n > 0 && n <= (2 << 20)) { byte[] b = new byte[n]; in.readFully(b); lastRx = android.os.SystemClock.elapsedRealtime(); return b; }
        FerryInput.log("usb: leftover bytes from the Mac's previous session; looking for its reply");
        byte[] b = resyncFrame(in, n, 64 << 10);
        lastRx = android.os.SystemClock.elapsedRealtime();
        return b;
    }

    /**
     * After an impossible length {@code badLen} (its 4 bytes already read): slide forward one byte at a time until a
     * plausible frame start, a length of 8 to 8192 followed by <code>{"</code>, and return that frame's body. Gives up
     * with "bad length" after {@code maxScan} bytes. Pure (host-tested in LeftoverFrameTest).
     */
    static byte[] resyncFrame(DataInputStream in, int badLen, int maxScan) throws IOException {
        byte[] w = ByteBuffer.allocate(6).putInt(badLen).array();
        int have = 4, scanned = 0;
        while (true) {
            while (have < 6) { w[have++] = in.readByte(); }
            int n = ByteBuffer.wrap(w, 0, 4).getInt();
            if (n >= 8 && n <= 8192 && w[4] == '{' && w[5] == '"') {
                byte[] body = new byte[n];
                body[0] = '{'; body[1] = '"';
                in.readFully(body, 2, n - 2);
                return body;
            }
            if (++scanned > maxScan) throw new IOException("bad length " + badLen + " (no frame in " + maxScan + " bytes)");
            System.arraycopy(w, 1, w, 0, 5);
            have = 5;
        }
    }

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
        if (tx == null && viaRelay && sock instanceof RelaySocket) {
            // Handshake frames use relay class 0 (shed last, matching the Mac's sendControl).
            byte[] all = new byte[4 + body.length];
            ByteBuffer.wrap(all).putInt(body.length);
            System.arraycopy(body, 0, all, 4, body.length);
            ((RelaySocket) sock).sendControl(all);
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
