package io.github.ferry_mtp.ferry;

import java.io.Closeable;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.Inet4Address;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.NetworkInterface;
import java.net.SocketException;
import java.security.SecureRandom;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.function.BiConsumer;
import java.util.zip.CRC32;

/**
 * P3.5 "Direct path before relay", first part (docs/P3.5-DIRECT.md): a STUN Binding client (RFC 5389), candidate
 * gathering and UDP hole punching with authenticated probes, all on ONE UDP socket so the port STUN reports is the port
 * that punches (and, later, carries the link). Byte-for-byte compatible with Sources/LinkCore/DirectPath.swift; the
 * vectors are checked by DirectPathTest and the Mac's ferry-harness. Plain java.* only (the test runs on the build
 * machine's JVM). Never resolves names: addresses are numeric literals only. Addresses are personal data: never log them.
 * Not wired into the link yet.
 */
final class DirectPath implements Closeable {
    static final byte ROLE_MAC = 0, ROLE_PHONE = 1;
    private static final SecureRandom RND = new SecureRandom();

    // ---------------------------------------------------------------------------------------------------------------
    /** RFC 5389 Binding only. */
    static final class Stun {
        private Stun() {}
        static final int COOKIE = 0x2112A442;
        static final String DEFAULT_HOST = "stun.cloudflare.com";
        static final int DEFAULT_PORT = 3478;
        static final int BINDING_REQUEST = 0x0001, BINDING_SUCCESS = 0x0101;
        static final int ATTR_MAPPED = 0x0001, ATTR_XOR_MAPPED = 0x0020, ATTR_FINGERPRINT = 0x8028;
        static final int FINGERPRINT_XOR = 0x5354554E;

        static byte[] newTransactionId() { byte[] t = new byte[12]; RND.nextBytes(t); return t; }

        /** Type 0x0001, length 0, the magic cookie, the 12-byte transaction id. */
        static byte[] bindingRequest(byte[] txid) {
            byte[] d = new byte[20];
            put16(d, 0, BINDING_REQUEST); put32(d, 4, COOKIE);
            System.arraycopy(txid, 0, d, 8, 12);
            return d;
        }

        /** Top two bits 0, a whole header, the magic cookie in place. (Probes start with 0xFD.) */
        static boolean isStun(byte[] d, int len) {
            return len >= 20 && (d[0] & 0xC0) == 0 && get32(d, 4) == COOKIE;
        }

        /**
         * The mapped address of a Binding success response (XOR-MAPPED-ADDRESS, else MAPPED-ADDRESS), or null: another
         * type, another transaction id (when {@code txid} is given), a bad length or padding, or a FINGERPRINT that
         * doesn't match. MESSAGE-INTEGRITY is skipped.
         */
        static InetSocketAddress parseBindingResponse(byte[] d, int n, byte[] txid) {
            if (!isStun(d, n) || get16(d, 0) != BINDING_SUCCESS) return null;
            int len = get16(d, 2);
            if (len % 4 != 0 || 20 + len != n) return null;
            byte[] tx = Arrays.copyOfRange(d, 8, 20);
            if (txid != null && !Arrays.equals(tx, txid)) return null;
            InetSocketAddress xor = null, plain = null;
            int off = 20;
            while (off < n) {
                if (off + 4 > n) return null;
                int type = get16(d, off), alen = get16(d, off + 2), vs = off + 4, ve = vs + alen;
                if (ve > n) return null;
                if (type == ATTR_XOR_MAPPED) {
                    if (xor == null) { xor = address(d, vs, alen, true, tx); if (xor == null) return null; }
                } else if (type == ATTR_MAPPED) {
                    if (plain == null) plain = address(d, vs, alen, false, tx);
                } else if (type == ATTR_FINGERPRINT) {
                    if (alen != 4 || ve != n || get32(d, vs) != (crc32(d, off) ^ FINGERPRINT_XOR)) return null;
                }
                off = vs + ((alen + 3) & ~3);
                if (off > n) return null;
            }
            return xor != null ? xor : plain;
        }

