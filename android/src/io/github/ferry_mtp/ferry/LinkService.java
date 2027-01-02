package io.github.ferry_mtp.ferry;

import android.app.Notification;
import android.app.NotificationChannel;
import android.app.NotificationManager;
import android.app.PendingIntent;
import android.app.Service;
import android.content.BroadcastReceiver;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.ContentValues;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.SharedPreferences;
import android.content.pm.ServiceInfo;
import android.database.Cursor;
import android.media.AudioAttributes;
import android.media.AudioManager;
import android.media.MediaPlayer;
import android.media.RingtoneManager;
import android.net.Uri;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.BatteryManager;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.Looper;
import android.os.ParcelFileDescriptor;
import android.os.SystemClock;
import android.provider.MediaStore;
import android.provider.OpenableColumns;
import android.util.Base64;
import android.util.Log;
import java.io.InputStream;
import java.io.OutputStream;
import java.util.HashMap;
import java.util.Map;
import java.util.Random;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.json.JSONObject;

/** Keeps the link to the paired Mac alive (connectedDevice foreground service) and runs the phone-side features. */
public class LinkService extends Service implements Link.Listener {
    static final String TAG = "FerryLink";
    static final String CH_LINK = "link", CH_EVENTS = "events", CH_XFER = "transfers";
    private android.os.PowerManager.WakeLock keepScreen;
    static final String ACTION_PAIR = "pair", ACTION_SEND_TEXT = "send_text", ACTION_SEND_FILE = "send_file", ACTION_STOP_RING = "stop_ring";
    /** The transfer notification's Cancel (extra "key"; "*" = every transfer). */
    static final String ACTION_CANCEL_XFER = "cancel_xfer";
    /** MainActivity opened on its transfers list (a transfer notification tapped). */
    static final String ACTION_SHOW_XFERS = "io.github.ferry_mtp.ferry.TRANSFERS";
    static volatile LinkService instance;
    static volatile String status = "Not connected";
    // The phone's side of the Mac (MacSide): its battery (-1: unknown or no battery) and whether it is ringing.
    static volatile int macPct = -1;
    static volatile boolean macCharging, macRinging;
    private final MacSide.LowWarn macLow = new MacSide.LowWarn();
    private static final int MAC_LOW_NOTIF = 104;

    final Handler main = new Handler(Looper.getMainLooper());
    private final ExecutorService sender = Executors.newSingleThreadExecutor();
    /** Files go on their own thread so messages and pings are not stuck behind a large transfer. */
    private final ExecutorService fileSender = Executors.newSingleThreadExecutor();
    /** Texts from the Mac never wait behind a file transfer on fileSender. */
    private final ExecutorService smsWork = Executors.newSingleThreadExecutor();
    private int savedAlarmVolume = -1;
    private HandlerThread workerThread;
    private Handler worker;
    private volatile java.net.DatagramSocket wakeSocket;
    private volatile Thread pauseWatchThread;
    private volatile boolean pauseWatchStop;
    private final Object pauseLock = new Object();
    private android.net.ConnectivityManager.NetworkCallback netCallback;
    private final java.util.List<BroadcastReceiver> dynamicReceivers = new java.util.ArrayList<>();
    private volatile Link link;
    /** Sequence-tracked clipboard delivery/retry state (phone -> Mac). */
    static final CopySignal.ClipState clipState = new CopySignal.ClipState();
    /** In-process FIFO handoff map so large text never crosses Binder Intent extras (~1 MB limit). */
    private static final java.util.LinkedHashMap<String, String> pendingClipTexts = new java.util.LinkedHashMap<>();
    /** When Ferry last put something from the Mac on the phone's clipboard (elapsedRealtime ms). */
    static volatile long macClipAt;
    /** Wall-clock time of the newest clipboard copy sent to or received from the Mac (Android stamps each copy with
     *  System.currentTimeMillis: ClipDescription.getTimestamp). Persisted so restarts don't resend older copies. */
    static void clipSynced(Context ctx, long stamp) {
        CopySignal.synced(stamp);
        long cur = CopySignal.syncAt();
        if (ctx != null && cur > 0) prefs(ctx).edit().putLong("clipSyncAt", cur).apply();
    }
    static boolean newerThanLastSync(Context ctx, long stamp) {
        if (ctx != null) CopySignal.loadSyncAt(prefs(ctx).getLong("clipSyncAt", 0), System.currentTimeMillis());
        return CopySignal.isNew(stamp);
    }
    static void enqueueText(Context ctx, String text, boolean auto) {
        if (text == null || text.isEmpty()) return;
        String key = UUID.randomUUID().toString();
        synchronized (pendingClipTexts) {
            pendingClipTexts.put(key, text);
            // FIFO eviction: keep newest entries if the service is stopped/restarted before consuming.
            while (pendingClipTexts.size() > 8) {
                java.util.Iterator<String> it = pendingClipTexts.keySet().iterator();
                it.next();
                it.remove();
            }
        }
        ctx.startService(new Intent(ctx, LinkService.class).setAction(ACTION_SEND_TEXT)
                .putExtra("textKey", key).putExtra("auto", auto));
    }
    /** A copy stamped 0 (an app that set no time) counts as new, as before. */
    static final int V2_AUDIO_CHUNK_ID = 0x6F000001;
    static final int V2_APP_VIDEO_BASE = 0x6F000010;
    static final int V2_SIDECAR_VIDEO_CHUNK_ID = 0x6F000020;
    private AppWindowService appWindows;

    private AppWindowService appWindowsLazy() {
        if (appWindows == null) {
            appWindows = new AppWindowService(this, new AppWindowService.Sink() {
                @Override public void onState(String pkg, int slotIndex, String state, int displayId, int width, int height, String reason) {
                    send(json("app_state").put2("pkg", pkg).put2("slot", slotIndex).put2("state", state)
                            .put2("displayId", displayId).put2("w", width).put2("h", height).put2("reason", reason));
                }
                @Override public void onFrame(String pkg, int slotIndex, byte flags, long ptsUs, byte[] annexB) {
                    if (slotIndex < 0 || slotIndex >= AppWindowService.MAX_WINDOWS || annexB == null) return;
                    byte[] framed = new byte[1 + annexB.length];
                    framed[0] = flags;
                    System.arraycopy(annexB, 0, framed, 1, annexB.length);
                    sendChunkNow(V2_APP_VIDEO_BASE + slotIndex, framed, framed.length);
                }
            });
        }
        return appWindows;
    }

    private void stopV2Subsystems() {
        if (appWindows != null) { appWindows.closeAll(); appWindows = null; }
        AudioCaptureService.stopActive(this);
        SidecarActivity sa = SidecarActivity.current();
        if (sa != null) main.post(sa::finish);
        AppCatalog.clearCache();
        Contacts.clearCache();
    }

    static boolean newerThanLastSync(long stamp) { return CopySignal.isNew(stamp); }
    long appVersion() {
        try { return getPackageManager().getPackageInfo(getPackageName(), 0).getLongVersionCode(); } catch (Exception e) { return 0; }
    }
    static boolean linked() { LinkService s = instance; return s != null && s.link != null; }
    private int backoff = 1000;
    /** When connecting started failing (0 while connected or on the first try). */
    private long failingSince;
    // ---- staying reachable while the phone sleeps (3.25) ----
    // Overnight the link once stayed down 92 min with the phone locked on battery, the Mac awake and calling it every
    // 20 s. The phone logged nothing, and its retry timer (a Handler) does not run while the CPU sleeps. Now an alarm
    // that fires in Doze retries too, and network, Doze and blocking changes are logged for the Mac to read.
    private static final String ACTION_RETRY = "io.github.ferry_mtp.ferry.RETRY";
    private android.app.PendingIntent retryAlarm;
    private int failedTries;
    private long downAtElapsed, downAtUptime;
    // ---- Walk-away lock beacon (P4.6): the last token from the Mac, and why the beacon is off (shown on both sides).
    private volatile byte[] presenceToken;
    static volatile String presenceWhy;
    /** Starts the beacon and tells the Mac whether it runs (presence_state {on, why}). Main thread. */
    private boolean startPresence(byte[] tok, String how) {
        boolean on = PresenceBeacon.start(this, tok);
        String why = null;
        if (!on) {
            boolean bt = false, adv = false;
            try {
                android.bluetooth.BluetoothAdapter ad = getSystemService(android.bluetooth.BluetoothManager.class).getAdapter();
                bt = ad != null && ad.isEnabled();
                adv = bt && ad.getBluetoothLeAdvertiser() != null;
            } catch (Exception ignored) { }
            why = PresenceState.why(permitted(PresenceBeacon.permissions()), bt, adv);
            if (why == null) why = "cannot advertise";
        }
        if (!java.util.Objects.equals(why, presenceWhy) || how.equals("bluetooth on"))
            FerryInput.log("presence beacon: " + (on ? "on" : "off (" + why + ")") + " (" + how + ")");
        presenceWhy = why;
        send(json("presence_state").put2("on", on).put2("why", why == null ? "" : why));
        MainActivity.refreshIfVisible();
        return on;
    }
    private boolean linkDown() { Link l = link; return l == null || l.closed; }

