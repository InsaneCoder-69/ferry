package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.app.PendingIntent;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothDevice;
import android.bluetooth.BluetoothGatt;
import android.bluetooth.BluetoothGattCallback;
import android.bluetooth.BluetoothGattCharacteristic;
import android.bluetooth.BluetoothGattDescriptor;
import android.bluetooth.BluetoothGattService;
import android.bluetooth.BluetoothManager;
import android.bluetooth.BluetoothProfile;
import android.bluetooth.le.BluetoothLeScanner;
import android.bluetooth.le.ScanCallback;
import android.bluetooth.le.ScanFilter;
import android.bluetooth.le.ScanResult;
import android.bluetooth.le.ScanSettings;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.ParcelUuid;
import android.os.SystemClock;
import android.util.Base64;
import java.nio.charset.StandardCharsets;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.json.JSONObject;

/**
 * The Bluetooth LE side channel to the Mac (ecosystem plan step 2; docs/LINK-PROTOCOL.md, "Bluetooth side channel"):
 * a GATT client for when the normal link (Wi-Fi or cable) is down. It carries only: wake and ring (Mac → phone),
 * clipboard text (both ways, with the link's own rules) and a notification's app name and title (phone → Mac).
 *
 * Battery: no connection while the link is up. With the link down it connects only when Android's companion presence
 * says the Mac is near (or nearness is unknown, at most every 10 min) and there is a reason: the phone has a clip or a
 * notification, the screen is on (held while it stays on, so a Mac copy is there to paste), or the Mac asked (its
 * advertisement switches to the "want" token; a low-power filtered scan, offloaded to the Bluetooth chip, wakes Ferry
 * for it). It disconnects after 60 s idle. Finding the Mac is an 8 s scan for its token, never a continuous one.
 *
 * Needs Nearby devices (scan, already held, and connect): connect is asked for once, the first time the channel is
 * needed, with a one-line reason. Everything runs on one background thread.
 */
final class BleChannel {
    private static final long IDLE_MS = 60_000, SCAN_MS = 8_000, RETRY_UNKNOWN_MS = 10 * 60_000;
    /** While the screen is on, the link down and the Mac near, the connection stays (a Mac copy must paste within 3 s). */
    private static final boolean HOLD_WHILE_SCREEN_ON = true;
    private static final UUID CCCD = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb");

    private static Handler h;
    private static Context app;
    private static volatile boolean linkUp, screenOn = true;
    private static volatile boolean near, nearKnown;     // Android presence (debounced); known once it has said anything
    private static long nearAt, lastMiss, linkDownAt, lastWantAt, failedAt;
    private static BluetoothGatt gatt;
    private static BluetoothGattCharacteristic wr;
    private static BleWire.Session session;
    private static BleWire.Reassembler rx;
    private static byte[] phoneSalt, lt;
    private static int packetSize = 20;
    private static boolean writing;
    private static String why = "";
    private static final ArrayDeque<byte[]> outQ = new ArrayDeque<>();
    private static final ArrayList<JSONObject> pending = new ArrayList<>();
    /** The phone's last copy sent over Bluetooth until the Mac's clip_ok says it arrived; sent once more if not. */
    private static JSONObject unacked;
    private static boolean resent;
    private static ScanCallback scanCb;
    private static boolean wantOn;
    private static final Runnable idle = BleChannel::idleCheck, scanTimeout = () -> stopScan(true), refreshWant = BleChannel::refreshWant;

    private BleChannel() {}

    static synchronized void init(Context c) {
        if (h != null) return;
        app = c.getApplicationContext();
        HandlerThread t = new HandlerThread("ferry-ble"); t.start();
        h = new Handler(t.getLooper());
        linkDownAt = SystemClock.elapsedRealtime();
        // Ferry often starts with the screen already off (after an update, a crash, a boot): "on" until the next screen
        // event held a Bluetooth connection open for good (seen: 10 min on the realme instead of 60 s).
        try { screenOn = app.getSystemService(android.os.PowerManager.class).isInteractive(); } catch (Throwable ignored) { }
    }

