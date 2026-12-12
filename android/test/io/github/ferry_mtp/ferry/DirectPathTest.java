package io.github.ferry_mtp.ferry;

import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Collections;
import java.util.List;
import java.util.concurrent.atomic.AtomicReference;

/**
 * P3.5: same vectors as directPathTests() in Sources/ferry-harness/DirectPathTests.swift (RFC 5769 responses; probe and
 * stand-in STUN vectors computed independently with Python), plus a loopback punch between two phones' worth of
 * DirectPath (127.0.0.1 and ::1 only: no network).
 */
public class DirectPathTest {
    static int n, bad;
    static void check(boolean ok, String what) { n++; if (!ok) { bad++; System.out.println("DirectPathTest FAIL " + what); } }
    static byte[] h(String s) { return LinkCrypto.hex(s.replace(" ", "")); }
    static String hx(byte[] b) { return RelayToken.hex(b); }
    static byte[] seq(int from, int count) { byte[] b = new byte[count]; for (int i = 0; i < count; i++) b[i] = (byte) (from + i); return b; }
    static InetSocketAddress at(String ip, int port) { return DirectPath.socketAddress(DirectPath.parseIp(ip), port); }

    public static void main(String[] a) throws Exception {
        // --- STUN codec -------------------------------------------------------------------------------------------
        byte[] rfc4 = h("0101003c2112a442b7e7a701bc34d686fa87dfae8022000b7465737420766563746f7220002000080001a147e112a643000800142b91f599fd9e90c38c7489f92af9ba53f06be7d780280004c07d4c96");
        byte[] rfc6 = h("010100482112a442b7e7a701bc34d686fa87dfae8022000b7465737420766563746f7220002000140002a1470113a9faa5d3f179bc25f4b5bed2b9d900080014a382954e4be67bf11784c97c8292c275bfe3ed4180280004c8fb0b4c");
        byte[] rfcTx = h("b7e7a701bc34d686fa87dfae"), tx = seq(1, 12);
        check(hx(DirectPath.Stun.bindingRequest(tx)).equals("000100002112a4420102030405060708090a0b0c"), "binding request bytes");
        check(at("192.0.2.1", 32853).equals(DirectPath.Stun.parseBindingResponse(rfc4, rfc4.length, null)), "RFC 5769 IPv4 response");
        check(DirectPath.Stun.parseBindingResponse(rfc4, rfc4.length, rfcTx) != null, "matching transaction id");
        check(DirectPath.Stun.parseBindingResponse(rfc4, rfc4.length, tx) == null, "other transaction id refused");
        InetSocketAddress v6 = DirectPath.Stun.parseBindingResponse(rfc6, rfc6.length, null);
        check(at("2001:db8:1234:5678:11:2233:4455:6677", 32853).equals(v6), "RFC 5769 IPv6 response");
        check(v6 != null && DirectPath.ipText(v6.getAddress()).equals("2001:db8:1234:5678:11:2233:4455:6677"), "IPv6 text form");
        byte[] t = rfc4.clone(); t[t.length - 1] ^= 1;
        check(DirectPath.Stun.parseBindingResponse(t, t.length, null) == null, "wrong FINGERPRINT refused");
        t = rfc4.clone(); t[44] ^= 1;
        check(DirectPath.Stun.parseBindingResponse(t, t.length, null) == null, "tampered address refused");
        check(DirectPath.Stun.parseBindingResponse(rfc4, 40, null) == null, "truncated refused");
        check(DirectPath.Stun.parseBindingResponse(new byte[20], 20, null) == null && DirectPath.Stun.parseBindingResponse(new byte[0], 0, null) == null, "zeros and empty refused");
        byte[] req = DirectPath.Stun.bindingRequest(tx);
        check(DirectPath.Stun.parseBindingResponse(req, req.length, null) == null, "a request is not a response");
        t = rfc4.clone(); t[3] = 0x40;
        check(DirectPath.Stun.parseBindingResponse(t, t.length, null) == null, "length past the end refused");
        t = DirectPath.Stun.bindingResponse(tx, at("192.0.2.1", 32853), false); t[23] = 9;
        check(DirectPath.Stun.parseBindingResponse(t, t.length, null) == null, "attribute past the end refused");
        byte[] r4 = DirectPath.Stun.bindingResponse(tx, at("192.0.2.1", 32853), true);
        check(hx(r4).equals("010100142112a4420102030405060708090a0b0c002000080001a147e112a643802800045089d898"), "stand-in IPv4 response bytes");
        byte[] r6 = DirectPath.Stun.bindingResponse(tx, at("2001:db8::1", 50000), true);
        check(hx(r6).equals("010100202112a4420102030405060708090a0b0c002000140002e2420113a9fa0102030405060708090a0b0d80280004027c60b0"), "stand-in IPv6 response bytes");
        check(at("2001:db8::1", 50000).equals(DirectPath.Stun.parseBindingResponse(r6, r6.length, tx)), "IPv6 round trip");
        byte[] plain = h("0101000c2112a442 0102030405060708090a0b0c 00010008 00011f90 c0000207");
        check(at("192.0.2.7", 8080).equals(DirectPath.Stun.parseBindingResponse(plain, plain.length, null)), "MAPPED-ADDRESS fallback");

        // --- probes -----------------------------------------------------------------------------------------------
        byte[] lt = seq(1, 32), nMac = seq(0xa0, 16), nPhone = seq(0xb0, 16);
        byte[] ps = DirectPath.Probe.punchSecret(lt, nMac, nPhone), pk = DirectPath.Probe.probeKey(ps);
        check(hx(ps).equals("22e1ec0d95ed6554943b97260ccd56749ffebc8c3d7e7e68f49d31fbde1c2fde"), "punch secret");
        check(hx(pk).equals("9e36385c4c6e65b3367f632ea97f80567e78d6188e80e30a075b96c45097d4b8"), "probe key");
        byte[] n1 = seq(0xc0, 16), n2 = seq(0xd0, 16);
        byte[] probe = DirectPath.Probe.encode(DirectPath.Probe.PROBE, DirectPath.ROLE_MAC, n1, new byte[16], pk);
        check(hx(probe).equals("fd010100c0c1c2c3c4c5c6c7c8c9cacbcccdcecf00000000000000000000000000000000042ab3d876f28cea8f739262604cb0bc"), "probe bytes");
        byte[] reply = DirectPath.Probe.encode(DirectPath.Probe.REPLY, DirectPath.ROLE_PHONE, n2, n1, pk);
        check(hx(reply).equals("fd010201d0d1d2d3d4d5d6d7d8d9dadbdcdddedfc0c1c2c3c4c5c6c7c8c9cacbcccdcecf626bad802ed9ba2bc1d25b9ef9008c41"), "reply bytes");
        DirectPath.Probe.Parsed pr = DirectPath.Probe.open(reply, reply.length, pk);
        check(pr != null && pr.kind == DirectPath.Probe.REPLY && pr.from == DirectPath.ROLE_PHONE && Arrays.equals(pr.nonce, n2) && Arrays.equals(pr.echo, n1), "reply opens");
        check(DirectPath.Probe.open(probe, probe.length, DirectPath.Probe.probeKey(new byte[32])) == null, "wrong key refused");
        t = probe.clone(); t[5] ^= 1;
        check(DirectPath.Probe.open(t, t.length, pk) == null, "tampered nonce refused");
        t = probe.clone(); t[3] = 1;
        check(DirectPath.Probe.open(t, t.length, pk) == null, "changed sender refused");
        check(DirectPath.Probe.open(probe, 51, pk) == null && DirectPath.Probe.open(Arrays.copyOf(probe, 53), 53, pk) == null, "wrong size refused");
        check(!DirectPath.Stun.isStun(probe, probe.length), "a probe never looks like STUN");
        check(!Arrays.equals(DirectPath.Probe.punchSecret(lt, nPhone, nMac), ps), "nonce order matters");

        // --- candidates (same fixed list as the Mac) ----------------------------------------------------------------
        List<String> wire = Arrays.asList("s 192.0.2.7 50000", "h 198.51.100.20 50001", "h 2001:DB8:0:0:0:0:0:1 50002",
                "h 2001:db8::1 50002", "x 192.0.2.1 1", "h 192.0.2.1 0", "h 192.0.2.1 65536", "h example.com 80",
                "h fe80::1%en0 9", "h 192.0.2.1  1", "h 192.0.2.1 080");
        DirectPath.Candidates c = DirectPath.Candidates.parse(1, "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf", wire);
        check(c != null && Arrays.equals(c.nonce, nMac), "nonce");
        check(c != null && c.wireList().equals(Arrays.asList("s 192.0.2.7 50000", "h 198.51.100.20 50001", "h 2001:db8::1 50002")),
              "valid kept, duplicate dropped, bad skipped: " + (c == null ? null : c.wireList()));
        check(c != null && c.list.get(0).kind == 's' && c.list.get(1).kind == 'h', "kinds");
        @SuppressWarnings("unchecked")
        DirectPath.Candidates back = c == null ? null : DirectPath.Candidates.parse((Integer) c.toMap().get("v"), (String) c.toMap().get("n"), (List<String>) c.toMap().get("c"));
        check(c != null && c.equals(back), "round trip through the map");
        check(DirectPath.Candidates.parse(2, "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf", wire) == null, "other version refused");
        check(DirectPath.Candidates.parse(1, "a0a1", wire) == null, "short nonce refused");
        List<String> many = new ArrayList<>(); for (int i = 1; i <= 20; i++) many.add("h 192.0.2." + i + " 4000");
        DirectPath.Candidates capped = DirectPath.Candidates.parse(1, "a0a1a2a3a4a5a6a7a8a9aaabacadaeaf", many);
        check(capped != null && capped.list.size() == DirectPath.Candidates.MAX, "capped at 8");
        check(DirectPath.ipText(at("::ffff:192.0.2.1", 9).getAddress()).equals("192.0.2.1"), "IPv4-mapped shown as IPv4");
        String[][] texts = {{"::", "::"}, {"::1", "::1"}, {"2001:db8::", "2001:db8::"}, {"1:0:0:2:0:0:0:3", "1:0:0:2::3"},
                            {"2001:db8:0:1:1:1:1:1", "2001:db8:0:1:1:1:1:1"}, {"FFFF::ABCD", "ffff::abcd"}};
        for (String[] x : texts) check(DirectPath.parseIp(x[0]) != null && DirectPath.ipText(InetAddress.getByAddress(DirectPath.parseIp(x[0]))).equals(x[1]), "text form " + x[0]);
        for (String x : new String[]{"1.2.3.256", "1.2.3", "01.2.3.4", "example.com", "1::2::3", ":1:2:3:4:5:6:7", "1:2:3:4:5:6:7:8:9", "12345::", "fe80::1%en0", "::1.2.3.4:5"})
            check(DirectPath.parseIp(x) == null, "not a literal: " + x);
        List<InetAddress> loc = DirectPath.localAddresses();
        boolean clean = true;
        for (InetAddress x : loc) clean &= !x.isLoopbackAddress() && !x.isLinkLocalAddress();
        check(clean, "no loopback or link-local offered");

        // --- STUN client against a loopback stand-in server ---------------------------------------------------------
        try (DirectPath server = new DirectPath(DirectPath.ROLE_MAC, 0); DirectPath client = new DirectPath(DirectPath.ROLE_PHONE, 0)) {
            server.setOnOther((d, from) -> {
                if (d.length >= 20 && d[0] == 0 && d[1] == 1 && DirectPath.Stun.isStun(d, d.length))
                    server.send(DirectPath.Stun.bindingResponse(Arrays.copyOfRange(d, 8, 20), from, true), from);
            });
            check(at("127.0.0.1", client.localPort()).equals(client.stun(at("127.0.0.1", server.localPort()), 1000)), "mapped = own loopback address and port");
            check(at("::1", client.localPort()).equals(client.stun(at("::1", server.localPort()), 1000)), "over IPv6 loopback too (one socket)");
            DirectPath.Candidates g = client.gather(at("127.0.0.1", server.localPort()), 1000);
            check(g.list.get(0).equals(new DirectPath.Candidate('s', at("127.0.0.1", client.localPort()))), "gathered: mapped first");
            boolean samePort = true; for (DirectPath.Candidate x : g.list) samePort &= x.address.getPort() == client.localPort();
            check(samePort && g.list.size() <= 8, "every candidate on the one socket's port, at most 8");
            int deadPort; try (DirectPath dead = new DirectPath(DirectPath.ROLE_MAC, 0)) { deadPort = dead.localPort(); }
            long t0 = System.nanoTime();
            check(client.stun(at("127.0.0.1", deadPort), 300) == null && System.nanoTime() - t0 < 1_000_000_000L, "no server: null after the timeout");
        }

        // --- loopback punch ---------------------------------------------------------------------------------------
        int closedPort; try (DirectPath x = new DirectPath(DirectPath.ROLE_MAC, 0)) { closedPort = x.localPort(); }
        try (DirectPath mac = new DirectPath(DirectPath.ROLE_MAC, 0); DirectPath phone = new DirectPath(DirectPath.ROLE_PHONE, 0)) {
            List<InetSocketAddress> toPhone = Arrays.asList(at("127.0.0.1", closedPort), at("::1", phone.localPort()));
            DirectPath.Win[] w = punchBoth(mac, toPhone, ps, phone, Collections.singletonList(at("127.0.0.1", mac.localPort())), ps, 2000);
            check(w[0] != null && w[0].address.equals(toPhone.get(1)), "Mac wins on the phone's live address");
            check(w[1] != null && w[1].address.equals(at("127.0.0.1", mac.localPort())), "phone wins on the Mac's address");
            check(w[0] != null && w[1] != null && w[0].rttMs < 500 && w[1].rttMs < 500, "round trips measured");
            check(tookMs < 1500, "both done well inside 2 s (" + tookMs + " ms)");
        }
        try (DirectPath x = new DirectPath(DirectPath.ROLE_MAC, 0); DirectPath y = new DirectPath(DirectPath.ROLE_PHONE, 0)) {
            DirectPath.Win[] w = punchBoth(x, Collections.singletonList(at("127.0.0.1", y.localPort())), ps,
                                           y, Collections.singletonList(at("127.0.0.1", x.localPort())), new byte[32], 300);
            check(w[0] == null && w[1] == null, "wrong secret: no path");
            check(x.rejected() > 0 && y.rejected() > 0, "wrong-secret probes refused");
            check(tookMs < 1000, "gave up at the budget");
        }
        try (DirectPath m1 = new DirectPath(DirectPath.ROLE_MAC, 0); DirectPath m2 = new DirectPath(DirectPath.ROLE_MAC, 0)) {
            DirectPath.Win[] w = punchBoth(m1, Collections.singletonList(at("127.0.0.1", m2.localPort())), ps,
                                           m2, Collections.singletonList(at("127.0.0.1", m1.localPort())), ps, 300);
            check(w[0] == null && w[1] == null && m1.rejected() > 0, "own-role probes refused");
        }
        DirectPath c1 = new DirectPath(DirectPath.ROLE_MAC, 0);
        AtomicReference<Object> got = new AtomicReference<>();
        Thread th = new Thread(() -> { try { DirectPath.Win r = c1.punch(Collections.singletonList(at("127.0.0.1", closedPort)), ps, 2000, 100); got.set(r == null ? "nil" : r); } catch (Exception e) { got.set(e); } });
        th.start(); Thread.sleep(150); c1.close(); th.join(500);
        check("nil".equals(got.get()), "close ends a punch with null");

        if (bad > 0) { System.out.println("DirectPathTest: " + bad + " of " + n + " failed"); System.exit(1); }
        System.out.println("DirectPathTest: " + n + " checks passed (matches the Mac's vectors)");
    }

    static long tookMs;
    /** Both sides punch at once on two threads: {a's win, b's win}; tookMs is set. */
    static DirectPath.Win[] punchBoth(DirectPath a, List<InetSocketAddress> toB, byte[] sa, DirectPath b, List<InetSocketAddress> toA, byte[] sb, long budget) throws Exception {
        DirectPath.Win[] w = new DirectPath.Win[2];
        long t0 = System.nanoTime();
        Thread ta = new Thread(() -> { try { w[0] = a.punch(toB, sa, budget, 100); } catch (Exception e) { throw new RuntimeException(e); } });
        Thread tb = new Thread(() -> { try { w[1] = b.punch(toA, sb, budget, 100); } catch (Exception e) { throw new RuntimeException(e); } });
        ta.start(); tb.start(); ta.join(budget + 2000); tb.join(budget + 2000);
        tookMs = (System.nanoTime() - t0) / 1_000_000;
        return w;
    }
}
