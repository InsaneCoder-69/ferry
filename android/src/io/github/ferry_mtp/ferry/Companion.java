package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.bluetooth.le.ScanFilter;
import android.companion.AssociationInfo;
import android.companion.AssociationRequest;
import android.companion.BluetoothLeDeviceFilter;
import android.companion.CompanionDeviceManager;
import android.companion.ObservingDevicePresenceRequest;
import android.content.Context;
import android.content.Intent;
import android.content.IntentSender;
import android.content.pm.PackageManager;
import android.net.MacAddress;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.ParcelUuid;
import android.util.Base64;
import android.widget.Toast;
import java.util.List;

/**
 * Android's companion association with the paired Mac (ecosystem plan steps 0–1). With it Android knows the Mac:
 * Ferry may run in the background without a battery-settings trip, and MacPresenceService is woken when the Mac
 * comes near. No device profile (COMPUTER is privileged; WATCH is the owner's call, step 5).
 *
 * A bonus, never a gate: pairing and the link work exactly as before when it is declined, Bluetooth is off, or
 * the phone has no companion support.
 *
 * The Mac advertises a service UUID derived from the pairing secret (MacToken); the request matches only that
 * UUID, for the current 15-minute slot and its neighbours (clock skew), so a neighbour's Ferry Mac never shows.
 */
final class Companion {
    static final int REQ = 11;
    private static final Handler main = new Handler(Looper.getMainLooper());

    /** True while the one-line explanation, the wait for the Mac's beacon or Android's dialog is up. */
    static boolean busy;
    private static Activity waiting;
    private static Runnable timeout;

    private Companion() {}

    static CompanionDeviceManager cdm(Context c) {
        try {
            if (!c.getPackageManager().hasSystemFeature(PackageManager.FEATURE_COMPANION_DEVICE_SETUP)) return null;
            return c.getSystemService(CompanionDeviceManager.class);
        } catch (Throwable e) { return null; }
    }

    static boolean bluetoothOn(Context c) {
        try {
            BluetoothManager bm = c.getSystemService(BluetoothManager.class);
            BluetoothAdapter a = bm == null ? null : bm.getAdapter();
            return a != null && a.isEnabled();
        } catch (Throwable e) { return false; }
    }

    /** Ferry's association with the Mac, or null. */
    static AssociationInfo mine(Context c) {
        CompanionDeviceManager m = cdm(c);
        if (m == null) return null;
        try {
            List<AssociationInfo> all = m.getMyAssociations();
            int want = LinkService.prefs(c).getInt("cdmId", -1);
            for (AssociationInfo a : all) if (a.getId() == want) return a;
            return all.isEmpty() ? null : all.get(0);
        } catch (Throwable e) { return null; }
    }

    /** "on", "off" or "unsupported", for the Mac's log. */
    static String state(Context c) { return cdm(c) == null ? "unsupported" : mine(c) != null ? "on" : "off"; }

    /** Offered already. A search that timed out (Mac not found) earns one more offer a day later, never more. */
    static boolean asked(Context c) {
        android.content.SharedPreferences p = LinkService.prefs(c);
        if (!p.getBoolean("cdmAsked", false)) return false;
        long at = p.getLong("cdmRetryAt", 0);
        if (at > 0 && at != -1 && System.currentTimeMillis() >= at) { p.edit().putLong("cdmRetryAt", -1).apply(); return false; }
        return true;
    }

    /** The one-time offer: paired, connected, Bluetooth on, supported, no association yet, never offered. */
    static boolean shouldOffer(Context c) {
        return !busy && LinkService.isPaired(c) && LinkService.status.startsWith("Connected")
                && !asked(c) && bluetoothOn(c) && cdm(c) != null && mine(c) == null;
    }