    private static void post(Runnable r) { if (h != null) h.post(r); }

    // ---------------------------------------------------------------- events from LinkService and MacPresenceService

    /** The normal link came up (Bluetooth closes) or went down. */
    static void link(boolean up) {
        linkUp = up;
        post(() -> {
            if (up) { close("the link is back"); wantScan(false); pending.clear(); return; }
            linkDownAt = SystemClock.elapsedRealtime();
            // A Wi-Fi blip or a cable/Wi-Fi switch usually heals within seconds: decide after 10 s.
            h.postDelayed(() -> {
                if (linkUp) return;
                FerryInput.log("ble: link down 10 s: near " + (nearKnown ? near : "unknown") + ", association " + (Companion.mine(app) != null)
                        + ", Bluetooth " + (adapter() != null) + ", scan permission " + granted(Manifest.permission.BLUETOOTH_SCAN) + ", screen " + (screenOn ? "on" : "off"));
                refreshWant(); if (screenOn) connect("screen on, link down");
            }, 10_000);
        });
    }

    /** Android's companion presence: the Mac appeared or went out of range (flaps are ignored for 90 s). */
    static void presence(boolean appeared) {
        post(() -> {
            nearKnown = true;
            if (appeared) { near = true; nearAt = SystemClock.elapsedRealtime(); refreshWant(); return; }
            long at = nearAt;
            h.postDelayed(() -> { if (nearAt == at) { near = false; refreshWant(); } }, 90_000);
        });
    }

    static void screen(boolean on) {
        screenOn = on;
        post(() -> {
            if (!on) { touch(); return; }                            // the 60 s idle clock starts now
            if (linkUp) return;
            // Just after the screen comes on, the link itself often reconnects first: give it 4 s unless it has been down a while.
            long down = SystemClock.elapsedRealtime() - linkDownAt;
            if (down > 30_000) connect("screen on"); else h.postDelayed(() -> { if (!linkUp && screenOn) connect("screen on"); }, 4_000);
        });
    }

    /** The link's sleep-proof retry alarm: renew the want scan's 15-minute tokens. */
    static void tick() { post(BleChannel::refreshWant); }

    /** The want scan matched: the Mac has something for the phone. */
    static void macAsked(BluetoothDevice d) {
        post(() -> {
            long now = SystemClock.elapsedRealtime();
            if (gatt != null || scanCb != null || now - lastWantAt < 5_000) return;
            // A connection that just failed is not retried at every ask (the Mac keeps asking for 2 min): 30 s apart.
            if (failedAt != 0 && now - failedAt < 30_000) return;
            lastWantAt = now;
            if (d != null) wantDevice = d;
            FerryInput.log("ble: the Mac asked (want scan matched)");
            // Straight to d (P1.2, 12-12 night, realme asleep: the token scan failed to register every time, code 2 after
            // 2 s, and d opened fine; the old "no Ferry channel" on d is gone since the services cache refresh). If d
            // ever has no Ferry channel, the next asks use the token scan again.
            connect("the Mac asked", directBad ? null : d);
        });
    }