        private static InetSocketAddress address(byte[] d, int vs, int alen, boolean xor, byte[] tx) {
            if (alen < 4) return null;
            int family = d[vs + 1] & 0xff, port = get16(d, vs + 2);
            byte[] a;
            if (family == 1 && alen == 8) a = Arrays.copyOfRange(d, vs + 4, vs + 8);
            else if (family == 2 && alen == 20) a = Arrays.copyOfRange(d, vs + 4, vs + 20);
            else return null;
            if (xor) {
                port ^= COOKIE >>> 16;
                byte[] pad = pad(tx);
                for (int i = 0; i < a.length; i++) a[i] ^= pad[i];
            }
            return socketAddress(a, port);
        }

        private static byte[] pad(byte[] tx) {
            byte[] p = new byte[16];
            put32(p, 0, COOKIE); System.arraycopy(tx, 0, p, 4, 12);
            return p;
        }

        /** What a STUN server answers (XOR-MAPPED-ADDRESS, optional FINGERPRINT): for the tests' stand-in server. */
        static byte[] bindingResponse(byte[] txid, InetSocketAddress mapped, boolean fingerprint) {
            byte[] a = mapped.getAddress().getAddress();
            int alen = 4 + a.length, body = 4 + alen + (fingerprint ? 8 : 0);
            byte[] d = new byte[20 + body];
            put16(d, 0, BINDING_SUCCESS); put16(d, 2, body); put32(d, 4, COOKIE);
            System.arraycopy(txid, 0, d, 8, 12);
            put16(d, 20, ATTR_XOR_MAPPED); put16(d, 22, alen);
            d[25] = (byte) (a.length == 4 ? 1 : 2);
            put16(d, 26, mapped.getPort() ^ (COOKIE >>> 16));
            byte[] pad = pad(txid);
            for (int i = 0; i < a.length; i++) d[28 + i] = (byte) (a[i] ^ pad[i]);
            if (fingerprint) {
                int o = 24 + alen;
                put16(d, o, ATTR_FINGERPRINT); put16(d, o + 2, 4);
                put32(d, o + 4, crc32(d, o) ^ FINGERPRINT_XOR);
            }
            return d;
        }

        static int crc32(byte[] d, int n) { CRC32 c = new CRC32(); c.update(d, 0, n); return (int) c.getValue(); }
    }

    // ---------------------------------------------------------------------------------------------------------------
    /**
     * The punch probe, 52 bytes: 0xFD magic, version 1, kind (1 probe, 2 reply), sender (0 Mac, 1 phone), nonce (16),
     * echo (16: the answered probe's nonce in a reply, zeros in a probe), tag (16: first 16 bytes of
     * HMAC-SHA256(probe key, bytes 0..35)). probe key = HKDF(punch secret, "ferry-direct-probe"); punch secret =
     * HKDF(LT ‖ macNonce ‖ phoneNonce, "ferry-direct-v1"), the link's HKDF (salt "ferrylink-v1").
     */
    static final class Probe {
        private Probe() {}
        static final byte MAGIC = (byte) 0xFD, VERSION = 1, PROBE = 1, REPLY = 2;
        static final int SIZE = 52;

        static final class Parsed {
            final byte kind, from; final byte[] nonce, echo;
            Parsed(byte kind, byte from, byte[] nonce, byte[] echo) { this.kind = kind; this.from = from; this.nonce = nonce; this.echo = echo; }
        }

        static byte[] punchSecret(byte[] pairSecret, byte[] macNonce, byte[] phoneNonce) throws Exception {
            return LinkCrypto.hkdf(LinkCrypto.concat(pairSecret, macNonce, phoneNonce), "ferry-direct-v1");
        }
        static byte[] probeKey(byte[] punchSecret) throws Exception { return LinkCrypto.hkdf(punchSecret, "ferry-direct-probe"); }

        static byte[] encode(byte kind, byte from, byte[] nonce, byte[] echo, byte[] key) throws Exception {
            if (nonce.length != 16 || echo.length != 16) throw new IllegalArgumentException("nonce sizes");
            byte[] d = new byte[SIZE];
            d[0] = MAGIC; d[1] = VERSION; d[2] = kind; d[3] = from;
            System.arraycopy(nonce, 0, d, 4, 16); System.arraycopy(echo, 0, d, 20, 16);
            System.arraycopy(tag(d, key), 0, d, 36, 16);
            return d;
        }

