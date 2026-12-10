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

    /** The one-time offer: paired, connected, Bluetooth on, supported, no association yet, never offered. */
    static boolean shouldOffer(Context c) {
        return !busy && LinkService.isPaired(c) && LinkService.status.startsWith("Connected")
                && !LinkService.prefs(c).getBoolean("cdmAsked", false) && bluetoothOn(c) && cdm(c) != null && mine(c) == null;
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
        byte[] lt = Base64.decode(LinkService.prefs(c).getString("lt", ""), Base64.DEFAULT);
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
                @Override public void onFailure(CharSequence error) { FerryInput.log("companion: not associated: " + error); done(a); }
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
}