    /** A link message the phone sends while the link is down (LinkService.send): only the side channel's uses pass. */
    static void offer(JSONObject m) {
        String t = m.optString("t");
        JSONObject out;
        try {
            if (t.equals("notif")) {          // app name and title only: never the text, a code or anything else
                String title = m.optString("title");
                out = new JSONObject().put("t", "notif").put("key", m.optString("key")).put("app", m.optString("app"))
                        .put("appName", m.optString("appName")).put("title", title.length() > 200 ? title.substring(0, 200) : title);
            } else if (t.equals("clip") || t.equals("clip_ok") || t.equals("ring_state") || t.equals("mac_ring") || t.equals("mac_ring_stop")) out = m;   // ring my Mac works over Bluetooth too (finding a Mac)
            // Step 4's answers when the Mac asked over Bluetooth (no shared Wi-Fi): without them the phone starts its
            // private network and the Mac never hears where it is (12-11 frozen run: "round ended: noanswer").
            else if (t.equals("privnet_state") || t.equals("privnet_ready") || t.equals("privnet_fail") || t.equals("privnet_stopped")) out = m;
            else return;
        } catch (Exception e) { return; }
        int n = out.toString().getBytes(StandardCharsets.UTF_8).length;
        if (n > BleWire.MAX_MESSAGE) { FerryInput.log("ble: refused " + t + ", " + n + " bytes (max " + BleWire.MAX_MESSAGE + ")"); return; }
        post(() -> {
            if (linkUp) return;
            if (session != null) { transmit(out); return; }
            if (!t.equals("clip") && !t.equals("notif")) return;   // answers only on an open channel
            if (t.equals("clip")) pending.removeIf(p -> p.optString("t").equals("clip"));
            if (pending.size() >= 8) pending.remove(0);
            pending.add(out);
            if (!connect("phone " + t)) pending.clear();
        });
    }

    /** The link is down and the Mac may be near: a copied text is worth reading for the channel. Any thread. */
    static boolean usable() { return h != null && !linkUp && (near || !nearKnown) && Companion.mine(app) != null; }

    // ---------------------------------------------------------------- connecting

    private static boolean granted(String p) { return app.checkSelfPermission(p) == android.content.pm.PackageManager.PERMISSION_GRANTED; }

    private static BluetoothAdapter adapter() {
        try { BluetoothAdapter a = app.getSystemService(BluetoothManager.class).getAdapter(); return a != null && a.isEnabled() ? a : null; }
        catch (Throwable e) { return null; }
    }

    /** Near by presence, or (presence has said nothing since Ferry started) one try every 10 min. Never without an association. */
    private static boolean mayTry() {
        if (Companion.mine(app) == null) return false;
        return near || (!nearKnown && (lastMiss == 0 || SystemClock.elapsedRealtime() - lastMiss > RETRY_UNKNOWN_MS));
    }

    private static byte[] secret() {
        if (lt == null) lt = Base64.decode(LinkService.getSecret(LinkService.prefs(app), "lt"), Base64.DEFAULT);
        return lt;
    }