        /** Null unless size, magic, version, kind, sender and tag (constant time) are all right. */
        static Parsed open(byte[] d, int n, byte[] key) {
            if (n != SIZE || d[0] != MAGIC || d[1] != VERSION || (d[2] != PROBE && d[2] != REPLY) || (d[3] != ROLE_MAC && d[3] != ROLE_PHONE)) return null;
            try {
                if (!LinkCrypto.equal(tag(d, key), Arrays.copyOfRange(d, 36, 52))) return null;
            } catch (Exception e) { return null; }
            return new Parsed(d[2], d[3], Arrays.copyOfRange(d, 4, 20), Arrays.copyOfRange(d, 20, 36));
        }

        private static byte[] tag(byte[] d, byte[] key) throws Exception {
            return Arrays.copyOf(LinkCrypto.hmac(key, Arrays.copyOf(d, 36)), 16);
        }
    }

    // ---------------------------------------------------------------------------------------------------------------
    /** One address the peer may reach this side at. Wire: "&lt;kind&gt; &lt;ip&gt; &lt;port&gt;", kind h (host) or s (STUN-mapped). */
    static final class Candidate {
        final char kind; final InetSocketAddress address;
        Candidate(char kind, InetSocketAddress address) { this.kind = kind; this.address = address; }
        String wire() { return kind + " " + ipText(address.getAddress()) + " " + address.getPort(); }
        static Candidate parse(String w) {
            if (w == null || w.length() > 64) return null;
            String[] p = w.split(" ", -1);
            if (p.length != 3 || !(p[0].equals("h") || p[0].equals("s")) || !p[2].matches("[1-9][0-9]{0,4}")) return null;
            int port = Integer.parseInt(p[2]);
            byte[] a = parseIp(p[1]);
            if (port > 65535 || a == null) return null;
            InetSocketAddress s = socketAddress(a, port);
            return s == null ? null : new Candidate(p[0].charAt(0), s);
        }
        @Override public boolean equals(Object o) { return o instanceof Candidate && ((Candidate) o).kind == kind && ((Candidate) o).address.equals(address); }
        @Override public int hashCode() { return address.hashCode() * 31 + kind; }
    }

    /**
     * One side's candidate message: {"v":1,"n":"&lt;32 hex punch nonce&gt;","c":["h 192.0.2.7 50000", …]}; at most
     * MAX candidates. {@link #toMap()} gives the fields for the caller's JSON; {@link #parse} reads them back.
     */
    static final class Candidates {
        static final int MAX = 8;
        final byte[] nonce; final List<Candidate> list;
        Candidates(byte[] nonce, List<Candidate> in) {
            if (nonce.length != 16) throw new IllegalArgumentException("nonce");
            this.nonce = nonce;
            List<Candidate> l = new ArrayList<>(new LinkedHashSet<>(in));
            this.list = Collections.unmodifiableList(l.size() > MAX ? l.subList(0, MAX) : l);
        }
        List<String> wireList() { List<String> w = new ArrayList<>(); for (Candidate c : list) w.add(c.wire()); return w; }
        Map<String, Object> toMap() {
            Map<String, Object> m = new LinkedHashMap<>();
            m.put("v", 1); m.put("n", RelayToken.hex(nonce)); m.put("c", wireList());
            return m;
        }
        List<InetSocketAddress> addresses() { List<InetSocketAddress> a = new ArrayList<>(); for (Candidate c : list) a.add(c.address); return a; }
        /** Bad entries skipped, more than MAX cut. Null without version 1 or a 16-byte hex nonce. */
        static Candidates parse(int version, String nonceHex, List<String> entries) {
            if (version != 1 || nonceHex == null || !nonceHex.matches("[0-9a-fA-F]{32}") || entries == null) return null;
            List<Candidate> l = new ArrayList<>();
            for (int i = 0; i < entries.size() && i < 4 * MAX; i++) { Candidate c = Candidate.parse(entries.get(i)); if (c != null) l.add(c); }
            return new Candidates(LinkCrypto.hex(nonceHex), l);
        }
        @Override public boolean equals(Object o) { return o instanceof Candidates && Arrays.equals(((Candidates) o).nonce, nonce) && ((Candidates) o).list.equals(list); }
        @Override public int hashCode() { return list.hashCode(); }
    }

