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
    private final Socket sock = new Socket();
    private DataInputStream in;
    private DataOutputStream out;
    private LinkCrypto.FrameCipher tx, rx;
    volatile boolean closed;
    String macId, macName;
    /** Set after a successful pairing: the long-term secret to store. */
    byte[] newSecret;

    /** Connects and runs the handshake. Pair mode when {@code code} is set, resume mode when {@code lt} is set. */
    void open(String host, String phoneId, String phoneName, String code, byte[] lt) throws Exception {
        sock.connect(new InetSocketAddress(host, PORT), 2500);
        sock.setTcpNoDelay(true);
        sock.setSoTimeout(0);
        in = new DataInputStream(sock.getInputStream());
        out = new DataOutputStream(sock.getOutputStream());

        KeyPair eph = LinkCrypto.newEphemeral();
        byte[] ekPhone = LinkCrypto.rawPublic(eph);
        JSONObject hello = new JSONObject()
                .put("v", 1).put("mode", code != null ? "pair" : "resume")
                .put("id", phoneId).put("name", phoneName)
                .put("ek", Base64.encodeToString(code != null ? LinkCrypto.mask(ekPhone, code, "pw-p2m") : ekPhone, Base64.NO_WRAP));
        writeFrame(hello.toString().getBytes(StandardCharsets.UTF_8));

        sock.setSoTimeout(8000);
        JSONObject r = new JSONObject(new String(readFrame(), StandardCharsets.UTF_8));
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
        sock.setSoTimeout(30_000);   // the Mac pings every 10 s; a dead Mac is noticed within 30 s
    }

    /** Reads until the connection ends. */
    void run(Listener l) throws Exception {
        while (!closed) {
            byte[] p = rx.open(readFrame());
            if (p.length == 0) continue;
            if (p[0] == 1) {
                JSONObject m = new JSONObject(new String(p, 1, p.length - 1, StandardCharsets.UTF_8));
                if ("ping".equals(m.optString("t"))) send(new JSONObject().put("t", "pong"));   // lets the Mac see we're here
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

    private byte[] readFrame() throws IOException {
        int n = in.readInt();
        if (n <= 0 || n > (2 << 20)) throw new IOException("bad length " + n);
        byte[] b = new byte[n];
        in.readFully(b);
        return b;
    }

    private void writeFrame(byte[] body) throws IOException {
        out.writeInt(body.length);
        out.write(body);
        out.flush();
    }

    void close() {
        closed = true;
        try { sock.close(); } catch (IOException ignored) { }
    }

    static String hex(byte[] b) { StringBuilder s = new StringBuilder(); for (byte x : Arrays.copyOf(b, 4)) s.append(String.format("%02x", x)); return s.toString(); }
}