    /** Starts finding the Mac; true while that (or a connection) is under way. */
    private static boolean connect(String reason) { return connect(reason, null); }
    private static boolean directBad;               // the want device had no Ferry channel: scan instead
    private static BluetoothDevice directTry;
    private static boolean connect(String reason, BluetoothDevice direct) {
        if (gatt != null || scanCb != null) return true;
        if (linkUp || !LinkService.isPaired(app) || !mayTry()) {
            FerryInput.log("ble: not connecting for " + reason + " (" + (linkUp ? "link up" : !LinkService.isPaired(app) ? "not paired"
                    : Companion.mine(app) == null ? "no association" : nearKnown ? "Mac not near" : "tried in the last 10 min") + ")");
            return false;
        }
        BluetoothAdapter a = adapter();
        if (a == null) return false;
        if (!granted(Manifest.permission.BLUETOOTH_CONNECT) || !granted(Manifest.permission.BLUETOOTH_SCAN)) { askOnce(); return false; }
        BluetoothLeScanner sc = a.getBluetoothLeScanner();
        if (sc == null) return false;
        lt = null;                                       // re-read: a new pairing changes it
        why = reason;
        if (direct != null) { directTry = direct; open(direct); return gatt != null; }
        directTry = null;
        List<ScanFilter> f = filters(false);
        f.addAll(filters(true));                          // the Mac advertises "want" instead of its token while it waits
        scanCb = new ScanCallback() {
            @Override public void onScanResult(int type, ScanResult r) { post(() -> found(r.getDevice())); }
            @Override public void onScanFailed(int code) { post(() -> scanFailed(this, code)); }
        };
        try { sc.startScan(f, new ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY).build(), scanCb); }
        catch (Throwable e) { FerryInput.log("ble: can't scan: " + e); scanCb = null; return false; }
        h.postDelayed(scanTimeout, SCAN_MS);
        return true;
    }

    private static void askOnce() {
        if (LinkService.prefs(app).getBoolean("bleAsked", false)) return;
        LinkService s = LinkService.instance;
        if (s == null) return;
        LinkService.prefs(app).edit().putBoolean("bleAsked", true).apply();
        FerryInput.log("ble: asking for Nearby devices (connect), first use");
        s.main.post(() -> s.askPerms(new String[]{Manifest.permission.BLUETOOTH_CONNECT, Manifest.permission.BLUETOOTH_SCAN},
                "Allow Nearby devices so Ferry can reach your Mac over Bluetooth when there's no shared Wi-Fi"));
    }

    private static List<ScanFilter> filters(boolean want) {
        List<ScanFilter> f = new ArrayList<>();
        long slot = MacToken.slot(System.currentTimeMillis());
        for (long d = -1; d <= 1; d++)
            f.add(new ScanFilter.Builder().setServiceUuid(new ParcelUuid(want ? BleWire.want(secret(), slot + d) : MacToken.uuid(secret(), slot + d))).build());
        return f;
    }

    private static void stopScan(boolean missed) {
        h.removeCallbacks(scanTimeout);
        ScanCallback cb = scanCb; scanCb = null;
        if (cb == null) return;
        try { BluetoothAdapter a = adapter(); if (a != null && a.getBluetoothLeScanner() != null) a.getBluetoothLeScanner().stopScan(cb); } catch (Throwable ignored) { }
        if (missed) {
            lastMiss = SystemClock.elapsedRealtime();
            FerryInput.log("ble: Mac not found in " + SCAN_MS / 1000 + " s (" + why + ")" + (pending.isEmpty() ? "" : "; " + pending.size() + " message(s) dropped"));
            pending.clear();
        }
    }

    /** The device the want scan saw (P1.2 night run: the phone's own scan then failed to register, code 2, while the
     *  phone slept, every 5 s for minutes). */
    private static BluetoothDevice wantDevice;
    private static void scanFailed(ScanCallback which, int code) {
        if (which != scanCb) return;
        BluetoothDevice d = wantDevice;
        if (d != null && gatt == null) {
            FerryInput.log("ble: scan failed " + code + "; connecting to the device the Mac's ask came from");
            found(d);
            return;
        }
        FerryInput.log("ble: scan failed " + code + "; next try in 30 s");
        failedAt = SystemClock.elapsedRealtime();      // not every 5 s: each failed registration makes the next likelier
        stopScan(false);
    }

    private static void found(BluetoothDevice d) {
        if (scanCb == null || gatt != null) return;
        stopScan(false);
        open(d);
    }

    private static boolean cacheRefreshed;

    private static void open(BluetoothDevice d) {
        if (gatt != null) return;
        cacheRefreshed = false;
        session = null; outQ.clear(); writing = false; packetSize = 20;
        try { gatt = d.connectGatt(app, false, cb, BluetoothDevice.TRANSPORT_LE); }
        catch (Throwable e) { FerryInput.log("ble: can't connect: " + e); gatt = null; }
        if (gatt == null) { pending.clear(); return; }
        h.postDelayed(idle, IDLE_MS);                    // also bounds a connection that never gets ready
    }

    private static void close(String reason) {
        h.removeCallbacks(idle);
        stopScan(false);
        BluetoothGatt g = gatt;
        if (g == null) return;
        gatt = null; wr = null; session = null; outQ.clear(); writing = false;
        try { g.disconnect(); g.close(); } catch (Throwable ignored) { }
        FerryInput.log("ble: disconnected (" + reason + ")");
        if (reason.startsWith("no Ferry channel") || reason.startsWith("subscribe failed") || reason.startsWith("write failed")) failedAt = SystemClock.elapsedRealtime();
        if (directTry != null && reason.startsWith("no Ferry channel")) { directBad = true; FerryInput.log("ble: the asking device had no Ferry channel; scanning from now on"); }
        directTry = null;
        refreshWant();
    }

    private static void touch() { if (gatt != null) { h.removeCallbacks(idle); h.postDelayed(idle, IDLE_MS); } }

    private static void idleCheck() {
        if (gatt == null) return;
        if (HOLD_WHILE_SCREEN_ON && screenOn && !linkUp && session != null) { touch(); return; }
        close(session == null ? "setup did not finish" : "idle " + IDLE_MS / 1000 + " s");
    }

    // ---------------------------------------------------------------- the GATT conversation

    private static boolean servicesStarted;
    private static final Runnable mtuFallback = () -> {
        BluetoothGatt g = gatt;
        if (g != null && !servicesStarted) { servicesStarted = true; FerryInput.log("ble: MTU callback missing; discovering services"); g.discoverServices(); }
    };

    private static final BluetoothGattCallback cb = new BluetoothGattCallback() {
        @Override public void onConnectionStateChange(BluetoothGatt g, int status, int state) {
            post(() -> {
                if (g != gatt) return;
                if (state == BluetoothProfile.STATE_CONNECTED) {
                    servicesStarted = false;
                    h.removeCallbacks(mtuFallback);
                    if (!g.requestMtu(517)) { servicesStarted = true; g.discoverServices(); }
                    else h.postDelayed(mtuFallback, 3_000); // guard against BLE stacks that drop onMtuChanged
                }
                else if (state == BluetoothProfile.STATE_DISCONNECTED) {
                    h.removeCallbacks(mtuFallback);
                    servicesStarted = false;
                    close(session == null ? "connect failed, status " + status : "the Mac went away");
                }
            });
        }
        @Override public void onMtuChanged(BluetoothGatt g, int mtu, int status) {
            post(() -> {
                if (g != gatt) return;
                h.removeCallbacks(mtuFallback);
                if (status == BluetoothGatt.GATT_SUCCESS) packetSize = mtu - 3;
                if (!servicesStarted) { servicesStarted = true; g.discoverServices(); }
            });
        }
        @Override public void onServicesDiscovered(BluetoothGatt g, int status) { post(() -> { if (g == gatt) subscribe(g); }); }
        @Override public void onDescriptorWrite(BluetoothGatt g, BluetoothGattDescriptor d, int status) {
            post(() -> {
                if (g != gatt) return;
                // A stale copy of the Mac's service list (its app restarted and the handles moved) fails here, often with 1,
                // invalid handle: refresh it once per connection, as for a missing service.
                if (status != BluetoothGatt.GATT_SUCCESS) { if (!refreshCopy(g, "subscribe failed " + status)) close("subscribe failed " + status); return; }
                phoneSalt = new byte[BleWire.SALT]; new java.security.SecureRandom().nextBytes(phoneSalt);
                rx = new BleWire.Reassembler();
                outQ.add(BleWire.hello(phoneSalt)); pump();
            });
        }
        @Override public void onCharacteristicWrite(BluetoothGatt g, BluetoothGattCharacteristic c, int status) {
            post(() -> { if (g != gatt) return; writing = false; if (status != BluetoothGatt.GATT_SUCCESS) close("write failed " + status); else pump(); });
        }
        @Override public void onCharacteristicChanged(BluetoothGatt g, BluetoothGattCharacteristic c, byte[] v) {
            post(() -> { if (g == gatt) received(v); });
        }
    };

    private static void subscribe(BluetoothGatt g) {
        long slot = MacToken.slot(System.currentTimeMillis());
        for (long d = -1; d <= 1; d++) {
            UUID[] u = BleWire.uuids(secret(), slot + d);
            BluetoothGattService s = g.getService(u[0]);
            if (s == null) continue;
            wr = s.getCharacteristic(u[1]);
            BluetoothGattCharacteristic n = s.getCharacteristic(u[2]);
            BluetoothGattDescriptor cccd = n == null ? null : n.getDescriptor(CCCD);
            if (wr == null || cccd == null || !g.setCharacteristicNotification(n, true)) break;
            if (g.writeDescriptor(cccd, BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == BluetoothGatt.GATT_SUCCESS) return;
            break;
        }
        // The Mac changes its service every 15 min; Android can keep an old copy of its service list for that address.
        // Once per connection: drop Android's copy and look again (BluetoothGatt.refresh, not public but on every Android).
        if (!refreshCopy(g, "no Ferry service among " + g.getServices().size() + " services")) close("no Ferry channel on this Mac");
    }

    /** Once per connection: drops Android's copy of the Mac's services and looks again. False if already done or impossible. */
    private static boolean refreshCopy(BluetoothGatt g, String why) {
        if (cacheRefreshed) return false;
        cacheRefreshed = true;
        boolean ok = false;
        try { ok = (Boolean) BluetoothGatt.class.getMethod("refresh").invoke(g); } catch (Throwable ignored) { }
        FerryInput.log("ble: " + why + "; " + (ok ? "refreshing Android's copy and looking again" : "Android's copy can't be refreshed"));
        if (ok) h.postDelayed(() -> { if (g == gatt) g.discoverServices(); }, 300);
        return ok;
    }

    private static void received(byte[] v) {
        touch();
        try {
            if (session == null) {
                byte[] macSalt = BleWire.parseHello(v);
                if (macSalt == null) { close("unexpected first packet"); return; }
                session = new BleWire.Session(secret(), phoneSalt, macSalt, false);
                near = true; nearAt = SystemClock.elapsedRealtime(); lastMiss = 0;
                gatt.requestConnectionPriority(BluetoothGatt.CONNECTION_PRIORITY_LOW_POWER);
                FerryInput.log("ble: connected (" + why + "), " + (packetSize + 3) + "-byte MTU");
                wantScan(false);
                for (JSONObject m : pending) transmit(m);
                pending.clear();
                return;
            }
            byte[] sealed = rx.feed(v);
            if (sealed == null) return;
            JSONObject m = new JSONObject(new String(session.open(sealed), StandardCharsets.UTF_8));
            String t = m.optString("t");
            FerryInput.log("ble: in " + t);
            LinkService s = LinkService.instance;
            switch (t) {
                case "wake": LinkService.reconnect(app, "the Mac asked over Bluetooth"); break;
                case "clip": case "ring": case "ring_stop": case "mac_ring_state": case "mac_battery": if (s != null) s.onMessage(m); break;
                case "clip_ok": unacked = null; if (s != null) s.onBleClipAck(m); break;          // the Mac has the phone's copy
                case "privnet_start": case "privnet_busy": case "privnet_stop": PrivNet.onMessage(app, m, BleChannel::offer); break;   // step 4 over step 2
                default: FerryInput.log("ble: ignored " + t);
            }
        } catch (Exception e) {
            // A refused size, a replay, a gap or the wrong key: this connection is no longer trusted.
            close("refused: " + e.getMessage());
        }
    }

    private static void transmit(JSONObject m) {
        try {
            byte[] sealed = session.seal(m.toString().getBytes(StandardCharsets.UTF_8));
            String t = m.optString("t");
            if (sealed == null) { FerryInput.log("ble: refused " + t + " over " + BleWire.MAX_MESSAGE + " bytes (it goes when the link is back)"); return; }
            outQ.addAll(BleWire.packets(sealed, packetSize));
            FerryInput.log("ble: out " + t);
            if (t.equals("clip")) {
                if (unacked != m) resent = false;
                unacked = m;
                h.postDelayed(() -> checkReceipt(m), 3000);
            }
            touch(); pump();
        } catch (Exception e) { close("seal failed: " + e); }
    }

    /** No clip_ok 3 s after a copy went out: send it once more (on this channel, or the next one). Main handler. */
    private static void checkReceipt(JSONObject m) {
        if (unacked != m || linkUp) return;
        if (resent) { unacked = null; FerryInput.log("ble: no receipt for the copy after a second try"); return; }
        resent = true;
        FerryInput.log("ble: no receipt for the copy in 3 s; sending it again");
        if (session != null) { transmit(m); return; }
        pending.removeIf(p -> p.optString("t").equals("clip"));
        pending.add(m);
        connect("phone clip again");
    }

    private static void pump() {
        if (writing || gatt == null || wr == null || outQ.isEmpty()) return;
        int r = gatt.writeCharacteristic(wr, outQ.peek(), BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT);
        if (r == BluetoothGatt.GATT_SUCCESS) { outQ.poll(); writing = true; }
        else h.postDelayed(BleChannel::pump, 50);        // the stack is busy: try again shortly
    }

    // ---------------------------------------------------------------- the Mac asking (want scan)

    /** Renews (or stops) the low-power filtered scan for the Mac's want token: on while the link is down and the Mac near. */
    private static void refreshWant() {
        h.removeCallbacks(refreshWant);
        // Also while nearness is unknown: Android reports presence only when it changes, so after Ferry restarts (an update,
        // a crash, a boot) with the Mac near all along, no event comes, and the phone never heard the Mac ask (seen on the realme).
        boolean on = !linkUp && (near || !nearKnown) && gatt == null && Companion.mine(app) != null;
        wantScan(on);
        if (on) h.postDelayed(refreshWant, MacToken.SLOT_SECONDS * 1000);
    }

    private static void wantScan(boolean on) {
        BluetoothAdapter a = adapter();
        BluetoothLeScanner sc = a == null ? null : a.getBluetoothLeScanner();
        if (sc == null || !granted(Manifest.permission.BLUETOOTH_SCAN)) {
            if (on) FerryInput.log("ble: can't listen for the Mac (" + (sc == null ? "Bluetooth off or no scanner" : "no scan permission") + ")");
            return;
        }
        // The same PendingIntent each time, so this also stops a scan left registered by an earlier Ferry process.
        PendingIntent pi = PendingIntent.getBroadcast(app, 31, new Intent(app, Want.class), PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        try { sc.stopScan(pi); } catch (Throwable ignored) { }
        if (!on) { if (wantOn) { wantOn = false; FerryInput.log("ble: stopped listening for the Mac"); } return; }
        try {
            // Low power: balanced was tried (P1.2, 12-12, 0.4.152) and measured the same with the screen off (Android sets
            // its own screen-off duty cycle), so it would only cost battery.
            int r = sc.startScan(filters(true), new ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_LOW_POWER).build(), pi);
            if (r != 0) { FerryInput.log("ble: want scan failed " + r); wantOn = false; return; }
            if (!wantOn) { wantOn = true; FerryInput.log("ble: listening for the Mac (low-power filtered scan)"); }
        } catch (Throwable e) { FerryInput.log("ble: can't start the want scan: " + e); wantOn = false; }
    }

    /** Woken by the want scan (Android delivers its matches here, even with Ferry's process asleep or gone). */
    public static final class Want extends BroadcastReceiver {
        @Override public void onReceive(Context c, Intent i) {
            if (i.getIntExtra(BluetoothLeScanner.EXTRA_ERROR_CODE, 0) != 0) return;
            LinkService.ensure(c);
            init(c);
            BluetoothDevice d = null;
            try {
                java.util.ArrayList<ScanResult> rs = i.getParcelableArrayListExtra(BluetoothLeScanner.EXTRA_LIST_SCAN_RESULT, ScanResult.class);
                if (rs != null && !rs.isEmpty()) d = rs.get(0).getDevice();
            } catch (Throwable ignored) { }
            macAsked(d);
        }
    }
}