    /** The winning path: the peer's address and the probe's round trip. */
    static final class Win {
        final InetSocketAddress address; final long rttMs;
        Win(InetSocketAddress address, long rttMs) { this.address = address; this.rttMs = rttMs; }
    }

    // ---------------------------------------------------------------------------------------------------------------
    final byte role;
    private final DatagramSocket sock;
    private final Thread reader;
    private volatile BiConsumer<byte[], InetSocketAddress> onOther;
    // Guarded by this.
    private boolean closed;
    private final Map<String, InetSocketAddress[]> stunWaiting = new HashMap<>();  // txid hex -> {answer} slot
    private final List<byte[]> keys = new ArrayList<>();
    private Punch punching;
    private int rejected;

    private static final class Punch {
        final byte[] key; final List<InetSocketAddress> targets;
        final Map<String, Object[]> sent = new HashMap<>();   // nonce hex -> {address, Long nanos}
        Win win;
        Punch(byte[] key, List<InetSocketAddress> targets) { this.key = key; this.targets = targets; }
    }

    /** Binds one UDP socket on all addresses (dual-stack where the platform has IPv6); port 0 = any free port. */
    DirectPath(byte role, int port) throws SocketException {
        this.role = role;
        sock = new DatagramSocket(null);
        sock.bind(new InetSocketAddress(port));
        try { sock.setReceiveBufferSize(1 << 20); sock.setSendBufferSize(1 << 20); } catch (SocketException ignored) { }   // a DirectStream window
        reader = new Thread(this::readLoop, "ferry-direct");
        reader.setDaemon(true);
        reader.start();
    }

    int localPort() { return sock.getLocalPort(); }
    synchronized int rejected() { return rejected; }
    /** Packets that are neither STUN responses nor probes (STUN requests too): for the framing to come, and tests. */
    void setOnOther(BiConsumer<byte[], InetSocketAddress> f) { onOther = f; }

    @Override public void close() {
        synchronized (this) {
            closed = true;
            punching = null;
            notifyAll();
        }
        sock.close();
    }

    /** One datagram; false when it could not be sent (no route for that family, closed). On an IPv4-only stack an
     *  IPv6 address throws UnsupportedAddressTypeException, a RuntimeException rather than an IOException; it used to
     *  escape and end the caller (a STUN loop, the punching thread), so a phone on an IPv4-only network lost the
     *  direct path. Any failure to send one datagram is now just "not sent". */
    boolean send(byte[] d, InetSocketAddress to) {
        try { sock.send(new DatagramPacket(d, d.length, to)); return true; } catch (IOException | RuntimeException e) { return false; }
    }

    /**
     * Asks {@code server} what address this socket is seen at: sends at 0, 250, 750, 1750 ms… until an answer or
     * {@code timeoutMs}; null on timeout. Blocks.
     */
    InetSocketAddress stun(InetSocketAddress server, long timeoutMs) throws InterruptedException {
        byte[] txid = Stun.newTransactionId(), req = Stun.bindingRequest(txid);
        String k = RelayToken.hex(txid);
        InetSocketAddress[] slot = new InetSocketAddress[1];
        long start = System.nanoTime(), next = 0, gap = 250;
        synchronized (this) {
            if (closed) return null;
            stunWaiting.put(k, slot);
            try {
                while (true) {
                    if (slot[0] != null || closed) return slot[0];
                    long el = (System.nanoTime() - start) / 1_000_000;
                    if (el >= timeoutMs) return null;
                    if (el >= next) { send(req, server); next += gap; gap *= 2; continue; }
                    wait(Math.max(1, Math.min(next, timeoutMs) - el));
                }
            } finally { stunWaiting.remove(k); }
        }
    }