    /** Asks the Mac to advertise, waits (at most 8 s) for it, then shows Android's dialog. Call on the main thread. */
    static void start(Activity a) {
        busy = true;
        LinkService s = LinkService.instance;
        if (s == null || !LinkService.linked()) { associate(a, "no link to ask the Mac"); return; }
        waiting = a;
        s.send(LinkService.json("mac_beacon"));
        timeout = () -> { Activity w = waiting; waiting = null; if (w != null) associate(w, "the Mac did not answer"); };
        main.postDelayed(timeout, 8000);
    }

    /** The Mac's answer (and later changes): "advertising", "poweredOff", "unauthorized", "unsupported", … */
    static void macBeaconState(Context c, String st) {
        FerryInput.log("companion: Mac beacon " + st);
        Activity w = waiting;
        if (w == null) return;
        if ("advertising".equals(st)) {
            waiting = null; main.removeCallbacks(timeout);
            associate(w, "Mac advertising");
        } else if ("poweredOff".equals(st) || "unauthorized".equals(st) || "unsupported".equals(st)) {
            waiting = null; main.removeCallbacks(timeout);
            Toast.makeText(w, "poweredOff".equals(st) ? "Turn on Bluetooth on the Mac, then try again (Extras)"
                    : "Allow Ferry to use Bluetooth on the Mac, then try again (Extras)", Toast.LENGTH_LONG).show();
            done(w);
        }
    }

    private static AssociationRequest request(Context c) {
        byte[] lt = Base64.decode(LinkService.getSecret(LinkService.prefs(c), "lt"), Base64.DEFAULT);
        long slot = MacToken.slot(System.currentTimeMillis());
        AssociationRequest.Builder b = new AssociationRequest.Builder().setSingleDevice(true);
        for (long d = -1; d <= 1; d++)
            b.addDeviceFilter(new BluetoothLeDeviceFilter.Builder().setScanFilter(new ScanFilter.Builder()
                    .setServiceUuid(new ParcelUuid(MacToken.uuid(lt, slot + d))).build()).build());
        return b.build();
    }

    private static void associate(Activity a, String why) {
        CompanionDeviceManager m = cdm(a);
        if (m == null) { done(a); return; }
        FerryInput.log("companion: asking Android to associate with the Mac (" + why + ")");
        try {
            m.associate(request(a), a.getMainExecutor(), new CompanionDeviceManager.Callback() {
                @Override public void onAssociationPending(IntentSender s) {
                    try { a.startIntentSenderForResult(s, REQ, null, 0, 0, 0); }
                    catch (Exception e) { FerryInput.log("companion: can't show Android's dialog: " + e); done(a); }
                }
                @Override public void onAssociationCreated(AssociationInfo info) { created(a.getApplicationContext(), info); done(a); }
                @Override public void onFailure(CharSequence error) {
                    FerryInput.log("companion: not associated: " + error);
                    // Android's dialog searched and gave up (Mac too far, its Bluetooth off, or asleep): say so, and let the
                    // offer come back once more later instead of failing silently for good (seen on Android 13).
                    if (error != null && error.toString().contains("timeout")) {
                        Toast.makeText(a, "Couldn't find your Mac over Bluetooth. Keep Bluetooth on near the Mac; Ferry will ask again later (or use Extras).", Toast.LENGTH_LONG).show();
                        android.content.SharedPreferences p = LinkService.prefs(a);
                        if (p.getLong("cdmRetryAt", 0) == 0) p.edit().putLong("cdmRetryAt", System.currentTimeMillis() + 24 * 3600_000L).apply();
                    }
                    done(a);
                }
            });
        } catch (Throwable e) {
            FerryInput.log("companion: associate failed: " + e);
            done(a);
        }
    }

    /** Android's dialog closed (MainActivity.onActivityResult). */
    static void result(Activity a, int code, Intent data) {
        AssociationInfo info = null;
        try { if (data != null) info = data.getParcelableExtra(CompanionDeviceManager.EXTRA_ASSOCIATION, AssociationInfo.class); }
        catch (Exception ignored) { }
        if (code == Activity.RESULT_OK && info != null) created(a.getApplicationContext(), info);
        else if (code != Activity.RESULT_OK) FerryInput.log("companion: Android's dialog closed without an association (result " + code + ")");
        done(a);
    }

