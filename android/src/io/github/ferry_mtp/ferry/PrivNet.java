package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.content.Context;
import android.net.wifi.SoftApConfiguration;
import android.net.wifi.WifiManager;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import org.json.JSONObject;

/**
 * Ecosystem step 4: a private network for the Mac when the two share no Wi-Fi. On the Mac's privnet_start the phone
 * starts Android's local-only hotspot (WifiManager.startLocalOnlyHotspot: no internet, Android picks the name and
 * password, the phone keeps its own Wi-Fi where it can do both) and answers with the name and password; the Mac joins,
 * says "ferry-wake privnet" from there, and the link moves onto it (LinkService's wake listener).
 *
 * The hotspot goes off on privnet_stop, when the Mac's link over it ends and doesn't come back in 10 s, after 2 min
 * without privnet_start or privnet_busy, and when the link service ends. Needs "Nearby devices" (NEARBY_WIFI_DEVICES,
 * never used for location), asked only the first time the Mac needs it: Android grants it without a dialog where Ferry
 * already holds Bluetooth advertising, which is in the same group.
 *
 * Messages arrive from the link or a side channel (step 2): answers go back the way the request came (Reply).
 * The name and password are never logged. Decisions: PrivNetRules (tested on the Mac by build.sh).
 */
final class PrivNet {
    private PrivNet() { }

    /** Where answers go: the link's sendObj, or a side channel's sender. */
    interface Reply { void send(JSONObject m); }

    private static final Handler main = new Handler(Looper.getMainLooper());
    private static WifiManager.LocalOnlyHotspotReservation res;      // main thread only, like everything below
    private static boolean starting, asking;
    private static Reply reply;
    private static String ssid, pass, sec, band, chans = "auto";
    private static long lastWord, sessionEndedAt;
    private static boolean hadSession, sessionUp;
    private static long round;              // the Mac's "rd" of the round now running (0: an older Mac sends none)
    /** The Mac's address on the hotspot (the source of its privnet wake). */
    private static volatile String peer;
    private static volatile boolean on;

    /** True while the hotspot is up or starting (any thread). */
    static boolean active() { return on; }

    private static LinkService.JSONX msg(String t) { return LinkService.json(t); }
    private static void answer(JSONObject m) { Reply r = reply; if (r != null) try { r.send(m); } catch (Exception ignored) { } }
    private static void log(String s) { FerryInput.log("privnet: " + s); }

    /** privnet_start, privnet_busy, privnet_stop. Any thread. */
    static void onMessage(Context c, JSONObject m, Reply r) {
        String t = m.optString("t");
        Context app = c.getApplicationContext();
        main.post(() -> {
            if (r != null) reply = r;
            switch (t) {
                case "privnet_start": lastWord = SystemClock.elapsedRealtime(); round = m.optLong("rd", 0); start(app, m.optString("why")); break;
                case "privnet_busy": lastWord = SystemClock.elapsedRealtime(); break;
                case "privnet_stop":                 // the same stop may come twice (link and Bluetooth), or late
                    if (!PrivNetRules.stopIsForThisRound(m.optLong("rd", 0), round)) { log("a stop for an earlier round; ignored"); break; }
                    stop("the Mac is done"); break;
                default: break;
            }
        });
    }

    private static void start(Context c, String why) {
        // A new round on the same network: forget the last round's session, or its "the Mac left" fires at once (P1.5 12-12).
        if (res != null) { hadSession = false; sessionUp = false; sessionEndedAt = 0; log("the Mac asked again (" + why + "); same network"); sendReady(); return; }
        if (starting || asking) return;                       // the answer follows
        if (c.checkSelfPermission(Manifest.permission.NEARBY_WIFI_DEVICES) != 0) { askPermission(c, why); return; }
        starting = true; on = true;
        log("starting the private network for the Mac (" + why + ")");
        begin(c, Build.VERSION.SDK_INT >= 36);
    }