    /**
     * This side's candidates: local addresses (IPv4, global IPv6; up to 4 + 3) on this socket's port, plus the
     * STUN-mapped one first when {@code stunServer} answers in time. A fresh punch nonce. Blocks.
     */
    Candidates gather(InetSocketAddress stunServer, long timeoutMs) throws InterruptedException {
        byte[] nonce = new byte[16]; RND.nextBytes(nonce);
        List<Candidate> host = new ArrayList<>();
        int v4 = 0, v6 = 0;
        for (InetAddress a : localAddresses()) {
            boolean six = a instanceof Inet6Address;
            if (six ? v6++ >= 3 : v4++ >= 4) continue;
            host.add(new Candidate('h', new InetSocketAddress(a, localPort())));
        }
        List<Candidate> all = new ArrayList<>();
        InetSocketAddress m = stunServer == null ? null : stun(stunServer, timeoutMs);
        boolean same = false;
        for (Candidate c : host) same |= c.address.equals(m);
        if (m != null && !same) all.add(new Candidate('s', m));
        all.addAll(host);
        return new Candidates(nonce, all);
    }

    /**
     * The STUN server to ask, from a lookup's results: the first IPv4 address, else the first result (same rule as the
     * Mac's DirectPath.pickStun). Null for an empty list.
     */
    static InetSocketAddress pickStun(List<InetAddress> addrs, int port) {
        if (addrs == null || addrs.isEmpty()) return null;
        InetAddress pick = addrs.get(0);
        for (InetAddress a : addrs) if (a instanceof Inet4Address) { pick = a; break; }
        return socketAddress(pick.getAddress(), port);
    }

    /**
     * Looks the STUN server up (DNS) on a daemon thread and returns {@link #pickStun} of the results, or null after
     * {@code timeoutMs}. Blocks the caller that long at most: never call it on the main thread.
     */
    static InetSocketAddress resolveStun(String host, int port, long timeoutMs) throws InterruptedException {
        final InetSocketAddress[] out = new InetSocketAddress[1];
        Thread t = new Thread(() -> {
            try {
                List<InetAddress> l = new ArrayList<>(Arrays.asList(InetAddress.getAllByName(host)));
                synchronized (out) { out[0] = pickStun(l, port); }
            } catch (Exception ignored) { }
        }, "ferry-stun-lookup");
        t.setDaemon(true);
        t.start();
        t.join(timeoutMs);
        synchronized (out) { return out[0]; }
    }

    /** Up, not loopback; IPv4 except 169.254/16; IPv6 global unicast (2000::/3) only, without scope. Mac awdl/llw skipped. */
    static List<InetAddress> localAddresses() {
        List<InetAddress> out = new ArrayList<>();
        try {
            for (NetworkInterface ni : Collections.list(NetworkInterface.getNetworkInterfaces())) {
                if (!ni.isUp() || ni.isLoopback() || ni.getName().startsWith("awdl") || ni.getName().startsWith("llw")) continue;
                for (InetAddress a : Collections.list(ni.getInetAddresses())) {
                    byte[] b = a.getAddress();
                    if (a instanceof Inet4Address) {
                        int b0 = b[0] & 0xff, b1 = b[1] & 0xff;
                        if (b0 == 127 || b0 == 0 || (b0 == 169 && b1 == 254)) continue;
                    } else if ((b[0] & 0xE0) != 0x20) continue;
                    InetAddress plain = InetAddress.getByAddress(b);
                    if (!out.contains(plain)) out.add(plain);
                }
            }
        } catch (Exception ignored) { }
        return out;
    }