    // ---- Night standby hint (MASTER-PLAN P1.1 "If it fails", 3.25 c): see NightCut. State kept in prefs ("nc*").
    private final NightCut nightCut = new NightCut();
    /** elapsedRealtime when the screen went off, 0 while it is on. */
    private volatile long screenOffAt;
    private void nightLoad() {
        SharedPreferences p = prefs(this);
        nightCut.startedAt = p.getLong("ncStart", 0); nightCut.startDoze = p.getBoolean("ncStartDoze", false);
        nightCut.reportAt = p.getLong("ncAt", 0); nightCut.reportMin = p.getInt("ncMin", 0); nightCut.reportDoze = p.getBoolean("ncDoze", false);
    }
    private void nightSave() {
        prefs(this).edit().putLong("ncStart", nightCut.startedAt).putBoolean("ncStartDoze", nightCut.startDoze)
                .putLong("ncAt", nightCut.reportAt).putInt("ncMin", nightCut.reportMin).putBoolean("ncDoze", nightCut.reportDoze).apply();
    }
    private synchronized void nightLost() {
        long off = screenOffAt == 0 ? -1 : SystemClock.elapsedRealtime() - screenOffAt;
        boolean doze = false;
        try { doze = getSystemService(android.os.PowerManager.class).isDeviceIdleMode(); } catch (Exception ignored) { }
        long before = nightCut.startedAt;
        nightCut.lost(System.currentTimeMillis(), java.util.Calendar.getInstance().get(java.util.Calendar.HOUR_OF_DAY), off, doze);
        if (nightCut.startedAt != before) nightSave();
    }
    /** The network is back or a link came up: a cut of 10 min or more becomes the report (and the phone's line). */
    private synchronized void nightEnded(String how) {
        if (nightCut.startedAt == 0) return;
        if (nightCut.ended(System.currentTimeMillis())) {
            FerryInput.log("night cut: the network was off at night for " + nightCut.reportMin + " min with the screen off"
                    + (nightCut.reportDoze ? " (in Doze)" : "") + ", until " + how + "; the Mac is told on the next link", true);
            prefs(this).edit().putLong("nightHintAt", nightCut.reportAt).putInt("nightHintMin", nightCut.reportMin).apply();
            main.post(MainActivity::refreshIfVisible);
        }
        nightSave();
    }
    /** On every link: a waiting cut goes to the Mac once; a day after a night without one clears the Mac's line. */
    private synchronized void nightSend() {
        long[] r = nightCut.take();
        SharedPreferences p = prefs(this);
        String setting = NightCut.setting(android.os.Build.MANUFACTURER);
        if (r != null) {
            nightSave();
            p.edit().putLong("ncLastCut", r[0]).apply();
            send(json("night_cut").put2("at", r[0]).put2("min", (int) r[1]).put2("doze", r[2] == 1).put2("setting", setting));
            return;
        }
        java.util.Calendar c = java.util.Calendar.getInstance();
        if (NightCut.night(c.get(java.util.Calendar.HOUR_OF_DAY))) return;
        c.set(java.util.Calendar.HOUR_OF_DAY, 8); c.set(java.util.Calendar.MINUTE, 0); c.set(java.util.Calendar.SECOND, 0);
        long morning = c.getTimeInMillis(), nightStart = morning - 10 * 3_600_000L;
        if (p.getLong("ncLastCut", 0) < nightStart && p.getLong("ncOkSent", 0) < morning) {
            p.edit().putLong("ncOkSent", System.currentTimeMillis()).apply();
            send(json("night_ok"));
        }
    }
    /** The best screen for the night setting: the maker's page if this phone has it, else the battery page, else Settings. */
    static Intent nightSettingsIntent(Context c) {
        android.content.pm.PackageManager pm = c.getPackageManager();
        for (String comp : NightCut.components(android.os.Build.MANUFACTURER)) {
            Intent i = new Intent().setComponent(android.content.ComponentName.unflattenFromString(comp));
            try {
                android.content.pm.ActivityInfo ai = i.resolveActivityInfo(pm, 0);
                if (ai != null && ai.exported) return i.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
            } catch (Exception ignored) { }
        }
        Intent b = new Intent(Intent.ACTION_POWER_USAGE_SUMMARY);
        try { if (b.resolveActivity(pm) != null) return b.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK); } catch (Exception ignored) { }
        return new Intent(android.provider.Settings.ACTION_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
    }
    private android.os.PowerManager.WakeLock tryWake;
    private int alarmTries;
    private boolean blockedNow;
    /** Try the Mac now, holding the CPU awake for the one try. A real change (screen on, charger, Doze ended, network
     *  back) starts the backoff over; the sleep-proof alarm only makes the next try happen, with no reset. */
    /** Set while a pairing waits on the worker: a reconnect must not wipe it from the queue. */
    private volatile boolean pairPending;
    private void reconnectNow(String why, boolean fresh) {
        Link cur = link;
        if (cur != null && !cur.closed && (cur.viaRelay || cur.viaDirect)) { probeNearby(why); return; }      // P3.4: far apart, look nearby
        if (pairPending || !isPaired(this) || !linkDown()) return;
        if (!fresh) alarmTries++;
        if (tryWake == null) { tryWake = getSystemService(android.os.PowerManager.class).newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "ferry:reconnect"); tryWake.setReferenceCounted(false); }
        tryWake.acquire(20_000);
        if (fresh) { backoff = 1000; macQuit = false; lastDiscovery = 0; }
        worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop);
    }
    private void releaseTryWake() { android.os.PowerManager.WakeLock w = tryWake; if (w != null && w.isHeld()) w.release(); }
    // Held only while a USB accessory session is up (phone is charging on the cable): bounded 120 s lease renewed in
    // keepalive() so a hang/destroy can never wedge the phone awake indefinitely.
    private static final long USB_WAKE_LEASE_MS = 120_000L;
    private android.os.PowerManager.WakeLock usbWake;
    private volatile Link usbWakeOwner;
    private void acquireUsbWake(Link owner) {
        synchronized (linkLock) {
            if (stopNow || owner.closed) return;
            usbWakeOwner = owner;
            try {
                if (usbWake == null) {
                    usbWake = getSystemService(android.os.PowerManager.class).newWakeLock(android.os.PowerManager.PARTIAL_WAKE_LOCK, "ferry:usb");
                    usbWake.setReferenceCounted(false);
                }
                boolean wasHeld = usbWake.isHeld();
                usbWake.acquire(USB_WAKE_LEASE_MS);
                if (!wasHeld) FerryInput.log("usb: wake lock held while cable link is up");
            } catch (Throwable t) { FerryInput.log("usb: wake lock failed (" + t + ")"); }
        }
    }
    private void renewUsbWake(Link owner) {
        synchronized (linkLock) {
            if (stopNow || owner == null || owner.closed || !owner.overUsb || usbWakeOwner != owner) return;
            try { if (usbWake != null) usbWake.acquire(USB_WAKE_LEASE_MS); } catch (Throwable ignored) { }
        }
    }
    private void releaseUsbWake(Link owner) {
        synchronized (linkLock) {
            if (owner != null && usbWakeOwner != owner) return;
            usbWakeOwner = null;
            android.os.PowerManager.WakeLock w = usbWake;
            if (w != null && w.isHeld()) {
                try { w.release(); } catch (Throwable ignored) { }
            }
        }
    }
    // Lightweight parallel Wi-Fi TCP keepalive socket while a USB session is up (requested by the Mac via "usb_keep").
    // Incoming TCP frames unfreeze ColorOS/realme UI Hans in the kernel before USB's 15 s write timeout can fire.
    private volatile Link usbKeepOwner;
    private volatile java.net.Socket usbKeepSock;
    private volatile Thread usbKeepThread;
    private void startUsbKeepalive() {
        final Link owner = link;
        if (owner == null || !owner.overUsb || owner.closed || stopNow) return;
        synchronized (linkLock) {
            if (usbKeepOwner == owner) return;
            stopUsbKeepaliveLocked();
            usbKeepOwner = owner;
            Thread t = new Thread(() -> runUsbKeepalive(owner), "ferry-usb-keep");
            t.setDaemon(true);
            usbKeepThread = t;
            t.start();
        }
    }
    private void runUsbKeepalive(Link owner) {
        while (!stopNow && link == owner && owner.overUsb && !owner.closed) {
            String host = prefs(this).getString("host", null);
            String ltB64 = getSecret(prefs(this), "lt");
            if (host == null || host.isEmpty() || ltB64.isEmpty()) return;
            java.net.Socket s = null;
            try {
                s = new java.net.Socket();
                s.connect(new java.net.InetSocketAddress(host, Link.PORT), 2500);
                s.setTcpNoDelay(true);
                s.setSoTimeout(25_000);
                synchronized (linkLock) {
                    if (usbKeepOwner != owner || owner.closed || stopNow) { s.close(); return; }
                    usbKeepSock = s;
                }
                String pid = phoneId();
                long ts = System.currentTimeMillis() / 1000L;
                byte[] lt = Base64.decode(ltB64, Base64.DEFAULT);
                byte[] kKeep = LinkCrypto.hkdf(lt, "keep");
                byte[] tag = LinkCrypto.auth(kKeep, "keepalive", (pid + ":" + ts).getBytes(java.nio.charset.StandardCharsets.UTF_8));
                byte[] hello = new JSONX().put2("v", 1).put2("mode", "keepalive")
                        .put2("id", pid).put2("ts", ts)
                        .put2("auth", Base64.encodeToString(tag, Base64.NO_WRAP))
                        .toString().getBytes(java.nio.charset.StandardCharsets.UTF_8);
                java.io.DataOutputStream dos = new java.io.DataOutputStream(s.getOutputStream());
                dos.writeInt(hello.length); dos.write(hello); dos.flush();
                java.io.DataInputStream dis = new java.io.DataInputStream(s.getInputStream());
                int n = dis.readInt();
                if (n <= 0 || n > 1024) break;
                byte[] reply = new byte[n]; dis.readFully(reply);
                JSONObject r = new JSONObject(new String(reply, java.nio.charset.StandardCharsets.UTF_8));
                if (r.optInt("ok") != 1) { FerryInput.log("usb: keepalive rejected"); return; }
                while (!stopNow && link == owner && owner.overUsb && !owner.closed) {
                    int fn = dis.readInt();
                    if (fn <= 0 || fn > 4096) break;
                    byte[] body = new byte[fn]; dis.readFully(body);
                }
            } catch (Exception ignored) {
                // Different network, Wi-Fi off, or VPN blocking LAN: back off quietly and let USB carry on.
            } finally {
                if (s != null) try { s.close(); } catch (Exception ignored) { }
                synchronized (linkLock) { if (usbKeepSock == s) usbKeepSock = null; }
            }
            if (!stopNow && link == owner && owner.overUsb && !owner.closed) {
                try { Thread.sleep(15_000); } catch (InterruptedException e) { return; }
            }
        }
    }
    private void stopUsbKeepalive(Link owner) {
        synchronized (linkLock) {
            if (owner != null && usbKeepOwner != owner) return;
            stopUsbKeepaliveLocked();
        }
    }
    private void stopUsbKeepaliveLocked() {
        usbKeepOwner = null;
        java.net.Socket s = usbKeepSock; usbKeepSock = null;
        if (s != null) try { s.close(); } catch (Exception ignored) { }
        Thread t = usbKeepThread; usbKeepThread = null;
        if (t != null) t.interrupt();
    }
    private void scheduleRetryAlarm(long inMs) {
        if (retryAlarm == null) retryAlarm = android.app.PendingIntent.getBroadcast(this, 7, new Intent(ACTION_RETRY).setPackage(getPackageName()),
                android.app.PendingIntent.FLAG_IMMUTABLE | android.app.PendingIntent.FLAG_UPDATE_CURRENT);
        // Inexact and allowed in Doze: needs no permission (Android spaces these out to about one per 9 min in deep Doze).
        getSystemService(android.app.AlarmManager.class).setAndAllowWhileIdle(android.app.AlarmManager.ELAPSED_REALTIME_WAKEUP,
                SystemClock.elapsedRealtime() + inMs, retryAlarm);
    }
    private void cancelRetryAlarm() { if (retryAlarm != null) getSystemService(android.app.AlarmManager.class).cancel(retryAlarm); }
    private String batteryState() {
        try {
            android.os.PowerManager pm = getSystemService(android.os.PowerManager.class);
            android.app.ActivityManager am = getSystemService(android.app.ActivityManager.class);
            int bucket = getSystemService(android.app.usage.UsageStatsManager.class).getAppStandbyBucket();
            return (pm.isIgnoringBatteryOptimizations(getPackageName()) ? "unrestricted" : "optimised")
                    + (am.isBackgroundRestricted() ? ", background restricted" : "") + ", standby bucket " + bucket
                    + (pm.isPowerSaveMode() ? ", battery saver on" : "");
        } catch (Exception e) { return "unknown (" + e + ")"; }
    }
    private int statusRedraws;
    private volatile boolean stopNow;
    private volatile Link usbLink;

    // ---------------------------------------------------------------- USB cable (Android Open Accessory)

    /** The Mac switched the phone into Ferry's accessory mode: run the link over the cable (preferred over Wi-Fi). */
    static void usbAttached(Context c, android.hardware.usb.UsbAccessory a) {
        LinkService s = instance;
        if (s == null) { ensure(c); new Handler(android.os.Looper.getMainLooper()).postDelayed(() -> { if (instance != null) instance.startUsb(a); }, 800); return; }
        s.startUsb(a);
    }

    private static boolean isFerryAccessory(android.hardware.usb.UsbAccessory a) {
        return a != null && "Ferry".equals(a.getManufacturer()) && "FerryLink".equals(a.getModel());
    }

    /** At start (e.g. after an update while plugged in): pick up an accessory that is already there. */
    private void checkUsbAccessory() {
        android.hardware.usb.UsbManager um = getSystemService(android.hardware.usb.UsbManager.class);
        android.hardware.usb.UsbAccessory[] list = um.getAccessoryList();
        if (list != null) for (android.hardware.usb.UsbAccessory a : list) if (isFerryAccessory(a) && um.hasPermission(a)) startUsb(a);
    }

    /** While Ferry's accessory is still attached and no cable link runs, open it again (a few tries, then the next plug-in). */
    private volatile long laneSwitchUntil;
    private int usbRetries;
    private void retryUsb() {
        Link u = usbLink;
        if (u != null && !u.closed) { usbRetries = 0; return; }
        // In File transfer the old accessory entry lingers but can't be opened; the next mode change brings it back.
        if (usbMtpAny) { usbRetries = 0; return; }
        // Fast lane is switching USB away from the cable link: don't fight it by reopening the accessory.
        if (SystemClock.elapsedRealtime() < laneSwitchUntil) { usbRetries = 0; return; }
        // 12-15 review: with USB tethering on, the cable carries IP and the link runs over it; the accessory can't open
        // (12-14: 20 tries, all ENODEV). Stop until the next plug-in or mode change. USB_STATE's rndis/ncm: every Android.
        if (FerryInput.usbTetherState(this) == 1) {
            if (usbRetries > 0) FerryInput.log("usb: tethering is on, the cable link waits (the link runs over the tether)");
            usbRetries = 0; return;
        }
        if (++usbRetries > 20) { usbRetries = 0; return; }
        android.hardware.usb.UsbAccessory[] list = getSystemService(android.hardware.usb.UsbManager.class).getAccessoryList();
        FerryInput.log("usb: retry " + usbRetries + ", accessory " + (list != null && list.length > 0 ? "attached" : "gone"));
        checkUsbAccessory();
    }

    synchronized void startUsb(android.hardware.usb.UsbAccessory a) {
        if (!isPaired(this) || !isFerryAccessory(a)) return;
        Link cur = usbLink;
        if (cur != null && !cur.closed) return;
        android.os.ParcelFileDescriptor p;
        try { p = getSystemService(android.hardware.usb.UsbManager.class).openAccessory(a); } catch (Exception e) { FerryInput.log("usb: open failed: " + e); return; }
        if (p == null) { FerryInput.log("usb: openAccessory gave nothing"); return; }
        Link l = new Link();
        usbLink = l;
        new Thread(() -> {
            SharedPreferences pr = prefs(this);
            try {
                l.keyring = keyring(this);
                l.openUsb(p, phoneId(), Build.MANUFACTURER + " " + Build.MODEL, Base64.decode(getSecret(pr, "lt"), Base64.DEFAULT));
            } catch (Exception e) { FerryInput.log("usb: handshake failed: " + e); l.close(); usbLink = null; main.postDelayed(this::retryUsb, 2000); return; }
            FerryInput.log("usb: link up");
            usbRetries = 0;
            Link old;
            synchronized (linkLock) { old = link; link = l; }   // before closing Wi-Fi, so its ending is seen as a hand-over
            if (old != null && old != l) old.close();
            session(l);
            usbLink = null;
            FerryInput.log("usb: link down, Wi-Fi takes over");
            main.postDelayed(this::retryUsb, 700);       // cable still in (the Mac reopened it): take it again
            if (link == null) { backoff = 1000; macQuit = false; worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop); }
        }, "ferry-usb").start();
    }

    /** The Mac app quit: retry slowly (it sends a wake when it starts again). */
    private volatile boolean macQuit;
    private volatile String busyWith;       // the phone the Mac served instead of this one (log once per change)
    private MediaPlayer ringer;
    private final Map<Integer, OutputStream> incoming = new HashMap<>();
    private final Map<Integer, String> incomingNames = new HashMap<>();
    private final Map<Integer, long[]> incomingSize = new HashMap<>();   // {expected, received}
    /** The incoming* maps belong to the link's reader thread; a cancel from the screen or a notification takes this too. */
    private final Object inLock = new Object();
    /** Every link file transfer on this phone, for the transfers view (MainActivity) and file_cancel. */
    static final Transfers board = new Transfers();
    /** Cancel all skips files still queued behind the running send: each queued send remembers the epoch it was queued in. */
    private volatile int sendEpoch;
    /** Cancels from the screen run here: never on fileSender (busy with the very send being cancelled) or main. */
    private final ExecutorService xferCtl = Executors.newSingleThreadExecutor();
    private NsdManager.DiscoveryListener discovery;
    private android.net.wifi.WifiManager.WifiLock wifiLock;
    private int transfers = 0;
    private synchronized boolean transferring() { return transfers > 0; }

    private synchronized void transferStarted() {
        if (transfers++ == 0) {
            wifiLock = getSystemService(android.net.wifi.WifiManager.class)
                    .createWifiLock(android.net.wifi.WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "ferry:transfer");
            wifiLock.acquire();
        }
    }

    private synchronized void transferEnded() {
        if (--transfers <= 0) { transfers = 0; if (wifiLock != null && wifiLock.isHeld()) wifiLock.release(); }
    }

    static SharedPreferences prefs(Context c) { return c.getSharedPreferences("link", MODE_PRIVATE); }
    static boolean isSecretKey(String k) {
        return k != null && (k.equals("lt") || k.startsWith("lt:") || k.equals("kr_priv")
                || k.equals("pushToken") || k.equals("pushEndpoint") || k.equals("upToken"));
    }
    static String getSecret(SharedPreferences p, String key) {
        String v = SecretBox.get(p, key);
        return v == null ? "" : v;
    }
    static void putSecret(SharedPreferences.Editor e, String key, String value) {
        SecretBox.put(e, key, value);
    }
    static boolean isPaired(Context c) { return prefs(c).contains("lt"); }

    @Override public void onCreate() {
        super.onCreate();
        instance = this;
        CopySignal.loadSyncAt(prefs(this).getLong("clipSyncAt", 0), System.currentTimeMillis());
        BleChannel.init(this);
        Crashes.start(this);
        try { Push.start(getApplicationContext()); } catch (Throwable t) { FerryInput.log("push: not started (" + t + ")"); }   // P3.3/P3.6
        // Half files from a process that died mid-transfer: only at start-up, when none are open or kept for a resume
        // (it ran on every cable retry before 0.4.147 and removed transfers still arriving over Wi-Fi).
        new Thread(this::dropOrphanedDownloads, "ferry-sweep").start();
        NotificationManager nm = getSystemService(NotificationManager.class);
        nm.createNotificationChannel(new NotificationChannel(CH_LINK, "Connection to your Mac", NotificationManager.IMPORTANCE_MIN));
        nm.createNotificationChannel(new NotificationChannel(CH_EVENTS, "Ring and files", NotificationManager.IMPORTANCE_HIGH));
        nm.createNotificationChannel(new NotificationChannel(CH_XFER, "File transfers in progress", NotificationManager.IMPORTANCE_LOW));
        startForeground(1, ongoing("Connecting…"), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE);
        HandlerThread t = new HandlerThread("link"); t.start();
        workerThread = t;
        worker = new Handler(t.getLooper());
        registerReceiver(battery, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
        fs.start();
        // 12-13 (P1.6): a new copy (after an update, the usual OEM flip) looks at once, link or not, so the prompt
        // can put it back before the Mac ever waits; it used to wait for the next session or unlock.
        main.postDelayed(() -> checkBattery(false), 1500);
        // Single USB_STATE receiver: logs settled USB mode, tracks File transfer picks, and updates usbPlugged.
        usbSettledAt = 0;
        BroadcastReceiver usbStateRx = new BroadcastReceiver() {
            String last = "", logged = "";
            long pickPendingUntil = 0;
            Runnable logState = () -> { };
            @Override public void onReceive(Context c, Intent i) {
                boolean connected = i.getBooleanExtra("connected", false);
                if (connected != usbStateOn) {
                    usbStateOn = connected;
                    Log.i(TAG, "usb state: connected=" + usbStateOn);
                    setUsbPlugged(usbStateOn);
                }
                android.os.Bundle b = i.getExtras(); if (b == null) return;
                StringBuilder sb = new StringBuilder();
                for (String k : new String[]{"connected", "configured", "accessory", "adb", "mtp", "ptp", "unlocked"})
                    if (b.getBoolean(k)) sb.append(k).append(' ');
                String now = sb.toString().trim();
                if (now.equals(last)) return;
                boolean files = b.getBoolean("mtp") && b.getBoolean("unlocked") && connected;
                if (last.contains("accessory") && files) {
                    FerryInput.log("usb: File transfer picked on the phone");
                    userPickedFiles = true;
                    send(json("usb_user_files"));
                } else if (!userPickedFiles && files && last.contains("mtp") && !last.contains("unlocked") && pickPendingUntil > SystemClock.elapsedRealtime()) {
                    FerryInput.log("usb: File transfer picked on the phone (data unlocked)");
                    userPickedFiles = true;
                    send(json("usb_user_files"));
                } else if (userPickedFiles && !files && !b.getBoolean("accessory") && connected) {
                    FerryInput.log("usb: File transfer ended on the phone");
                    send(json("usb_user_files_off"));
                }
                if (last.contains("accessory") && b.getBoolean("mtp") && !files) pickPendingUntil = SystemClock.elapsedRealtime() + 8000;
                if (!files) userPickedFiles = false;
                boolean settled = connected && b.getBoolean("configured") && !b.getBoolean("accessory");
                usbSettledAt = settled ? SystemClock.elapsedRealtime() : 0;
                last = now; usbMtp = files; usbMtpAny = b.getBoolean("mtp");
                String line = "usb state: " + (now.isEmpty() ? "unplugged" : now);
                main.removeCallbacks(logState);
                logState = () -> { if (!line.equals(logged)) { logged = line; FerryInput.log(line); } };
                main.postDelayed(logState, 600);
            }
        };
        registerReceiver(usbStateRx, new IntentFilter("android.hardware.usb.action.USB_STATE"), RECEIVER_EXPORTED);
        dynamicReceivers.add(usbStateRx);
        nightLoad();
        if (!getSystemService(android.os.PowerManager.class).isInteractive()) screenOffAt = SystemClock.elapsedRealtime();
        IntentFilter sf = new IntentFilter(Intent.ACTION_SCREEN_ON);
        sf.addAction(Intent.ACTION_SCREEN_OFF); sf.addAction(Intent.ACTION_USER_PRESENT);
        registerReceiver(screen, sf, RECEIVER_NOT_EXPORTED);
        MirrorService.restoreBrightness(this);
        if (isPaired(this)) worker.post(this::connectLoop);
        // Wi-Fi back (or a new network): try at once instead of waiting out the backoff.
        netCallback = new android.net.ConnectivityManager.NetworkCallback() {
            @Override public void onAvailable(android.net.Network n) {
                Log.i(TAG, "network available");
                if (linkDown() && downAtElapsed != 0) FerryInput.log("network: back", true);
                nightEnded("the network came back");
                if (link == null || link.closed) { backoff = 1000; macQuit = false; lastDiscovery = 0; worker.removeCallbacksAndMessages(null); worker.post(LinkService.this::connectLoop); }
            }
            @Override public void onBlockedStatusChanged(android.net.Network n, boolean blocked) {
                if (blocked == blockedNow) return;
                blockedNow = blocked;
                FerryInput.log("network: Android " + (blocked ? "blocked" : "unblocked") + " Ferry's network", true);
                if (blocked) nightLost(); else nightEnded("Android unblocked it");
                if (!blocked) reconnectNow("network unblocked", true);
            }
            @Override public void onLost(android.net.Network n) {
                Log.i(TAG, "network lost");
                FerryInput.log("network: lost" + (linkDown() ? "" : " (the link was up)"), true);
                nightLost();
                Link l = link; if (l != null) l.close();
            }
        };
        getSystemService(android.net.ConnectivityManager.class).registerDefaultNetworkCallback(netCallback);
        BroadcastReceiver retryRx = new BroadcastReceiver() {
            @Override public void onReceive(Context c, Intent i) { if (linkDown()) { reconnectNow("timer", false); BleChannel.tick(); } }
        };
        registerReceiver(retryRx, new IntentFilter(ACTION_RETRY), RECEIVER_NOT_EXPORTED);
        dynamicReceivers.add(retryRx);
        // P4.6: Bluetooth turned on: the beacon comes back by itself with the last token; off: the Mac is told at once.
        BroadcastReceiver btRx = new BroadcastReceiver() {
            @Override public void onReceive(Context c, Intent i) {
                int st = i.getIntExtra(android.bluetooth.BluetoothAdapter.EXTRA_STATE, -1);
                byte[] tok = presenceToken;
                if (st == android.bluetooth.BluetoothAdapter.STATE_ON && PresenceState.restartOnBluetoothOn(tok != null, !linkDown())) {
                    PresenceBeacon.stop(LinkService.this);          // a stale advertiser from before the switch
                    startPresence(tok, "bluetooth on");
                } else if (st == android.bluetooth.BluetoothAdapter.STATE_OFF && tok != null) {
                    PresenceBeacon.stop(LinkService.this);
                    if (!linkDown()) startPresence(tok, "bluetooth off");
                }
            }
        };
        registerReceiver(btRx, new IntentFilter(android.bluetooth.BluetoothAdapter.ACTION_STATE_CHANGED), RECEIVER_EXPORTED);
        dynamicReceivers.add(btRx);
        IntentFilter pf = new IntentFilter(android.os.PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED);
        pf.addAction(android.os.PowerManager.ACTION_POWER_SAVE_MODE_CHANGED); pf.addAction(Intent.ACTION_POWER_CONNECTED);
        BroadcastReceiver pwrRx = new BroadcastReceiver() {
            @Override public void onReceive(Context c, Intent i) {
                android.os.PowerManager pm = getSystemService(android.os.PowerManager.class);
                String a = String.valueOf(i.getAction());
                if (a.equals(android.os.PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)) {
                    boolean idle = pm.isDeviceIdleMode();
                    FerryInput.log("doze: " + (idle ? "on" : "off") + (linkDown() ? " (link down)" : ""), true);
                    if (!idle) reconnectNow("Doze ended", true);
                } else if (a.equals(android.os.PowerManager.ACTION_POWER_SAVE_MODE_CHANGED)) {
                    FerryInput.log("battery saver: " + (pm.isPowerSaveMode() ? "on" : "off"), true);
                } else reconnectNow("charger plugged in", true);
            }
        };
        registerReceiver(pwrRx, pf, RECEIVER_EXPORTED);
        dynamicReceivers.add(pwrRx);
        main.postDelayed(this::keepalive, 25_000);
        main.postDelayed(this::cableWatch, 1000);
        startPauseWatch();
        startWakeListener();
        android.content.IntentFilter uf = new android.content.IntentFilter(android.hardware.usb.UsbManager.ACTION_USB_ACCESSORY_DETACHED);
        BroadcastReceiver usbDetachRx = new BroadcastReceiver() {
            @Override public void onReceive(Context c, Intent i) { Link u = usbLink; if (u != null) { Log.i(TAG, "usb accessory detached"); u.close(); } }
        };
        registerReceiver(usbDetachRx, uf, RECEIVER_EXPORTED);
        dynamicReceivers.add(usbDetachRx);
        checkUsbAccessory();
    }
    /** elapsedRealtime of the last USB change that left the phone configured outside the cable link; 0 otherwise. */
    static volatile long usbSettledAt = 0;
    /** usbMtp: File transfer with its data unlocked (a pick or Ferry's fast lane); usbMtpAny: the MTP function at all. */
    private volatile boolean usbPlugged, usbStateOn, usbMtp, usbMtpAny, userPickedFiles;
    boolean inFileMode() { return usbMtp; }
    /** The phone's Wi-Fi IPv4 address, or "" when it has none (the Mac checks it shares that network before the fast lane). */
    private String wifiIp() {
        try {
            android.net.ConnectivityManager cm = getSystemService(android.net.ConnectivityManager.class);
            for (android.net.Network n : cm.getAllNetworks()) {
                android.net.NetworkCapabilities nc = cm.getNetworkCapabilities(n);
                if (nc == null || !nc.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI)) continue;
                android.net.LinkProperties lp = cm.getLinkProperties(n);
                if (lp == null) continue;
                for (android.net.LinkAddress a : lp.getLinkAddresses())
                    if (a.getAddress() instanceof java.net.Inet4Address)
                        return a.getAddress().getHostAddress() + "/" + a.getPrefixLength();
            }
        } catch (Exception e) { FerryInput.log("wifi: address check failed: " + e); }
        return "";
    }
    private void setUsbPlugged(boolean on) {
        if (on == usbPlugged) return;
        usbPlugged = on;
        Link l = link;
        if (l != null && !l.overUsb) send(json("usb").put2("connected", on));
    }

    /** The Mac (re)starting or waking sends a UDP "ferry-wake" here: connect at once instead of waiting out the backoff. */
    static final int WAKE_PORT = 47131;
    /** SECURITY.md fix 7 (v2): a wake must carry a fresh nonce and a tag made with one of this phone's pairing secrets.
     *  Until the first v2 wake arrives (a Mac before 0.4.147) a bare or v1 one is still taken; after that, never again. */
    private final java.util.LinkedHashMap<String, Long> seenWakeNonces = new java.util.LinkedHashMap<>();
    private boolean wakeTrusted(String msg) {
        SharedPreferences p = prefs(this);
        WakeTag.Wake w = WakeTag.parse(msg);
        if (w == null) {
            if (p.getBoolean("wakeTag2Seen", false)) { logRefusedWake("no tag"); return false; }
            return true;
        }
        java.util.List<byte[]> keys = new java.util.ArrayList<>();
        for (java.util.Map.Entry<String, ?> e : p.getAll().entrySet())
            if ((e.getKey().equals("lt") || e.getKey().startsWith("lt:")) && e.getValue() instanceof String)
                try {
                    String s = getSecret(p, e.getKey());
                    if (!s.isEmpty()) keys.add(Base64.decode(s, Base64.DEFAULT));
                } catch (Exception ignored) { }
        if (!WakeTag.ok(w, keys, System.currentTimeMillis())) { logRefusedWake("tag doesn't verify (or clocks over 5 min apart)"); return false; }
        long wallNow = System.currentTimeMillis();
        synchronized (seenWakeNonces) {
            if (seenWakeNonces.isEmpty()) loadWakeNonces(p, wallNow);
            for (java.util.Iterator<Long> it = seenWakeNonces.values().iterator(); it.hasNext(); ) if (wallNow - it.next() > 11 * 60_000L) it.remove();
            if (seenWakeNonces.containsKey(w.nonceHex)) { logRefusedWake("a repeat"); return false; }
            seenWakeNonces.put(w.nonceHex, wallNow);
            while (seenWakeNonces.size() > 64) {
                java.util.Iterator<String> it = seenWakeNonces.keySet().iterator();
                if (it.hasNext()) { it.next(); it.remove(); }
            }
            saveWakeNonces(p);
        }
        long now = SystemClock.elapsedRealtime();
        if (!p.getBoolean("wakeTag2Seen", false)) p.edit().putBoolean("wakeTag2Seen", true).apply();
        if (now - acceptedWakeLogged > 60_000) { acceptedWakeLogged = now; FerryInput.log("wake: signed " + (w.privnet ? "privnet " : "") + "wake verified"); }
        return true;
    }
    private void loadWakeNonces(SharedPreferences p, long wallNow) {
        String raw = p.getString("wakeNonces", "");
        if (raw == null || raw.isEmpty()) return;
        for (String item : raw.split(",")) {
            int sep = item.indexOf(':');
            if (sep <= 0) continue;
            try {
                long ts = Long.parseLong(item.substring(sep + 1));
                if (wallNow - ts <= 11 * 60_000L && ts <= wallNow + 60_000L) seenWakeNonces.put(item.substring(0, sep), ts);
            } catch (NumberFormatException ignored) { }
        }
    }
    private void saveWakeNonces(SharedPreferences p) {
        StringBuilder sb = new StringBuilder();
        for (java.util.Map.Entry<String, Long> e : seenWakeNonces.entrySet()) {
            if (sb.length() > 0) sb.append(',');
            sb.append(e.getKey()).append(':').append(e.getValue());
        }
        p.edit().putString("wakeNonces", sb.toString()).apply();
    }
    private long refusedWakeLogged, acceptedWakeLogged;
    private void logRefusedWake(String why) {
        long now = SystemClock.elapsedRealtime();
        if (now - refusedWakeLogged > 60_000) { refusedWakeLogged = now; FerryInput.log("wake: ignored one (" + why + ")"); }
    }
    private long lastWake;
    private volatile String wakeHost;
    private void startWakeListener() {
        Thread t = new Thread(() -> {
            try (java.net.DatagramSocket ds = new java.net.DatagramSocket(WAKE_PORT)) {
                wakeSocket = ds;
                byte[] buf = new byte[128];
                while (!ds.isClosed()) {
                    java.net.DatagramPacket pk = new java.net.DatagramPacket(buf, buf.length);
                    ds.receive(pk);
                    String msg = new String(pk.getData(), 0, pk.getLength(), java.nio.charset.StandardCharsets.UTF_8);
                    if (!msg.startsWith("ferry-wake") || !isPaired(this)) continue;
                    if (!wakeTrusted(msg)) continue;            // SECURITY.md fix 7
                    long now = android.os.SystemClock.elapsedRealtime();
                    Link cur = link;
                    // Step 4: the Mac joined this phone's private network and says so from there: move the link onto it.
                    if (msg.startsWith("ferry-wake privnet") && PrivNet.active() && pk.getAddress() != null) {
                        if ((cur != null && !cur.closed && pk.getAddress().equals(cur.peer())) || now - lastWake < 1000) continue;
                        lastWake = now;
                        wakeHost = pk.getAddress().getHostAddress();
                        PrivNet.wokeBy(wakeHost);
                        if (cur != null && !cur.closed && !cur.overUsb) { FerryInput.log("privnet: the Mac is on this phone's private network; moving the link there", true); cur.close(); }
                        backoff = 1000; macQuit = false;
                        worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop);
                        continue;
                    }
                    // The Mac only sends a wake when it has no session. A cable session that has heard nothing for 3 s
                    // is then a dead one (the Mac's port dropped it): end it now rather than after 35 s of silence.
                    if (cur != null && !cur.closed && cur.overUsb && now - cur.lastRx > 3000) {
                        FerryInput.log("usb: the Mac has no session but the cable link is silent; ending it", true);
                        cur.close(); continue;      // its thread starts Wi-Fi and retries the cable
                    }
                    // Same for Wi-Fi: a wake from the very Mac this session talks to means the Mac restarted and its goodbye
                    // was lost on the way (seen 12-10: 22 s until the read timed out). Not in a session's first 3 s, which
                    // may be the reply to this same wake.
                    if (cur != null && !cur.closed && !cur.overUsb && now - cur.born > 3000 && pk.getAddress() != null
                            && pk.getAddress().equals(cur.peer())) {
                        FerryInput.log("reconnect: the Mac restarted (its wake reached an old session); reconnecting now", true);
                        cur.close();
                        lastWake = now;
                        wakeHost = pk.getAddress().getHostAddress();
                        backoff = 1000; macQuit = false;
                        worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop);
                        continue;
                    }
                    // Step 4: the session is over the phone's private network, but the Mac wakes us from somewhere else: it
                    // left (12-11: its owner picked the usual Wi-Fi from the menu bar) and the session is dead; its goodbye
                    // went out on the network it had just left. Reconnect to it now, not after the 17 s read timeout.
                    String pv = PrivNet.wakePeer();
                    if (cur != null && !cur.closed && !cur.overUsb && pv != null && pk.getAddress() != null && cur.peer() != null
                            && pv.equals(cur.peer().getHostAddress()) && !pk.getAddress().equals(cur.peer())) {
                        FerryInput.log("privnet: the Mac woke the phone from another network; its private session is gone, reconnecting there", true);
                        cur.close();
                        lastWake = now;
                        wakeHost = pk.getAddress().getHostAddress();
                        backoff = 1000; macQuit = false;
                        worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop);
                        continue;
                    }
                    if (now - lastWake < 1000 || (cur != null && !cur.closed)) continue;
                    lastWake = now;
                    // Connect back to whoever woke us: over Wired Internet the Mac is on the cable's network, not Wi-Fi.
                    wakeHost = pk.getAddress() != null ? pk.getAddress().getHostAddress() : null;
                    Log.i(TAG, "wake from the Mac at " + wakeHost);
                    backoff = 1000; macQuit = false;
                    worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop);
                }
            } catch (Exception e) { Log.i(TAG, "wake listener ended: " + e); }
        }, "ferry-wake");
        t.setDaemon(true); t.start();
    }

    private volatile Link pairingLink;
    private volatile int pairEpoch;

    @Override public int onStartCommand(Intent i, int flags, int startId) {
        if (i == null) return START_STICKY;
        String a = i.getAction();
        if (ACTION_PAIR.equals(a)) {
            String host = i.getStringExtra("host"), code = i.getStringExtra("code");
            final int epoch = ++pairEpoch;
            final Link prevPair = pairingLink, prevLink = link;
            if (prevPair != null || prevLink != null) {
                new Thread(() -> {
                    if (prevPair != null) prevPair.close();
                    if (prevLink != null && prevLink != prevPair) prevLink.close();
                }, "ferry-pair-cancel").start();
            }
            worker.removeCallbacksAndMessages(null);
            pairPending = true;
            // No code: ask the Mac to add this phone to its Ferry devices instead (device keyring).
            worker.post(() -> {
                try {
                    if (epoch != pairEpoch) return;
                    if (code == null || code.isEmpty()) join(host, epoch);
                    else pair(host, code, epoch);
                } finally {
                    if (epoch == pairEpoch) pairPending = false;
                }
            });
        } else if (ACTION_SEND_TEXT.equals(a)) {
            String key = i.getStringExtra("textKey");
            String text;
            if (key != null) { synchronized (pendingClipTexts) { text = pendingClipTexts.remove(key); } }
            else text = i.getStringExtra("text");
            if (text != null) sendClipText(text, i.getBooleanExtra("auto", false));
        } else if (ACTION_SEND_FILE.equals(a)) {
            Uri u = i.getData();
            boolean clip = i.getBooleanExtra("clip", false);
            boolean auto = i.getBooleanExtra("auto", false);
            if (u != null && clip && !(auto && clipState.isSameConfirmedFile(u.toString()))) queueSend(u, true, -1, null, 1, false);
            else if (u != null && !clip) queueSend(u, false, -1, i.getStringExtra("share"), i.getIntExtra("shareN", 1), false);
        } else if (ACTION_LANE.equals(a)) {           // 12-13: the lane question's answer (its notification or LaneAskActivity)
            laneAnswered(i.getStringExtra("key"), i.getBooleanExtra("fast", false));
        } else if (ACTION_CANCEL_XFER.equals(a)) {
            String key = i.getStringExtra("key");
            if ("*".equals(key)) cancelAllTransfers(); else if (key != null) cancelTransfer(key);
        } else if (ACTION_STOP_RING.equals(a)) {
            stopRing();
        }
        return START_STICKY;
    }

    @Override public IBinder onBind(Intent i) { return null; }

    @Override public void onDestroy() {
        stopNow = true;
        pauseWatchStop = true;
        main.removeCallbacksAndMessages(null);
        instance = null;
        PrivNet.shutdown();
        cancelRetryAlarm();
        stopUsbKeepalive(null);
        releaseUsbWake(null);
        if (link != null) link.close();
        java.net.DatagramSocket ws = wakeSocket; wakeSocket = null;
        if (ws != null) try { ws.close(); } catch (Exception ignored) { }
        Thread pw = pauseWatchThread; pauseWatchThread = null;
        if (pw != null) pw.interrupt();
        if (netCallback != null) {
            try { getSystemService(android.net.ConnectivityManager.class).unregisterNetworkCallback(netCallback); } catch (Exception ignored) { }
            netCallback = null;
        }
        try { unregisterReceiver(battery); } catch (Exception ignored) { }
        try { unregisterReceiver(screen); } catch (Exception ignored) { }
        for (BroadcastReceiver rx : dynamicReceivers) { try { unregisterReceiver(rx); } catch (Exception ignored) { } }
        dynamicReceivers.clear();
        stopDiscovery();
        if (smsObserver != null) { try { getContentResolver().unregisterContentObserver(smsObserver); } catch (Exception ignored) { } smsObserver = null; }
        stopV2Subsystems();
        if (workerThread != null) { workerThread.quitSafely(); workerThread = null; }
        fs.shutdown();
        sender.shutdown();
        fileSender.shutdown();
        smsWork.shutdown();
        xferCtl.shutdown();
        laneWorker.shutdown();
        super.onDestroy();
    }

    // ---------------------------------------------------------------- connection

    private void pair(String host, String code, int epoch) {
        if (link != null) link.close();
        Keyring kr = keyring(this);             // made (and the old pairing's secret filed under its Mac) before "lt" changes
        Link l = new Link();
        pairingLink = l;
        try {
            if (epoch != pairEpoch) return;
            setStatus("Pairing with " + host + "…");
            l.open(host, phoneId(), Build.MANUFACTURER + " " + Build.MODEL, code, null);
            if (epoch != pairEpoch) { l.close(); return; }
            String oldMac = prefs(this).getString("macId", null);
            if (oldMac != null && !oldMac.equals(l.macId)) Companion.forget(this);   // a different Mac: offer the new one
            SharedPreferences.Editor pe = prefs(this).edit();
            putSecret(pe, "lt", Base64.encodeToString(l.newSecret, Base64.NO_WRAP));
            pe.putString("host", host).putString("macId", l.macId).putString("macName", l.macName).apply();
            if (kr != null) kr.savePairing(l.macId, l.newSecret);
            Log.i(TAG, "paired with " + l.macName);
            if (pairingLink == l) pairingLink = null;
            session(l);
        } catch (Exception e) {
            if (epoch != pairEpoch) { l.close(); return; }
            Log.w(TAG, "pairing failed", e);
            setStatus("Pairing didn't finish. Check that the code matches the one on the Mac and that both are on the same Wi-Fi, then try again.");
            l.close();
        } finally {
            if (pairingLink == l) pairingLink = null;
        }
        if (epoch == pairEpoch) worker.post(this::connectLoop);
    }

    // ---------------------------------------------------------------- device keyring (ecosystem plan step 3)

    private static Keyring keyringInstance;
    /** This phone's device keyring (identity key + member list, in the "link" prefs); null if the key can't be made. */
    /** SECURITY.md fix 5: the person drops this phone's trust in every Mac (lost or stolen Mac): the pairing secrets,
     *  the keyring identity and list, and the companion association. Pairing again with a code starts fresh. */
    static void forgetMac(Context c, String macId) {
        if (macId == null || macId.isEmpty()) return;
        Keyring kr = keyring(c);
        if (kr != null) kr.removeMac(macId);
        SharedPreferences p = prefs(c);
        boolean wasActive = macId.equals(p.getString("macId", null));
        SharedPreferences.Editor e = p.edit().remove("lt:" + macId);
        if (wasActive) e.remove("lt").remove("macId").remove("macName").remove("host");
        e.apply();
        LinkService s = instance;
        if (wasActive) {
            Companion.forget(c);
            if (s != null) {
                Link cur = s.link;
                if (cur != null) new Thread(cur::close, "ferry-forget-one").start();
                s.setStatus("Removed Mac. Pair another Mac or choose one to continue.");
            }
        } else if (s != null && kr != null) {
            s.send(json("keyring").put2("list", kr.text()));
        }
        FerryInput.log("forgot one paired Mac (the person's choice)");
    }

    static void forgetAllMacs(Context c) {
        SharedPreferences p = prefs(c);
        SharedPreferences.Editor e = p.edit();
        for (String k : p.getAll().keySet())
            if (k.equals("lt") || k.startsWith("lt:") || k.startsWith("kr_") || k.equals("macId") || k.equals("macName") || k.equals("host") || k.equals("wakeTag2Seen")) e.remove(k);
        e.commit();
        synchronized (LinkService.class) { keyringInstance = null; }
        Companion.forget(c);
        LinkService s = instance;
        // Closing a relay link writes a close frame: never on the UI thread (review 12-11 #9).
        if (s != null) { Link cur = s.link; if (cur != null) new Thread(cur::close, "ferry-forget").start(); s.setStatus("Not paired. Pair a Mac to use Ferry."); }
        FerryInput.log("forgot every Mac (the person's choice)");
    }

    static synchronized Keyring keyring(Context c) {
        if (keyringInstance == null) try {
            SharedPreferences p = prefs(c);
            keyringInstance = new Keyring(new Keyring.Store() {
                public String get(String k) { return isSecretKey(k) ? SecretBox.get(p, k) : p.getString(k, null); }
                public void put(String k, String v) {
                    SharedPreferences.Editor e = p.edit();
                    if (v == null) e.remove(k);
                    else if (isSecretKey(k)) putSecret(e, k, v);
                    else e.putString(k, v);
                    e.apply();
                }
            }, phoneIdOf(c), Build.MANUFACTURER + " " + Build.MODEL);
        } catch (Exception e) { Log.w(TAG, "keyring unavailable: " + e); }
        return keyringInstance;
    }

    /** No code: asks the Mac to add this phone to its Ferry devices; its person clicks Add when both show the same number. */
    private void join(String host, int epoch) { join(host, true, epoch); }
    private void join(String host, boolean retry, int epoch) {
        if (link != null) link.close();
        Keyring kr = keyring(this);
        Link l = new Link();
        pairingLink = l;
        try {
            if (epoch != pairEpoch) return;
            if (kr == null) throw new Exception("this phone can't make its device key");
            setStatus("Asking the Mac to add this phone…");
            l.join(host, kr, (sas, mac) -> {
                if (epoch == pairEpoch) setStatus("Click Add on " + mac + " if it shows " + sas.substring(0, 3) + " " + sas.substring(3) + ".");
            });
            if (epoch != pairEpoch) { l.close(); return; }
            String oldMac = prefs(this).getString("macId", null);
            if (oldMac != null && !oldMac.equals(l.macId)) Companion.forget(this);   // a different Mac: offer the new one
            SharedPreferences.Editor pe = prefs(this).edit();
            putSecret(pe, "lt", Base64.encodeToString(l.newSecret, Base64.NO_WRAP));
            pe.putString("host", host).putString("macId", l.macId).putString("macName", l.macName).apply();
            FerryInput.log("keyring: " + l.macName + " added this phone to its Ferry devices");
            setStatus("Added. Connecting to " + l.macName + "…");
        } catch (Exception e) {
            l.close();
            if (epoch != pairEpoch) return;
            if (retry && kr != null && "removed before: new key needed".equals(e.getMessage())) {
                // This phone was removed once: it makes a new key and asks again (the person sees one ask).
                try { kr.renew(); FerryInput.log("keyring: made a new key to join again"); join(host, false, epoch); return; }
                catch (Exception e2) { Log.w(TAG, "renew failed", e2); }
            }
            Log.w(TAG, "join failed", e);
            setStatus("Not added: " + e.getMessage());
        } finally {
            if (pairingLink == l) pairingLink = null;
            l.close();
        }
        if (epoch == pairEpoch) worker.post(this::connectLoop);
    }

    /** A Mac's list (on every session, and after each change). Merge it, answer when this phone knows more, and let go
     *  of this phone's Mac if it was removed from the devices. */
    private void keyringHeard(JSONObject m) {
        Keyring k = keyring(this);
        String text = m.optString("list");
        Keyring.KList l = Keyring.KList.parse(text);
        if (k == null || l == null) return;
        Link active = link;
        String senderMac = (active != null && active.macId != null && !active.macId.isEmpty())
                ? active.macId : prefs(this).getString("macId", null);
        if (k.merge(l, senderMac)) FerryInput.log("keyring: " + k.list().live().size() + " devices now (version " + k.list().version() + ")");
        for (Keyring.Member a : k.lastArrivals)                 // trust gap: a device that came in a list, not a confirm
            FerryInput.log("keyring: " + a.kind + " " + a.name + " (key " + a.fp().substring(0, 8) + ") arrived in the Mac's list");
        // Removed once, then paired again with a code: a new key joins this phone to the devices again.
        if (k.selfRemoved()) try { k.renew(); FerryInput.log("keyring: this phone was removed before; made a new key"); } catch (Exception e) { Log.w(TAG, "renew failed", e); }
        if (!k.text().equals(text)) send(json("keyring").put2("list", k.text()));
        SharedPreferences p = prefs(this);
        String mac = p.getString("macId", null);
        if (mac != null && k.list().isTombstoned(mac)) {   // removed, not only unsigned (a code pairing is its own trust)
            String name = p.getString("macName", "Your Mac");
            FerryInput.log("keyring: " + name + " was removed from the Ferry devices; forgetting it");
            p.edit().remove("lt").remove("macId").remove("host").apply();
            Companion.forget(this);
            Link cur = link; if (cur != null) cur.close();
            setStatus(name + " was removed from your Ferry devices. Pair or join it again to use it.");
        }
    }

    /** Brings the link back whenever Android revives Ferry's process (after a force-stop, a crash or memory pressure). */
    // ---------------------------------------------------------------- P3.4: far apart through the relay
    /** Next relay try (elapsedRealtime) and the wait after it: 30 s doubling to 30 min while the Mac stays away (it
     *  may just be asleep: every try costs a TLS connection and relay quota, review 12-11 #2); a push wake resets it. */
    private long relayNextTry, relayWait = 30_000, relayEndedAt;
    /** 12-13 live: when this process started. Right after an update the Mac opens its room within a second or two of
     *  the phone's first try; an 8 s wait missed it by a second and the next try was 30 s away (44 s to link). For the
     *  first 2 minutes a missed try is tried again 5 s later. (A 25 s wait was worse, 32 s: the first hello can reach the
     *  Mac's old relay socket, still in the room until the old session closes, and is never answered.) */
    private static final long PROCESS_START = SystemClock.elapsedRealtime();
    static final long FRESH_MS = 120_000, FRESH_RETRY_MS = 5_000;
    static boolean freshStart(long now, long started) { return now - started < FRESH_MS; }
    /** When a push woke the phone: the Mac opens its room every 20 s, so a woken try waits up to 25 s for it. */
    private long pushWokeAt;
    private volatile boolean probing;
    /** Every hand-over between links (cable, Wi-Fi, relay, nearby probe) goes through this lock (review 12-11 #3). */
    final Object linkLock = new Object();
    /** wss:// anywhere; ws:// only to a private IPv4 network (tests), as on the Mac. */
    static boolean relayAllowed(String u) {
        if (u == null || u.isEmpty()) return false;
        try {
            java.net.URI x = new java.net.URI(u);
            String h = x.getHost();
            if (h == null) return false;
            if ("wss".equals(x.getScheme())) return true;
            if (!"ws".equals(x.getScheme())) return false;
            String[] p = h.split("\\.");
            if (p.length != 4) return false;
            int a = Integer.parseInt(p[0]), b = Integer.parseInt(p[1]);
            return a == 10 || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31);
        } catch (Exception e) { return false; }
    }

    /** On the worker thread, after nearby tries failed: a session through the relay, run until it ends. */
    private boolean tryRelay() {
        SharedPreferences p = prefs(this);
        String u = p.getString("relayURL", "");
        long now = SystemClock.elapsedRealtime();
        if (!relayAllowed(u) || now < relayNextTry) return false;
        boolean fresh = freshStart(now, PROCESS_START);
        if (fresh) relayNextTry = now + FRESH_RETRY_MS;
        else { relayNextTry = now + relayWait; relayWait = Math.min(relayWait * 2, 30 * 60_000); }
        byte[] lt = Base64.decode(getSecret(p, "lt"), Base64.DEFAULT);
        Link l = new Link();
        try {
            l.keyring = keyring(this);
            // 12-12: woken 7 s before the Mac's room opened, an 8 s wait gave up just as the Mac came (45 s to link).
            // 12-12 live: right after a relay session ended the Mac opens a new room within seconds; an 8 s wait gave
            // up 1 s before it (the relay held our hello for it), then waited 30 s more. Wait as long as when woken.
            boolean woken = (pushWokeAt != 0 && now - pushWokeAt < 60_000) || (relayEndedAt != 0 && now - relayEndedAt < 60_000);
            RelaySocket rs = RelaySocket.connect(u, lt, "phone", 8000);
            l.openRelay(rs, phoneId(), Build.MANUFACTURER + " " + Build.MODEL, lt, woken ? 25_000 : 8000);
            { final Link rl = l; rs.onNote = note -> directOffer(rl, rs, note); }      // P3.5: directOffer checks the switch, so turning it on mid-link works
        } catch (Exception e) {
            FerryInput.log("relay: no link (" + e.getMessage() + ")");
            l.close();
            return false;
        }
        synchronized (linkLock) {
            Link cur = link;
            if (cur != null && !cur.closed) { l.close(); return true; }     // a nearby link came meanwhile: keep it
            link = l;
        }
        FerryInput.log("relay: link up (far apart)");
        backoff = 1000; macQuit = false; relayWait = 30_000;
        new Thread(() -> {
            session(l);
            // 12-12 live: the next try was booked when this one started (30 s or more), so a session that ended sooner
            // (a cut, or the Mac saying this session is over) waited out the rest: 25–62 s to relink. The Mac was there
            // a moment ago: the next relay try may go at once (one try; if the Mac is gone, the back-off starts again).
            relayNextTry = 0; relayWait = 30_000; relayEndedAt = SystemClock.elapsedRealtime();
            if (link == null) { backoff = 1000; worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop); }
        }, "ferry-relay").start();
        return true;
    }

    // ---------------------------------------------------------------- P3.5: direct path (draft, off by default)
    /** The relay link kept while a direct one runs; the link goes back to it when the direct path ends. */
    private volatile Link relayStandby;
    private volatile boolean directBusy;
    /** The switch: pref "directPath", off unless set. Off: no socket, nothing said in "info", offers ignored. */
    static boolean directOn(Context c) { return prefs(c).getBoolean("directPath", false); }

    /** The Mac's offer arrived on the relay link (class 1, on its reader thread): answer and punch on a worker. */
    private void directOffer(Link relay, RelaySocket rs, byte[] note) {
        if (directBusy || !directOn(this) || relay.noteRx == null) return;
        directBusy = true;
        new Thread(() -> {
            try {
                byte[] lt = Base64.decode(getSecret(prefs(this), "lt"), Base64.DEFAULT);
                DirectAttempt a = new DirectAttempt(lt, relay.noteTx, relay.noteRx, rs::sendNote,
                        DirectPath.Stun.DEFAULT_HOST, DirectPath.Stun.DEFAULT_PORT, null, 2000);
                DirectStream ds = a.answer(note);
                if (ds == null) { FerryInput.log("direct: no path (" + a.why + "); staying on the relay"); return; }
                Link d = new Link();
                d.keyring = keyring(this);
                try { d.openDirect(ds, phoneId(), Build.MANUFACTURER + " " + Build.MODEL, lt); }
                catch (Exception e) { FerryInput.log("direct: handshake failed (" + e.getMessage() + "); staying on the relay"); d.close(); return; }
                synchronized (linkLock) {
                    if (link != relay || relay.closed) { d.close(); return; }
                    relayStandby = relay; link = d;
                }
                FerryInput.log("direct: path up; the relay link waits as the fallback");
                session(d);
                if (link == null) { backoff = 1000; worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop); }
            } catch (Exception e) { FerryInput.log("direct: " + e.getMessage()); }
            finally { directBusy = false; }
        }, "ferry-direct").start();
    }

    void sendInfo() {
        boolean isTablet = getResources().getConfiguration().smallestScreenWidthDp >= 600;
        send(json("info").put2("model", Build.MANUFACTURER + " " + Build.MODEL).put2("android", Build.VERSION.RELEASE)
                .put2("input", FerryInput.on()).put2("inputPaused", FerryInput.pausedForPayment(this)).put2("inputSwitched", FerryInput.switchedOn(this)).put2("userFiles", userPickedFiles && usbMtp).put2("files", FsServer.allowed()).put2("ver", appVersion())
                .put2("companion", Companion.state(this)).put2("tablet", isTablet).put2("direct", directOn(this) ? 1 : null));      // P3.5: offers welcome
    }

    /** Far apart on the relay and something says the Mac may be near (Wi-Fi change, wake, Bluetooth): try nearby once
     *  on its own thread; a nearby link replaces the relay one at once, like the cable replaces Wi-Fi. */
    private void probeNearby(String why) {
        if (probing) return;
        String host = wakeHost != null ? wakeHost : prefs(this).getString("host", null);
        if (host == null) return;
        probing = true;
        new Thread(() -> {
            Link l = new Link();
            try {
                SharedPreferences p = prefs(this);
                l.keyring = keyring(this);
                l.open(host, phoneId(), Build.MANUFACTURER + " " + Build.MODEL, null, Base64.decode(getSecret(p, "lt"), Base64.DEFAULT));
            } catch (Exception e) { l.close(); probing = false; return; }
            probing = false;
            Link old;
            synchronized (linkLock) {
                old = link;
                // Only replace the relay link: if the cable (or anything else) took over meanwhile, it wins.
                if (old == null || old.closed || !(old.viaRelay || old.viaDirect)) { l.close(); return; }
                link = l;
            }
            FerryInput.log("relay: nearby link back (" + why + "); leaving the relay");
            old.close();
            Link sb = relayStandby; relayStandby = null; if (sb != null) sb.close();      // P3.5: the waiting relay link too
            session(l);
            if (link == null) { backoff = 1000; worker.removeCallbacksAndMessages(null); worker.post(this::connectLoop); }
        }, "ferry-nearby").start();
    }

    /** P3.3: a push (FCM or UnifiedPush) says the Mac wants the phone: start Ferry and connect now. */
    static void wakeFromPush(Context c, String via) {
        FerryInput.log("push: wake (" + via + ")");
        LinkService s0 = instance;
        if (s0 != null) { s0.relayNextTry = 0; s0.relayWait = 30_000; s0.pushWokeAt = SystemClock.elapsedRealtime(); }      // the Mac asked: the relay is worth a try now
        if (s0 != null) s0.main.post(() -> s0.checkBattery(false));     // 12-13: a held request's wake may find it flipped
        reconnect(c, "push " + via);
    }

    /** P3.3: the push token or endpoint changed: the Mac registers it with the relay on the next session. */
    static void pushTokenChanged(Context c) {
        LinkService s = instance;
        if (s == null) return;
        SharedPreferences p = prefs(c);
        s.send(json("push_token").put2("fcm", getSecret(p, "pushToken")).put2("up", getSecret(p, "pushEndpoint")));
    }

    static void ensure(Context c) {
        if (instance != null || !isPaired(c)) return;
        try { c.startForegroundService(new Intent(c, LinkService.class)); Log.i(TAG, "link revived"); }
        catch (Exception e) { Log.w(TAG, "can't revive the link: " + e); }
    }

    /** Android says the Mac is nearby (companion presence, MacPresenceService): connect now, not after the backoff. */
    static void macNear(Context c) {
        BleChannel.init(c); BleChannel.presence(true);
        reconnect(c, "Mac nearby");
    }

    /** Try the link now, not after the backoff (the Mac is near, or asked over Bluetooth). */
    static void reconnect(Context c, String why) {
        LinkService s = instance;
        if (s == null) {
            FerryInput.log("companion: starting Ferry's link (it was not running)");
            ensure(c);                    // a new service connects at once (onCreate)
            return;
        }
        s.main.post(() -> s.reconnectNow(why, true));
    }

    /** Resume-mode connect with capped backoff. Falls back to Bonjour discovery when the saved address stops working. */
    private void connectLoop() {
        if (!isPaired(this) || (link != null && !link.closed)) return;
        SharedPreferences p = prefs(this);
        String host = p.getString("host", null);
        String woke = wakeHost; wakeHost = null;
        if (woke != null && !woke.equals(host)) host = woke;        // one try at the address the wake came from
        Link l = new Link();
        try {
            // Retries while the Mac is away keep one calm line: no flicker between "Connecting…" and an error every few seconds.
            if (failingSince == 0) setStatus("Connecting to " + p.getString("macName", "Mac") + "…");
            l.keyring = keyring(this);
            l.open(host, phoneId(), Build.MANUFACTURER + " " + Build.MODEL, null, Base64.decode(getSecret(p, "lt"), Base64.DEFAULT));
            backoff = 1000; macQuit = false; failingSince = 0;
            if (downAtElapsed != 0 && failedTries > 0) {
                long down = SystemClock.elapsedRealtime() - downAtElapsed, awake = SystemClock.uptimeMillis() - downAtUptime;
                FerryInput.log("reconnect: back after " + down / 60_000 + " min and " + failedTries + " failed tries (" + alarmTries
                        + " woken by the sleep-proof timer); the phone slept " + Math.max(0, down - awake) / 60_000 + " min of it");
            }
            releaseTryWake();
            session(l);
        } catch (Exception e) {
            Log.w(TAG, "connect to " + host + " failed: " + e);
            l.close();
            if (String.valueOf(e.getMessage()).contains("removed from your Ferry devices")) {
                // The Mac said no for good: forget it and stop. Retrying (Bonjour finds it every few seconds) only drains the battery.
                FerryInput.log("reconnect: " + p.getString("macName", "the Mac") + " says this phone was removed from the Ferry devices; forgetting it, no more tries");
                p.edit().remove("lt").remove("macId").remove("host").apply();
                Companion.forget(this);
                stopDiscovery(); cancelRetryAlarm(); releaseTryWake();
                failingSince = 0; failedTries = 0;
                setStatus("This phone was removed from your Ferry devices. Pair or join again to use it.");
                return;
            }
            if (failedTries++ == 0) {
                downAtElapsed = SystemClock.elapsedRealtime(); downAtUptime = SystemClock.uptimeMillis();
                FerryInput.log("reconnect: first try failed: " + e + "; battery: " + batteryState());
            }
            if (failingSince == 0) failingSince = SystemClock.elapsedRealtime();
            // P3.4: nearby failed twice and the Mac gave a relay: go far apart (a nearby link replaces it later).
            if (failedTries >= 2 && tryRelay()) return;      // the relay session runs on its own thread
            setStatus(String.valueOf(e.getMessage()).contains("removed from your Ferry devices")
                    ? "This phone was removed from your Ferry devices. Pair or join again to use it."
                    : "Not connected to " + p.getString("macName", "your Mac") + ". It connects when they're on the same Wi-Fi or plugged in.");
            startDiscovery();
        }
        // The Mac's wake packet, a Wi-Fi change and Bonjour all reconnect at once, so a long wait only saves battery.
        boolean longAway = failingSince != 0 && SystemClock.elapsedRealtime() - failingSince > 2 * 60_000;
        backoff = Math.min(backoff * 2, macQuit || longAway ? 60_000 : 10_000);
        worker.postDelayed(this::connectLoop, backoff);
        // While the Mac stays away the alarm spaces out to 5 min; the wake packet, Wi-Fi and Bonjour still connect at once.
        if (linkDown()) scheduleRetryAlarm(longAway ? 5 * 60_000 : Math.max(backoff, 30_000));
        releaseTryWake();
    }

    /** Runs an open session on the worker thread until it ends. */
    private void session(Link l) {
        link = l;
        if (l.overUsb) acquireUsbWake(l);
        FerryInput.flushHeld(l);                // first, so every line logged in this session start is kept too (HeldLog)
        PrivNet.linkStarted(l.peer());          // step 4
        failingSince = 0;            // also for a cable session, which doesn't go through connectLoop
        failedTries = 0; alarmTries = 0; downAtElapsed = 0; cancelRetryAlarm(); releaseTryWake();
        if (statusRedraws > 0) FerryInput.log("status: connection notification redrawn " + statusRedraws + " times since the last session");
        statusRedraws = 0;
        stopDiscovery();
        BleChannel.link(true);                  // the link carries everything now: Bluetooth closes
        sendHeldClip();                         // a copy made while apart
        setStatus(FarGuard.connectedLine(l.macName, l.kind(), prefs(this).getBoolean(FarGuard.PREF, false)));
        sendInfo();
        sendBatteryMode();
        nightEnded("a link came up"); nightSend();
        pushTokenChanged(this);                 // P3.3: every session, so a token that came while no Mac was linked isn't lost
        // P3.6: no wake address yet (the UnifiedPush app wasn't running when Ferry first asked, or FCM hadn't answered):
        // ask again; distributors answer a repeat request with the same address.
        if (Push.kind(this).isEmpty()) { try { Push.start(getApplicationContext()); } catch (Throwable t) { FerryInput.log("push: retry failed (" + t + ")"); } }
        Companion.ensureObserving(this);
        // The person's File transfer pick: the link it was first sent on often dies in the same instant (that pick is
        // what ends the cable link), so every new session hears it again while the phone is still in file mode.
        if (userPickedFiles && usbMtp) send(json("usb_user_files"));
        lastLevel = -1;                         // a new session always gets the current battery level
        sendBattery(registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED)));
        NotifListener.resendActive();
        FerryInput.log("setup: restricted settings " + (restrictedSettings(this) ? "still needed" : "allowed") + " (" + restrictedHow + "), control service "
                + (FerryInput.on() ? "on" : FerryInput.switchedOn(this) ? "not running (its switch in Settings is still on)"
                   : "off (its switch in Settings is off)") + "; battery: " + batteryState());
        Crashes.report();
        sendLock();
        if (!l.overUsb) send(json("usb").put2("connected", usbPlugged));
        main.post(this::startCalls);
        // The lines count as delivered once the Mac answers or the session has lasted 10 s (HeldLog).
        main.postDelayed(() -> { if (!l.closed) FerryInput.held.confirm(l); }, 10_000);
        if (Build.VERSION.SDK_INT >= 30 && !staApLogged) { staApLogged = true; try {
            FerryInput.log("wifi: hotspot alongside Wi-Fi " + (getSystemService(android.net.wifi.WifiManager.class).isStaApConcurrencySupported() ? "supported" : "NOT supported (hotspot on = Wi-Fi off)"));
        } catch (Throwable ignored) { } }
        if (pendingWifiResult != null && SystemClock.uptimeMillis() - pendingWifiResultAt < 60_000) send(pendingWifiResult);
        pendingWifiResult = null;
        try {
            try { l.run(this); } catch (Exception e) { FerryInput.log("session ended (" + l.kind() + "): " + e, true); }
        } finally {
            l.close();
            if (l.overUsb) { stopUsbKeepalive(l); releaseUsbWake(l); }
        }
        FerryInput.held.died(l);                // never confirmed (e.g. the Mac turned it away): its lines go back
        PrivNet.linkEnded(l.peer());            // step 4
        // Promote an unconfirmed phone copy BEFORE checking replacement, so Wi-Fi <-> USB <-> relay handovers never lose it.
        String promoted = clipState.onLinkClosed(SystemClock.elapsedRealtime());
        if (promoted != null) {
            FerryInput.log("clip: not confirmed before the link closed; will send again");
            if (link != null && !link.closed) sendHeldClip();
            else {
                CopySignal.ClipState.SendPlan held = clipState.heldPlanFor(promoted);
                if (held != null) BleChannel.offer(json("clip").put2("text", held.text).put2("seq", held.seq));
            }
        }
        if (link != l) return;              // replaced by the other transport (cable ↔ Wi-Fi): everything carries on
        if (l.viaDirect) {                  // P3.5: the direct path ended: back to the relay link that waited
            Link sb = relayStandby; relayStandby = null;
            synchronized (linkLock) { if (sb != null && !sb.closed && link == l) link = sb; else sb = null; }
            if (sb != null) {               // the Mac reset its side when the direct session closed: reset here, say hello again
                FerryInput.log("direct: path ended; back on the relay link");
                macWantsMirror = false; dropPartialFiles(); fs.reset();
                setStatus(FarGuard.connectedLine(sb.macName, sb.kind(), prefs(this).getBoolean(FarGuard.PREF, false)));
                sendInfo(); sendBatteryMode();
                return;
            }
        }
        link = null; macWantsMirror = false;
        BleChannel.link(false);
        FerryInput.pointer(0, 0, 0);        // the Mac's pointer never outlives the link (Mac app killed mid Universal Control)
        dropPartialFiles();
        fs.reset();
        setStatus("Disconnected from " + l.macName);
        // A cable pulled or Wi-Fi blip: give the other transport a few seconds to take over before stopping the
        // screen and calls. The Mac quitting or sleeping stops them at once.
        boolean now = stopNow; stopNow = false;
        main.postDelayed(() -> {
            if (link != null && !link.closed) return;
            relockIfMacUnlocked("Mac disconnected");
            MirrorService.stop("Mac disconnected"); CallMonitor.stop(this); PresenceBeacon.stop(this); stopV2Subsystems();
        }, now ? 0 : 6000);
    }

    /** A cable link whose Mac pings every second and has gone quiet for 3 s is dead (the Mac's port dropped the phone's
     *  data with the cable still in): end it so Wi-Fi takes over now, without waiting for a Wi-Fi wake that can be lost. */
    // 12-16 diagnostic (cable sessions end 20-27 s in; the phone notices 30-39 s late): does Ferry's process stop running?
    // Two clocks: elapsedRealtime runs in deep sleep, uptimeMillis does not. A late tick with uptime late too = the process
    // was frozen while the phone ran; with only elapsed late = the CPU was asleep. A thread of its own vs the main thread
    // tells a frozen process from a busy main thread.
    private long mainTickUp = android.os.SystemClock.uptimeMillis(), mainTickEl = android.os.SystemClock.elapsedRealtime(), mainExpect = 1000;
    private volatile long linkSetAt;
    private volatile Object linkSeen;
    private final java.util.concurrent.atomic.AtomicLong cableGraceUntil = new java.util.concurrent.atomic.AtomicLong();
    private void startPauseWatch() {
        pauseWatchStop = false;
        Thread t = new Thread(() -> {
            long up = android.os.SystemClock.uptimeMillis(), el = android.os.SystemClock.elapsedRealtime();
            while (!pauseWatchStop && !stopNow) {
                try { Thread.sleep(1000); } catch (InterruptedException e) { return; }
                long up2 = android.os.SystemClock.uptimeMillis(), el2 = android.os.SystemClock.elapsedRealtime();
                notePause("watch thread", up2 - up - 1000, el2 - el - 1000);
                up = up2; el = el2;
            }
        }, "ferry-pausewatch");
        t.setDaemon(true);
        pauseWatchThread = t;
        t.start();
    }
    private void notePause(String who, long upGap, long elGap) {
        long nowEl = android.os.SystemClock.elapsedRealtime();
        if (elGap >= CableWatch.PAUSE_TRIGGER_MS) {
            cableGraceUntil.accumulateAndGet(nowEl + CableWatch.GRACE_MS, Math::max);
        }
        if (elGap < 3000) return;            // gaps are lateness past the planned tick
        Link u = link;
        long setAt;
        synchronized (pauseLock) {
            if (u != linkSeen) { linkSeen = u; linkSetAt = android.os.SystemClock.elapsedRealtime(); }
            setAt = linkSetAt;
        }
        String what = upGap >= elGap - 1500 ? "process frozen while the phone ran" : upGap < 1500 ? "CPU asleep" : "partly asleep";
        android.app.ActivityManager.RunningAppProcessInfo pi = new android.app.ActivityManager.RunningAppProcessInfo();
        android.app.ActivityManager.getMyMemoryState(pi);
        android.os.PowerManager pm = (android.os.PowerManager) getSystemService(POWER_SERVICE);
        FerryInput.log(String.format(java.util.Locale.ROOT,
                "pause: Ferry's %s ran %.1f s late (awake part %.1f s: %s); link %s%s, Mac last heard %.1f s ago; screen %s, importance %d, idle %b",
                who, elGap / 1000.0, upGap / 1000.0, what, u == null ? "none" : u.kind() + (u.closed ? " closed" : ""),
                u == null ? "" : String.format(java.util.Locale.ROOT, " (%.0f s old)", (android.os.SystemClock.elapsedRealtime() - setAt) / 1000.0),
                u == null ? -1.0 : (android.os.SystemClock.elapsedRealtime() - u.lastRx) / 1000.0,
                pm != null && pm.isInteractive() ? "on" : "off", pi.importance, pm != null && pm.isDeviceIdleMode()));
    }

    private void cableWatch() {
        Link u = link;
        synchronized (pauseLock) {
            if (u != linkSeen) { linkSeen = u; linkSetAt = android.os.SystemClock.elapsedRealtime(); }
        }
        long up = android.os.SystemClock.uptimeMillis(), el = android.os.SystemClock.elapsedRealtime();
        notePause("main thread", up - mainTickUp - mainExpect, el - mainTickEl - mainExpect);
        mainTickUp = up; mainTickEl = el;
        long nowEl = android.os.SystemClock.elapsedRealtime();
        boolean onCable = u != null && !u.closed && u.overUsb;
        if (CableWatch.shouldDrop(onCable, u != null && u.fastPings, nowEl, u == null ? nowEl : u.lastRx, cableGraceUntil.get())) {
            FerryInput.log("usb: the Mac went quiet on the cable for 3 s; ending it so Wi-Fi takes over", true);
            u.close();
        }
        mainExpect = onCable ? 1000 : 5000;
        main.postDelayed(this::cableWatch, mainExpect);
    }

    static final long RELAY_SILENT_MS = 330_000;     // the Mac's relay ping is every 300 s (Link.swift)
    private void keepalive() {
        Link u = link;      // a USB read does not time out by itself: the Mac pings every 10 s
        long nowEl = android.os.SystemClock.elapsedRealtime();
        if (u != null && !u.closed && u.overUsb) renewUsbWake(u);
        if (CableWatch.shouldDropSlow(u != null && !u.closed && u.overUsb, nowEl, u == null ? nowEl : u.lastRx, cableGraceUntil.get())) {
            Log.i(TAG, "usb link silent: closing"); u.close();
        }
        // 12-13 live: over the relay the Mac pings every 5 min and the relay's own pings keep the socket reading, so a
        // Mac that is gone (moved relay, crashed) was never noticed. Nothing from it for 5.5 min: link again.
        if (u != null && u.viaRelay && !u.closed && android.os.SystemClock.elapsedRealtime() - u.lastRx > RELAY_SILENT_MS) {
            FerryInput.log("relay: nothing from the Mac for " + (RELAY_SILENT_MS / 1000) + " s; linking again"); u.close();
        }
        send(json("ping"));
        main.postDelayed(this::keepalive, 25_000);
    }

    /** Starts call reporting when the phone permissions are granted (also called after the user grants them). */
    void startCalls() { if (link != null) CallMonitor.start(this, this::sendObj); }

    /** Sends a plain JSONObject (from helpers that don't know JSONX). */
    void sendObj(JSONObject o) {
        JSONX x = new JSONX();
        for (java.util.Iterator<String> it = o.keys(); it.hasNext(); ) { String k = it.next(); try { x.put(k, o.opt(k)); } catch (Exception ignored) { } }
        send(x);
    }

    /** Thread-safe, never blocks the caller. */
    boolean linkUp() { Link l = link; return l != null && !l.closed; }

    void send(JSONX m) {
        Link l = link;
        if (l == null || l.closed) {
            // A phone copy with no link (direct caller fallback): keep it for when the Mac is back too.
            if ("clip".equals(m.optString("t"))) {
                String t = m.optString("text", null);
                if (t != null && !t.isEmpty()) {
                    clipState.onLocalText(t, false, false, SystemClock.elapsedRealtime());
                    FerryInput.log("clip: no link; held for when the Mac is back");
                }
            }
            BleChannel.offer(m);                                        // only clip, notif and their answers pass
            return;
        }
        sender.execute(() -> { try { l.send(m); } catch (Exception e) { Log.w(TAG, "send failed: " + e); l.close(); } });
    }

    private boolean heldTimerPending;

    private void sendClipText(String text, boolean auto) {
        if (text == null || text.isEmpty()) return;
        long now = SystemClock.elapsedRealtime();
        boolean up = linkUp();
        byte[] utf8 = text.getBytes(java.nio.charset.StandardCharsets.UTF_8);
        if (utf8.length > CopySignal.ClipState.INLINE_TEXT_LIMIT_BYTES) {
            if (utf8.length > (20 << 20)) {
                FerryInput.log("clip: text too big for clipboard sync (" + utf8.length + " bytes, max 20 MB)");
                return;
            }
            java.io.File outDir = new java.io.File(getCacheDir(), "clip-out");
            outDir.mkdirs();
            java.io.File tmp = new java.io.File(outDir, "clipboard.txt.tmp");
            java.io.File f = new java.io.File(outDir, "clipboard.txt");
            try (java.io.FileOutputStream fos = new java.io.FileOutputStream(tmp)) { fos.write(utf8); }
            catch (Exception e) { tmp.delete(); FerryInput.log("clip: could not stage large text: " + e); return; }
            if (!tmp.renameTo(f)) { tmp.delete(); FerryInput.log("clip: could not finalize staged large text"); return; }
            FerryInput.log("clip: staging large text (" + utf8.length + " bytes) as clipText file");
            queueSend(Uri.fromFile(f), true, -1, null, 1, true);
            return;
        }
        CopySignal.ClipState.SendPlan plan = clipState.onLocalText(text, auto, up, now);
        if (plan == null) {
            CopySignal.ClipState.SendPlan held = !up ? clipState.heldPlanFor(text) : null;
            if (held != null) {
                FerryInput.log("clip: no link; held for when the Mac is back");
                BleChannel.offer(json("clip").put2("text", held.text).put2("seq", held.seq));
            }
            return;
        }
        send(json("clip").put2("text", plan.text).put2("seq", plan.seq));
    }

    /** A held phone copy goes when a session opens: if under 30 min old, and only if no Mac copy reached the phone
     *  since (the newest copy wins, as on the Mac). A short wait lets the Mac's own held copy arrive first. */
    private void sendHeldClip() {
        if (!clipState.hasHeld()) return;
        synchronized (this) {
            if (heldTimerPending) return;
            heldTimerPending = true;
        }
        main.postDelayed(() -> {
            synchronized (this) { heldTimerPending = false; }
            if (!linkUp()) return;
            String[] skip = {null};
            CopySignal.ClipState.SendPlan plan = clipState.takeHeld(SystemClock.elapsedRealtime(), skip);
            if (plan == null) {
                if (skip[0] != null) FerryInput.log("clip: held copy not sent: " + skip[0]);
                return;
            }
            FerryInput.log("clip: held copy sent now the Mac is back (" + plan.text.length() + " chars)");
            send(json("clip").put2("text", plan.text).put2("seq", plan.seq));
        }, 1500);
    }

    // ---------------------------------------------------------------- discovery (Bonjour)

    private long lastDiscovery;

    private void startDiscovery() {
        if (discovery != null) return;
        // The direct reconnect runs every 10 s at most; Bonjour (which holds a multicast lock) at most every 2 min.
        long now = android.os.SystemClock.elapsedRealtime();
        if (lastDiscovery != 0 && now - lastDiscovery < 120_000) return;
        lastDiscovery = now;
        NsdManager nsd = getSystemService(NsdManager.class);
        String macName = prefs(this).getString("macName", "");
        // SECURITY fix 4: from 0.4.146 Macs advertise a generic "Ferry-xxxx" name, so the Mac is told by its TXT "id"
        // (Macs have published it all along). Resolving reads the TXT; Android before 14 resolves one service at a
        // time, so the services found queue up, the last one that matched (saved as "macService") first.
        String macService = prefs(this).getString("macService", "");
        java.util.ArrayDeque<NsdServiceInfo> waiting = new java.util.ArrayDeque<>();
        boolean[] resolving = {false};
        discovery = new NsdManager.DiscoveryListener() {
            void next() {
                NsdServiceInfo s;
                synchronized (waiting) { if (resolving[0] || waiting.isEmpty()) return; s = waiting.poll(); resolving[0] = true; }
                try {
                    nsd.resolveService(s, new NsdManager.ResolveListener() {
                        public void onResolveFailed(NsdServiceInfo s, int e) { done(); }
                        public void onServiceResolved(NsdServiceInfo s) {
                            try { found(s); } finally { done(); }
                        }
                    });
                } catch (RuntimeException e) { FerryInput.log("wifi: resolve refused (" + e + ")"); done(); }
            }
            void done() { synchronized (waiting) { resolving[0] = false; } next(); }
            void found(NsdServiceInfo s) {
                String id = LinkNames.txtId(s.getAttributes()), cur = prefs(LinkService.this).getString("macId", "");
                Keyring k = keyring(LinkService.this);
                java.util.Map<String, String> family = new java.util.HashMap<>();
                if (k != null) for (Keyring.Member m : k.list().live())
                    if (m.kind.equals("mac") && !m.id.equals(cur) && !k.secretsFor(m.id).isEmpty()) family.put(m.id, m.name);
                // Some phones' NSD gives no TXT: the last service name that matched (saved) counts as ours too.
                String saved = (id == null || id.isEmpty()) && s.getServiceName().equals(macService) ? macService : macName;
                int what = LinkNames.match(s.getServiceName(), id, cur, saved, family.keySet());
                if (what == LinkNames.NOT_OURS) return;
                if (what == LinkNames.FAMILY) {
                    // Another Mac of this phone's Ferry devices while its own isn't answering: use that one.
                    byte[] sec = k.homeSecret(id);
                    if (sec == null) return;
                    FerryInput.log("keyring: " + prefs(LinkService.this).getString("macName", "this phone's Mac") + " isn't answering; using "
                            + family.get(id) + " instead");
                    SharedPreferences.Editor fe = prefs(LinkService.this).edit();
                    putSecret(fe, "lt", Base64.encodeToString(sec, Base64.NO_WRAP));
                    fe.putString("macId", id).putString("macName", family.get(id)).apply();
                }
                String h = pickHost(s);
                Log.i(TAG, "found " + s.getServiceName() + " at " + h);
                prefs(LinkService.this).edit().putString("host", h).putString("macService", s.getServiceName()).apply();
                backoff = 1000;
                worker.removeCallbacksAndMessages(null);
                worker.post(LinkService.this::connectLoop);
            }
            public void onServiceFound(NsdServiceInfo s) {
                synchronized (waiting) {
                    boolean likely = s.getServiceName().equals(macService) || s.getServiceName().equals(macName);
                    if (likely) waiting.addFirst(s); else waiting.addLast(s);
                }
                next();
            }
            public void onServiceLost(NsdServiceInfo s) { }
            public void onDiscoveryStarted(String t) { }
            public void onDiscoveryStopped(String t) { }
            public void onStartDiscoveryFailed(String t, int e) { discovery = null; }
            public void onStopDiscoveryFailed(String t, int e) { }
        };
        nsd.discoverServices("_ferrylink._tcp", NsdManager.PROTOCOL_DNS_SD, discovery);
        // Bounded: discovery holds a multicast lock, which costs battery (KDE bug 527012). Stop after 30 s.
        main.postDelayed(this::stopDiscovery, 30_000);
    }

    /** Prefer the Mac's IPv4 LAN address: a global IPv6 address from Bonjour can sit on another network and only time out. */
    static String pickHost(NsdServiceInfo s) {
        java.util.List<java.net.InetAddress> all = new java.util.ArrayList<>();
        if (Build.VERSION.SDK_INT >= 34) all.addAll(s.getHostAddresses());
        else if (s.getHost() != null) all.add(s.getHost());
        for (java.net.InetAddress a : all) if (a instanceof java.net.Inet4Address) return a.getHostAddress();
        for (java.net.InetAddress a : all) if (a.isLinkLocalAddress() || a.isSiteLocalAddress()) return a.getHostAddress();
        if (!all.isEmpty()) return all.get(0).getHostAddress();
        return s.getHost() != null ? s.getHost().getHostAddress() : "";
    }

    private void stopDiscovery() {
        if (discovery == null) return;
        try { getSystemService(NsdManager.class).stopServiceDiscovery(discovery); } catch (Exception ignored) { }
        discovery = null;
    }

    // ---------------------------------------------------------------- incoming messages

    final FsServer fs = new FsServer(this);

    /** Blocking chunk send for the file server (back-pressure from the link). False when the link is gone. */
    boolean sendChunkNow(int id, byte[] b, int n) {
        Link l = link;
        if (l == null || l.closed) return false;
        try { l.sendChunk(id, b, n); return true; } catch (Exception e) { l.close(); return false; }
    }

    @Override public void onMessage(JSONObject m) {
        String t = m.optString("t");
        // The Mac's first real message (not a refusal such as {"err": "unknown phone"}): the held lines arrived.
        if (!t.isEmpty() && !m.has("err")) { Link cur = link; if (cur != null) FerryInput.held.confirm(cur); }
        if (t.startsWith("fs_")) {
            if (t.equals("fs_allow")) main.post(this::askFileAccess);
            else fs.message(m);
            return;
        }
        switch (t) {
            case "welcome": break;
            case "usb_keep": startUsbKeepalive(); break;
            case "keyring": keyringHeard(m); break;
            case "keyring_log": { Keyring k = keyring(this); if (k != null) send(json("keyring_log").put2("lines", new org.json.JSONArray(k.describe()))); break; }
            case "clip": {
                String text = m.optString("text");
                long seq = m.optLong("seq", 0);
                long prevMac = macClipAt;
                // Guard overlay popup immediately while posting setPrimaryClip onto the main thread.
                macClipAt = SystemClock.elapsedRealtime();
                main.post(() -> {
                    boolean ok = true;
                    try {
                        getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newPlainText("From Mac", text));
                    } catch (Exception e) {
                        // Large text can exceed Android's ~1 MB Binder limit: fall back to a text/plain ClipProvider URI.
                        try {
                            java.io.File d = ClipProvider.dir(LinkService.this);
                            java.io.File[] old = d.listFiles();
                            if (old != null) for (java.io.File f : old) f.delete();
                            java.io.File f = new java.io.File(d, "clipboard.txt");
                            try (java.io.FileOutputStream fos = new java.io.FileOutputStream(f)) {
                                fos.write(text.getBytes(java.nio.charset.StandardCharsets.UTF_8));
                            }
                            getSystemService(ClipboardManager.class).setPrimaryClip(ClipData.newUri(getContentResolver(), "From Mac", ClipProvider.uriFor(f)));
                            FerryInput.log("clip from Mac: set as text/plain URI fallback (" + text.length() + " chars)");
                        } catch (Exception e2) {
                            ok = false;
                            macClipAt = prevMac;
                            Log.w(TAG, "clip set failed", e2);
                        }
                    }
                    if (ok) {
                        long now = SystemClock.elapsedRealtime();
                        macClipAt = now;
                        clipState.onRemote(text, now);
                        clipSynced(LinkService.this, System.currentTimeMillis());   // the Mac's copy is now the newest
                    }
                    try {
                        JSONX ack = json("clip_ok").put2("ok", ok).put2("n", text.length());
                        if (seq > 0) ack.put2("seq", seq);
                        send(ack);
                    } catch (Exception ignored) { }
                });
                Log.i(TAG, "clip from Mac: " + text.length() + " chars");
                break;
            }
            case "clip_ok": {
                if (m.optBoolean("clipFile")) break;
                clipState.onConfirm(m.optLong("seq", 0), m.optInt("n", -1), m.optBoolean("ok", true), false);
                break;
            }
            case "ring": main.post(this::ring); break;
            case "mac_ring_state": {
                macRinging = m.optBoolean("on");
                boolean failed = m.optBoolean("failed");
                main.post(() -> { if (failed) toast("Your Mac couldn't play a sound"); MainActivity.refreshIfVisible(); });
                break;
            }
            case "mac_media_result": {
                String say = MacSide.mediaResultText(m.optBoolean("ok"), m.optString("why"));
                if (say != null) main.post(() -> toast(say));
                break;
            }
            case "mac_battery": {
                macPct = MacSide.pct(m.opt("pct")); macCharging = m.optBoolean("charging");
                if (macLow.shouldWarn(macPct, macCharging)) {
                    int pct = macPct;
                    main.post(() -> getSystemService(NotificationManager.class).notify(MAC_LOW_NOTIF, new Notification.Builder(this, CH_EVENTS)
                            .setSmallIcon(android.R.drawable.ic_lock_idle_low_battery).setContentTitle("Your Mac's battery is at " + pct + "%")
                            .setContentText("Plug it in soon").setAutoCancel(true).build()));
                }
                main.post(MainActivity::refreshIfVisible);
                break;
            }
            case "ring_stop": main.post(this::stopRing); break;
            case "wifi_add": {                 // Wi-Fi password sharing from the Mac (never logged: it carries the password)
                Intent go = new Intent(this, WifiAddActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        .putExtra("ssid", m.optString("ssid")).putExtra("pass", m.optString("pass")).putExtra("sec", m.optString("sec"));
                main.post(() -> {
                    getSystemService(NotificationManager.class).notify(WIFI_ADD, new Notification.Builder(this, CH_EVENTS)
                            .setSmallIcon(android.R.drawable.ic_menu_share)
                            .setContentTitle(prefs(this).getString("macName", "Your Mac") + " shared Wi-Fi “" + m.optString("ssid") + "”")
                            .setContentText("Tap to save it on this phone").setAutoCancel(true).setTimeoutAfter(120_000)
                            .setContentIntent(PendingIntent.getActivity(this, 10, go, PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT)).build());
                    openFromBackground(go, WIFI_ADD);
                });
                break;
            }
            case "call_answer": { boolean ok = (permitted(new String[]{android.Manifest.permission.ANSWER_PHONE_CALLS}) && CallMonitor.answer(this))
                    || NotifListener.pressCall(true); send(json("call_result").put2("ok", ok)); break; }
            case "call_decline": { boolean ok = (permitted(new String[]{android.Manifest.permission.ANSWER_PHONE_CALLS}) && CallMonitor.decline(this))
                    || NotifListener.pressCall(false); send(json("call_result").put2("ok", ok)); break; }
            case "call_dial": { boolean ok = CallMonitor.dial(this, m.optString("number")); send(json("call_result").put2("ok", ok));
                if (!ok && !permitted(CallMonitor.permissions())) main.post(() -> askPerms(CallMonitor.permissions(), "Allow calls so the Mac can dial and show who's calling"));
                break; }
            case "presence_token": {
                byte[] tok = android.util.Base64.decode(m.optString("token"), android.util.Base64.DEFAULT);
                presenceToken = tok;
                main.post(() -> {
                    boolean on = startPresence(tok, "token");
                    if (!on && !permitted(PresenceBeacon.permissions())) askPerms(PresenceBeacon.permissions(), "Allow Nearby devices so the Mac can tell when you walk away");
                });
                break;
            }
            case "cable_ip": {                          // P1.14 C: Wired Internet is on: the link moves onto the cable
                String ip = m.optString("ip", "");
                Link cur = link;
                String peer = cur == null || cur.peer() == null ? null : cur.peer().getHostAddress();
                if (CableRoute.shouldMove(peer, cur != null && cur.overUsb, ip)) {
                    FerryInput.log("wired internet: moving the link onto the cable (" + ip + ")", true);
                    wakeHost = ip; backoff = 1000; macQuit = false;
                    if (cur != null) cur.close();          // its session thread ends; connectLoop dials wakeHost first
                }
                break;
            }
            case "presence_stop": presenceToken = null; presenceWhy = null; main.post(() -> { PresenceBeacon.stop(this); MainActivity.refreshIfVisible(); }); break;
            case "mac_beacon_state": { String st = m.optString("state"); main.post(() -> Companion.macBeaconState(this, st)); break; }
            case "bye": {                         // the Mac app is quitting (or serving another phone): stop, then retry only slowly
                boolean busy = "busy".equals(m.optString("why"));
                Log.i(TAG, busy ? "Mac is serving another phone" : "Mac app quit");
                macQuit = true; backoff = 30_000; stopNow = true;
                Link l = link; if (l != null) l.close();
                if (busy) {
                    String with = m.optString("with", "another phone"), mac = prefs(this).getString("macName", "Your Mac");
                    if (!with.equals(busyWith)) FerryInput.log("link: " + mac + " is serving " + with + "; this phone waits its turn");
                    busyWith = with;
                    main.postDelayed(() -> setStatus(mac + " is connected to " + with + ". This phone connects when it's free."), 300);
                }
                break;
            }
            case "mac_sleep": {                   // the Mac is about to sleep: drop the link now and retry soon after
                Log.i(TAG, "Mac is going to sleep");
                backoff = 2000; stopNow = true;
                Link l = link; if (l != null) l.close();
                break;
            }
            case "reply": NotifListener.reply(m.optString("key"), m.optString("text")); break;
            case "dismiss": NotifListener.dismiss(m.optString("key")); break;
            case "notif_action": NotifListener.pressAction(m.optString("key"), m.optInt("idx", -1)); break;
            case "media": MediaBridge.command(m.optString("cmd"), m.optLong("pos", -1)); break;   // Mac media keys, menu, Control Center
            case "focus_set": NotifListener.setFocus(m.optBoolean("on")); break;
            case "photos_list": fileSender.execute(() -> RecentPhotos.list(this, m.optInt("n", 24), m.optInt("offset", 0))); break;
            case "photos_ask": main.post(() -> RecentPhotos.ask(this)); break;
            case "sms_threads": fileSender.execute(() -> SmsThreads.threads(this, m.optInt("n", 40))); break;
            case "sms_messages": { long tid = m.optLong("thread"); int k = m.optInt("n", 60); fileSender.execute(() -> SmsThreads.messages(this, tid, k)); break; }
            case "sms_ask": main.post(() -> SmsThreads.ask(this)); break;
            case "probe": fileSender.execute(this::probe); break;
            case "blescan": main.post(() -> Companion.probeScan(this)); break;
            case "contacts_list": fileSender.execute(() -> Contacts.list(this)); break;
            case "photo_get": { long pid = m.optLong("id"); queueSend(RecentPhotos.uri(pid), false, pid); break; }
            case "file": synchronized (inLock) {
                int fid = m.optInt("id"); String fname = m.optString("name", "file"), rid = m.optString("rid", "");
                long fsize = m.optLong("size", -1), from = m.optLong("from", 0);
                if (board.buried(rid, SystemClock.elapsedRealtime())) {
                    // A re-send of a cancelled file (a Mac from before file_cancel): nothing is kept; its chunks are dropped.
                    FerryInput.log("files: " + fname + " was cancelled; not receiving it again", true);
                    send(json("file_cancel").put2("dir", Transfers.TO_PHONE).put2("id", fid).put2("rid", rid));
                    break;
                }
                if (m.optBoolean("clip")) openClip(fid, fname, fsize, m.optBoolean("clipText"));
                else if (from > 0 && !rid.isEmpty()) {
                    // The rest of a file this phone no longer has the start of: ask for it whole (never a silent loss).
                    if (!resumeIncoming(fid, fname, fsize, rid, from)) {
                        FerryInput.log("files: no half of " + fname + " to continue; asking the Mac to send it whole");
                        send(json("file_bad").put2("rid", rid));
                    }
                }
                else {
                    if (!rid.isEmpty()) {            // a re-send from 0: an older half under the same id is no longer needed
                        Partial old; synchronized (this) { old = partials.remove(rid); }
                        if (old != null) try { getContentResolver().delete(old.uri, null, null); } catch (Exception ignored) { }
                    }
                    openIncoming(fid, fname, fsize, rid);
                }
                break;
            }
            case "file_q": synchronized (inLock) {       // P4.4: the Mac resumes a send to this phone
                String rid = m.optString("rid", "");
                if (board.buried(rid, SystemClock.elapsedRealtime())) {     // cancelled: nothing to continue, and the Mac stops
                    send(json("file_have").put2("rid", rid).put2("have", 0));
                    send(json("file_cancel").put2("dir", Transfers.TO_PHONE).put2("rid", rid));
                    break;
                }
                // The link was handed over (cable <-> Wi-Fi) without ending: that stream is still open here.
                for (Map.Entry<Integer, String> e : new java.util.ArrayList<>(incomingRid.entrySet()))
                    if (rid.equals(e.getValue())) retireIncoming(e.getKey());
                prunePartials();
                Partial p; synchronized (this) { p = partials.get(rid); }
                send(json("file_have").put2("rid", rid).put2("have", p == null ? 0 : p.have));
                break;
            }
            case "file_bad": {                           // the Mac couldn't continue a resumed send: send it whole
                String rid = m.optString("rid", "");
                badRids.put(rid, Boolean.TRUE);
                String n = sentRecently.remove(rid);
                if (n != null) {
                    badRids.remove(rid);
                    FerryInput.log("file to Mac: the Mac couldn't keep " + n + " after it was sent", true);
                    event(90, "Not sent: " + n, "The connection changed while it was being sent. Share it again.", null);
                }
                break;
            }
            case "file_have": {
                java.util.concurrent.ArrayBlockingQueue<Long> q = haveWaiters.get(m.optString("rid", ""));
                if (q != null) q.offer(m.optLong("have", 0));
                break;
            }
            case "file_end": closeIncoming(m.optInt("id")); break;
            case "file_cancel": {                        // the Mac stopped a transfer: the same here, never answered
                String dir = m.has("dir") ? m.optString("dir") : null;
                int k = Transfers.kind(m.optBoolean("all"), dir, m.optLong("id", 0), m.optString("rid", ""));
                if (k == Transfers.ALL) cancelEverything("on the Mac");
                else if (k == Transfers.ONE) peerCancelled(dir, m.optLong("id", 0), m.optString("rid", ""));
                break;
            }
            case "mirror_start": macWantsMirror = true; if (m.has("fps")) MirrorService.macFps = Math.max(30, Math.min(240, m.optInt("fps", 60)));
                MirrorService.macCodecs = MirrorService.codecsFrom(m.optJSONArray("codecs"));      // 12-13: none (an old Mac) = H.264 only
                main.post(this::askMirror); break;
            case "in_touch": FerryInput.touch(m.optInt("a"), m.optDouble("x"), m.optDouble("y"), m.optInt("probe")); break;
            case "in_key": FerryInput.key(m.optString("k")); break;
            case "uc": FerryInput.pointer(m.optInt("on"), m.optDouble("x"), m.optDouble("y")); break;
            case "in_text": FerryInput.text(m.optString("s")); break;
            case "unlock": FerryInput.unlock(m.optString("code")); break;
            case "unlock_probe": FerryInput.probeUnlock(); break;
            case "wifi_q": {                      // fast lane preflight: same Wi-Fi? can the phone switch to file mode now?
                String why = FerryInput.usbFilesBlocker(this);
                send(json("wifi_a").put2("ip", wifiIp()).put2("can", why.isEmpty()).put2("why", why).put2("auto", FerryInput.canTapUsbFiles()));
                break;
            }
            case "test_keep_screen": {     // test (owner's request): hold the screen on, dimmed, capped at 60 min (0 = let go)
                android.os.PowerManager pm = getSystemService(android.os.PowerManager.class);
                if (keepScreen != null && keepScreen.isHeld()) keepScreen.release();
                int min = Math.max(0, Math.min(m.optInt("min", 0), 60));
                if (min > 0) { keepScreen = pm.newWakeLock(android.os.PowerManager.SCREEN_DIM_WAKE_LOCK, "ferry:keepscreen"); keepScreen.acquire(min * 60_000L); }
                FerryInput.log("test: screen kept on for " + min + " min (locked=" + getSystemService(android.app.KeyguardManager.class).isKeyguardLocked()
                        + " screen=" + pm.isInteractive() + ")", true);
                break;
            }
            case "test_share": {                  // test: hand a ferrytest- file in Download to the share path, as the share sheet does
                String nm = m.optString("name");
                if (!nm.startsWith("ferrytest-") || nm.contains("/")) break;
                try (Cursor c = getContentResolver().query(MediaStore.Downloads.EXTERNAL_CONTENT_URI, new String[]{MediaStore.Downloads._ID},
                        MediaStore.Downloads.DISPLAY_NAME + "=?", new String[]{nm}, null)) {
                    if (c != null && c.moveToFirst()) {
                        Uri su = android.content.ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, c.getLong(0));
                        startService(new Intent(this, LinkService.class).setAction(ACTION_SEND_FILE).setData(su));
                        FerryInput.log("test: shared " + nm + " to the Mac", true);
                    } else FerryInput.log("test: " + nm + " not found in Download", true);
                } catch (Exception e) { FerryInput.log("test: share failed: " + e, true); }
                break;
            }
            case "lane_a": synchronized (laneLock) { laneA = m; laneLock.notifyAll(); } break;      // 12-13 PhoneLane
            case "lane_done": {
                String id = m.optString("id");
                if (laneHeard.containsKey(id)) { laneHeard.put(id, SystemClock.elapsedRealtime()); laneStates.put(id, m.optString("state", "unknown")); }
                synchronized (laneLock) { laneLock.notifyAll(); }
                break;
            }
            case "test_lane": testLaneAnswer = m.optString("answer", "").isEmpty() ? null : m.optString("answer"); break;   // test hook (ferrytest- files only)
            case "usb_files_not_user":            // the Mac's own re-plug put the phone in File transfer: not a pick
                if (userPickedFiles) { userPickedFiles = false; FerryInput.log("usb: File transfer came from the Mac's re-plug, not a pick", true); }
                break;
            case "usb_files":                     // fast lane: the Mac leaves the cable link; the phone picks File transfer
            {
                long size = m.optLong("size");
                boolean person = m.optBoolean("person");
                laneSwitchUntil = SystemClock.elapsedRealtime() + 30_000;
                // The system posts its USB notification a moment after the data mode ends: look for it a few times.
                final int[] tries = {0};
                Runnable open = new Runnable() { @Override public void run() {
                    if (usbMtp) { FerryInput.log("fast lane: phone already in file mode"); return; }
                    if (FerryInput.pickUsbFiles(LinkService.this, size, person)) return;
                    if (++tries[0] < 10) main.postDelayed(this, 800);
                    else FerryInput.log("fast lane: the phone's USB choice never showed up");
                }};
                main.postDelayed(open, 1200);
                main.postDelayed(() -> FerryInput.log("fast lane: phone usb " + (usbMtp ? "in file mode" : "not in file mode")), 12000);
                break;
            }
            case "echo": send(json("echo_reply").put2("ts", m.optLong("ts"))); break;
            case "battery_req": {      // the Mac's battery hour asks for one precise reading now
                Intent bi = registerReceiver(null, new IntentFilter(Intent.ACTION_BATTERY_CHANGED));
                if (bi != null) sendBatteryNow(Math.round(100f * bi.getIntExtra(BatteryManager.EXTRA_LEVEL, 0) / Math.max(1, bi.getIntExtra(BatteryManager.EXTRA_SCALE, 100))),
                        bi.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0);
                break;
            }
            case "tether": { boolean on = m.optBoolean("on", true); main.post(() -> FerryInput.usbTether(this, on)); break; }
            case "input_setup": main.post(this::openInputSetup); break;
            case "battery_setup": main.post(this::openBatterySetup); break;
            case "night_setup": main.post(() -> {        // the Mac's "Show on Phone" for the night standby line
                Intent go = nightSettingsIntent(this);
                FerryInput.log("night cut: opening " + (go.getComponent() != null ? go.getComponent().flattenToShortString() : go.getAction()));
                openFromBackground(go, 0);
            }); break;
            case "direct_switch": {                     // P3.5 test switch, from the Mac's test hook
                boolean on = m.optBoolean("on", false);
                prefs(this).edit().putBoolean("directPath", on).apply();
                FerryInput.log("direct: switch " + (on ? "on" : "off") + " (asked by the Mac)");
                sendInfo();
                break;
            }
            // 12-12 (owner): ✕ on the Mac ends everything, the phone's "sharing" dot included.
            case "mirror_stop": macWantsMirror = false; main.post(() -> { MirrorService.stop("closed on the Mac"); relockIfMacUnlocked("Mac closed the phone screen"); }); break;
            case "mirror_key": { MirrorService ms = MirrorService.instance; if (ms != null) ms.requestKeyframe(); break; }
            case "hotspot_prompt": main.post(() -> {
                FerryInput.log("hotspot: asked by the Mac (hotspot " + (HotspotHelper.isHotspotOn(this) ? "already on" : "off") + ", control service " + (FerryInput.on() ? "on" : "off") + ")");
                if (HotspotHelper.isHotspotOn(this)) {
                    send(json("hotspot_state").put2("on", true));
                    if (!FerryInput.on()) return;                // else: visit the page anyway to read its name and password
                }
                // Locked: Settings can't open until the person unlocks; the Mac waits instead of asking for a password.
                if (getSystemService(android.app.KeyguardManager.class).isKeyguardLocked()) send(json("hotspot_wait").put2("why", "locked"));
                // Control off (switched off, or paused for a payment app): only the person's tap on the page below turns it on.
                else if (!FerryInput.on()) send(json("hotspot_wait").put2("why", "tap"));
                if (FerryInput.on()) FerryInput.hotspotOn(this);
                else HotspotHelper.promptTurnOn(this, CH_EVENTS, prefs(this).getString("macName", "Your Mac"));
                openFromBackground(HotspotHelper.settingsIntent(this), 104);
            }); break;
            case "open_main":                           // test: bring Ferry's own main screen forward
                main.post(() -> { try { startActivity(new Intent(this, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_CLEAR_TOP)); }
                                  catch (Exception e) { Log.w(TAG, "open main failed", e); } });
                break;
            case "open_settings": {                     // a system Settings screen, by its android.settings.* action only
                String a = m.optString("action", "");
                if (a.startsWith("android.settings.")) main.post(() -> openFromBackground(new Intent(a).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), 106));
                break;
            }
            case "relay": {                             // P3.4: the Mac's relay address ("" = far apart off)
                String u = m.optString("url");
                String was = prefs(this).getString("relayURL", "");
                // 12-13 live: the Mac moved to another relay; a relay link (current or waiting) on the old one would sit
                // "Connected, far apart" forever (the old relay keeps its socket alive) while the Mac waits on the new one.
                if (!was.equals(relayAllowed(u) ? u : "")) {
                    Link sb = relayStandby; relayStandby = null;
                    if (sb != null) { FerryInput.log("relay: the Mac moved to another relay; ending the waiting relay link"); sb.close(); }
                    Link cur = link;
                    if (cur != null && cur.viaRelay) { FerryInput.log("relay: the Mac moved to another relay; linking again there"); cur.close(); }
                }
                // P3.8 (12-13): "wake" is where the Mac's wake pushes and this phone's push target live (the project's
                // relay; rooms can be the person's own). A Mac from before 12-13 sends none: the room relay, as before.
                String wake = RelayWake.fromMessage(u, m.has("wake"), m.optString("wake", ""), LinkService::relayAllowed);
                if (!wake.equals(prefs(this).getString("wakeURL", ""))) FerryInput.log("relay: wake pushes come through " + (wake.isEmpty() ? "no relay" : wake.equals(u) ? "the room relay" : "the project's relay (rooms elsewhere)"));
                prefs(this).edit().putString("relayURL", relayAllowed(u) ? u : "").putString("wakeURL", wake)
                        .putBoolean(FarGuard.PREF, m.optBoolean("bigOverData", false)).apply();     // P3.4: the Mac's opt-in
                { Link cur = link; if (cur != null && !cur.closed && status.startsWith("Connected")) setStatus(FarGuard.connectedLine(cur.macName, cur.kind(), m.optBoolean("bigOverData", false))); }
                break;
            }
            case "open_url": {                          // P4.2: a page from the Mac's browser (web addresses only)
                Uri u = Uri.parse(m.optString("url", ""));
                String sch = u.getScheme() == null ? "" : u.getScheme().toLowerCase(java.util.Locale.ROOT);
                if (!sch.equals("http") && !sch.equals("https")) { FerryInput.log("open url: refused (not a web address)"); break; }
                main.post(() -> openUrl(u));
                break;
            }
            case "show_app": main.post(() -> openFromBackground(new Intent(this, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_REORDER_TO_FRONT), 105)); break;
            case "privnet_start": case "privnet_busy": case "privnet_stop": PrivNet.onMessage(this, m, this::sendObj); break;     // step 4
            case "hotspot_stop": main.post(() -> {        // the Mac is done with the hotspot
                if (!HotspotHelper.isHotspotOn(this)) { send(json("hotspot_state").put2("on", false)); return; }
                if (!FerryInput.on()) { FerryInput.log("hotspot: control service off; turn the hotspot off on the phone"); return; }
                FerryInput.hotspotSet(this, false);
                openFromBackground(HotspotHelper.settingsIntent(this), 104);
            }); break;
            case "sms_send": { long tid = m.optLong("thread"); smsWork.execute(() -> { int sim = SmsThreads.lastSim(this, tid);
                main.post(() -> sendSms(m.optString("to"), m.optString("text"), m.optInt("id"), sim)); }); break; }
            case "app_list": laneWorker.execute(() -> send(json("app_list").put2("items", AppCatalog.listApps(this)))); break;
            case "contact_avatar": { long cid = m.optLong("cid", 0); if (cid > 0) laneWorker.execute(() -> send(json("contact_avatar").put2("cid", cid).put2("png", Contacts.avatarBase64(this, cid)))); break; }
            case "mms_part": { long pid = m.optLong("partId", 0); boolean thumb = m.optBoolean("thumb", true); smsWork.execute(() -> SmsThreads.sendMmsPart(this, pid, thumb)); break; }
            case "app_icon": { String pkg = m.optString("pkg", ""); if (!pkg.isEmpty()) laneWorker.execute(() -> send(json("app_icon").put2("pkg", pkg).put2("png", AppCatalog.iconBase64(this, pkg)))); break; }
            case "app_launch": {
                String pkg = m.optString("pkg", ""), act = m.optString("act", "");
                if (pkg.isEmpty()) break;
                main.post(() -> {
                    try {
                        Intent li = null;
                        if (!act.isEmpty()) {
                            Intent cand = new Intent(Intent.ACTION_MAIN)
                                    .addCategory(Intent.CATEGORY_LAUNCHER)
                                    .setComponent(new android.content.ComponentName(pkg, act));
                            if (getPackageManager().resolveActivity(cand, 0) != null) li = cand;
                        }
                        if (li == null) li = getPackageManager().getLaunchIntentForPackage(pkg);
                        if (li == null) {
                            send(json("app_launch_result").put2("ok", false).put2("pkg", pkg).put2("reason", "not_found"));
                            return;
                        }
                        li.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED);
                        openFromBackground(li, 0);
                        send(json("app_launch_result").put2("ok", true).put2("pkg", pkg));
                        FerryInput.log("app_launch: opened " + pkg);
                    } catch (Throwable err) {
                        send(json("app_launch_result").put2("ok", false).put2("pkg", pkg).put2("reason", err.getClass().getSimpleName()));
                    }
                });
                break;
            }
            case "wifi_qr_show": {
                String ssid = m.optString("ssid", ""), pass = m.optString("pass", ""), sec = m.optString("sec", "wpa2");
                if (ssid.isEmpty()) break;
                Intent qi = new Intent(this, MainActivity.class)
                        .setAction(MainActivity.ACTION_SHOW_WIFI_QR)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP)
                        .putExtra("ssid", ssid).putExtra("pass", pass).putExtra("sec", sec);
                main.post(() -> openFromBackground(qi, 111));
                break;
            }
            case "app_open": {
                String pkg = m.optString("pkg", ""), act = m.optString("act", "");
                int w = m.optInt("w", 720), h = m.optInt("h", 1280), dpi = m.optInt("dpi", 280);
                laneWorker.execute(() -> appWindowsLazy().openApp(pkg, act, w, h, dpi));
                break;
            }
            case "app_close": { String pkg = m.optString("pkg", ""); if (appWindows != null && !pkg.isEmpty()) laneWorker.execute(() -> appWindows.closeApp(pkg)); break; }
            case "app_input": {
                String pkg = m.optString("pkg", "");
                int disp = appWindows == null ? -1 : appWindows.displayIdFor(pkg);
                int[] dims = appWindows == null ? null : appWindows.dimsFor(pkg);
                if (disp >= 0 && dims != null) {
                    int action = m.optInt("a", -1);
                    float nx = (float) m.optDouble("x", 0.0), ny = (float) m.optDouble("y", 0.0);
                    boolean sent = FerryInput.dispatchOnDisplay(disp, action, nx, ny, dims[0], dims[1]);
                    if (!sent && action == 2 && !FerryInput.on()) {
                        FerryInput.log("appstream: control service off; enable Accessibility to interact with floating app windows");
                    }
                }
                break;
            }
            case "sketch_open": {
                String b64 = m.optString("data", "");
                laneWorker.execute(() -> {
                    Intent si = new Intent(this, SketchActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    if (!b64.isEmpty()) {
                        try {
                            byte[] raw = android.util.Base64.decode(b64, android.util.Base64.DEFAULT);
                            if (raw.length <= 2 * 1024 * 1024) {
                                java.io.File tmp = new java.io.File(getCacheDir(), "sketch-base-" + System.currentTimeMillis() + ".img");
                                try (java.io.FileOutputStream fos = new java.io.FileOutputStream(tmp)) { fos.write(raw); }
                                si.putExtra(SketchActivity.EXTRA_BASE_PATH, tmp.getAbsolutePath());
                            }
                        } catch (Throwable ignored) {}
                    }
                    main.post(() -> openFromBackground(si, 108));
                });
                break;
            }
            case "audio_start": {
                String mode = m.optString("mode", "mic");
                int sr = m.optInt("sr", 48000);
                int codec = m.optInt("codec", AudioBridge.CODEC_PCM16_MONO);
                boolean playback = "playback".equals(mode);
                if (playback && MirrorService.activeProjection() != null) {
                    // Reuse Phone Screen's live MediaProjection directly — ZERO second consent prompt!
                    Intent si = new Intent(this, AudioCaptureService.class)
                            .putExtra(AudioCaptureService.EXTRA_MODE, "playback")
                            .putExtra(AudioCaptureService.EXTRA_SR, sr)
                            .putExtra(AudioCaptureService.EXTRA_CODEC, codec)
                            .putExtra(AudioCaptureService.EXTRA_REUSE_PROJECTION, true);
                    main.post(() -> {
                        try { startForegroundService(si); }
                        catch (Throwable err) { send(json("audio_state").put2("state", "error").put2("mode", "playback").put2("reason", err.getClass().getSimpleName())); }
                    });
                    break;
                }
                Intent ai = new Intent(this, AudioCaptureActivity.class)
                        .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        .putExtra(AudioCaptureActivity.EXTRA_MODE, playback ? "playback" : "mic")
                        .putExtra(AudioCaptureActivity.EXTRA_SR, sr)
                        .putExtra(AudioCaptureService.EXTRA_CODEC, codec);
                main.post(() -> openFromBackground(ai, 109));
                break;
            }
            case "audio_stop":
                AudioCaptureService.stopActive(this);
                send(json("audio_state").put2("state", "stopped"));
                break;
            case "sidecar_open": {
                int w = m.optInt("w", 1280), h = m.optInt("h", 800);
                Intent si = new Intent(this, SidecarActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        .putExtra("w", w).putExtra("h", h);
                main.post(() -> openFromBackground(si, 110));
                break;
            }
            case "sidecar_close": {
                SidecarActivity sa = SidecarActivity.current();
                if (sa != null) main.post(sa::finish);
                break;
            }
            default: break;
        }
    }

    @Override public void onChunk(int id, byte[] d, int off, int len) {
        if (id >= 0x70000000) { fs.chunk(id, d, off, len); return; }
        if (id == V2_SIDECAR_VIDEO_CHUNK_ID && len > 1) {
            SidecarActivity sa = SidecarActivity.current();
            if (sa != null) {
                boolean isCfg = (d[off] & 1) != 0;
                byte[] nal = java.util.Arrays.copyOfRange(d, off + 1, off + len);
                sa.feedFrame(nal, System.nanoTime() / 1000L, isCfg);
            }
            return;
        }
        synchronized (inLock) {
            OutputStream o = incoming.get(id);
            if (o == null) return;           // not ours, finished, or cancelled: dropped
            try {
                o.write(d, off, len);
                long[] sz = incomingSize.get(id);
                if (sz != null) { sz[1] += len; String info = incomingNames.get(id);
                    Transfers.Item it = board.get("r:" + id);
                    if (it != null) board.progress(it, sz[1], SystemClock.elapsedRealtime());
                    if (info != null) progress(id, "r:" + id, info.split("\n", 2)[1], sz[1], sz[0], false); }
            }
            catch (Exception e) { Log.w(TAG, "write failed", e); }
        }
    }

    /** A picture, file, or oversized text the Mac copied: kept in Ferry's cache (one at a time) and put on the clipboard when complete. */
    private final Map<Integer, java.io.File> incomingClip = new HashMap<>();
    private final java.util.Set<Integer> incomingClipText = new java.util.HashSet<>();
    private void openClip(int id, String name, long expectedSize, boolean clipText) { synchronized (inLock) {
        java.io.File d = ClipProvider.dir(this);
        java.io.File[] old = d.listFiles();
        if (old != null) for (java.io.File f : old) f.delete();
        String safe = name.replace('/', '_'); if (safe.startsWith(".")) safe = "_" + safe;
        java.io.File f = new java.io.File(d, safe);
        FerryInput.log("clip: receiving " + safe + " id " + id);
        try {
            incoming.put(id, new java.io.BufferedOutputStream(new java.io.FileOutputStream(f), 1 << 20));
            incomingClip.put(id, f);
            if (clipText) incomingClipText.add(id);
            incomingSize.put(id, new long[]{expectedSize, 0});
        } catch (Exception e) { Log.w(TAG, "can't keep clip " + name, e); }
    } }

    private void closeClip(int id, java.io.File f) {
        incomingClipText.remove(id);
        OutputStream o = incoming.remove(id);
        try { if (o != null) o.close(); } catch (Exception e) { FerryInput.log("clip: close failed " + e); }
        long[] sz = incomingSize.remove(id);
        long expected = sz == null ? -1 : sz[0];
        long got = sz == null ? -1 : sz[1];
        FerryInput.log("clip: id " + id + " got " + got + " of " + expected + " bytes, file " + f.length() + " exists " + f.exists());
        if (f.length() == 0 || (expected >= 0 && got != expected)) {
            f.delete();
            FerryInput.log("clip: discarded incomplete/empty file " + f.getName());
            send(json("clip_ok").put2("ok", false).put2("clipFile", true).put2("n", got));
            return;
        }
        Uri u = ClipProvider.uriFor(f);
        macClipAt = SystemClock.elapsedRealtime();
        main.post(() -> {
            try {
                ClipData c = ClipData.newUri(getContentResolver(), "From Mac", u);
                getSystemService(ClipboardManager.class).setPrimaryClip(c);
                long now = SystemClock.elapsedRealtime();
                macClipAt = now;
                clipState.onRemote(u.toString(), now);
                clipSynced(LinkService.this, System.currentTimeMillis());
                FerryInput.log("clip from Mac: file " + f.getName() + " (" + f.length() + " bytes)");
                send(json("clip_ok").put2("ok", true).put2("clipFile", true).put2("n", f.length()));
            } catch (Exception e) {
                Log.w(TAG, "clip file set failed", e);
                send(json("clip_ok").put2("ok", false).put2("clipFile", true).put2("n", 0));
            }
        });
    }

    // P4.4: resumable files (see the Mac's LinkController): a cut-off half file stays a pending download for 15 min
    // under the send's resume id; "file_q" asks how much is here, and "file" with "from" continues it.
    private static final class Partial { Uri uri; String name; long size, have, at; }
    private final Map<Integer, String> incomingRid = new HashMap<>();
    private final Map<String, Partial> partials = new HashMap<>();
    private final Map<String, java.util.concurrent.ArrayBlockingQueue<Long>> haveWaiters = new java.util.concurrent.ConcurrentHashMap<>();
    private final Map<String, Boolean> badRids = new java.util.concurrent.ConcurrentHashMap<>();
    private final Map<String, String> sentRecently = new java.util.concurrent.ConcurrentHashMap<>();    // rid -> name, 10 min
    static final String SEND_WHOLE = "\u0000whole";

    private synchronized void prunePartials() {
        long now = SystemClock.elapsedRealtime();
        for (java.util.Iterator<Map.Entry<String, Partial>> it = partials.entrySet().iterator(); it.hasNext(); ) {
            Partial p = it.next().getValue();
            if (now - p.at < 15 * 60_000) continue;
            try { getContentResolver().delete(p.uri, null, null); } catch (Exception ignored) { }
            FerryInput.log("files: half file not resumed in 15 min, removed: " + p.name);
            it.remove();
        }
    }

    /** As the receiver: continue a kept half file at `from`. False when there is none to continue. */
    private boolean resumeIncoming(int id, String name, long size, String rid, long from) {
        Partial p;
        synchronized (this) { p = partials.remove(rid); }
        if (p == null || p.have < from || p.size != size) { if (p != null) synchronized (this) { partials.put(rid, p); } return false; }
        try {
            ParcelFileDescriptor fd = getContentResolver().openFileDescriptor(p.uri, "rw");
            java.io.FileOutputStream fo = new java.io.FileOutputStream(fd.getFileDescriptor()) {
                @Override public void close() throws java.io.IOException { super.close(); fd.close(); }
            };
            fo.getChannel().truncate(from); fo.getChannel().position(from);
            synchronized (inLock) {
                incoming.put(id, new java.io.BufferedOutputStream(fo, 1 << 20));
                transferStarted();
                incomingNames.put(id, p.uri.toString() + "\n" + name);
                incomingSize.put(id, new long[]{size, from});
                incomingRid.put(id, rid);
                Transfers.Item it = board.start("r:" + id, name, false, size, linkKind(), SystemClock.elapsedRealtime());
                it.wireId = id; it.rid = rid; board.restart(it, from, SystemClock.elapsedRealtime());
                progress(id, "r:" + id, name, from, size, false);
            }
            FerryInput.log("files: resuming " + name + " at " + from + " of " + size + " bytes");
            return true;
        } catch (Exception e) {
            FerryInput.log("files: couldn't resume " + name + " (" + e + ")");
            try { getContentResolver().delete(p.uri, null, null); } catch (Exception ignored) { }
            return false;
        }
    }

    /** As the sender: how much of `rid` the Mac already has (0 after 5 s: a Mac from before P4.4). */
    private long askHave(Link l, String rid) {
        java.util.concurrent.ArrayBlockingQueue<Long> q = new java.util.concurrent.ArrayBlockingQueue<>(1);
        haveWaiters.put(rid, q);
        try {
            l.send(json("file_q").put2("rid", rid));
            Long have = q.poll(l.viaRelay ? 20 : 10, java.util.concurrent.TimeUnit.SECONDS);
            return have == null ? 0 : have;
        } catch (Exception e) { return 0; }
        finally { haveWaiters.remove(rid); }
    }

    private void openIncoming(int id, String name, long size, String rid) {
        ContentValues v = new ContentValues();
        v.put(MediaStore.Downloads.DISPLAY_NAME, name.replace('/', '_'));
        v.put(MediaStore.Downloads.IS_PENDING, 1);
        Uri u = getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, v);
        if (u == null) { Log.w(TAG, "can't create download entry for " + name); return; }
        synchronized (inLock) { try {
            java.io.OutputStream raw = getContentResolver().openOutputStream(u);
            if (raw == null) throw new java.io.IOException("openOutputStream returned null");
            incoming.put(id, new java.io.BufferedOutputStream(raw, 1 << 20));
            transferStarted();
            incomingNames.put(id, u.toString() + "\n" + name);
            incomingSize.put(id, new long[]{size, 0});
            if (!rid.isEmpty()) incomingRid.put(id, rid);
            Transfers.Item it = board.start("r:" + id, name, false, size, linkKind(), SystemClock.elapsedRealtime());
            it.wireId = id; it.rid = rid.isEmpty() ? null : rid;
            progress(id, "r:" + id, name, 0, size, false);
        } catch (Exception e) {
            try { getContentResolver().delete(u, null, null); } catch (Exception ignored) { }
            Log.w(TAG, "can't save " + name, e);
        } }
    }

    /** Half-files Ferry left in Downloads when its process died mid-transfer (none are open at start-up). */
    private void dropOrphanedDownloads() {
        if (android.os.Build.VERSION.SDK_INT < 30) return;
        android.os.Bundle q = new android.os.Bundle();
        q.putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_ONLY);
        q.putString(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION, MediaStore.MediaColumns.OWNER_PACKAGE_NAME + "=?");
        q.putStringArray(android.content.ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, new String[]{getPackageName()});
        try (android.database.Cursor c = getContentResolver().query(MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                new String[]{MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME}, q, null)) {
            while (c != null && c.moveToNext()) {
                Uri u = android.content.ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, c.getLong(0));
                getContentResolver().delete(u, null, null);
                FerryInput.log("files: removed an unfinished download from before: " + c.getString(1));
            }
        } catch (Exception e) { Log.w(TAG, "orphan sweep failed", e); }
    }

    /** A transfer cut off by a disconnect leaves no pending half-file behind. */
    private void dropPartialFiles() {
        synchronized (inLock) { for (Integer id : new java.util.ArrayList<>(incoming.keySet())) retireIncoming(id); }
    }

    /** One transfer that won't continue on its link: kept for a resume when it can be, else removed. */
    private void retireIncoming(int id) {
        synchronized (inLock) {
            board.end("r:" + id);
            java.io.File clip = incomingClip.remove(id);
            incomingClipText.remove(id);
            if (clip != null) { try { incoming.remove(id).close(); } catch (Exception ignored) { } clip.delete(); return; }
            if (!incoming.containsKey(id)) return;
            OutputStream o = incoming.remove(id);
            String info = incomingNames.remove(id);
            String rid = incomingRid.remove(id);
            long[] sz = incomingSize.remove(id);
            try { o.close(); } catch (Exception ignored) { }
            if (info != null && rid != null && sz != null && sz[1] > 0) {         // P4.4: kept for a resume
                Partial p = new Partial();
                p.uri = Uri.parse(info.split("\n", 2)[0]); p.name = info.split("\n", 2)[1]; p.size = sz[0]; p.have = sz[1];
                p.at = SystemClock.elapsedRealtime();
                synchronized (this) { partials.put(rid, p); }
                FerryInput.log("files: half file kept for a resume: " + p.name + " (" + p.have + " of " + p.size + " bytes)");
            } else if (info != null) {
                getContentResolver().delete(Uri.parse(info.split("\n", 2)[0]), null, null);
                Log.i(TAG, "partial file removed: " + info.split("\n", 2)[1]);
            }
            cancelProgress(id);
            transferEnded();
        }
    }

    private void closeIncoming(int id) { synchronized (inLock) { closeIncomingLocked(id); } }

    private void closeIncomingLocked(int id) {
        board.end("r:" + id);
        java.io.File clip = incomingClip.remove(id);
        if (clip != null) { closeClip(id, clip); return; }
        OutputStream o = incoming.remove(id);
        String info = incomingNames.remove(id);
        String doneRid = incomingRid.remove(id);
        if (o == null || info == null) return;
        transferEnded();
        cancelProgress(id);
        try { o.close(); } catch (Exception ignored) { }
        String[] parts = info.split("\n", 2);
        Uri u = Uri.parse(parts[0]);
        long[] sz = incomingSize.remove(id);
        if (sz != null && sz[0] >= 0 && sz[0] != sz[1]) {
            getContentResolver().delete(u, null, null);
            FerryInput.log("files: DISCARDED " + parts[1] + " (got " + sz[1] + " of " + sz[0] + " bytes)" + (doneRid != null ? "; asked the Mac to send it again" : ""));
            if (doneRid != null) send(json("file_bad").put2("rid", doneRid));
            return;
        }
        ContentValues v = new ContentValues(); v.put(MediaStore.Downloads.IS_PENDING, 0);
        getContentResolver().update(u, v, null, null);
        Log.i(TAG, "file saved: " + parts[1] + " (" + (sz == null ? "?" : sz[1]) + " bytes)");
        if (parts[1].toLowerCase(java.util.Locale.ROOT).endsWith(".apk")) {     // a Ferry update from the Mac
            main.post(() -> Updater.install(this, u, parts[1], () -> received(id, u, parts[1])));
            return;
        }
        received(id, u, parts[1]);
    }

    private void received(int id, Uri u, String name) {
        Intent open = new Intent(Intent.ACTION_VIEW, u).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION | Intent.FLAG_ACTIVITY_NEW_TASK);
        event(id, "Received from " + prefs(this).getString("macName", "Mac"), name,
                PendingIntent.getActivity(this, id, open, PendingIntent.FLAG_IMMUTABLE));
    }

    // ---------------------------------------------------------------- screen mirror

    /** Video goes out on the encoder's own thread. Returns false when there is no link (the mirror then stops). */
    /** usb, wifi or relay: what carries the link now (the picture's bitrate follows it). */
    String linkKind() { Link l = link; return l == null ? "wifi" : l.kind(); }

    private volatile boolean farStopPosted;
    /** The current link (null between links): MirrorService's log reads the direct path's state from it. */
    Link currentLink() { return link; }

    boolean sendVideo(int flags, long pts, byte[] data) {
        Link l = link;
        if (l == null || l.closed) return false;
        // P3.4: the link moved far apart (relay, or direct without the Mac's opt-in): no screen frame goes; the share
        // stops. (flags 4 = the camera stream, which this rule does not cover.)
        if ((flags & 4) == 0 && (l.viaRelay || l.viaDirect) && FarGuard.screen(l.kind(), prefs(this).getBoolean(FarGuard.PREF, false)) != FarGuard.ALLOW) {
            if (!farStopPosted) {
                farStopPosted = true;
                FerryInput.log("mirror: the link is now " + l.kind() + " (far apart); stopping the screen share");
                main.post(() -> { MirrorService.stop(FarGuard.SCREEN_REASON); farStopPosted = false; });
            }
            return true;
        }
        if (data.length > (2 << 20) - 64) { Log.w(TAG, "mirror: frame too big, skipped"); return true; }
        DirectStream ds = l.direct;
        if (ds != null && (flags & 4) == 0) {       // P3.5: over direct a frame that would queue is dropped (VideoGate)
            int g = l.gate.decide(flags, ds.queueDelayMs(), android.os.SystemClock.elapsedRealtime());
            if (g == VideoGate.SEND_PAUSE && MirrorService.instance == null) g = VideoGate.SEND;
            if (g != VideoGate.SEND) {
                MirrorService m = MirrorService.instance;
                if (m != null && g == VideoGate.SEND_PAUSE) { m.pauseInput(l, ds.queueDelayMs()); g = VideoGate.SEND; }
                else if (m != null && g == VideoGate.DROP_SLOW_DOWN) m.slowDown(ds.queueDelayMs());
                else if (m != null && g == VideoGate.DROP_ASK_KEY) m.requestSyncFrame();
                if (g != VideoGate.SEND) return true;
            }
        }
        try { l.sendVideo(flags, pts, data); return true; }
        catch (Exception e) { Log.w(TAG, "video send failed: " + e); l.close(); return false; }
    }

    /**
     * The Mac asked to see the screen. Android requires the user's consent for every capture session, so: open the
     * consent screen directly when Android allows it, and always post a notification that opens it with one tap.
     */
    /** Set while the Mac waits for the control switch to be turned on; mirroring then starts by itself. */
    volatile boolean mirrorAfterInput;
    private long inputAskedAt, mirrorAskedAt;

    void askMirror() {
        if (FarGuard.screen(linkKind(), prefs(this).getBoolean(FarGuard.PREF, false)) != FarGuard.ALLOW) {      // P3.4
            FerryInput.log("mirror: not over " + linkKind() + " (far apart); it starts when the phone is near");
            send(json("mirror_state").put2("state", "off").put2("reason", FarGuard.SCREEN_REASON));
            return;
        }
        if (android.os.SystemClock.uptimeMillis() < FerryInput.expectInstallUntil) {      // an update prompt is up: don't cover it
            main.postDelayed(this::askMirror, 2000); return;
        }
        // Android's share box can't be pressed over the lock screen, and it would wait there for the person. While
        // locked, wait: the unlock receiver asks the moment the phone is unlocked, and the control service presses Start.
        if (MirrorService.instance == null && getSystemService(android.app.KeyguardManager.class).isKeyguardLocked()) {
            FerryInput.log("mirror: phone is locked; screen sharing starts by itself when it is unlocked");
            send(json("mirror_state").put2("state", "off").put2("reason", "phone locked"));
            return;
        }
        MirrorService ms = MirrorService.instance;
        if (ms != null) {
            if (!ms.resume()) { ms.requestKeyframe(); send(json("mirror_state").put2("state", "on").put2("ctl", FerryInput.on())); }
            return;
        }
        // Without Ferry's control service nobody can press "Cast" for the user, and the Mac can't touch the phone.
        // Android turns that service off whenever the app is force-stopped (e.g. "clear all" in Recents on some
        // phones), so bring the switch up first; the share prompt only comes if it stays off for 30 s.
        long now = android.os.SystemClock.uptimeMillis();
        // D10: only when the person uses control (it was on) and Android, not a payment pause, turned it off.
        if (!FerryInput.on() && prefs(this).getBoolean("inputWasOn", false) && !FerryInput.pausedForPayment(this)
                && (inputAskedAt == 0 || now - inputAskedAt > 120_000)) {
            inputAskedAt = now;
            mirrorAfterInput = true;
            send(json("mirror_state").put2("state", "needs_control"));
            openInputSetup();
            main.postDelayed(() -> { if (mirrorAfterInput && macWantsMirror) { mirrorAfterInput = false; askMirror(); } }, 30_000);
            return;
        }
        mirrorAfterInput = false;
        // 12-12: the unlock path and the Mac's "no picture in 3 s" retry can both ask within a moment: one share box only.
        if (mirrorAskedAt != 0 && now - mirrorAskedAt < 5000) { FerryInput.log("mirror: already asking the phone; not asking twice"); return; }
        mirrorAskedAt = now;
        send(json("mirror_state").put2("state", "asking"));
        Intent ask = new Intent(this, MirrorActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        PendingIntent pi = PendingIntent.getActivity(this, 5, ask, PendingIntent.FLAG_IMMUTABLE);
        getSystemService(NotificationManager.class).notify(MIRROR_ASK, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.ic_menu_slideshow)
                .setContentTitle(prefs(this).getString("macName", "Your Mac") + " wants to show your screen")
                .setContentText("Tap to choose whether to share it").setContentIntent(pi).setAutoCancel(true)
                .setTimeoutAfter(60_000).build());
        if (!openFromBackground(ask, MIRROR_ASK)) send(json("mirror_state").put2("state", "asking").put2("via", "notification"));
    }

    static final int WIFI_ADD = 107;

    /** Opens an activity from the background when "Display over other apps" allows it; else the posted notification stays. */
    private boolean staApLogged;
    static volatile JSONX pendingWifiResult;   // see WifiAddActivity.report
    static volatile long pendingWifiResultAt;

    private boolean permitted(String... perms) { for (String p : perms) if (checkSelfPermission(p) != 0) return false; return true; }
    /** A feature was used from the Mac and needs a permission: ask on the phone right then, with why. */
    void askPerms(String[] perms, String why) {
        Intent go = new Intent(this, MainActivity.class).putExtra("askPerms", perms).putExtra("why", why)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        getSystemService(NotificationManager.class).notify(PERM_ASK, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.ic_dialog_info).setContentTitle(why).setContentText("Tap to allow")
                .setAutoCancel(true).setTimeoutAfter(120_000)
                .setContentIntent(PendingIntent.getActivity(this, 11, go, PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT)).build());
        openFromBackground(go, PERM_ASK);
    }
    static final int PERM_ASK = 4711;

    /** The Mac's Phone Files needs All files access. A notification always (a new phone can't open pages from the
     *  background: no overlay permission yet), and the page itself at once where Android allows it. */
    private void askFileAccess() {
        FerryInput.log("files: the Mac asked for file access; asking on the phone");
        getSystemService(NotificationManager.class).notify(FILES_ASK, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.ic_menu_agenda)
                .setContentTitle("Let your Mac see this phone's files")
                .setContentText("Tap, then turn on \"Allow access to manage all files\" for Ferry")
                .setAutoCancel(true).setTimeoutAfter(10 * 60_000)
                .setContentIntent(PendingIntent.getActivity(this, FILES_ASK, FsServer.permissionPage(this), PendingIntent.FLAG_IMMUTABLE)).build());
        openFromBackground(FsServer.permissionPage(this), FILES_ASK);
    }
    static final int FILES_ASK = 108;

    /** Opens a screen from the background where Android allows it; false when only the notification can do it. */
    boolean openFromBackground(Intent ask, int notifId) {
        if (!android.provider.Settings.canDrawOverlays(this)) {
            // An app whose accessibility service is on ("Ferry: use from Mac") may open screens from the background
            // (Android's exemption for system-bound services), so the one switch is enough on a new phone.
            if (FerryInput.on()) {
                try { startActivity(ask); getSystemService(NotificationManager.class).cancel(notifId);
                      String what = ask.getAction() != null ? ask.getAction() : (ask.getComponent() != null ? ask.getComponent().getShortClassName() : "activity");
                      FerryInput.log("opened " + what + " from the background via the control switch"); return true; }
                catch (Exception e) { FerryInput.log("background open via the control switch failed: " + e); }
            }
            FerryInput.log("asked via a notification (no overlay permission" + (FerryInput.on() ? "" : ", control switch off") + ")");
            return false;
        }
        // Since Android 15 the overlay exemption from background-start limits needs a visible overlay window,
        // so show a 1-pixel transparent one for as long as it takes to open the consent screen.
        android.view.WindowManager wm = getSystemService(android.view.WindowManager.class);
        android.view.View dot = new android.view.View(this);
        android.view.WindowManager.LayoutParams lp = new android.view.WindowManager.LayoutParams(1, 1,
                android.view.WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
                android.view.WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | android.view.WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
                android.graphics.PixelFormat.TRANSLUCENT);
        lp.gravity = android.view.Gravity.TOP | android.view.Gravity.START;
        try { wm.addView(dot, lp); } catch (Exception e) { Log.w(TAG, "mirror: overlay failed: " + e); return false; }
        main.postDelayed(() -> {
            try { startActivity(ask); Log.i(TAG, "mirror: consent screen opened directly");
                  getSystemService(NotificationManager.class).cancel(notifId); }
            catch (Exception e) { Log.i(TAG, "mirror: direct open failed (" + e + ")"); }
            main.postDelayed(() -> { try { wm.removeView(dot); } catch (Exception ignored) { } }, 1500);
        }, 150);
        return true;
    }
    static final int MIRROR_ASK = 103;

    /** Screen on/off and lock changes go to the Mac: a locked phone gets a PIN box on the Mac instead of a black picture. */
    private final BroadcastReceiver screen = new BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) {
            sendLock();
            // The keyguard reports "locked" for a moment after unlocking starts: tell the Mac again once it has gone.
            main.postDelayed(LinkService.this::sendLock, 600);
            main.postDelayed(LinkService.this::sendLock, 1800);
            if (Intent.ACTION_SCREEN_OFF.equals(i.getAction())) screenOffAt = SystemClock.elapsedRealtime();
            else if (Intent.ACTION_SCREEN_ON.equals(i.getAction())) screenOffAt = 0;
            if (Intent.ACTION_SCREEN_OFF.equals(i.getAction())) { MirrorService ms = MirrorService.instance; if (ms != null) ms.screenWentOff(); BleChannel.screen(false); }
            else if (Intent.ACTION_SCREEN_ON.equals(i.getAction())) BleChannel.screen(true);
            boolean unlocked = Intent.ACTION_USER_PRESENT.equals(i.getAction()) || (Intent.ACTION_SCREEN_ON.equals(i.getAction())
                    && !getSystemService(android.app.KeyguardManager.class).isKeyguardLocked());
            if (Intent.ACTION_SCREEN_ON.equals(i.getAction()) || unlocked) reconnectNow("screen on", true);
            if (unlocked) { sendBatteryMode(); main.postDelayed(LinkService.this::regainNotifications, 1500); }   // P1.6, P1.13 (b)
            if (unlocked) FerryInput.remindIfPaused(LinkService.this);         // D10: the reminder survives app updates
            if (unlocked) {
                MirrorService ms = MirrorService.instance;
                if (ms != null) ms.requestKeyframe();
                else if (macWantsMirror && link != null) {
                    // Android stopped sharing when the phone locked: start again now that it is unlocked.
                    FerryInput.log("mirror: phone unlocked, sharing the screen again");
                    main.postDelayed(() -> { if (macWantsMirror && MirrorService.instance == null) askMirror(); }, 400);
                }
            }
        }
    };

    /** The Mac unlocked the phone (with the PIN typed on the Mac): lock it again when the Mac stops using it. */
    static volatile boolean relockWhenDone;

    static void relockIfMacUnlocked(String why) {
        if (!relockWhenDone) return;
        relockWhenDone = false;
        FerryInput.log("lock: locking the phone again (" + why + ")");
        FerryInput.key("lock");
    }

    /** The Mac's mirror window is open (it asked for the screen and hasn't closed). */
    static volatile boolean macWantsMirror;

    void sendLock() {
        android.app.KeyguardManager km = getSystemService(android.app.KeyguardManager.class);
        send(json("lock_state").put2("locked", km.isKeyguardLocked()).put2("secure", km.isDeviceSecure())
                .put2("screen", getSystemService(android.os.PowerManager.class).isInteractive()));
    }

    /** The Mac asked for control but the control service is off: open its switch (and say so in a notification). */
    private void openInputSetup() {
        boolean restricted = restrictedSettings(this);
        Intent go = restricted ? new Intent(this, MainActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK) : accessibilityPage(this);
        boolean wasOn = prefs(this).getBoolean("inputWasOn", false);
        getSystemService(NotificationManager.class).notify(INPUT_ASK, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.ic_menu_slideshow)
                .setContentTitle(wasOn ? "Turn Ferry's Mac control back on" : "Use this phone from your Mac")
                .setStyle(new Notification.BigTextStyle().bigText(restricted ? "Android blocks Ferry's switch until you allow it. Tap: Ferry shows the 3 short steps." : wasOn
                        ? FerryInput.stuck(this) ? "Android stopped Ferry's Mac control though its switch is still on. Turn \"Ferry: use from Mac\" off and on again."
                        : "Android switched it off because Ferry was force-stopped (Force stop in Settings, or a cleaner app). "
                          + "Turn on \"Ferry: use from Mac\" again."
                        : "One time: turn on \"Ferry: use from Mac\"."))
                .setContentText(wasOn ? "Android switched it off; tap to turn it on" : "One time: turn on \"Ferry: use from Mac\"")
                .setAutoCancel(true).setTimeoutAfter(120_000)
                .setContentIntent(PendingIntent.getActivity(this, 9, go, PendingIntent.FLAG_IMMUTABLE)).build());
        openFromBackground(go, INPUT_ASK);
    }
    static final int INPUT_ASK = 106;

    // ---------------------------------------------------------------- battery mode flips (MASTER-PLAN P1.6)
    // Some phones (seen on realme after an update and after an idle hour) quietly put Ferry back to "optimised", which
    // lets Android stop the link while the phone sleeps. The phone remembers that it was once allowed and tells the Mac
    // when that changes; the Mac shows one "Needs you" line with a button. Nothing is shown to someone who never allowed it.
    private Boolean lastBatteryAllowed, batterySent;
    /** When the current flip was first seen (elapsedRealtime), 0 = not flipped; and Ferry's own prompts this flip. */
    private long batteryFlippedAt, batteryAskedAt = -1_000_000;
    private int batteryAsks;
    void sendBatteryMode() { checkBattery(true); }
    /** session: a new session or an unlock, so the Mac hears the state even when it didn't change. */
    void checkBattery(boolean session) {
        boolean allowed;
        try { allowed = getSystemService(android.os.PowerManager.class).isIgnoringBatteryOptimizations(getPackageName()); }
        catch (Exception e) { return; }
        SharedPreferences p = prefs(this);
        // "Asked once" counts as "was allowed": an update that flips it before this build first ran (seen 12-11 on the
        // realme, 0.4.137 → 0.4.138) would otherwise never show.
        boolean seen = p.getBoolean("batteryAllowedSeen", false) || p.getBoolean("batteryAsked", false);
        if (allowed && !seen) p.edit().putBoolean("batteryAllowedSeen", true).apply();
        boolean flipped = batteryFlipped(seen, allowed);
        if (lastBatteryAllowed != null && lastBatteryAllowed != allowed)
            FerryInput.log("battery: background run " + (allowed ? "allowed again" : "changed from allowed to optimised (not by Ferry)"), true);
        lastBatteryAllowed = allowed;
        long now = SystemClock.elapsedRealtime();
        // 12-13: only the first check of a session and changes go to the Mac (it holds requests while flipped: HeldBack).
        Link l = link;
        if (session || BatteryGap.tellMac(batterySent, allowed)) {
            send(json("battery_mode").put2("allowed", allowed).put2("flipped", flipped));
            if (l != null && !l.closed) batterySent = allowed;
        }
        main.removeCallbacks(batteryRecheck);
        if (flipped) {
            if (batteryFlippedAt == 0) { batteryFlippedAt = now; batteryAsks = 0; }
            restoreBattery();
            // While flipped, look again (P1.6: the realme puts it back by itself 10 s to 13 min later; Ferry's own prompt
            // in seconds): the Mac's line goes and its held requests go again as soon as it is allowed.
            long next = BatteryGap.recheckMs(now - batteryFlippedAt);
            if (next > 0) main.postDelayed(batteryRecheck, next);
        } else if (batteryFlippedAt != 0) {
            FerryInput.log("battery: allowed again after " + (now - batteryFlippedAt) / 1000 + " s (" + batteryAsks + " of Ferry's own prompts)", true);
            batteryFlippedAt = 0; batteryAsks = 0;
        }
    }
    private final Runnable batteryRecheck = () -> checkBattery(false);
    /** Pure rule, host-tested: a flip is "was allowed at some point, optimised now". */
    static boolean batteryFlipped(boolean seenAllowed, boolean allowedNow) { return BatteryGap.flipped(seenAllowed, allowedNow); }

    /** 12-13 (P1.6): put it back at once with Android's own prompt, answered by Ferry's helper, where the person could
     *  see the phone anyway (BatteryGap.restoreBlocker). Elsewhere the Mac's line and the next unlock do it. */
    private void restoreBattery() {
        long now = SystemClock.elapsedRealtime();
        boolean unlocked = !getSystemService(android.app.KeyguardManager.class).isKeyguardLocked();
        boolean interactive = getSystemService(android.os.PowerManager.class).isInteractive();
        int mode = getSystemService(android.media.AudioManager.class).getMode();
        boolean inCall = mode == android.media.AudioManager.MODE_IN_CALL || mode == android.media.AudioManager.MODE_IN_COMMUNICATION
                || mode == android.media.AudioManager.MODE_RINGTONE;
        String why = BatteryGap.restoreBlocker(true, FerryInput.on(), prefs(this).getBoolean("autoAllow", true), unlocked, interactive,
                inCall, now - batteryAskedAt, batteryAsks);
        if (!why.isEmpty()) {
            if (batteryAsks == 0 && now - batteryFlippedAt < 1000) FerryInput.log("battery: optimised again; not asking Android now (" + why + ")", true);
            return;
        }
        batteryAskedAt = now; batteryAsks++;
        FerryInput.log("battery: optimised again; opening Android's own prompt (Ferry's helper answers it), try " + batteryAsks, true);
        openBatterySetup();
    }
    static final int OPEN_URL = 113;
    /** P4.2: open the Mac's page in the phone's browser; where Android forbids that from the background, a notification
     *  opens it with one tap. The address is never logged. */
    private void openUrl(Uri u) {
        Intent go = new Intent(Intent.ACTION_VIEW, u).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        getSystemService(NotificationManager.class).notify(OPEN_URL, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.ic_menu_view)
                .setContentTitle("Open the page from " + prefs(this).getString("macName", "your Mac"))
                .setContentText(u.getHost() == null ? "Tap to open" : u.getHost())
                .setContentIntent(PendingIntent.getActivity(this, OPEN_URL, go, PendingIntent.FLAG_IMMUTABLE))
                .setAutoCancel(true).build());
        boolean opened = openFromBackground(go, OPEN_URL);
        FerryInput.log("open url: " + (opened ? "opened in the browser" : "notification to open it"));
        send(json("open_url_result").put2("opened", opened));
    }

    private void openBatterySetup() {
        Intent go = new Intent(android.provider.Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, android.net.Uri.parse("package:" + getPackageName()))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        FerryInput.expectBatteryUntil = SystemClock.uptimeMillis() + 15_000;     // Ferry's helper answers Android's own pop-up
        getSystemService(NotificationManager.class).notify(BATTERY_ASK, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.ic_lock_idle_low_battery)
                .setContentTitle("Let Ferry stay connected in the background")
                .setStyle(new Notification.BigTextStyle().bigText("Android switched Ferry's battery use back to \"optimised\", so the Mac can lose the phone while it sleeps. Tap, then Allow."))
                .setContentText("Android switched it back; tap, then Allow")
                .setAutoCancel(true).setTimeoutAfter(120_000)
                .setContentIntent(PendingIntent.getActivity(this, 11, go, PendingIntent.FLAG_IMMUTABLE)).build());
        openFromBackground(go, BATTERY_ASK);
    }
    static final int BATTERY_ASK = 112;

    // ---------------------------------------------------------------- Ferry's own notifications (MASTER-PLAN P1.13 b)
    /** Ferry's "Allow notifications" is off: ask again once, right after an unlock (the person is looking; Ferry's
     *  helper answers Allow). Respect a repeated off: after Ferry got it back once and it went off again, or after a
     *  refusal, Ferry never asks by itself again (the app's own screen still offers it). */
    private void regainNotifications() {
        if (Build.VERSION.SDK_INT < 33 || checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) == 0) {
            if (prefs(this).getBoolean("notifRegainAsked", false) && !prefs(this).getBoolean("notifRegainGot", false))
                prefs(this).edit().putBoolean("notifRegainGot", true).apply();
            return;
        }
        SharedPreferences p = prefs(this);
        String rule = PrivNetRules.notifRegain(p.getBoolean("notifRegainAsked", false), p.getBoolean("notifRegainGot", false),
                p.getBoolean("notifRegainStop", false), FerryInput.on());
        if (!"ask".equals(rule)) {
            if (!rule.equals(p.getString("notifRegainLogged", ""))) { p.edit().putString("notifRegainLogged", rule).apply();
                FerryInput.log("notifications: Ferry's own \"Allow notifications\" is off; " + rule, true); }
            return;
        }
        p.edit().putBoolean("notifRegainAsked", true).putBoolean("notifRegainGot", false).apply();
        FerryInput.log("notifications: Ferry's own \"Allow notifications\" is off; asking once", true);
        try { startActivity(new Intent(this, NotifAskActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)); }
        catch (Exception e) { FerryInput.log("notifications: couldn't ask (" + e + ")", true); }
    }

    /**
     * Android 13+ greys out Accessibility, notification access and SMS for an app installed from a file (not a store)
     * until the person allows "restricted settings" in its App info (⋮ menu). True while that's still needed.
     */
    static boolean restrictedSettings(Context c) {
        try {
            android.app.AppOpsManager ao = c.getSystemService(android.app.AppOpsManager.class);
            int mode = ao.unsafeCheckOpNoThrow("android:access_restricted_settings", android.os.Process.myUid(), c.getPackageName());
            restrictedHow = "app op mode " + mode;
            return mode != android.app.AppOpsManager.MODE_ALLOWED;
        } catch (Exception e) {
            restrictedHow = "app op unreadable (" + e.getClass().getSimpleName() + "), install source";
            try {
                int src = c.getPackageManager().getInstallSourceInfo(c.getPackageName()).getPackageSource();
                return src == android.content.pm.PackageInstaller.PACKAGE_SOURCE_LOCAL_FILE
                        || src == android.content.pm.PackageInstaller.PACKAGE_SOURCE_DOWNLOADED_FILE;
            } catch (Exception e2) { return false; }
        }
    }
    static String restrictedHow = "";
    /** The next thing to do while Android greys out Ferry's switches (see MainActivity's setup steps). */
    static String restrictedText(Context c) {
        switch (prefs(c).getInt("restrictedStage", 0)) {
            case 0: return "Android blocks this for apps installed from a file. Tap here, then tap the grey Ferry line; Android says it was denied. Close that box (Close or OK) and come back.";
            case 1: return "Next: tap here for App info → ⋮ (top right) → Allow restricted settings, then come back.";
            default: return "Now turn it on. Still grey? Tap the grey Ferry line once, then App info → ⋮ (top right) → Allow restricted settings.";
        }
    }
    static Intent appInfo(Context c) {
        return new Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.parse("package:" + c.getPackageName()))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
    }

    /** Accessibility settings scrolled to Ferry's switch, highlighted (the per-app page is for system apps only). */
    static Intent accessibilityPage(Context c) {
        String key = new android.content.ComponentName(c, FerryInput.class).flattenToString();
        Bundle args = new Bundle(); args.putString(":settings:fragment_args_key", key);
        return new Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS)
                .putExtra(":settings:fragment_args_key", key).putExtra(":settings:show_fragment_args", args)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
    }

    // ---------------------------------------------------------------- SMS from the Mac

    /** While the Mac reads messages: any change in Android's message store (a text sent from the phone itself, a picture
     *  message, a deletion) refreshes the Mac's window, not only an incoming text. */
    private android.database.ContentObserver smsObserver;
    void watchMessages() {
        if (smsObserver != null) return;
        smsObserver = new android.database.ContentObserver(main) {
            @Override public void onChange(boolean self) {
                main.removeCallbacks(smsChanged);
                main.postDelayed(smsChanged, 1200);          // one refresh per burst (a send writes several rows)
            }
        };
        try { getContentResolver().registerContentObserver(Uri.parse("content://mms-sms/"), true, smsObserver); }
        catch (Exception e) { smsObserver = null; Log.w(TAG, "sms: can't watch the message store: " + e); }
    }
    private final Runnable smsChanged = () -> { if (!linkDown()) send(json("sms_changed")); };

    /** Test: what this phone allows an ordinary app (facts for the ecosystem plan). Reads only; asks for nothing. */
    private void probe() {
        StringBuilder b = new StringBuilder("probe:");
        String[] perms = {"android.permission.REQUEST_COMPANION_RUN_IN_BACKGROUND", "android.permission.REQUEST_COMPANION_USE_DATA_IN_BACKGROUND",
                "android.permission.REQUEST_COMPANION_START_FOREGROUND_SERVICES_FROM_BACKGROUND", "android.permission.REQUEST_COMPANION_PROFILE_COMPUTER",
                "android.permission.REQUEST_COMPANION_PROFILE_WATCH", "android.permission.REQUEST_OBSERVE_COMPANION_DEVICE_PRESENCE",
                "android.permission.REQUEST_COMPANION_SELF_MANAGED", "android.permission.BLUETOOTH_CONNECT", "android.permission.BLUETOOTH_SCAN",
                "android.permission.BLUETOOTH_ADVERTISE", "android.permission.NEARBY_WIFI_DEVICES"};
        for (String p : perms) {
            String lvl;
            try {
                android.content.pm.PermissionInfo pi = getPackageManager().getPermissionInfo(p, 0);
                int base = pi.getProtection(), flags = pi.getProtectionFlags();
                lvl = (base == 0 ? "normal" : base == 1 ? "dangerous" : base == 2 ? "signature" : "base" + base)
                        + ((flags & android.content.pm.PermissionInfo.PROTECTION_FLAG_PRIVILEGED) != 0 ? "|privileged" : "")
                        + ((flags & 0x4000000) != 0 ? "|role" : "") + (flags != 0 ? " (flags 0x" + Integer.toHexString(flags) + ")" : "");
            } catch (Exception e) { lvl = "absent"; }
            b.append(' ').append(p.substring(p.lastIndexOf('.') + 1)).append('=').append(lvl)
             .append(checkSelfPermission(p) == 0 ? ",granted" : "").append(';');
        }
        try {
            android.bluetooth.BluetoothAdapter ba = getSystemService(android.bluetooth.BluetoothManager.class).getAdapter();
            b.append(" bt: on=").append(ba != null && ba.isEnabled()).append(" multiAdv=").append(ba != null && ba.isMultipleAdvertisementSupported())
             .append(" extAdv=").append(ba != null && ba.isLeExtendedAdvertisingSupported()).append(" 2M=").append(ba != null && ba.isLe2MPhySupported())
             .append(" codedPhy=").append(ba != null && ba.isLeCodedPhySupported()).append(';');
        } catch (Throwable t) { b.append(" bt: ").append(t.getClass().getSimpleName()).append(';'); }
        try {
            android.net.wifi.WifiManager w = getSystemService(android.net.wifi.WifiManager.class);
            b.append(" wifi: 5GHz=").append(w.is5GHzBandSupported()).append(" 6GHz=").append(w.is6GHzBandSupported())
             .append(" staAp=").append(w.isStaApConcurrencySupported()).append(" aware=").append(getPackageManager().hasSystemFeature("android.hardware.wifi.aware"))
             .append(" direct=").append(getPackageManager().hasSystemFeature("android.hardware.wifi.direct")).append(';');
        } catch (Throwable t) { b.append(" wifi: ").append(t.getClass().getSimpleName()).append(';'); }
        try {
            android.companion.CompanionDeviceManager cdm = getSystemService(android.companion.CompanionDeviceManager.class);
            b.append(" companion: feature=").append(getPackageManager().hasSystemFeature("android.software.companion_device_setup"))
             .append(" mine=").append(cdm == null ? -1 : cdm.getMyAssociations().size()).append(';');
        } catch (Throwable t) { b.append(" companion: ").append(t.getClass().getSimpleName()).append(';'); }
        b.append(" android=").append(Build.VERSION.SDK_INT).append(" maker=").append(Build.MANUFACTURER);
        FerryInput.log(b.toString());
    }

    /** The SMS manager for the SIM a conversation uses; else the phone's default for texts; else the first SIM. */
    private android.telephony.SmsManager smsFor(int sim) {
        android.telephony.SmsManager base = getSystemService(android.telephony.SmsManager.class);
        android.telephony.SubscriptionManager subs = getSystemService(android.telephony.SubscriptionManager.class);
        java.util.List<android.telephony.SubscriptionInfo> active = null;
        if (checkSelfPermission(android.Manifest.permission.READ_PHONE_STATE) == 0)
            try { active = subs.getActiveSubscriptionInfoList(); } catch (Exception ignored) { }
        boolean known = sim >= 0 && (active == null || active.stream().anyMatch(i -> i.getSubscriptionId() == sim));
        int pick = known ? sim : android.telephony.SubscriptionManager.getDefaultSmsSubscriptionId();
        if (pick < 0 && active != null && !active.isEmpty()) pick = active.get(0).getSubscriptionId();
        FerryInput.log("sms: sending from SIM " + (pick < 0 ? "default" : pick) + (known ? " (the conversation's)" : sim >= 0 ? " (the conversation's SIM " + sim + " is gone)" : "")
                + (active == null ? ", SIM list not readable" : ", " + active.size() + " SIM(s) active"));
        return pick < 0 ? base : base.createForSubscriptionId(pick);
    }

    private void sendSms(String to, String text, int id, int sim) {
        if (checkSelfPermission(android.Manifest.permission.SEND_SMS) != 0) {
            send(json("sms_result").put2("id", id).put2("ok", false).put2("error", "Allow text messages on your phone (Ferry just asked there), then send again"));
            askPerms(new String[]{android.Manifest.permission.READ_SMS, android.Manifest.permission.RECEIVE_SMS, android.Manifest.permission.SEND_SMS}, "Allow text messages so the Mac can send them");
            return;
        }
        if (to.trim().isEmpty() || text.isEmpty()) {
            send(json("sms_result").put2("id", id).put2("ok", false).put2("error", "Add a number and a message, then send again"));
            return;
        }
        android.telephony.SmsManager sm = smsFor(sim);
        java.util.ArrayList<String> parts = sm.divideMessage(text);
        String action = "io.github.ferry_mtp.ferry.SMS_SENT." + id;
        final int[] left = {parts.size()};
        final boolean[] failed = {false};
        BroadcastReceiver r = new BroadcastReceiver() {
            @Override public void onReceive(Context c, Intent i) {
                if (getResultCode() != android.app.Activity.RESULT_OK) failed[0] = true;
                if (--left[0] > 0) return;
                unregisterReceiver(this);
                FerryInput.log("sms: " + (failed[0] ? "the carrier did not accept it" : "sent"));
                send(json("sms_result").put2("id", id).put2("ok", !failed[0]).put2("error", failed[0] ? "The carrier did not accept it: check the phone's signal and balance, then send again" : ""));
            }
        };
        registerReceiver(r, new IntentFilter(action), RECEIVER_NOT_EXPORTED);
        java.util.ArrayList<PendingIntent> sent = new java.util.ArrayList<>();
        for (int k = 0; k < parts.size(); k++)
            sent.add(PendingIntent.getBroadcast(this, id * 31 + k, new Intent(action).setPackage(getPackageName()), PendingIntent.FLAG_IMMUTABLE));
        try { sm.sendMultipartTextMessage(to.trim(), null, parts, sent, null); Log.i(TAG, "sms: sending " + parts.size() + " part(s)"); }
        catch (Exception e) {
            unregisterReceiver(r);
            send(json("sms_result").put2("id", id).put2("ok", false).put2("error", "The phone couldn't send it. Send it again from the phone's Messages app"));
            Log.w(TAG, "sms: send failed", e);
        }
    }

    // ---------------------------------------------------------------- outgoing files

    /** Sends a file to the Mac. A send cut off by a link change (cable to Wi-Fi and back) goes again from the start once
     *  a link is back, like the Mac's sends to the phone: up to 4 times, within 2 minutes of each cut. The Mac drops the
     *  half-file when its session ends. */
    private void sendFile(Uri u, boolean clip) { sendFile(u, clip, -1, null, 1, false); }
    private void sendFile(Uri u, boolean clip, long photoId, String share, int shareN) { sendFile(u, clip, photoId, share, shareN, false); }
    /** photoId ≥ 0: a Recent Photos pick from the Mac (a refusal is answered to the Mac, not shown here). share: one
     *  id for the files of one share (shareN of them), so a big share asks the lane question once. */
    private void sendFile(Uri u, boolean clip, long photoId, String share, int shareN, boolean clipText) {
        // A file shared from another app comes with a read grant that can end once the share is handed over, so the
        // name, size and an open handle are taken now and kept for every try; a re-send rewinds the handle instead of
        // opening the file again.
        String name = "file"; long size = -1;
        try (Cursor c = getContentResolver().query(u, new String[]{OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE}, null, null, null)) {
            if (c != null && c.moveToFirst()) { name = c.getString(0); size = c.isNull(1) ? -1 : c.getLong(1); }      // P3.4: no size is unknown, not 0
        } catch (Exception ignored) { }
        if (name == null || name.isEmpty() || ("file".equals(name) && u.getLastPathSegment() != null)) {
            String seg = u.getLastPathSegment();
            if (seg != null && !seg.isEmpty()) name = seg;
        }
        ParcelFileDescriptor pfd = null;
        try { pfd = getContentResolver().openFileDescriptor(u, "r"); } catch (Exception e) { Log.w(TAG, "file to Mac: no file handle, reading as a stream", e); }
        if (size < 0 && pfd != null) size = pfd.getStatSize();     // -1 when it isn't a plain file
        // 12-13: a big file over the cable asks fast lane or cable link (PhoneLane). The question and the pull wait on
        // their own thread, so clipboard files and small sends behind it are not held up; the handle stays open for
        // the cable-link send if it comes to that.
        // The rest of a share whose first file asked goes the same way, even while that one has the cable in file mode.
        boolean sameShare = share != null && !clip && size >= PhoneLane.ASK_MIN_BYTES && laneAskedAt.containsKey(share);
        if (sameShare || PhoneLane.shouldAsk(size, linkKind(), clip, photoId >= 0, FerryInput.usbFilesBlocker(this), transferring())) {
            final ParcelFileDescriptor keep = pfd; final String fname = name; final long fsize = size;
            final String key = share != null ? share : java.util.UUID.randomUUID().toString();
            final String dedupKey = (fname != null && !fname.isEmpty() && fsize > 0) ? (fname + "|" + fsize) : null;
            if (dedupKey != null) {
                long nowMs = SystemClock.elapsedRealtime();
                laneDoneAt.entrySet().removeIf(e -> nowMs - e.getValue() >= 60_000);
                if (laneDoneAt.containsKey(dedupKey)) {
                    FerryInput.log("lane: ignoring duplicate send of " + fname + " (just sent over the fast lane)", true);
                    closeQuietly(keep);
                    return;
                }
                if (laneActive.putIfAbsent(dedupKey, nowMs) != null) {
                    FerryInput.log("lane: ignoring duplicate send of " + fname + " (already in progress)", true);
                    closeQuietly(keep);
                    return;
                }
            }
            laneWorker.execute(() -> {
                boolean done = false;
                try { done = laneSend(u, keep, fname, fsize, key, Math.max(1, shareN)); }
                catch (Exception e) { FerryInput.log("lane: " + e + "; sending over the cable link", true); }
                finally { if (dedupKey != null) laneActive.remove(dedupKey); }
                if (done) { closeQuietly(keep); return; }
                fileSender.execute(() -> { try { sendFileTries(u, keep, fname, fsize, false, -1, false); } finally { closeQuietly(keep); } });
            });
            return;
        }
        try { sendFileTries(u, pfd, name, size, clip, photoId, clipText); }
        finally { if (pfd != null) try { pfd.close(); } catch (Exception ignored) { } }
    }

    private void sendFileTries(Uri u, ParcelFileDescriptor pfd, String name, long size, boolean clip, long photoId) {
        sendFileTries(u, pfd, name, size, clip, photoId, false);
    }

    private void sendFileTries(Uri u, ParcelFileDescriptor pfd, String name, long size, boolean clip, long photoId, boolean clipText) {
        String rid = java.util.UUID.randomUUID().toString();     // P4.4: one resume id for every try of this file
        // In the transfers view from the start, also between tries; a cancel sets it.cancelled (rids change, it doesn't).
        Transfers.Item it = board.start(board.newSendKey(), name, true, size, linkKind(), SystemClock.elapsedRealtime());
        it.rid = rid; it.waiting = true;
        try { sendFileTries(u, pfd, name, size, clip, photoId, rid, it, clipText); }
        finally { board.end(it.key); main.post(MainActivity::refreshTransfersIfVisible); }
    }

    private void sendFileTries(Uri u, ParcelFileDescriptor pfd, String name, long size, boolean clip, long photoId, String rid, Transfers.Item it, boolean clipText) {
        Link cutFrom = null;     // the link a try was cut on: its reader may not have noticed yet, so wait for another
        for (int attempt = 0; attempt < 5; attempt++) {
            if (it.cancelled) return;
            Link l = link;
            long until = SystemClock.elapsedRealtime() + 120_000;
            while ((l == null || l.closed || l == cutFrom) && SystemClock.elapsedRealtime() < until) {
                if (it.cancelled) return;
                it.waiting = true;
                try { Thread.sleep(500); } catch (InterruptedException e) { return; }
                l = link;
            }
            if (it.cancelled) return;
            if (l == null || l.closed || l == cutFrom) {
                FerryInput.log("file to Mac: gave up on " + name + ", the Mac was not " + (attempt > 0 ? "back" : "connected") + " within 2 minutes", true);
                // The person shared it and waited: say so on the phone instead of ending silently.
                event(90, "Not sent: " + name, "Your Mac wasn't connected. Share it again when the Mac is nearby and awake.", null);
                return;
            }
            // P3.4: far apart, files over 20 MB go only over a direct path with the Mac's opt-in on; never the relay.
            int far = FarGuard.file(l.kind(), prefs(this).getBoolean(FarGuard.PREF, false), size);
            if (far != FarGuard.ALLOW) {
                FerryInput.log("file to Mac: not sent, far apart over " + l.kind() + " (" + size + " bytes)", true);
                if (photoId >= 0) send(json("photo_refused").put2("id", photoId).put2("name", name).put2("size", size).put2("why", FarGuard.wireName(far)));
                else if (!clip) { String[] n = FarGuard.fileNote(name, size, far); event(90, n[0], n[1], null); }
                return;
            }
            String cut = sendFileOnce(l, u, pfd, name, size, clip, attempt, rid, it, clipText);
            if (cut == null || it.cancelled) return;
            if (cut.equals(SEND_WHOLE)) {               // the Mac lost its half: the whole file again, as a new send
                FerryInput.log("file to Mac: the Mac couldn't continue " + name + "; sending it whole", true);
                rid = java.util.UUID.randomUUID().toString(); cutFrom = null;
                String again = sendFileOnce(l, u, pfd, name, size, clip, 0, rid, it, clipText);
                if (again == null || it.cancelled) return;
                cutFrom = l; continue;
            }
            cutFrom = l;
            FerryInput.log("file to Mac cut off (connection changed): " + cut + (attempt < 4 ? "; sending it again" : "; gave up after 4 tries"), true);
        }
    }

    /** One try. Returns null when done (or failed for a reason other than the link), else the file's name: the link was cut. */
    private String sendFileOnce(Link l, Uri u, ParcelFileDescriptor pfd, String name, long size, boolean clip, int attempt, String rid, Transfers.Item it, boolean clipText) {
        int id = 1 + new Random().nextInt(0x6EFFFFFF);      // 0x6F000000+ Continuity v2, 0x70000000+ Phone Files (FsServer)
        it.wireId = id; it.rid = rid; it.link = l.kind(); it.waiting = false;
        long t0 = System.nanoTime();
        transferStarted();
        boolean writing = false;     // a failed write means the link is gone, even before its reader notices
        try (InputStream in = openForTry(u, pfd, attempt)) {
            if (clip && size > 20L << 20) { FerryInput.log("clip: copied file too big for the clipboard (" + size + " bytes)"); return null; }
            // P4.4: a re-send continues from what the Mac already has.
            long from = 0;
            if (attempt > 0 && !clip && size > 0) {
                long have = askHave(l, rid);
                if (it.cancelled) return null;
                if (have > 0 && have <= size && skip(in, have)) { from = have; FerryInput.log("file to Mac: resuming " + name + " at " + have + " of " + size + " bytes", true); }
                else if (have > 0) { FerryInput.log("file to Mac: can't skip ahead in " + name + "; sending it whole", true); return sendFileOnce(l, u, pfd, name, size, clip, 0, java.util.UUID.randomUUID().toString(), it, clipText); }
            }
            if (it.cancelled) return null;
            board.restart(it, from, SystemClock.elapsedRealtime());
            JSONX offer = json("file").put2("id", id).put2("name", name).put2("size", size).put2("clip", clip).put2("rid", rid).put2("from", from);
            if (clipText) offer.put2("clipText", true);
            writing = true; l.send(offer); writing = false;
            byte[] buf = new byte[256 * 1024];
            int n; long sent = from;
            progress(id, it.key, name, from, size, true);
            badRids.remove(rid);
            while ((n = readFull(in, buf)) > 0) {
                if (it.cancelled) { FerryInput.log("file to Mac cancelled: " + name + " at " + sent + " of " + size + " bytes", true); return null; }
                if (l.closed) return name;
                if (badRids.remove(rid) != null) return SEND_WHOLE;
                writing = true; l.sendChunk(id, buf, n); writing = false; sent += n;
                board.progress(it, sent, SystemClock.elapsedRealtime()); progress(id, it.key, name, sent, size, true);
            }
            if (it.cancelled) { FerryInput.log("file to Mac cancelled: " + name + " before its end", true); return null; }
            if (l.closed) return name;
            if (badRids.remove(rid) != null) return SEND_WHOLE;
            writing = true; l.send(json("file_end").put2("id", id)); writing = false;
            if (!clip) { sentRecently.put(rid, name); main.postDelayed(() -> sentRecently.remove(rid), 600_000); }
            else if (!clipText) clipState.setConfirmedFile(u.toString());
            double s = (System.nanoTime() - t0) / 1e9;
            Log.i(TAG, String.format("file sent: %s %.1f MB in %.2f s (%.1f MB/s)", name, size / 1e6, s, size / 1e6 / s));
            return null;
        } catch (Exception e) {
            if (writing || l.closed || link != l) return name;
            FerryInput.log("file to Mac failed: " + name + ": " + e, true); return null;
        }
        finally { cancelProgress(id); transferEnded(); }
    }

    /** Every file to the Mac goes through the one sender, in turn. Cancel all also skips the ones still waiting their turn. */
    private void queueSend(Uri u, boolean clip, long photoId) { queueSend(u, clip, photoId, null, 1, false); }
    private void queueSend(Uri u, boolean clip, long photoId, String share, int shareN) { queueSend(u, clip, photoId, share, shareN, false); }
    private void queueSend(Uri u, boolean clip, long photoId, String share, int shareN, boolean clipText) {
        int epoch = sendEpoch;
        fileSender.execute(() -> {
            if (epoch != sendEpoch) { FerryInput.log("file to Mac: cancelled before it started", true); return; }
            sendFile(u, clip, photoId, share, shareN, clipText);
        });
    }

    private static void closeQuietly(ParcelFileDescriptor p) { if (p != null) try { p.close(); } catch (Exception ignored) { } }

    // ---------------------------------------------------------------- 12-13 big sends over the cable (PhoneLane)

    static final String ACTION_LANE = "io.github.ferry_mtp.ferry.LANE";
    /** Big sends wait for their question and pull here, one after another (one fast lane at a time on the Mac), off
     *  the file sender so the small sends behind them go on. */
    private final ExecutorService laneWorker = Executors.newSingleThreadExecutor();
    private final Object laneLock = new Object();
    private org.json.JSONObject laneA;                               // the Mac's last lane_a
    /** Per share: the person's answer (kept 60 s for the rest of that share), or null while the question is up. */
    private final Map<String, Boolean> laneAnswers = new java.util.concurrent.ConcurrentHashMap<>();
    private final Map<String, Long> laneAskedAt = new java.util.concurrent.ConcurrentHashMap<>();
    /** Pull id → the Mac's last lane_done state, and when it came. */
    private final Map<String, String> laneStates = new java.util.concurrent.ConcurrentHashMap<>();
    private final Map<String, Long> laneHeard = new java.util.concurrent.ConcurrentHashMap<>();
    /** Dedup active and just-completed fast-lane sends by "name|size" (prevents duplicate share intents from re-sending). */
    private final Map<String, Long> laneActive = new java.util.concurrent.ConcurrentHashMap<>();
    private final Map<String, Long> laneDoneAt = new java.util.concurrent.ConcurrentHashMap<>();
    /** Test (Mac's test_lane): the answer for ferrytest- files, "fast" or "slow"; null asks the person. */
    static volatile String testLaneAnswer;

    /** Asks the Mac whether the fast lane is free now. Null: no answer in 3 s (a Mac from before 12-13). */
    private org.json.JSONObject laneQuery() throws InterruptedException {
        synchronized (laneLock) {
            laneA = null;
            send(json("lane_q").put2("ip", wifiIp()).put2("auto", FerryInput.canTapUsbFiles()));
            long until = SystemClock.elapsedRealtime() + 3000;
            while (laneA == null && SystemClock.elapsedRealtime() < until) laneLock.wait(Math.max(1, until - SystemClock.elapsedRealtime()));
            return laneA;
        }
    }

    /** True when the file reached the Mac over the fast lane (or the person cancelled it on the Mac); false: send it
     *  over the cable link. */
    private boolean laneSend(Uri u, ParcelFileDescriptor pfd, String name, long size, String share, int shareN) throws Exception {
        // A later file of a share: the cable link comes back after the last pull (a few seconds).
        for (long until = SystemClock.elapsedRealtime() + 90_000; laneAskedAt.containsKey(share) && !"usb".equals(linkKind())
                && SystemClock.elapsedRealtime() < until; ) Thread.sleep(500);
        if (!"usb".equals(linkKind())) { FerryInput.log("lane: no cable link now; " + name + " goes the usual way", true); return false; }
        org.json.JSONObject a = laneQuery();
        if (a == null) { FerryInput.log("lane: the Mac didn't answer (an older Ferry); " + name + " goes over the cable link", true); return false; }
        if (!a.optBoolean("ok")) { FerryInput.log("lane: the fast lane isn't free on the Mac; " + name + " goes over the cable link", true); return false; }
        boolean same = a.optBoolean("same");
        if (!laneAsk(share, shareN, name, size, same)) { FerryInput.log("lane: cable link for " + name, true); return false; }
        if (!"usb".equals(linkKind())) { FerryInput.log("lane: the cable link ended while asking; " + name + " goes the usual way", true); return false; }
        String path = mtpPathFor(u, name);
        Uri copy = null;
        if (path == null) {
            copy = copyForLane(pfd, u, name, size);
            if (copy == null) return false;
            path = "/" + PhoneLane.COPY_DIR + displayName(copy, name);
            FerryInput.log("lane: " + name + " isn't in the phone's file mode as it is; copied to " + path, true);
        }
        try { return lanePull(path, name, size, same); }
        finally { if (copy != null) try { getContentResolver().delete(copy, null, null); } catch (Exception ignored) { } }
    }

    /** The question, once per share: LaneAskActivity where Ferry may open a screen, else a notification with both
     *  answers. No answer in 2 minutes, or the notification swiped away: the cable link (everything keeps working). */
    private boolean laneAsk(String share, int shareN, String name, long size, boolean same) throws InterruptedException {
        String t = testLaneAnswer;
        if (t != null && name.startsWith("ferrytest-")) { FerryInput.log("lane: test answer " + t + " for " + name, true); return "fast".equals(t); }
        boolean show;
        synchronized (laneLock) {
            Long at = laneAskedAt.get(share);
            show = at == null || SystemClock.elapsedRealtime() - at > 180_000;
            if (show) { laneAskedAt.put(share, SystemClock.elapsedRealtime()); laneAnswers.remove(share); }
        }
        if (show) {
            String[] q = PhoneLane.question(size, 1, prefs(this).getString("macName", "your Mac"), same);
            String text = q[1] + (shareN > 1 ? "\n\nThe same goes for the other " + (shareN - 1) + " file" + (shareN > 2 ? "s" : "") + " you shared." : "");
            FerryInput.log("lane: asking the person: " + name + " (" + size + " bytes), Wi-Fi in common " + same, true);
            Intent ask = new Intent(this, LaneAskActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    .putExtra("key", share).putExtra("title", q[0]).putExtra("text", text);
            if (!openFromBackground(ask, 0)) laneNotify(share, q[0], text);
        }
        long until = SystemClock.elapsedRealtime() + 120_000;
        synchronized (laneLock) {
            while (!laneAnswers.containsKey(share) && SystemClock.elapsedRealtime() < until) laneLock.wait(Math.max(1, until - SystemClock.elapsedRealtime()));
        }
        Boolean ans = laneAnswers.get(share);
        if (ans == null) { FerryInput.log("lane: no answer in 2 minutes; the cable link", true); laneAnswered(share, false); return false; }
        return ans;
    }

    private void laneNotify(String key, String title, String text) {
        int id = 0x1A00 + (key.hashCode() & 0xFF);
        java.util.function.BiFunction<Integer, Boolean, PendingIntent> answer = (rc, fast) -> PendingIntent.getService(this, rc,
                new Intent(this, LinkService.class).setAction(ACTION_LANE).putExtra("key", key).putExtra("fast", fast)
                        .setData(Uri.parse("ferry-lane:" + key + "/" + fast)), PendingIntent.FLAG_IMMUTABLE);
        PendingIntent open = PendingIntent.getActivity(this, id, new Intent(this, LaneAskActivity.class)
                .putExtra("key", key).putExtra("title", title).putExtra("text", text), PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
        getSystemService(NotificationManager.class).notify(id, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.stat_sys_upload).setContentTitle(title).setStyle(new Notification.BigTextStyle().bigText(text))
                .setContentText(text).setContentIntent(open).setDeleteIntent(answer.apply(id + 2, false)).setAutoCancel(true).setTimeoutAfter(120_000)
                .addAction(new Notification.Action.Builder(null, PhoneLane.FAST, answer.apply(id, true)).build())
                .addAction(new Notification.Action.Builder(null, PhoneLane.LINK, answer.apply(id + 1, false)).build()).build());
    }

    /** The person answered (the first answer counts; a late swipe of the notification changes nothing). */
    void laneAnswered(String key, boolean fast) {
        if (key == null) return;
        synchronized (laneLock) {
            if (laneAnswers.containsKey(key)) return;
            laneAnswers.put(key, fast);
            laneLock.notifyAll();
        }
        getSystemService(NotificationManager.class).cancel(0x1A00 + (key.hashCode() & 0xFF));
        FerryInput.log("lane: the person chose " + (fast ? "the fast lane" : "the cable link"), true);
        main.postDelayed(() -> { laneAnswers.remove(key); laneAskedAt.remove(key); }, 600_000);
    }

    /** Where the Mac finds the file in the phone's file mode, or null (then it is copied to Download/Ferry first). */
    private String mtpPathFor(Uri u, String name) {
        Uri m = u;
        String docId = null;
        try {
            if (android.provider.DocumentsContract.isDocumentUri(this, u)) {
                docId = "com.android.externalstorage.documents".equals(u.getAuthority()) ? android.provider.DocumentsContract.getDocumentId(u) : null;
                if ("com.android.providers.media.documents".equals(u.getAuthority())) m = MediaStore.getMediaUri(this, u);
            }
        } catch (Exception ignored) { }
        String rel = null, vol = null, disp = name;
        if (m != null && MediaStore.AUTHORITY.equals(m.getAuthority())) {
            try (Cursor c = getContentResolver().query(m, new String[]{MediaStore.MediaColumns.RELATIVE_PATH, MediaStore.MediaColumns.VOLUME_NAME,
                    MediaStore.MediaColumns.DISPLAY_NAME}, null, null, null)) {
                if (c != null && c.moveToFirst()) { rel = c.getString(0); vol = c.getString(1); if (c.getString(2) != null) disp = c.getString(2); }
            } catch (Exception ignored) { }
        }
        return PhoneLane.mtpPath(vol, rel, disp, docId);
    }

    /** Copies the file into Download/Ferry (MediaStore picks a free name), or null if there's no room or it fails. */
    private Uri copyForLane(ParcelFileDescriptor pfd, Uri u, String name, long size) {
        if (android.os.Environment.getExternalStorageDirectory().getUsableSpace() < size + 500_000_000L) {
            FerryInput.log("lane: not enough free space to stage " + name + " for the fast lane", true); return null;
        }
        android.content.ContentValues v = new android.content.ContentValues();
        v.put(MediaStore.MediaColumns.DISPLAY_NAME, name);
        v.put(MediaStore.MediaColumns.RELATIVE_PATH, PhoneLane.COPY_DIR);
        v.put(MediaStore.MediaColumns.IS_PENDING, 1);
        Uri out = null;
        NotificationManager nm = getSystemService(NotificationManager.class);
        int stageNotifId = 0x1A00 + 0x100;
        long lastNote = 0;
        int lastPct = -1;
        try {
            out = getContentResolver().insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, v);
            if (out == null) return null;
            if (nm != null) {
                nm.notify("ferry-xfer", stageNotifId, new Notification.Builder(this, CH_XFER)
                        .setSmallIcon(android.R.drawable.stat_sys_upload)
                        .setContentTitle("Preparing for fast lane")
                        .setContentText(name)
                        .setProgress(100, 0, size <= 0).setOngoing(true).setOnlyAlertOnce(true).build());
            }
            try (InputStream in = openForTry(u, pfd, 0); java.io.OutputStream o = getContentResolver().openOutputStream(out)) {
                byte[] b = new byte[1 << 20]; int n; long copied = 0;
                while ((n = in.read(b)) > 0) {
                    o.write(b, 0, n);
                    copied += n;
                    long nowMs = SystemClock.uptimeMillis();
                    int pct = size > 0 ? (int) Math.min(100, copied * 100 / size) : 0;
                    if (nm != null && nowMs - lastNote >= 750 && pct != lastPct) {
                        lastNote = nowMs; lastPct = pct;
                        nm.notify("ferry-xfer", stageNotifId, new Notification.Builder(this, CH_XFER)
                                .setSmallIcon(android.R.drawable.stat_sys_upload)
                                .setContentTitle("Preparing for fast lane (" + pct + "%)")
                                .setContentText(name + (size > 0 ? String.format(java.util.Locale.ROOT, " · %.1f of %.1f GB", copied / 1e9, size / 1e9) : ""))
                                .setProgress(100, pct, size <= 0).setOngoing(true).setOnlyAlertOnce(true).build());
                    }
                }
            }
            v.clear(); v.put(MediaStore.MediaColumns.IS_PENDING, 0);
            getContentResolver().update(out, v, null, null);
            return out;
        } catch (Exception e) {
            FerryInput.log("lane: couldn't stage " + name + ": " + e, true);
            if (out != null) try { getContentResolver().delete(out, null, null); } catch (Exception ignored) { }
            return null;
        } finally {
            if (nm != null) nm.cancel("ferry-xfer", stageNotifId);
        }
    }

    private String displayName(Uri u, String fallback) {
        try (Cursor c = getContentResolver().query(u, new String[]{MediaStore.MediaColumns.DISPLAY_NAME}, null, null, null)) {
            if (c != null && c.moveToFirst() && c.getString(0) != null) return c.getString(0);
        } catch (Exception ignored) { }
        return fallback;
    }

    /** Asks the Mac to pull it and waits for how it went. The link leaves the cable meanwhile (file mode) and may be
     *  down altogether (no Wi-Fi in common), so the phone asks again (lane_poll) whenever a link is up. */
    private boolean lanePull(String path, String name, long size, boolean same) throws InterruptedException {
        String id = java.util.UUID.randomUUID().toString();
        long t0 = SystemClock.elapsedRealtime(), lastPoll = 0;
        laneSwitchUntil = t0 + 30_000;
        laneHeard.put(id, t0);
        send(json("lane_pull").put2("id", id).put2("path", path).put2("name", name).put2("size", size).put2("same", same));
        FerryInput.log("lane: asked the Mac to pull " + path, true);
        try {
            while (true) {
                Boolean end = PhoneLane.finished(laneStates.getOrDefault(id, "running"));
                String st = laneStates.get(id);
                if (st != null && end != null) {
                    if ("ok".equals(st)) {
                        if (name != null && !name.isEmpty() && size > 0) laneDoneAt.put(name + "|" + size, SystemClock.elapsedRealtime());
                        FerryInput.log(String.format(java.util.Locale.ROOT, "file sent: %s %.1f MB over the fast lane in %.0f s", name, size / 1e6,
                                (SystemClock.elapsedRealtime() - t0) / 1e3), true);
                        event(91, "Sent to " + prefs(this).getString("macName", "your Mac"), name + " went over the fast lane", null);
                    } else if (end) FerryInput.log("lane: " + name + " was cancelled on the Mac", true);
                    else FerryInput.log("lane: the Mac couldn't pull " + name + " (" + st + "); sending it over the cable link", true);
                    return end;
                }
                long now = SystemClock.elapsedRealtime();
                Link l = link;
                boolean up = l != null && !l.closed;
                // Silent while a link is up for a minute (the Mac quit?), or far past any copy's time: the cable link.
                if ((up && now - laneHeard.get(id) > 60_000 && now - t0 > 30_000) || now - t0 > Math.max(30 * 60_000L, PhoneLane.waitMs(size))) {
                    FerryInput.log("lane: no word from the Mac about " + name + "; sending it over the cable link", true);
                    return false;
                }
                if (up && now - lastPoll > 5000) { lastPoll = now; send(json("lane_poll").put2("id", id)); }
                synchronized (laneLock) { laneLock.wait(1000); }
            }
        } finally { laneSwitchUntil = 0; laneStates.remove(id); laneHeard.remove(id); }
    }

    // ---------------------------------------------------------------- cancel (file_cancel; Transfers has the rules)

    /** The transfers view's or the notification's Cancel: this transfer stops here and on the Mac. */
    void cancelTransfer(String key) {
        xferCtl.execute(() -> {
            Transfers.Item it = board.get(key);
            if (it == null) return;              // already finished
            stopLocally(it, "on this phone");
            JSONX m = json("file_cancel").put2("dir", it.toMac ? Transfers.TO_MAC : Transfers.TO_PHONE);
            if (it.wireId != 0) m.put2("id", it.wireId);
            if (it.rid != null) m.put2("rid", it.rid);
            send(m);
        });
    }

    /** Cancel all: everything here (queued files too) and everything on the Mac. */
    void cancelAllTransfers() {
        xferCtl.execute(() -> { cancelEverything("on this phone"); send(json("file_cancel").put2("all", true)); });
    }

    /** Stops every transfer here, without telling the Mac (the caller does, or the Mac asked). */
    private void cancelEverything(String why) {
        sendEpoch++;
        long now = SystemClock.elapsedRealtime();
        for (Transfers.Item it : board.list()) stopLocally(it, why);
        synchronized (inLock) { for (Integer id : new java.util.ArrayList<>(incoming.keySet())) cancelIncoming(id, why); }    // clipboard files too
        java.util.List<Partial> kept;
        synchronized (this) { kept = new java.util.ArrayList<>(partials.values()); for (String r : partials.keySet()) board.bury(r, now); partials.clear(); }
        for (Partial p : kept) try { getContentResolver().delete(p.uri, null, null); } catch (Exception ignored) { }
        FerryInput.log("files: every transfer cancelled " + why, true);
    }

    /** The Mac cancelled one transfer: the same here, never answered. One that matches nothing is ignored. */
    private void peerCancelled(String dir, long id, String rid) {
        int hit = 0;
        for (Transfers.Item it : board.matching(dir, id, rid)) { stopLocally(it, "on the Mac"); hit++; }
        synchronized (inLock) {                 // receives not on the list (clipboard files)
            for (Integer fid : new java.util.ArrayList<>(incoming.keySet()))
                if (Transfers.matches(dir, id, rid, false, fid, incomingRid.get(fid)) && cancelIncoming(fid, "on the Mac")) hit++;
        }
        if (!Transfers.TO_MAC.equals(dir) && rid != null && !rid.isEmpty()) {   // a half file kept for a resume that must not come
            Partial p; synchronized (this) { p = partials.remove(rid); }
            if (p != null) { board.bury(rid, SystemClock.elapsedRealtime()); try { getContentResolver().delete(p.uri, null, null); } catch (Exception ignored) { } hit++; }
        }
        FerryInput.log(hit > 0 ? "files: the Mac cancelled " + hit + " transfer(s)" : "files: the Mac cancelled a transfer that already ended; ignored", true);
    }

    /** One transfer stops for good here: a send ends at its next chunk (no file_end, no re-send), a receive is deleted. */
    private void stopLocally(Transfers.Item it, String why) {
        it.cancelled = true;
        board.bury(it.rid, SystemClock.elapsedRealtime());
        board.end(it.key);
        if (it.toMac) { if (it.wireId != 0) cancelProgress(it.wireId); FerryInput.log("file to Mac cancelled " + why + ": " + it.name, true); }
        else cancelIncoming(it.wireId, why);
        main.post(MainActivity::refreshTransfersIfVisible);
    }

    /** One file from the Mac that stops for good: its pending download is deleted and no resume is kept. */
    private boolean cancelIncoming(int id, String why) {
        synchronized (inLock) {
            OutputStream o = incoming.remove(id);
            if (o == null) return false;
            java.io.File clip = incomingClip.remove(id);
            incomingClipText.remove(id);
            String info = incomingNames.remove(id), rid = incomingRid.remove(id);
            incomingSize.remove(id);
            board.end("r:" + id);
            try { o.close(); } catch (Exception ignored) { }
            if (clip != null) { clip.delete(); FerryInput.log("clip: file from the Mac cancelled " + why); return true; }
            String name = info == null ? "file" : info.split("\n", 2)[1];
            if (info != null) try { getContentResolver().delete(Uri.parse(info.split("\n", 2)[0]), null, null); } catch (Exception ignored) { }
            if (rid != null) {
                board.bury(rid, SystemClock.elapsedRealtime());
                Partial p; synchronized (this) { p = partials.remove(rid); }
                if (p != null) try { getContentResolver().delete(p.uri, null, null); } catch (Exception ignored) { }
            }
            cancelProgress(id);
            transferEnded();
            FerryInput.log("files: " + name + " from the Mac cancelled " + why + "; its half file removed", true);
            return true;
        }
    }

    /** The file from its start: a copy of the kept handle rewound (it shares the handle's position), else opened again. */
    private InputStream openForTry(Uri u, ParcelFileDescriptor pfd, int attempt) throws Exception {
        if (pfd != null) {
            ParcelFileDescriptor d = pfd.dup();
            ParcelFileDescriptor.AutoCloseInputStream in = new ParcelFileDescriptor.AutoCloseInputStream(d);
            try { in.getChannel().position(0); if (attempt > 0) FerryInput.log("file to Mac: re-sending from the kept handle", true); return in; }
            catch (Exception e) { in.close(); if (attempt > 0) FerryInput.log("file to Mac: the handle can't rewind; opening the file again", true); }
        }
        return getContentResolver().openInputStream(u);
    }

    /** Moves `in` forward by n bytes (the kept handle's channel when it has one). */
    private static boolean skip(InputStream in, long n) {
        try {
            if (in instanceof java.io.FileInputStream) { ((java.io.FileInputStream) in).getChannel().position(n); return true; }
            long left = n;
            while (left > 0) { long k = in.skip(left); if (k <= 0) return false; left -= k; }
            return true;
        } catch (Exception e) { return false; }
    }

    private static int readFull(InputStream in, byte[] b) throws Exception {
        int o = 0, n;
        while (o < b.length && (n = in.read(b, o, b.length - o)) > 0) o += n;
        return o;
    }

    // ---------------------------------------------------------------- ring, battery

    /** Ring my Mac: goes over the link, or Bluetooth when there is none (finding a Mac). */
    void ringMac(boolean on) {
        try { send(json(on ? "mac_ring" : "mac_ring_stop")); } catch (Exception ignored) { }
        macRinging = on;
    }

    /** Play/pause, next or previous on the Mac; needs the link (Bluetooth doesn't carry it). */
    boolean macMedia(String cmd) {
        if (!MacSide.mediaCmdOk(cmd) || !linkUp()) return false;
        try { send(json("mac_media").put2("cmd", cmd)); } catch (Exception e) { return false; }
        return true;
    }

    private void toast(String s) { android.widget.Toast.makeText(this, s, android.widget.Toast.LENGTH_LONG).show(); }

    private void ring() {
        stopRing();
        AudioManager am = getSystemService(AudioManager.class);
        if (savedAlarmVolume < 0) savedAlarmVolume = am.getStreamVolume(AudioManager.STREAM_ALARM);
        am.setStreamVolume(AudioManager.STREAM_ALARM, am.getStreamMaxVolume(AudioManager.STREAM_ALARM), 0);
        ringer = new MediaPlayer();
        try {
            ringer.setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build());
            ringer.setDataSource(this, RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM));
            ringer.setLooping(true);
            ringer.prepare();
            ringer.start();
        } catch (Exception e) {
            Log.w(TAG, "ring failed", e);
            ringer.release(); ringer = null;
            am.setStreamVolume(AudioManager.STREAM_ALARM, savedAlarmVolume, 0); savedAlarmVolume = -1;
            try { send(json("ring_state").put2("on", false).put2("failed", true)); } catch (Exception ignored) { }
            return;
        }
        PendingIntent stop = PendingIntent.getService(this, 2, new Intent(this, LinkService.class).setAction(ACTION_STOP_RING), PendingIntent.FLAG_IMMUTABLE);
        // Its own group (never bundled with file notifications); tap, Stop or swipe away all stop it.
        getSystemService(NotificationManager.class).notify(RING_NOTIF, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.ic_lock_idle_alarm).setContentTitle("Ringing from your Mac").setContentText("Tap to stop")
                .setCategory(Notification.CATEGORY_ALARM).setGroup("ring").setContentIntent(stop).setDeleteIntent(stop)
                .addAction(new Notification.Action.Builder(null, "Stop", stop).build()).setAutoCancel(true).build());
        main.removeCallbacks(stopRingRunnable);
        main.postDelayed(stopRingRunnable, 20_000);
        Log.i(TAG, "ringing");
        try { send(json("ring_state").put2("on", true)); } catch (Exception ignored) { }
    }

    private final Runnable stopRingRunnable = this::stopRing;
    private static final int RING_NOTIF = 102;

    private void stopRing() {
        if (ringer != null) {
            try { ringer.stop(); } catch (Exception ignored) { }
            ringer.release(); ringer = null; Log.i(TAG, "ring stopped");
            try { send(json("ring_state").put2("on", false)); } catch (Exception ignored) { }
        }
        if (savedAlarmVolume >= 0) {
            getSystemService(AudioManager.class).setStreamVolume(AudioManager.STREAM_ALARM, savedAlarmVolume, 0);
            savedAlarmVolume = -1;
        }
        getSystemService(NotificationManager.class).cancel(RING_NOTIF);
    }

    private int lastLevel = -1; private boolean lastCharging;
    private final BroadcastReceiver battery = new BroadcastReceiver() {
        @Override public void onReceive(Context c, Intent i) { sendBattery(i); }
    };

    private void sendBattery(Intent i) {
        if (i == null) return;
        // USB power from a computer also means "plugged into a Mac" (some phones don't let apps see USB_STATE).
        setUsbPlugged(usbStateOn || i.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) == BatteryManager.BATTERY_PLUGGED_USB);
        int level = Math.round(100f * i.getIntExtra(BatteryManager.EXTRA_LEVEL, 0) / Math.max(1, i.getIntExtra(BatteryManager.EXTRA_SCALE, 100)));
        boolean charging = i.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0;
        if (level == lastLevel && charging == lastCharging && link != null) return;
        lastLevel = level; lastCharging = charging;
        sendBatteryNow(level, charging);
    }

    /** One battery line with the precise charge (µAh) and current (µA) when the phone reports them (public API, no
     *  permission). Phones that don't fill them return Integer.MIN_VALUE or 0: the fields are left out and the Mac says
     *  "whole percent only". Used for the idle battery hour (MASTER-PLAN P0.3). */
    private void sendBatteryNow(int level, boolean charging) {
        JSONX m = json("battery").put2("level", level).put2("charging", charging);
        try {
            BatteryManager bm = getSystemService(BatteryManager.class);
            int uah = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CHARGE_COUNTER);
            int ua = bm.getIntProperty(BatteryManager.BATTERY_PROPERTY_CURRENT_NOW);
            if (uah > 0 && uah != Integer.MIN_VALUE) m.put2("uah", uah);
            if (ua != 0 && ua != Integer.MIN_VALUE) m.put2("ua", ua);
        } catch (Exception ignored) { }
        send(m);
    }

    // ---------------------------------------------------------------- helpers

    private String phoneId() { return phoneIdOf(this); }
    static String phoneIdOf(Context c) {
        SharedPreferences p = prefs(c);
        String id = p.getString("phoneId", null);
        if (id == null) { id = UUID.randomUUID().toString(); p.edit().putString("phoneId", id).apply(); }
        return id;
    }

    private void setStatus(String s) {
        boolean same = s.equals(status);
        status = s;
        if (same) return;               // redrawing an unchanged notification makes it jump and blink in the shade
        statusRedraws++;
        Log.i(TAG, "status: " + s);
        getSystemService(NotificationManager.class).notify(1, ongoing(s));
        main.post(MainActivity::refreshIfVisible);
    }

    void onBleClipAck(JSONObject m) {
        if (m.optBoolean("clipFile")) return;
        clipState.onConfirm(m.optLong("seq", 0), m.optInt("n", -1), m.optBoolean("ok", true), true);
    }

    void refreshOngoing() {
        getSystemService(NotificationManager.class).notify(1, ongoing(status));
    }

    private Notification ongoing(String text) {
        Notification.Builder b = new Notification.Builder(this, CH_LINK)
                .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
                .setContentTitle(linked() ? "Ferry" : "Ferry · not connected").setContentText(text).setOngoing(true)
                .setStyle(new Notification.BigTextStyle().bigText(text))
                .setShowWhen(false).setOnlyAlertOnce(true)
                .setContentIntent(PendingIntent.getActivity(this, 0, new Intent(this, MainActivity.class), PendingIntent.FLAG_IMMUTABLE));
        // Auto-clipboard is autonomous whenever FerryInput is running; only surface a one-tap resume action when Android turned it off or paused it (even over BLE).
        if (isPaired(this) && !FerryInput.on()) {
            b.addAction(new Notification.Action.Builder(null,
                    FerryInput.pausedForPayment(this) ? "Resume auto clipboard" : "Enable auto clipboard",
                    PendingIntent.getActivity(this, 1, accessibilityPage(this), PendingIntent.FLAG_IMMUTABLE)).build());
        }
        return b.build();
    }

    private final java.util.Map<Integer, Long> progressShown = new java.util.concurrent.ConcurrentHashMap<>();

    private final java.util.Map<Integer, Integer> progressPct = new java.util.concurrent.ConcurrentHashMap<>();

    /** A quiet progress bar in the shade while a file moves either way: at most one redraw a second, and only when
     *  the percentage moved (each redraw costs System UI real CPU, which slows the phone and the transfer). */
    private void progress(int id, String key, String name, long done, long size, boolean toMac) {
        long now = android.os.SystemClock.uptimeMillis();
        Long last = progressShown.get(id);
        int pct = size > 0 ? (int) Math.min(100, done * 100 / size) : 0;
        Integer lastPct = progressPct.get(id);
        if (last != null && done < size && (now - last < 1000 || (lastPct != null && lastPct == pct))) return;
        progressShown.put(id, now); progressPct.put(id, pct);
        String mac = prefs(this).getString("macName", "Mac");
        // Tapping it opens Ferry on its transfers list; Cancel stops this transfer on both devices.
        Intent show = new Intent(this, MainActivity.class).setAction(ACTION_SHOW_XFERS)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_SINGLE_TOP);
        Intent stop = new Intent(this, LinkService.class).setAction(ACTION_CANCEL_XFER)
                .setData(Uri.parse("ferry-transfer:" + key)).putExtra("key", key);   // one action per transfer, never mixed up
        getSystemService(NotificationManager.class).notify("ferry-xfer", id, new Notification.Builder(this, CH_XFER)
                .setSmallIcon(toMac ? android.R.drawable.stat_sys_upload : android.R.drawable.stat_sys_download)
                .setContentTitle((toMac ? "Sending to " : "Receiving from ") + mac)
                .setContentText(name + (size > 0 ? String.format(java.util.Locale.ROOT, " · %.1f of %.1f MB", done / 1e6, size / 1e6) : ""))
                .setContentIntent(PendingIntent.getActivity(this, 3, show, PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT))
                .addAction(new Notification.Action.Builder(null, "Cancel",
                        PendingIntent.getService(this, 4, stop, PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT)).build())
                .setProgress(100, pct, size <= 0).setOngoing(true).setOnlyAlertOnce(true).build());
    }

    private void cancelProgress(int id) {
        progressPct.remove(id);
        if (progressShown.remove(id) != null) getSystemService(NotificationManager.class).cancel("ferry-xfer", id);
    }

    private void event(int id, String title, String text, PendingIntent tap) {
        getSystemService(NotificationManager.class).notify(100 + id, new Notification.Builder(this, CH_EVENTS)
                .setSmallIcon(android.R.drawable.stat_sys_download_done).setContentTitle(title).setContentText(text)
                .setContentIntent(tap).setAutoCancel(true).build());
    }

    static JSONX json(String t) { return new JSONX().put2("t", t); }

    /** JSONObject with a non-throwing, chainable put. */
    static final class JSONX extends JSONObject {
        JSONX put2(String k, Object v) { try { put(k, v); } catch (Exception ignored) { } return this; }
    }
}