    /** fast: Android 16+ lets an app ask for 5 GHz too (2.4 GHz alone may be too slow for Phone Screen at 60 fps).
     *  Anything odd with that request (refused, or a network the Mac can't be told about) tries once more the plain way. */
    private static void begin(Context c, boolean fast) {
        WifiManager wm = c.getSystemService(WifiManager.class);
        WifiManager.LocalOnlyHotspotCallback cb = new WifiManager.LocalOnlyHotspotCallback() {
                @Override public void onStarted(WifiManager.LocalOnlyHotspotReservation r) {
                    starting = false;
                    if (!on) { r.close(); return; }               // stopped while starting
                    res = r;
                    SoftApConfiguration conf = r.getSoftApConfiguration();
                    ssid = conf.getWifiSsid() == null ? null : PrivNetRules.ssidName(conf.getWifiSsid().getBytes());
                    pass = conf.getPassphrase();
                    sec = PrivNetRules.security(conf.getSecurityType());
                    band = bandOf(conf);
                    if (!PrivNetRules.joinable(ssid, pass, sec)) {
                        if (fast) { log("the 5 GHz request gave a network a Mac can't join (" + sec + "); trying the plain way"); res = null; r.close(); starting = true; begin(c, false); return; }
                        fail("unsupported"); stop("its network can't be joined from a Mac (" + sec + ")"); return;
                    }
                    hadSession = false; sessionUp = false; sessionEndedAt = 0; lastWord = SystemClock.elapsedRealtime();
                    chans = channelsOf(conf);
                    log("private network up (" + sec + ", " + band + " GHz, channel " + chans + ")");
                    sendReady();
                    main.postDelayed(PrivNet::watch, 5000);
                }
                @Override public void onStopped() {
                    if (res == null) return;
                    log("Android stopped the private network");
                    res = null; clear();
                    answer(msg("privnet_stopped").put2("why", "system"));
                }
                @Override public void onFailed(int reason) {
                    if (fast && on) { log("the 5 GHz request was refused (" + reason + "); trying the plain way"); begin(c, false); return; }
                    starting = false; on = false;
                    String w = PrivNetRules.failWhy(reason, HotspotHelper.isHotspotOn(c));
                    log("Android refused the private network: " + w + " (" + reason + ")");
                    fail(w);
                }
            };
        try {
            if (fast) {
                try {
                    android.util.SparseIntArray ch = new android.util.SparseIntArray();
                    ch.put(1 | 2, 0);                                  // BAND_2GHZ | BAND_5GHZ, channel chosen by Android
                    wm.startLocalOnlyHotspotWithConfiguration(new SoftApConfiguration.Builder().setChannels(ch).build(), main::post, cb);
                    return;
                } catch (IllegalArgumentException | UnsupportedOperationException e) { log("5 GHz request not taken (" + e + "); the plain way"); }
            }
            wm.startLocalOnlyHotspot(cb, main);
        } catch (SecurityException e) {
            starting = false; on = false; log("not allowed: " + e.getMessage()); fail("permission");
        } catch (RuntimeException e) {          // IllegalStateException: Android thinks Ferry already has one
            starting = false; on = false; log("couldn't start: " + e); fail("generic");
        }
    }

    /** First use: "Nearby devices" (one tap at most; none where Bluetooth advertising is already allowed). */
    private static void askPermission(Context c, String why) {
        asking = true;
        answer(msg("privnet_state").put2("state", "asking"));
        LinkService s = LinkService.instance;
        if (s != null) s.askPerms(new String[]{Manifest.permission.NEARBY_WIFI_DEVICES}, "Allow Nearby devices so your Mac can reach this phone without Wi-Fi");
        log("asking for Nearby devices (first use)");
        long until = SystemClock.elapsedRealtime() + PrivNetRules.PERMISSION_WAIT_MS;
        Runnable poll = new Runnable() { @Override public void run() {
            if (!asking) return;
            if (c.checkSelfPermission(Manifest.permission.NEARBY_WIFI_DEVICES) == 0) { asking = false; log("Nearby devices allowed"); start(c, why); return; }
            if (SystemClock.elapsedRealtime() > until) { asking = false; log("Nearby devices not allowed"); fail("permission"); return; }
            main.postDelayed(this, 1000);
        } };
        main.postDelayed(poll, 1000);
    }