    /**
     * Punches toward every {@code peer} address: a probe to each every {@code everyMs} (the first at once) for up to
     * {@code budgetMs}. The peer's authenticated probes are answered (their source added as a target); the first
     * authenticated reply echoing a probe this side sent to the address it came from wins. Null after the budget or on
     * close. After a win this side keeps answering the peer's probes until close(). Blocks.
     */
    Win punch(List<InetSocketAddress> peer, byte[] punchSecret, long budgetMs, long everyMs) throws Exception {
        byte[] key = Probe.probeKey(punchSecret);
        Punch p;
        synchronized (this) {
            if (closed) return null;
            boolean have = false;
            for (byte[] k : keys) have |= Arrays.equals(k, key);
            if (!have) { keys.add(key); if (keys.size() > 4) keys.remove(0); }
            List<InetSocketAddress> t = new ArrayList<>(new LinkedHashSet<>(peer));
            p = new Punch(key, new ArrayList<>(t.size() > 16 ? t.subList(0, 16) : t));
            punching = p;
            notifyAll();
        }
        long start = System.nanoTime(), next = 0;
        try {
            while (true) {
                List<InetSocketAddress> round;
                synchronized (this) {
                    if (p.win != null || closed || punching != p) return p.win;
                    long el = (System.nanoTime() - start) / 1_000_000;
                    if (el >= budgetMs) return null;
                    if (el < next) { wait(Math.max(1, Math.min(next, budgetMs) - el)); continue; }
                    next += everyMs;
                    round = new ArrayList<>(p.targets);
                }
                for (InetSocketAddress a : round) {
                    byte[] nonce = new byte[16]; RND.nextBytes(nonce);
                    synchronized (this) { p.sent.put(RelayToken.hex(nonce), new Object[]{a, System.nanoTime()}); }
                    send(Probe.encode(Probe.PROBE, role, nonce, new byte[16], key), a);
                }
            }
        } finally {
            synchronized (this) { if (punching == p) punching = null; }
        }
    }

    private void readLoop() {
        byte[] buf = new byte[2048];
        DatagramPacket pkt = new DatagramPacket(buf, buf.length);
        while (true) {
            try {
                pkt.setLength(buf.length);
                sock.receive(pkt);
            } catch (IOException e) {
                if (sock.isClosed()) return;
                try { Thread.sleep(50); } catch (InterruptedException ie) { return; }   // a persistent error: don't spin
                continue;
            }
            InetSocketAddress from = socketAddress(pkt.getAddress().getAddress(), pkt.getPort());
            if (from == null) continue;
            try { handle(Arrays.copyOf(buf, pkt.getLength()), pkt.getLength(), from); } catch (Exception ignored) { }
        }
    }

    private void handle(byte[] d, int n, InetSocketAddress from) throws Exception {
        if (Stun.isStun(d, n) && get16(d, 0) == Stun.BINDING_SUCCESS) {
            synchronized (this) {
                byte[] tx = Arrays.copyOfRange(d, 8, 20);
                InetSocketAddress[] slot = stunWaiting.get(RelayToken.hex(tx));
                if (slot == null) return;
                InetSocketAddress m = Stun.parseBindingResponse(d, n, tx);
                if (m != null) { slot[0] = m; notifyAll(); }
            }
            return;
        }
        if (n == 0 || d[0] != Probe.MAGIC) {
            BiConsumer<byte[], InetSocketAddress> f = onOther;
            if (f != null) f.accept(d, from);
            return;
        }
        byte[] reply = null;
        synchronized (this) {
            Probe.Parsed m = null; byte[] key = null;
            for (byte[] k : keys) { m = Probe.open(d, n, k); if (m != null) { key = k; break; } }
            if (m == null || m.from == role) { rejected++; return; }
            Punch p = punching;
            boolean current = p != null && Arrays.equals(p.key, key);
            if (m.kind == Probe.PROBE) {
                byte[] nonce = new byte[16]; RND.nextBytes(nonce);
                reply = Probe.encode(Probe.REPLY, role, nonce, m.nonce, key);
                if (current && !p.targets.contains(from) && p.targets.size() < 16) p.targets.add(from);
            } else if (current && p.win == null) {
                Object[] s = p.sent.get(RelayToken.hex(m.echo));
                if (s != null && s[0].equals(from)) {
                    p.win = new Win(from, (System.nanoTime() - (Long) s[1]) / 1_000_000);
                    notifyAll();
                }
            }
        }
        if (reply != null) send(reply, from);
    }

    // ---------------------------------------------------------------------------------------------------------------
    /** From raw bytes (never DNS); an IPv4-mapped IPv6 address becomes IPv4 (InetAddress does that itself). */
    static InetSocketAddress socketAddress(byte[] raw, int port) {
        if (port <= 0 || port > 65535) return null;
        try { return new InetSocketAddress(InetAddress.getByAddress(raw), port); } catch (Exception e) { return null; }
    }