    /** The activity went away (rotation, reclaimed): its dialog and the wait for the Mac end with it. */
    static void cancel() {
        busy = false; waiting = null;
        if (timeout != null) main.removeCallbacks(timeout);
    }

    private static void done(Context c) {
        busy = false;
        MainActivity.refreshIfVisible();
    }

    /** Stores the association and starts presence watching. Safe to call twice for the same association. */
    static synchronized void created(Context c, AssociationInfo info) {
        if (info == null) return;
        if (LinkService.prefs(c).getInt("cdmId", -1) == info.getId()) return;
        LinkService.prefs(c).edit().putInt("cdmId", info.getId()).apply();
        MacAddress addr = info.getDeviceMacAddress();
        FerryInput.log("companion: associated, id " + info.getId() + ", the Mac's Bluetooth address then " + addr
                + "; background run " + (c.getSystemService(android.os.PowerManager.class).isIgnoringBatteryOptimizations(c.getPackageName()) ? "allowed" : "not allowed yet"));
        observe(c, info, true);
    }

    /** Asks Android to wake MacPresenceService when the Mac comes near. Repeating it is harmless. */
    static void observe(Context c, AssociationInfo info, boolean loud) {
        CompanionDeviceManager m = cdm(c);
        if (m == null || info == null) return;
        try {
            if (Build.VERSION.SDK_INT >= 36) {
                m.startObservingDevicePresence(new ObservingDevicePresenceRequest.Builder().setAssociationId(info.getId()).build());
            } else {
                MacAddress addr = info.getDeviceMacAddress();
                if (addr == null) { FerryInput.log("companion: no Bluetooth address to watch"); return; }
                m.startObservingDevicePresence(addr.toString());
            }
            if (loud) FerryInput.log("companion: watching for the Mac nearby (" + (Build.VERSION.SDK_INT >= 36 ? "by association" : "by address") + ")");
        } catch (Throwable e) {
            FerryInput.log("companion: can't watch for the Mac: " + e);
        }
    }

    /** At link start: make sure presence watching is on for an existing association (quiet unless it fails). */
    static void ensureObserving(Context c) {
        AssociationInfo a = mine(c);
        if (a != null) observe(c, a, false);
    }

    /** A different Mac was paired: drop the old association so the new Mac is offered. */
    static void forget(Context c) {
        CompanionDeviceManager m = cdm(c);
        if (m != null) {
            try {
                for (AssociationInfo a : m.getMyAssociations()) { m.disassociate(a.getId()); FerryInput.log("companion: removed the old Mac's association " + a.getId()); }
            } catch (Throwable e) { FerryInput.log("companion: can't remove the old association: " + e); }
        }
        LinkService.prefs(c).edit().remove("cdmId").remove("cdmAsked").apply();
    }

    // ---- Step 0 probe (test only, driven by the Mac's blescan hook) ----

    private static boolean scanning;

