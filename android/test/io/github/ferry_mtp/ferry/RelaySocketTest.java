package io.github.ferry_mtp.ferry;

import java.io.ByteArrayOutputStream;
import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.ServerSocket;
import java.net.Socket;
import java.nio.charset.StandardCharsets;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.atomic.AtomicReference;

/**
 * RelaySocket against a tiny in-process ws:// server (no network beyond 127.0.0.1): handshake headers and token,
 * masked client frames with the class byte, echo, large writes split at 64 KB, a fragmented message with a ping in
 * the middle, reads across message boundaries, the busy close, and a bad Sec-WebSocket-Accept.
 */
public class RelaySocketTest {
    static int checks, bad;
    static void check(boolean ok, String what) { checks++; if (!ok) { bad++; System.out.println("RelaySocketTest FAIL: " + what); } }

    static final byte[] SECRET = new byte[32];
    static { for (int i = 0; i < 32; i++) SECRET[i] = (byte) (i + 1); }

    /** One server frame as received from the client. */
    static final class F { int op; boolean fin, masked; byte[] p; }

    static F readFrame(DataInputStream in) throws IOException {
        F f = new F();
        int b0 = in.readUnsignedByte(), b1 = in.readUnsignedByte();
        f.fin = (b0 & 0x80) != 0; f.op = b0 & 0xf; f.masked = (b1 & 0x80) != 0;
        long n = b1 & 0x7f;
        if (n == 126) n = in.readUnsignedShort(); else if (n == 127) n = in.readLong();
        byte[] m = new byte[4];
        if (f.masked) in.readFully(m);
        f.p = new byte[(int) n];
        in.readFully(f.p);
        if (f.masked) for (int i = 0; i < f.p.length; i++) f.p[i] ^= m[i & 3];
        return f;
    }

    static void sendFrame(OutputStream o, int op, boolean fin, byte[] p) throws IOException {
        ByteArrayOutputStream h = new ByteArrayOutputStream();
        h.write((fin ? 0x80 : 0) | op);
        if (p.length < 126) h.write(p.length);
        else if (p.length < 65536) { h.write(126); h.write(p.length >>> 8); h.write(p.length); }
        else { h.write(127); for (int i = 7; i >= 0; i--) h.write((int) ((long) p.length >>> (8 * i))); }
        h.write(p, 0, p.length);
        o.write(h.toByteArray()); o.flush();
    }

    static byte[] cat(byte c, byte[] p) { byte[] r = new byte[p.length + 1]; r[0] = c; System.arraycopy(p, 0, r, 1, p.length); return r; }
    static byte[] ascii(String s) { return s.getBytes(StandardCharsets.UTF_8); }

    /** Reads the HTTP upgrade request; returns the request line and headers (lower-case names). */
    static Map<String, String> readRequest(DataInputStream in) throws IOException {
        Map<String, String> h = new HashMap<>();
        StringBuilder b = new StringBuilder();
        String first = null;
        while (true) {
            int c = in.read();
            if (c < 0) throw new IOException("eof");
            if (c == '\n') {
                String l = b.toString().replace("\r", ""); b.setLength(0);
                if (l.isEmpty()) break;
                if (first == null) { first = l; h.put("", l); continue; }
                int i = l.indexOf(':');
                h.put(l.substring(0, i).trim().toLowerCase(), l.substring(i + 1).trim());
            } else b.append((char) c);
        }
        return h;
    }

