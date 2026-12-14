package io.github.ferry_mtp.ferry;

import org.json.JSONObject;
import java.io.*;
import java.nio.file.*;
import java.security.MessageDigest;
import java.util.*;
import java.util.concurrent.*;

/**
 * The bench's phone: Ferry's real Java link code (Link, Keyring, LinkCrypto, RelaySocket, NowPlaying) driven the way
 * LinkService drives it, against the bench's Mac. Each step checks what came back and prints PASS or FAIL.
 *   PhoneSim join HOST | pair HOST CODE | session wifi:HOST|relay:BASE|cable STEP...
 */
public class PhoneSim {
    static final String ID = "phone-bench", NAME = "Bench Phone";
    static Path dir = Paths.get(System.getenv().getOrDefault("BENCH_DIR", "run"));
    static Properties props = new Properties();
    static Path storeFile;
    static int fails = 0;
    static long t0 = System.currentTimeMillis();

    static void say(String s) { System.out.printf("PHONE %6.2fs %s%n", (System.currentTimeMillis() - t0) / 1000.0, s); System.out.flush(); }
    static void pass(String s) { say("PASS " + s); }
    static void fail(String s) { say("FAIL " + s); fails++; }
    static void save() { try (OutputStream o = Files.newOutputStream(storeFile)) { props.store(o, null); } catch (IOException e) { throw new UncheckedIOException(e); } }
    static String sha(byte[] d, int n) throws Exception { MessageDigest m = MessageDigest.getInstance("SHA-256"); m.update(d, 0, n); StringBuilder s = new StringBuilder(); for (byte b : m.digest()) s.append(String.format("%02x", b)); return s.toString(); }
    static byte[] data(int size, int seed) { byte[] d = new byte[size]; long x = 0x2545F4914F6CDD1DL * (seed | 1); for (int i = 0; i < size; i++) { x ^= x << 13; x ^= x >>> 7; x ^= x << 17; d[i] = (byte) x; } return d; }

    public static void main(String[] a) throws Exception {
        storeFile = dir.resolve("phone-store.properties");
        if (Files.exists(storeFile)) try (InputStream i = Files.newInputStream(storeFile)) { props.load(i); }
        Keyring.Store st = new Keyring.Store() {
            public String get(String k) { return props.getProperty(k); }
            public void put(String k, String v) { if (v == null) props.remove(k); else props.setProperty(k, v); save(); }
        };
        Keyring kr = new Keyring(st, ID, NAME);
        switch (a[0]) {
            case "join": join(kr, a[1]); break;
            case "pair": pair(kr, a[1], a[2]); break;
            case "session": session(kr, a[1], Arrays.copyOfRange(a, 2, a.length)); break;
            default: throw new IllegalArgumentException(a[0]);
        }
        say(fails == 0 ? "ALL PASSED" : fails + " FAILED");
        System.exit(fails == 0 ? 0 : 1);
    }

    static void join(Keyring kr, String host) throws Exception {
        Link l = new Link();
        String[] shown = new String[1];
        try {
            l.join(host, kr, (num, mac) -> { shown[0] = num; say("join: number " + num + " for " + mac); });
        } catch (Exception e) { fail("join refused: " + e.getMessage()); return; }
        String macNum = Files.exists(dir.resolve("mac-number")) ? Files.readString(dir.resolve("mac-number")).trim() : "";
        if (macNum.equals(shown[0])) pass("join: both sides showed the same number"); else fail("join: phone showed " + shown[0] + ", Mac " + macNum);
        if (l.newSecret != null && kr.homeSecret(l.macId) != null) pass("join: secret stored for " + l.macName); else fail("join: no secret");
        props.setProperty("mac", l.macId); save();
        l.close();
    }

    static void pair(Keyring kr, String host, String code) throws Exception {
        Link l = new Link();
        try { l.open(host, ID, NAME, code, null); }
        catch (Exception e) { say("pair: refused (" + e.getMessage() + ")"); props.setProperty("lastPair", "refused"); save(); fails++; return; }
        kr.savePairing(l.macId, l.newSecret);
        props.setProperty("mac", l.macId); props.setProperty("lastPair", "ok"); save();
        pass("pair: paired with " + l.macName + " by code");
        l.close();
    }