    /** Step 0: scans 8 s for this Mac's beacon (current slot and neighbours) and logs the address it uses now, next to
     *  the address Android stored at association. Answers "does the Mac change its Bluetooth address, and does presence
     *  still follow it". Asks for Nearby devices (scan) first if needed: same group as the advertise permission. */
    static void probeScan(Context c) {
        if (c.checkSelfPermission(android.Manifest.permission.BLUETOOTH_SCAN) != PackageManager.PERMISSION_GRANTED) {
            FerryInput.log("companion probe: asking for Nearby devices (scan) first");
            try {
                c.startActivity(new Intent(c, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        .putExtra("askPerms", new String[]{android.Manifest.permission.BLUETOOTH_SCAN})
                        .putExtra("why", "Test: let Ferry look for your Mac over Bluetooth"));
            } catch (Throwable e) { FerryInput.log("companion probe: can't ask: " + e); }
            return;
        }
        if (scanning) { FerryInput.log("companion probe: a scan is already running"); return; }
        android.bluetooth.le.BluetoothLeScanner sc;
        try {
            BluetoothAdapter ad = c.getSystemService(BluetoothManager.class).getAdapter();
            sc = ad == null || !ad.isEnabled() ? null : ad.getBluetoothLeScanner();
        } catch (Throwable e) { sc = null; }
        if (sc == null) { FerryInput.log("companion probe: Bluetooth is off on the phone"); return; }
        byte[] lt = Base64.decode(LinkService.getSecret(LinkService.prefs(c), "lt"), Base64.DEFAULT);
        long slot = MacToken.slot(System.currentTimeMillis());
        java.util.List<ScanFilter> filters = new java.util.ArrayList<>();
        final java.util.Map<String, Long> uuidSlot = new java.util.HashMap<>();
        // Also anything sent from the address Android stored: does the Mac's own system advertising (not Ferry's
        // beacon) keep presence alive? Android's presence watching follows the address, not Ferry's token.
        AssociationInfo as = mine(c);
        final String storedAddr = as == null || as.getDeviceMacAddress() == null ? null : as.getDeviceMacAddress().toString().toUpperCase(java.util.Locale.US);
        if (storedAddr != null) filters.add(new ScanFilter.Builder().setDeviceAddress(storedAddr).build());
        for (long d = -1; d <= 1; d++) {
            java.util.UUID u = MacToken.uuid(lt, slot + d);
            uuidSlot.put(u.toString().toLowerCase(java.util.Locale.US), d);
            filters.add(new ScanFilter.Builder().setServiceUuid(new ParcelUuid(u)).build());
        }
        final java.util.Map<String, String> seen = new java.util.LinkedHashMap<>();
        final android.bluetooth.le.ScanCallback cb = new android.bluetooth.le.ScanCallback() {
            @Override public void onScanResult(int type, android.bluetooth.le.ScanResult r) {
                String which = "not Ferry's beacon";
                try {
                    if (r.getScanRecord() != null && r.getScanRecord().getServiceUuids() != null)
                        for (ParcelUuid p : r.getScanRecord().getServiceUuids()) {
                            Long d = uuidSlot.get(p.getUuid().toString().toLowerCase(java.util.Locale.US));
                            if (d != null) which = d == 0 ? "slot now" : d < 0 ? "slot before" : "slot after";
                        }
                } catch (Throwable ignored) { }
                synchronized (seen) { String k = r.getDevice().getAddress(); String prev = seen.get(k);
                    if (prev == null || prev.contains("not Ferry")) seen.put(k, "rssi " + r.getRssi() + ", " + which); }
            }
            @Override public void onScanFailed(int code) { FerryInput.log("companion probe: scan failed " + code); }
        };
        final android.bluetooth.le.BluetoothLeScanner scanner = sc;
        try {
            scanner.startScan(filters, new android.bluetooth.le.ScanSettings.Builder()
                    .setScanMode(android.bluetooth.le.ScanSettings.SCAN_MODE_LOW_LATENCY).build(), cb);
        } catch (Throwable e) { FerryInput.log("companion probe: can't scan: " + e); return; }
        scanning = true;
        main.postDelayed(() -> {
            try { scanner.stopScan(cb); } catch (Throwable ignored) { }
            scanning = false;
            AssociationInfo a = mine(c);
            String stored = a == null || a.getDeviceMacAddress() == null ? "none" : a.getDeviceMacAddress().toString().toUpperCase(java.util.Locale.US);
            StringBuilder b = new StringBuilder("companion probe: ");
            synchronized (seen) {
                if (seen.isEmpty()) b.append("Mac beacon not seen in 8 s");
                else for (java.util.Map.Entry<String, String> e : seen.entrySet())
                    b.append("Mac beacon at ").append(e.getKey()).append(" (").append(e.getValue()).append(")")
                     .append(e.getKey().equalsIgnoreCase(stored) ? " = association address" : " != association address").append("; ");
            }
            b.append(" association ").append(a == null ? "none" : a.getId() + " stored " + stored);
            FerryInput.log(b.toString());
        }, 8000);
    }
}