    /** IPv4 dotted, or IPv6 in the RFC 5952 form (lowercase, longest run of 2+ zero groups as "::"), like inet_ntop. */
    static String ipText(InetAddress a) {
        byte[] b = a.getAddress();
        if (b.length == 4) return (b[0] & 0xff) + "." + (b[1] & 0xff) + "." + (b[2] & 0xff) + "." + (b[3] & 0xff);
        int[] g = new int[8];
        for (int i = 0; i < 8; i++) g[i] = ((b[2 * i] & 0xff) << 8) | (b[2 * i + 1] & 0xff);
        int best = -1, bestLen = 1;
        for (int i = 0; i < 8; ) {
            if (g[i] != 0) { i++; continue; }
            int j = i; while (j < 8 && g[j] == 0) j++;
            if (j - i > bestLen) { best = i; bestLen = j - i; }
            i = j;
        }
        StringBuilder s = new StringBuilder();
        for (int i = 0; i < 8; i++) {
            if (i == best) { s.append(i == 0 ? "::" : ":"); i += bestLen - 1; continue; }
            s.append(Integer.toHexString(g[i]));
            if (i < 7) s.append(':');
        }
        return s.toString();
    }

    /** A numeric IPv4 or IPv6 literal to 4 or 16 bytes; null for anything else (names, scope ids). Never DNS. */
    static byte[] parseIp(String s) {
        if (s == null || s.isEmpty() || s.length() > 45) return null;
        if (s.indexOf(':') < 0) return parseV4(s);
        if (!s.matches("[0-9A-Fa-f:.]+")) return null;
        byte[] tail = null;
        int dot = s.indexOf('.');
        if (dot >= 0) {                                   // embedded IPv4 at the end, e.g. ::ffff:192.0.2.1
            int c = s.lastIndexOf(':');
            if (c > dot) return null;
            tail = parseV4(s.substring(c + 1));
            if (tail == null) return null;
            s = s.substring(0, c + 1) + "0:0";
        }
        String[] halves = s.split("::", -1);
        if (halves.length > 2) return null;
        List<Integer> head = groups(halves[0]), back = halves.length == 2 ? groups(halves[1]) : new ArrayList<>();
        if (head == null || back == null) return null;
        int missing = 8 - head.size() - back.size();
        if (halves.length == 1 ? missing != 0 : missing < 1) return null;
        byte[] out = new byte[16];
        int i = 0;
        for (int v : head) { out[i++] = (byte) (v >> 8); out[i++] = (byte) v; }
        i += 2 * (halves.length == 2 ? missing : 0);
        for (int v : back) { out[i++] = (byte) (v >> 8); out[i++] = (byte) v; }
        if (tail != null) System.arraycopy(tail, 0, out, 12, 4);
        return out;
    }

    private static List<Integer> groups(String s) {
        List<Integer> g = new ArrayList<>();
        if (s.isEmpty()) return g;
        for (String p : s.split(":", -1)) {
            if (p.isEmpty() || p.length() > 4) return null;
            g.add(Integer.parseInt(p, 16));
        }
        return g;
    }

    private static byte[] parseV4(String s) {
        String[] p = s.split("\\.", -1);
        if (p.length != 4) return null;
        byte[] b = new byte[4];
        for (int i = 0; i < 4; i++) {
            if (!p[i].matches("0|[1-9][0-9]{0,2}")) return null;
            int v = Integer.parseInt(p[i]);
            if (v > 255) return null;
            b[i] = (byte) v;
        }
        return b;
    }

    static int get16(byte[] d, int o) { return ((d[o] & 0xff) << 8) | (d[o + 1] & 0xff); }
    static int get32(byte[] d, int o) { return (get16(d, o) << 16) | get16(d, o + 2); }
    static void put16(byte[] d, int o, int v) { d[o] = (byte) (v >> 8); d[o + 1] = (byte) v; }
    static void put32(byte[] d, int o, int v) { put16(d, o, v >>> 16); put16(d, o + 2, v & 0xffff); }
}