    public static void main(String[] a) throws Exception {
        String room = RelayToken.roomId(SECRET), token = RelayToken.authHeader(SECRET);
        ServerSocket ss = new ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"));
        int port = ss.getLocalPort();
        AtomicReference<Throwable> serverErr = new AtomicReference<>();
        Map<String, Object> seen = new java.util.concurrent.ConcurrentHashMap<>();

        Thread server = new Thread(() -> {
            try (Socket s = ss.accept()) {
                DataInputStream in = new DataInputStream(s.getInputStream());
                OutputStream o = s.getOutputStream();
                Map<String, String> h = readRequest(in);
                seen.put("req", h);
                o.write(ascii("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "
                        + RelaySocket.acceptFor(h.get("sec-websocket-key")) + "\r\n\r\n"));
                o.flush();
                // 1. Echo the client's first message (the link's bytes behind class byte 2).
                F f = readFrame(in);
                seen.put("first", f);
                sendFrame(o, 0x2, true, f.p);
                // 2. A 100 KB write arrives as two messages, each at most 64 KB with the class byte.
                ByteArrayOutputStream big = new ByteArrayOutputStream();
                int msgs = 0, maxLen = 0; boolean classes = true;
                while (big.size() < 100_000) {
                    F g = readFrame(in);
                    msgs++; maxLen = Math.max(maxLen, g.p.length); classes &= g.p[0] == 2 && g.masked && g.op == 0x2;
                    big.write(g.p, 1, g.p.length - 1);
                }
                seen.put("bigMsgs", msgs); seen.put("bigMax", maxLen); seen.put("bigClasses", classes); seen.put("big", big.toByteArray());
                // 3. A fragmented message with a ping between the fragments; then three small messages for one read.
                sendFrame(o, 0x2, false, cat((byte) 2, ascii("hel")));
                sendFrame(o, 0x9, true, ascii("p1"));
                sendFrame(o, 0x0, false, ascii("lo "));
                sendFrame(o, 0x0, true, ascii("world"));
                F pong = readFrame(in);
                seen.put("pong", pong);
                sendFrame(o, 0x1, true, ascii("pong"));          // the relay's text answer to "ping": ignored
                sendFrame(o, 0x2, true, cat((byte) 0, ascii("abc")));
                sendFrame(o, 0x2, true, cat((byte) 2, ascii("defg")));
                sendFrame(o, 0x2, true, cat((byte) 2, ascii("hij")));   // (class 1 is a DirectNote since P3.5, not link bytes)
                // 4. The busy close.
                byte[] reason = ascii(RelaySocket.BUSY);
                byte[] cp = new byte[2 + reason.length];
                cp[0] = (byte) (4429 >> 8); cp[1] = (byte) (4429 & 0xff);
                System.arraycopy(reason, 0, cp, 2, reason.length);
                sendFrame(o, 0x8, true, cp);
                F closeReply = readFrame(in);
                seen.put("closeReply", closeReply);
            } catch (Throwable t) { serverErr.set(t); }
        }, "test-relay");
        server.start();

        RelaySocket rs = RelaySocket.connect("ws://127.0.0.1:" + port + "/", SECRET, "phone", 3000);
        rs.setSoTimeout(5000);
        DataOutputStream out = new DataOutputStream(rs.getOutputStream());
        DataInputStream in = new DataInputStream(rs.getInputStream());

        // 1. echo
        out.writeInt(5); out.write(ascii("hello")); out.flush();
        check(in.readInt() == 5, "echo: length");
        byte[] e = new byte[5]; in.readFully(e);
        check(new String(e, StandardCharsets.UTF_8).equals("hello"), "echo: body");
        @SuppressWarnings("unchecked") Map<String, String> req = (Map<String, String>) seen.get("req");
        check(req.get("").equals("GET /v1/room/" + room + " HTTP/1.1"), "request line: " + req.get(""));
        check(("Bearer " + token).equals(req.get("authorization")), "Authorization header");
        check("phone".equals(req.get("ferry-side")), "Ferry-Side header");
        check("websocket".equalsIgnoreCase(req.get("upgrade")) && "13".equals(req.get("sec-websocket-version")), "upgrade headers");
        F first = (F) seen.get("first");
        check(first.masked && first.op == 0x2 && first.fin && first.p[0] == 2 && first.p.length == 10, "client frame masked, binary, class 2");

        // 2. large write split
        byte[] big = new byte[100_000];
        for (int i = 0; i < big.length; i++) big[i] = (byte) (i * 31);
        out.write(big); out.flush();
        long until = System.currentTimeMillis() + 5000;
        while (!seen.containsKey("big") && System.currentTimeMillis() < until) Thread.sleep(10);
        check(java.util.Arrays.equals(big, (byte[]) seen.get("big")), "100 KB arrives whole");
        check(Integer.valueOf(2).equals(seen.get("bigMsgs")), "100 KB as 2 messages: " + seen.get("bigMsgs"));
        check(((Integer) seen.get("bigMax")) <= RelaySocket.MAX_MESSAGE, "each message ≤ 64 KB: " + seen.get("bigMax"));
        check(Boolean.TRUE.equals(seen.get("bigClasses")), "every message masked with class byte 2");

        // 3. fragmented message, ping answered, reads across message boundaries
        byte[] frag = new byte[11]; in.readFully(frag);
        check(new String(frag, StandardCharsets.UTF_8).equals("hello world"), "fragments reassembled: " + new String(frag, StandardCharsets.UTF_8));
        byte[] ten = new byte[10]; in.readFully(ten);
        check(new String(ten, StandardCharsets.UTF_8).equals("abcdefghij"), "one read across three messages, class bytes stripped");
        F pong = (F) seen.get("pong");
        check(pong != null && pong.op == 0xA && pong.masked && new String(pong.p, StandardCharsets.UTF_8).equals("p1"), "ping answered with a masked pong");

        // 4. busy close
        String why = null;
        try { in.readInt(); } catch (IOException x) { why = x.getMessage(); }
        check(RelaySocket.BUSY.equals(why), "close 4429 reads as the busy reason: " + why);
        server.join(5000);
        F cr = (F) seen.get("closeReply");
        check(cr != null && cr.op == 0x8 && cr.masked, "client answered the close");
        check(rs.isClosed() && rs.getInetAddress() == null, "closed; no address taken for the Mac's");
        check(serverErr.get() == null, "server ran clean: " + serverErr.get());
        ss.close();

        // 5. A server with a wrong Sec-WebSocket-Accept, then one that answers 401: both refused.
        for (String answer : new String[]{"bad-accept", "401"}) {
            ServerSocket s2 = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"));
            Thread t2 = new Thread(() -> {
                try (Socket s = s2.accept()) {
                    readRequest(new DataInputStream(s.getInputStream()));
                    String r = answer.equals("401") ? "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n"
                            : "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: AAAA\r\n\r\n";
                    s.getOutputStream().write(ascii(r)); s.getOutputStream().flush();
                    Thread.sleep(200);
                } catch (Exception ignored) { }
            });
            t2.start();
            String err = null;
            try { RelaySocket.connect("ws://127.0.0.1:" + s2.getLocalPort(), SECRET, "phone", 3000).close(); } catch (IOException x) { err = x.getMessage(); }
            check(err != null && (answer.equals("401") ? err.contains("token") : err.contains("Accept")), answer + " refused: " + err);
            t2.join(3000); s2.close();
        }

        // 6. Only ws:// and wss:// addresses.
        String err = null;
        try { RelaySocket.connect("ftp://127.0.0.1:1", SECRET, "phone", 1000); } catch (IOException x) { err = x.getMessage(); }
        check(err != null && err.contains("wss"), "other schemes refused");

        // 7. Bench 12-14: woken, the phone waits 25 s for the Mac's answer through the relay. The relay answers the
        // phone's keepalive pings (every 25 s) with "pong", and each pong used to restart the socket's read timeout, so
        // a Mac that never answered (asleep, or its socket gone stale on the relay) held the phone in the handshake
        // for ever, and its link loop with it (seen: over 5 minutes). Pongs must not stretch a wait for the Mac's bytes.
        {
            ServerSocket s3 = new ServerSocket(0, 1, InetAddress.getByName("127.0.0.1"));
            Thread t3 = new Thread(() -> {
                try (Socket s = s3.accept()) {
                    DataInputStream rin = new DataInputStream(s.getInputStream());
                    Map<String, String> h = readRequest(rin);
                    s.getOutputStream().write(ascii("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "
                            + RelaySocket.acceptFor(h.get("sec-websocket-key")) + "\r\n\r\n"));
                    while (true) {                       // a relay whose Mac side never answers: pongs only
                        F f = readFrame(rin);
                        if (f.op == 0x1 && new String(f.p, StandardCharsets.UTF_8).equals("ping")) sendFrame(s.getOutputStream(), 0x1, true, ascii("pong"));
                        if (f.op == 0x8) break;
                    }
                } catch (Exception ignored) { }
            });
            t3.setDaemon(true); t3.start();
            long was = RelaySocket.pingMs;
            RelaySocket.pingMs = 200;                    // pongs every 200 ms, well inside the hello wait
            String[] hw = {null};
            long t0 = System.nanoTime();
            Thread opener = new Thread(() -> {
                try (RelaySocket r7 = RelaySocket.connect("ws://127.0.0.1:" + s3.getLocalPort(), SECRET, "phone", 3000)) {
                    r7.setSoTimeout(1500);
                    r7.waitForDataUntil(System.nanoTime() + 1500 * 1_000_000L);     // what Link.handshake sets over the relay
                    int b = r7.getInputStream().read();
                    hw[0] = "read " + b + "?";
                } catch (java.net.SocketTimeoutException x) { hw[0] = "timeout: " + x.getMessage(); }
                catch (Exception x) { hw[0] = String.valueOf(x); }
            });
            opener.setDaemon(true); opener.start(); opener.join(8000);
            long ms = (System.nanoTime() - t0) / 1_000_000;
            RelaySocket.pingMs = was;
            check(hw[0] != null && hw[0].startsWith("timeout") && !opener.isAlive(), "a 1.5 s hello wait ends though the relay keeps answering pings (still waiting after " + ms + " ms)");
            check(hw[0] == null || ms < 4000, "the wait ended in time: " + ms + " ms (" + hw[0] + ")");
            s3.close();
        }

        if (bad > 0) { System.out.println("RelaySocketTest: " + bad + " of " + checks + " failed"); System.exit(1); }
        System.out.println("RelaySocketTest: " + checks + " checks passed");
        System.exit(0);
    }
}