    /** The bands the hotspot may use (for the Mac's log: 2.4 GHz is slower). getChannels is public only on newer Android. */
    /** The channels Android was asked for, per band ("0" = Android picks): logged and sent so a missed scan can be
     *  matched to the channel the Mac looked on (P1.5). The live channel is a system-only callback. */
    private static String channelsOf(SoftApConfiguration conf) {
        try {
            android.util.SparseIntArray ch = conf.getChannels();
            StringBuilder b = new StringBuilder();
            for (int i = 0; i < ch.size(); i++) { if (b.length() > 0) b.append(','); b.append(ch.valueAt(i)); }
            return b.length() == 0 ? "auto" : b.toString();
        } catch (Throwable t) { return "auto"; }
    }
    private static String bandOf(SoftApConfiguration conf) {
        try {
            android.util.SparseIntArray ch = conf.getChannels();
            int bits = 0;
            for (int i = 0; i < ch.size(); i++) bits |= ch.keyAt(i);
            return PrivNetRules.band(bits);
        } catch (Throwable t) { return "any"; }
    }

    private static void sendReady() {
        answer(msg("privnet_ready").put2("ssid", ssid).put2("pass", pass == null ? "" : pass).put2("sec", sec).put2("band", band).put2("ch", chans));
    }

    private static void fail(String why) { answer(msg("privnet_fail").put2("why", why)); }

    private static void watch() {
        if (res == null) return;
        String why = PrivNetRules.stopReason(SystemClock.elapsedRealtime(), lastWord, hadSession, sessionUp, sessionEndedAt);
        if (why != null) { stop("mac_left".equals(why) ? "the Mac left it" : "nothing asked for it in 2 min"); answer(msg("privnet_stopped").put2("why", why)); return; }
        main.postDelayed(PrivNet::watch, 5000);
    }

    private static void clear() { on = false; starting = false; asking = false; ssid = null; pass = null; peer = null; hadSession = false; sessionUp = false; sessionEndedAt = 0; }

    /** Turns the hotspot off (main thread). */
    private static void stop(String why) {
        boolean was = res != null || starting || asking;
        WifiManager.LocalOnlyHotspotReservation r = res;
        res = null; clear();
        if (r != null) try { r.close(); } catch (Exception ignored) { }
        if (was) log("private network off: " + why);
    }

    /** The link service is ending: nothing keeps the hotspot alive without it. Any thread. */
    static void shutdown() { main.post(() -> stop("the link service ended")); }

    // ---- from LinkService (any thread)

    /** The Mac's privnet wake came from this address on the hotspot. */
    static void wokeBy(String addr) { peer = addr; }
    /** The address the Mac's privnet wake last came from (its address on the hotspot), or null. */
    static String wakePeer() { return peer; }

    static void linkStarted(java.net.InetAddress a) {
        if (on && a != null && peer != null && !a.getHostAddress().equals(peer))
            main.post(() -> log("a link came from another address while the network is up (not the Mac's wake address)"));
        if (!on || a == null || !a.getHostAddress().equals(peer)) return;
        main.post(() -> { hadSession = true; sessionUp = true; sessionEndedAt = 0; log("the Mac's link is on the private network"); });
    }

    static void linkEnded(java.net.InetAddress a) {
        if (!on || a == null || !a.getHostAddress().equals(peer)) return;
        main.post(() -> { sessionUp = false; sessionEndedAt = SystemClock.elapsedRealtime(); });
    }
}