    // ---- a session ------------------------------------------------------------------------------------------------
    static final BlockingQueue<JSONObject> inbox = new LinkedBlockingQueue<>();
    static final Map<Integer, ByteArrayOutputStream> chunks = new ConcurrentHashMap<>();
    static volatile String ended;

    static Link open(Keyring kr, String how) throws Exception {
        String mac = props.getProperty("mac");
        byte[] lt = kr.homeSecret(mac);
        if (lt == null) throw new Exception("not paired");
        Link l = new Link();
        l.keyring = kr;
        if (how.startsWith("wifi:")) l.open(how.substring(5), ID, NAME, null, lt);
        else if (how.startsWith("relay:")) l.openRelay(RelaySocket.connect(how.substring(6), lt, "phone", 10_000), ID, NAME, lt, 25_000);
        else if (how.equals("cable")) {
            String pty = Files.readString(dir.resolve("usb-phone.path")).trim();
            l.openUsb(new android.os.ParcelFileDescriptor(pty), ID, NAME, lt);
        } else throw new IllegalArgumentException(how);
        return l;
    }

    static JSONObject await(String t, String of, long ms) throws InterruptedException {
        long end = System.currentTimeMillis() + ms;
        List<JSONObject> other = new ArrayList<>();
        try {
            while (true) {
                long left = end - System.currentTimeMillis();
                if (left <= 0 || ended != null && inbox.isEmpty()) return null;
                JSONObject m = inbox.poll(Math.min(left, 200), TimeUnit.MILLISECONDS);
                if (m == null) continue;
                if (m.optString("t").equals(t) && (of == null || of.equals(m.optString("of")))) return m;
                other.add(m);
            }
        } finally { inbox.addAll(other); }
    }

    static void session(Keyring kr, String how, String[] steps) throws Exception {
        long start = System.currentTimeMillis();
        Link l;
        try { l = open(kr, how); }
        catch (Exception e) { fail(how.split(":")[0] + ": couldn't link (" + e + ")"); return; }
        pass(how.split(":")[0] + ": linked to " + l.macName + " in " + (System.currentTimeMillis() - start) + " ms");
        Thread reader = new Thread(() -> {
            try {
                l.run(new Link.Listener() {
                    public void onMessage(JSONObject m) { inbox.add(m); }
                    public void onChunk(int id, byte[] d, int off, int len) { chunks.computeIfAbsent(id, k -> new ByteArrayOutputStream()).write(d, off, len); }
                });
                ended = "closed";
            } catch (Throwable e) { ended = e.getMessage() != null ? e.getMessage() : e.toString(); if (e.getMessage() == null) e.printStackTrace(System.out); }
            say("session ended: " + ended);
        });
        reader.setDaemon(true); reader.start();
        for (String step : steps) {
            if (ended != null && !step.startsWith("expect-end")) { fail(step + ": session already ended (" + ended + ")"); break; }
            String[] p = step.split(":");
            long s0 = System.currentTimeMillis();
            switch (p[0]) {
                case "keyring": {
                    l.send(new JSONObject().put("t", "keyring").put("list", kr.text()));
                    pass("keyring: list sent"); break;
                }
                case "clip": {
                    String text = "Bench clip " + UUID.randomUUID() + " ünïcødé ✓ " + "x".repeat(p.length > 1 ? Integer.parseInt(p[1]) : 100);
                    l.send(new JSONObject().put("t", "clip").put("text", text));
                    JSONObject ack = await("bench_ack", "clip", 20_000);
                    JSONObject back = await("clip", null, 20_000);
                    if (ack != null && ack.optString("sha").equals(sha(text.getBytes("UTF-8"), text.getBytes("UTF-8").length))) pass("clip to Mac intact (" + text.length() + " chars, " + (System.currentTimeMillis() - s0) + " ms)");
                    else fail("clip to Mac: " + ack);
                    if (back != null && back.optString("text").startsWith("from the Mac")) pass("clip from Mac arrived"); else fail("clip from Mac missing");
                    break;
                }
                case "media": {
                    long now = System.currentTimeMillis();
                    NowPlaying.Info i = new NowPlaying.Info("com.example.music", "Music", "Bench Song", "Bench Band", "Album", "playing", 30_000, now, 200_000, 1f, Arrays.asList("play", "pause", "next", "prev", "seek"));
                    JSONObject m = new JSONObject();
                    for (Map.Entry<String, Object> e : NowPlaying.fields(i).entrySet()) m.put(e.getKey(), e.getValue());
                    l.send(m);
                    JSONObject ack = await("bench_ack", "now_playing", 20_000);
                    if (ack != null && !"REFUSED".equals(ack.optString("line"))) pass("media: Mac read now-playing (\"" + ack.optString("line") + "\", position " + ack.optLong("pos") + " ms)");
                    else fail("media: Mac couldn't read now-playing: " + ack);
                    List<String> got = new ArrayList<>();
                    for (int k = 0; k < 3; k++) {
                        JSONObject c = await("media", null, 20_000);
                        if (c == null) break;
                        NowPlaying.Command cmd = NowPlaying.command(c.optString("cmd"), c.optLong("pos", -1), i);
                        got.add(cmd == null ? "REFUSED:" + c.optString("cmd") : cmd.toString());
                    }
                    if (got.equals(Arrays.asList("pause", "next", "seek 61000"))) pass("media: phone accepted the Mac's pause, next and seek");
                    else fail("media: commands " + got);
                    break;
                }
                case "macside": {       // the phone rings the Mac, presses its media keys and reads its battery
                    l.send(new JSONObject().put("t", "mac_ring"));
                    JSONObject on = await("mac_ring_state", null, 20_000);
                    l.send(new JSONObject().put("t", "mac_ring_stop"));
                    JSONObject off = await("mac_ring_state", null, 20_000);
                    if (on != null && on.optBoolean("on") && off != null && !off.optBoolean("on")) pass("mac side: phone rang the Mac and stopped it");
                    else fail("mac side: ring " + on + " / " + off);
                    List<String> res = new ArrayList<>();
                    for (String c : new String[]{"play_pause", "next", "previous", "volume_up"}) {
                        l.send(new JSONObject().put("t", "mac_media").put("cmd", c));     // volume_up: the phone never sends it, the Mac must refuse it too
                        JSONObject r = await("mac_media_result", null, 20_000);
                        res.add(c + "=" + (r == null ? "none" : r.optBoolean("ok") ? "ok" : "refused"));
                    }
                    if (res.equals(Arrays.asList("play_pause=ok", "next=ok", "previous=ok", "volume_up=refused"))
                            && MacSide.mediaResultText(false, "unknown") != null) pass("mac side: phone pressed play, next and previous on the Mac; other keys refused");
                    else fail("mac side: media " + res);
                    l.send(new JSONObject().put("t", "bench_battery"));
                    JSONObject b1 = await("mac_battery", null, 20_000), b2 = await("mac_battery", null, 20_000);
                    JSONObject ups = await("bench_ack", "battery", 20_000);
                    MacSide.LowWarn w = new MacSide.LowWarn();
                    String line1 = b1 == null ? null : MacSide.batteryLine(MacSide.pct(b1.opt("pct")), b1.optBoolean("charging"));
                    boolean warned = b2 != null && w.shouldWarn(MacSide.pct(b2.opt("pct")), b2.optBoolean("charging"));
                    if ("Mac battery 54%, charging".equals(line1) && b2 != null && MacSide.pct(b2.opt("pct")) == 15 && warned && ups != null)
                        pass("mac side: Mac battery shown (" + line1 + "), the 53% reading held back, low warning at 15%");
                    else fail("mac side: battery " + b1 + " / " + b2 + " / " + ups);
                    break;
                }
                case "pushfile": {      // pushfile:size:chunk  a file from phone to Mac
                    int size = Integer.parseInt(p[1]), ch = Integer.parseInt(p[2]), id = 100 + (int) (Math.random() * 1000);
                    byte[] d = data(size, id);
                    for (int off = 0; off < size; off += ch) l.sendChunk(id, Arrays.copyOfRange(d, off, Math.min(size, off + ch)), Math.min(ch, size - off));
                    l.send(new JSONObject().put("t", "bench_file").put("id", id).put("sha", sha(d, size)));
                    JSONObject ack = await("bench_ack", "file", 120_000);
                    long ms = System.currentTimeMillis() - s0;
                    if (ack != null && ack.optString("sha").equals(sha(d, size))) pass(String.format("push %d KB to Mac intact, %d ms (%.1f MB/s)", size / 1024, ms, size / 1e3 / Math.max(ms, 1)));
                    else fail("push " + size + ": " + ack);
                    break;
                }
                case "pull": {          // pull:size:chunk  a file from Mac to phone
                    int size = Integer.parseInt(p[1]), ch = Integer.parseInt(p[2]), id = 5000 + (int) (Math.random() * 1000);
                    l.send(new JSONObject().put("t", "bench_pull").put("size", size).put("chunk", ch).put("id", id));
                    JSONObject done = await("bench_file", null, 120_000);
                    long ms = System.currentTimeMillis() - s0;
                    ByteArrayOutputStream b = chunks.remove(id);
                    byte[] got = b == null ? new byte[0] : b.toByteArray();
                    if (done != null && done.optString("sha").equals(sha(got, got.length))) pass(String.format("pull %d KB from Mac intact, %d ms (%.1f MB/s)", size / 1024, ms, size / 1e3 / Math.max(ms, 1)));
                    else fail("pull " + size + ": got " + got.length + " bytes, " + done);
                    break;
                }
                case "echo": {          // echo:count  round trips, for latency
                    int n = Integer.parseInt(p[1]); long[] rt = new long[n]; int ok = 0;
                    for (int k = 0; k < n; k++) {
                        long a0 = System.nanoTime();
                        l.send(new JSONObject().put("t", "bench_echo").put("n", k));
                        JSONObject e = await("bench_echo", null, 15_000);
                        if (e != null && e.optInt("n") == k) { rt[ok++] = (System.nanoTime() - a0) / 1_000_000; }
                    }
                    Arrays.sort(rt, 0, ok);
                    if (ok == n) pass("echo: " + n + " round trips, median " + rt[n / 2] + " ms, worst " + rt[n - 1] + " ms"); else fail("echo: " + ok + "/" + n);
                    break;
                }
                case "hold": {          // hold:ms  stay linked (the Mac's pings must keep working)
                    long ms = Long.parseLong(p[1]);
                    long end = System.currentTimeMillis() + ms;
                    while (System.currentTimeMillis() < end && ended == null) Thread.sleep(100);
                    if (ended == null) pass("held the link " + ms / 1000 + " s"); else fail("link dropped while holding: " + ended);
                    break;
                }
                case "expect-end": {    // expect-end:ms  the link must end within ms (cable pulled, Wi-Fi gone)
                    long ms = Long.parseLong(p[1]);
                    long end = System.currentTimeMillis() + ms;
                    while (System.currentTimeMillis() < end && ended == null) {
                        try { l.send(new JSONObject().put("t", "bench_echo").put("n", -1)); } catch (Exception e) { ended = "send failed: " + e.getMessage(); }
                        Thread.sleep(500);
                    }
                    if (ended != null) pass("phone noticed the link was gone after " + (System.currentTimeMillis() - s0) + " ms (" + ended + ")");
                    else fail("phone didn't notice the link was gone within " + ms + " ms");
                    l.close();
                    return;
                }
                case "push": {          // push:<UnifiedPush endpoint>  what LinkService sends after linking
                    l.send(new JSONObject().put("t", "push_token").put("fcm", "").put("up", step.substring(5)));
                    pass("push target sent to the Mac"); Thread.sleep(500); break;
                }
                case "bye": l.send(new JSONObject().put("t", "bench_bye")); Thread.sleep(500); break;
                default: throw new IllegalArgumentException(step);
            }
        }
        l.close();
    }
}
