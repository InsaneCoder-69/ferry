package io.github.ferry_mtp.ferry;

import android.accessibilityservice.AccessibilityService;
import android.accessibilityservice.GestureDescription;
import android.graphics.Path;
import android.graphics.Point;
import android.hardware.display.DisplayManager;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Log;
import android.view.Display;
import android.view.accessibility.AccessibilityEvent;
import android.view.accessibility.AccessibilityNodeInfo;
import android.view.accessibility.AccessibilityWindowInfo;
import android.content.Intent;
import java.util.List;

/**
 * Control from the Mac with no cable and no USB debugging: the Mac's touches, keys and text arrive over the link and
 * are replayed here as real gestures. One finger is streamed live (a stroke continued segment by segment), so drags,
 * scrolls and flings keep the speed of the Mac's finger. Presses Start on Ferry's own screen-share prompt only when the person turned that on (MirrorConsent).
 */
public class FerryInput extends AccessibilityService {
    static final String TAG = LinkService.TAG;
    static volatile FerryInput instance;
    /** Set just before Ferry itself asks for screen sharing; the prompt is accepted only inside this window. */
    static volatile long expectConsentUntil;
    /** Set when the Mac asked for the hotspot; Settings was opened and the switch gets turned on. */
    static volatile long expectHotspotUntil;
    static volatile long expectUsbFilesUntil;
    /** Set when Android asks to confirm a Ferry update the Mac sent. */
    static volatile long expectInstallUntil;
    static volatile long expectWifiSaveUntil;
    private static volatile String wifiSaveSsid = "";
    /** Wi-Fi share: press Save on Android's "Save network?" screen, only when it names the network the Mac sent. */
    static void expectWifiSave(String ssid) {
        wifiSaveSsid = ssid; expectWifiSaveUntil = SystemClock.uptimeMillis() + 30_000;
        FerryInput f = instance; if (f != null) f.h.postDelayed(f.wifiSave, 800);
    }
    private final Runnable wifiSave = this::pressWifiSave;
    /** Only the system screen that shows "Add this network?" (whatever app the phone maker uses for it) gets the tap. */
    private boolean wifiSettingsPackage(String pkg) {
        if (pkg.equals("com.android.settings")) return true;
        try {
            android.content.pm.ResolveInfo r = getPackageManager().resolveActivity(new Intent("android.settings.WIFI_ADD_NETWORKS"), 0);
            return r != null && r.activityInfo != null && pkg.equals(r.activityInfo.packageName);
        } catch (RuntimeException e) { return false; }
    }

    private String wifiSkipLogged = "";
    private void pressWifiSave() {
        if (SystemClock.uptimeMillis() > expectWifiSaveUntil || wifiSaveSsid.isEmpty()) return;
        if (!LinkService.prefs(this).getBoolean("autoSaveWifi", true)) return;
        String save = settingsText(this, "save", "Save").trim();
        for (AccessibilityWindowInfo w : getWindows()) {
            AccessibilityNodeInfo root = w.getRoot();
            if (root == null || !mentions(root, wifiSaveSsid)) continue;
            String pkg = String.valueOf(root.getPackageName());
            if (!wifiSettingsPackage(pkg)) {
                if (!pkg.equals(wifiSkipLogged)) { wifiSkipLogged = pkg; log("wifi share: not tapping in " + pkg + " (not the Settings screen)"); }
                continue;
            }
            AccessibilityNodeInfo b = key(root, save);
            if (b == null && !save.equalsIgnoreCase("Save")) b = key(root, "Save");
            if (b != null && b.isEnabled()) {
                boolean ok = selfClick(b);
                log("wifi share: pressed \"" + b.getText() + "\" on " + root.getPackageName() + ": " + ok);
                if (ok) { expectWifiSaveUntil = 0; return; }
            }
        }
        h.postDelayed(wifiSave, 500);
    }

    private final Handler h = new Handler(Looper.getMainLooper());

    static boolean on() { return instance != null; }

    /** Whether Ferry's switch is on in Android's Accessibility settings. When it is on but the service isn't running,
     *  Android only starts the service again after the app is reinstalled or the switch is turned off and on. */
    static boolean switchedOn(android.content.Context c) {
        String v = android.provider.Settings.Secure.getString(c.getContentResolver(), android.provider.Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES);
        if (v == null) return false;
        android.content.ComponentName me = new android.content.ComponentName(c, FerryInput.class);
        for (String s : v.split(":")) {
            android.content.ComponentName cn = android.content.ComponentName.unflattenFromString(s.trim());
            if (me.equals(cn)) return true;
        }
        return false;
    }
    /** Switched on in Settings but not running (seen 12-09; cause not known yet). */
    static boolean stuck(android.content.Context c) {
        // A freshly started app: Android binds the service a moment after the process starts; not stuck yet.
        long up = android.os.SystemClock.uptimeMillis() - android.os.Process.getStartUptimeMillis();
        return instance == null && up > 15_000 && switchedOn(c);
    }

    @Override protected void onServiceConnected() {
        instance = this;
        Log.i(TAG, "input: control service on");
        LinkService.ensure(this);
        LinkService.prefs(this).edit().putBoolean("inputWasOn", true).apply();
        getSystemService(android.app.NotificationManager.class).cancel(LinkService.INPUT_ASK);
        getSystemService(android.app.NotificationManager.class).cancel(PAY_PAUSED);
        if (LinkService.prefs(this).getLong("payPausedAt", 0) != 0) {
            log("control: back on after a payment pause");
            LinkService.prefs(this).edit().remove("payPausedAt").apply();
        }
        LinkService ls = LinkService.instance;
        if (ls != null && ls.mirrorAfterInput) { ls.mirrorAfterInput = false; new android.os.Handler(getMainLooper()).postDelayed(ls::askMirror, 600); }
        LinkService s = LinkService.instance;
        if (s != null) { s.send(LinkService.json("input_state").put2("on", true)); s.refreshOngoing(); }
        MainActivity.refreshIfVisible();
        if (justUpdated()) {      // the maker's "Installed" screen may already be up, before this service bound
            log("update: new copy running");
            for (int ms : new int[]{400, 1500, 4000}) h.postDelayed(install, ms);
        }
    }

    @Override public boolean onUnbind(android.content.Intent i) {
        // Only this copy: Android may bind a new copy before the old one is unbound or destroyed, and clearing it then
        // left Ferry thinking the switch was off while Android had it on (seen 12-12, Android 16, first switch-on).
        if (instance != null && instance != this) { log("control service: an older copy was unbound; the new one stays"); return super.onUnbind(i); }
        instance = null;
        log("control service: Android unbound it; switch in Settings " + (switchedOn(this) ? "still on" : "off"));
        LinkService s = LinkService.instance;
        boolean paused = SystemClock.uptimeMillis() - pausedAt < 10_000;
        if (s != null) {
            s.send(LinkService.json("input_state").put2("on", false).put2("switched", !paused && switchedOn(this)).put2("paused", paused));
            s.refreshOngoing();
        }
        h.post(MainActivity::refreshIfVisible);
        return super.onUnbind(i);
    }

    @Override public void onDestroy() { if (instance == this) instance = null; super.onDestroy(); }

    // ------------------------------------------------------------------ Android's own panels on Phone Screen

    /** Android leaves its notification panel and quick settings out of any screen share, so the Mac sees black.
     *  Spot one covering the screen (a System UI window at least half the screen tall, phone unlocked) and tell the Mac,
     *  which explains the black and offers to close it. Only package names and sizes are read, never the panel's text. */
    private boolean coverSent;
    private final Runnable coverCheck = () -> {
        boolean on = false; StringBuilder seen = new StringBuilder();
        if (MirrorService.streaming() && !getSystemService(android.app.KeyguardManager.class).isKeyguardLocked()) {
            android.graphics.Point p = new android.graphics.Point();
            getSystemService(android.view.WindowManager.class).getDefaultDisplay().getRealSize(p);
            int tall = Math.max(p.x, p.y);
            for (android.view.accessibility.AccessibilityWindowInfo w : getWindows()) {
                if (w.getType() != android.view.accessibility.AccessibilityWindowInfo.TYPE_SYSTEM) continue;
                android.graphics.Rect r = new android.graphics.Rect(); w.getBoundsInScreen(r);
                AccessibilityNodeInfo root = w.getRoot();
                String pkg = root == null ? "unknown" : String.valueOf(root.getPackageName());
                seen.append(pkg).append(' ').append(r.height()).append("px; ");
                if (r.height() >= tall / 2 && pkg.equals("com.android.systemui")) on = true;
            }
        }
        if (on == coverSent) return;
        coverSent = on;
        log("mirror: " + (on ? "Android's own panel covers the screen (" + seen.toString().trim() + ")" : "Android's panel closed"));
        LinkService s = LinkService.instance;
        if (s != null) s.send(LinkService.json("mirror_cover").put2("on", on));
    };
    static void recheckCover() {
        FerryInput f = instance;
        if (f != null) f.h.post(() -> { f.coverSent = false; f.h.removeCallbacks(f.coverCheck); f.h.postDelayed(f.coverCheck, 300); });
    }
    @Override public void onInterrupt() { }

    // ------------------------------------------------------------------ the screen-share prompt

    /** When the Mac last sent a touch, key or text: anything the phone does long after that is a real finger. */
    static volatile long lastMacInput;
    private long scrollBurstStart; private int scrollBurst;

    /** Ferry's own presses (Cast, hotspot, install) are not someone using the phone. */
    private static boolean selfClick(AccessibilityNodeInfo n) {
        lastMacInput = SystemClock.uptimeMillis();
        return n.performAction(AccessibilityNodeInfo.ACTION_CLICK);
    }

    // ---------------------------------------------------------------- D10: pause for payments
    static final int PAY_PAUSED = 114;
    /** uptime when Ferry last switched itself off for a payment app; onUnbind reports it to the Mac as a pause. */
    static volatile long pausedAt;

    static boolean payPauseOn(android.content.Context c) { return LinkService.prefs(c).getBoolean("payPause", true); }
    /** Switched off for a payment app and not switched back on since. */
    static boolean pausedForPayment(android.content.Context c) { return instance == null && LinkService.prefs(c).getLong("payPausedAt", 0) != 0; }

    /** The "paused for a payment" reminder. Android lets only the person turn an Accessibility service back on (that
     *  is why payment apps trust it), so this is the way back: one tap here, or one gesture with Android's
     *  Accessibility shortcut set to Ferry (hold both volume keys). Also re-posted after an app update dropped it. */
    static void showPaused(android.content.Context c) {
        android.app.PendingIntent pi = android.app.PendingIntent.getActivity(c, 14, LinkService.accessibilityPage(c),
                android.app.PendingIntent.FLAG_IMMUTABLE);
        android.app.NotificationManager nm = c.getSystemService(android.app.NotificationManager.class);
        // Its own quiet-sound but default-importance channel so Resume stays visible near the top of the shade
        // instead of getting buried silently (payment auto-pause itself stays intact for UPI/bank apps).
        android.app.NotificationChannel ch = new android.app.NotificationChannel("pay_resume", "Auto clipboard paused for payments",
                android.app.NotificationManager.IMPORTANCE_DEFAULT);
        ch.setSound(null, null);
        ch.enableVibration(false);
        nm.createNotificationChannel(ch);
        nm.notify(PAY_PAUSED,
                new android.app.Notification.Builder(c, "pay_resume")
                        .setSmallIcon(android.R.drawable.ic_lock_idle_lock)
                        .setContentTitle("Auto clipboard & Mac control paused to pay")
                        .setContentText("Done paying? Tap Resume to turn “Ferry: use from Mac” back on")
                        .setStyle(new android.app.Notification.BigTextStyle().bigText("Payment apps won't pay while any app "
                                + "can control the screen, so Ferry paused “Ferry: use from Mac”. Until it is back on, "
                                + "copies on the phone can't reach the Mac automatically (Mac → phone, notifications, files, "
                                + "texts and calls keep working). Android lets only you turn it back on: tap Resume below, or "
                                + "set Ferry as Android's Accessibility shortcut once and hold both volume keys for 3 s."))
                        .addAction(new android.app.Notification.Action.Builder(null, "Resume", pi).build())
                        .setContentIntent(pi).setAutoCancel(true).build());
    }

    /** After an app update (which can drop the reminder) a still-paused switch gets its reminder back, once per run. */
    private static boolean pausedShownThisRun;
    static void remindIfPaused(android.content.Context c) {
        if (pausedShownThisRun || !pausedForPayment(c)) return;
        pausedShownThisRun = true;
        for (android.service.notification.StatusBarNotification n : c.getSystemService(android.app.NotificationManager.class).getActiveNotifications())
            if (n.getId() == PAY_PAUSED) return;
        log("control: still paused after a payment; the reminder is back");
        showPaused(c);
    }

    private void pauseForPayment(String pkg) {
        pausedAt = SystemClock.uptimeMillis();
        log("control: paused itself so a payment app can pay");   // which app stays private
        LinkService.prefs(this).edit().putLong("payPausedAt", System.currentTimeMillis()).apply();
        pointer(0, 0, 0);
        pausedShownThisRun = true;
        showPaused(this);
        disableSelf();      // Android takes it out of the enabled list at once; onUnbind tells the Mac
    }

    @Override public void onAccessibilityEvent(AccessibilityEvent e) {
        long now = SystemClock.uptimeMillis();
        int t = e.getEventType();
        // D10: first thing, before anything else reads the payment app's screen.
        if (t == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED && PayApps.is(String.valueOf(e.getPackageName())) && payPauseOn(this)) {
            pauseForPayment(String.valueOf(e.getPackageName()));
            return;
        }
        // A finger on the phone, outside the Mac's own input (Ferry's presses count as Mac input): a click, or a burst
        // of scrolls. A carousel or feed that moves by itself scrolls once every few seconds, a swipe many times at once.
        if (ucOn && t == AccessibilityEvent.TYPE_VIEW_SCROLLED && now - scrolledSentAt > 150) {
            // The Mac's wheel moved something: it knows the wheel works on this phone.
            scrolledSentAt = now;
            LinkService s = LinkService.instance;
            if (s != null) s.send(LinkService.json("uc_scrolled"));
        }
        if (!ucOn && now - lastMacInput > 2000) {
            if (t == AccessibilityEvent.TYPE_VIEW_CLICKED || t == AccessibilityEvent.TYPE_VIEW_LONG_CLICKED) MirrorService.userIsHere();
            else if (t == AccessibilityEvent.TYPE_VIEW_SCROLLED) {
                if (now - scrollBurstStart > 1000) { scrollBurstStart = now; scrollBurst = 0; }
                if (++scrollBurst >= 3) MirrorService.userIsHere();
            }
        }
        if ((t == AccessibilityEvent.TYPE_WINDOWS_CHANGED || t == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) && MirrorService.streaming()) {
            h.removeCallbacks(coverCheck); h.postDelayed(coverCheck, 200);
        }
        if (getPackageName().equals(String.valueOf(e.getPackageName()))) return;
        if (looksLikeCopy(e)) pullClipSoon(t == AccessibilityEvent.TYPE_VIEW_CLICKED);
        String clickPkg = String.valueOf(e.getPackageName());
        if (t == AccessibilityEvent.TYPE_VIEW_CLICKED && !CopySignal.isSystemUiOrClipboard(clickPkg) && !CopySignal.isKeyboardPkg(clickPkg)) {
            lastUserClickAt = now;
        }
        if (now < expectConsentUntil) { h.removeCallbacks(accept); h.postDelayed(accept, 120); }   // let the dialog lay out
        // Owner's decision: this one switch is the only allowance. Ferry's own permission prompts (Android's box that
        // names Ferry, which only Ferry can raise) are answered "Allow" here; privacy switches and any
        // security setting are never touched.
        String ep = String.valueOf(e.getPackageName());
        if ((ep.contains("permissioncontroller") || ep.contains("packageinstaller") || now < expectBatteryUntil)
                && (t == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED || t == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED)) {
            h.removeCallbacks(permAllow); h.postDelayed(permAllow, 200);
        }
        if (now < expectHotspotUntil) { h.removeCallbacks(hotspot); h.postDelayed(hotspot, 250); }
        if (now < expectUsbFilesUntil) { h.removeCallbacks(usbFiles); h.postDelayed(usbFiles, 200); }
        if (now < expectWifiSaveUntil) { h.removeCallbacks(wifiSave); h.postDelayed(wifiSave, 250); }
        if (now < expectInstallUntil || (t == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED && justUpdated())) { h.removeCallbacks(install); h.postDelayed(install, 150); }
        if (BROWSERS.containsKey(String.valueOf(e.getPackageName()))
                && (t == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED || t == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED)) {
            h.removeCallbacks(handoff); h.postDelayed(handoff, 1500);   // settle: the bar changes many times while a page loads
        }
    }

    // ------------------------------------------------------------------ Handoff: the page open in the phone's browser

    /** Browser package → the view id of its address bar. Private (incognito) tabs are never sent. */
    static final java.util.Map<String, String[]> BROWSERS = new java.util.HashMap<>();
    static {
        BROWSERS.put("com.android.chrome", new String[]{"com.android.chrome:id/url_bar"});
        BROWSERS.put("com.chrome.beta", new String[]{"com.chrome.beta:id/url_bar"});
        BROWSERS.put("com.brave.browser", new String[]{"com.brave.browser:id/url_bar"});
        BROWSERS.put("com.microsoft.emmx", new String[]{"com.microsoft.emmx:id/url_bar"});
        BROWSERS.put("com.sec.android.app.sbrowser", new String[]{"com.sec.android.app.sbrowser:id/location_bar_edit_text"});
        BROWSERS.put("org.mozilla.firefox", new String[]{"org.mozilla.firefox:id/mozac_browser_toolbar_url_view"});
        BROWSERS.put("com.heytap.browser", new String[]{"com.heytap.browser:id/url_bar", "com.heytap.browser:id/title"});
    }
    private static String lastHandoff = "";
    private final Runnable handoff = this::sendHandoff;

    private void sendHandoff() {
        if (!LinkService.linked() || !LinkService.prefs(this).getBoolean("handoff", true)) return;
        AccessibilityNodeInfo root = getRootInActiveWindow();
        if (root == null) return;
        String pkg = String.valueOf(root.getPackageName());
        String[] ids = BROWSERS.get(pkg);
        if (ids == null || isPrivate(root, pkg)) return;
        for (String id : ids) {
            List<AccessibilityNodeInfo> l = root.findAccessibilityNodeInfosByViewId(id);
            if (l == null || l.isEmpty()) continue;
            AccessibilityNodeInfo bar = l.get(0);
            if (bar.isFocused()) return;                                // they are typing in it
            String u = bar.getText() == null ? "" : bar.getText().toString().trim();
            if (u.isEmpty() || u.contains(" ")) return;                 // a search being typed, or a hint
            if (!u.matches("(?i)^[a-z][a-z0-9+.-]*://.*")) u = "https://" + u;
            if (!u.matches("(?i)^https?://[^/\\s]+\\.[^/\\s]+.*")) return;  // only real web pages
            if (u.equals(lastHandoff)) return;
            lastHandoff = u;
            LinkService s = LinkService.instance;
            if (s != null) s.send(LinkService.json("handoff").put2("url", u).put2("app", pkg));
            return;
        }
    }

    private static boolean isPrivate(AccessibilityNodeInfo root, String pkg) {
        for (String id : new String[]{":id/incognito_badge", ":id/incognito_toggle_tabs", ":id/private_browsing_indicator"}) {
            List<AccessibilityNodeInfo> l = root.findAccessibilityNodeInfosByViewId(pkg + id);
            if (l != null && !l.isEmpty() && l.get(0).isVisibleToUser()) return true;
        }
        CharSequence d = root.getContentDescription();
        return d != null && d.toString().toLowerCase().matches(".*(incognito|private).*");
    }

    // ------------------------------------------------------------------ clipboard to the Mac, automatically

    private static long lastPull;
    private static long lastUserClickAt;
    private final Runnable pull = () -> {
        // No link: the copy is still read; LinkService sends it over Bluetooth, or holds it for when the Mac is back.
        if (LinkService.instance == null || !LinkService.isPaired(this)) return;
        lastPull = SystemClock.uptimeMillis();
        try {
            startActivity(new Intent(this, ClipActivity.class).setAction(ClipActivity.ACTION_PULL)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS));
        } catch (Exception x) { log("clip: could not read the clipboard: " + x); }
    };

    private void pullClipSoon(boolean isExplicitClick) {
        // No cable or Wi-Fi link: Bluetooth may still carry the text (same rule as the pull itself).
        if (LinkService.instance == null || !LinkService.isPaired(this) || SystemClock.uptimeMillis() - lastPull < 800) return;
        // Android's own "Copied" popup after Ferry put the Mac's copy on the clipboard: ignore it, never an explicit Copy tap.
        long sinceMac = SystemClock.elapsedRealtime() - LinkService.macClipAt;
        if (LinkService.macClipAt > 0 && CopySignal.shouldSuppressForMacClip(isExplicitClick ? CopySignal.CLICKED : CopySignal.CONTENT, sinceMac)) return;
        h.removeCallbacks(pull); h.postDelayed(pull, 350);         // let the app finish writing the clipboard
    }

    /** A tap on "Copy" (any app's menu or the text toolbar), Android's clipboard overlay, or a "Copied" toast
     *  (CopySignal, tested in CopySignalTest). For a tap whose event carries no text, inspects the tapped view,
     *  its immediate parent, and small direct child rows (Material 3 / Compose icon+label buttons). */
    private boolean looksLikeCopy(AccessibilityEvent e) {
        int t = e.getEventType();
        long now = SystemClock.uptimeMillis();
        String pkg = String.valueOf(e.getPackageName());
        boolean overlay = t == AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED
                && (CopySignal.isSystemUiOrClipboard(pkg) || CopySignal.isKeyboardPkg(pkg));
        // The overlay redraws for several seconds (seen: a second read 6 s after one Copy). Keep one read per copy,
        // while allowing a second copy within 10 s after a user click inside an app.
        if (overlay && !CopySignal.shouldAcceptOverlay(now, overlaySeenAt, lastPull, lastUserClickAt)) {
            if (overlaySeenAt < lastPull) overlaySeenAt = now;
            return false;
        }
        if (t != AccessibilityEvent.TYPE_VIEW_CLICKED && t != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED
                && t != AccessibilityEvent.TYPE_NOTIFICATION_STATE_CHANGED && !overlay) return false;
        StringBuilder b = new StringBuilder();
        for (CharSequence c : e.getText()) b.append(c).append(' ');
        if (e.getContentDescription() != null) b.append(e.getContentDescription());
        String eventText = b.toString();
        String cls = e.getClassName() == null ? null : e.getClassName().toString();
        String srcText = null, viewId = null;
        AccessibilityNodeInfo n = null;
        if (t == AccessibilityEvent.TYPE_VIEW_CLICKED || overlay) {
            try {
                n = e.getSource();
                if (n != null) {
                    viewId = n.getViewIdResourceName();
                    if (eventText.trim().isEmpty()) srcText = nodeText(n);
                }
            } catch (Exception ignored) { }
        }
        String copyWord = null, cutWord = null;
        try { copyWord = android.content.res.Resources.getSystem().getString(android.R.string.copy); } catch (Exception ignored) { }
        try { cutWord = android.content.res.Resources.getSystem().getString(android.R.string.cut); } catch (Exception ignored) { }
        boolean copy = CopySignal.looksLikeCopy(t, pkg, cls, eventText, overlay ? null : srcText, viewId, copyWord, cutWord);
        if (!copy && t == AccessibilityEvent.TYPE_VIEW_CLICKED && n != null && eventText.trim().isEmpty()) {
            copy = relatedNodeLooksLikeCopy(n, pkg, cls, copyWord, cutWord);
        }
        if (copy && overlay) overlaySeenAt = now;
        return copy;
    }

    private static String nodeText(AccessibilityNodeInfo n) {
        return (n.getText() == null ? "" : n.getText() + " ")
                + (n.getContentDescription() == null ? "" : n.getContentDescription());
    }

    private static boolean relatedNodeLooksLikeCopy(AccessibilityNodeInfo n, String pkg, String cls, String copyWord, String cutWord) {
        try {
            AccessibilityNodeInfo parent = n.getParent();
            if (parent != null && CopySignal.looksLikeCopy(CopySignal.CLICKED, pkg, cls, "", nodeText(parent), parent.getViewIdResourceName(), copyWord, cutWord)) {
                return true;
            }
            int count = n.getChildCount();
            if (count > 0 && count <= 4) {
                for (int i = 0; i < count; i++) {
                    AccessibilityNodeInfo child = n.getChild(i);
                    if (child != null && CopySignal.looksLikeCopy(CopySignal.CLICKED, pkg, cls, "", nodeText(child), child.getViewIdResourceName(), copyWord, cutWord)) {
                        return true;
                    }
                }
            }
        } catch (Exception ignored) { }
        return false;
    }
    private static long overlaySeenAt;

    // ------------------------------------------------------------------ file mode for the Mac's fast lane
    //
    // No app may pick the phone's USB mode. What every phone has is the system's own USB choice: the "Charging this
    // device via USB · Tap for more options" notification Android posts when the cable carries no data mode, which
    // opens the USB choice (a System UI pop-up on realme, USB Preferences on stock Android). Ferry opens that, then
    // taps "File transfer" for the person when its control service is on; otherwise the pop-up waits for their tap
    // with a short hint saying what to tap.

    /** Android's USB Preferences screen; most phones keep it private to Settings, so it's only a second way in. */
    static Intent usbScreen() {
        return new Intent().setClassName("com.android.settings", "com.android.settings.Settings$UsbDetailsActivity")
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_ACTIVITY_NO_ANIMATION | Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS);
    }
    private static boolean usbScreenOpen(android.content.Context c) {
        try {
            android.content.pm.ActivityInfo a = c.getPackageManager().getActivityInfo(usbScreen().getComponent(), 0);
            return a.exported && a.permission == null;
        } catch (Exception e) { return false; }
    }

    /** "" when the phone can get to file mode now (by Ferry's tap or the person's), else why not. */
    static String usbFilesBlocker(android.content.Context c) {
        if (c.getSystemService(android.app.KeyguardManager.class).isKeyguardLocked()) return "phone locked";
        if (!c.getSystemService(android.os.PowerManager.class).isInteractive()) return "screen off";
        if (NotifListener.instance == null && !usbScreenOpen(c)) return "notification access off";
        return "";
    }
    /** Ferry taps File transfer itself (else the person does, from the pop-up). */
    static boolean canTapUsbFiles() { return instance != null; }

    /** The system's USB notification ("Charging this device via USB"), from Android or System UI; never the
     *  "USB debugging" one, which opens Developer options. */
    static android.app.PendingIntent usbNotification() {
        NotifListener n = NotifListener.instance;
        if (n == null) return null;
        try {
            for (android.service.notification.StatusBarNotification sbn : n.getActiveNotifications()) {
                String p = sbn.getPackageName();
                if (!"android".equals(p) && !"com.android.systemui".equals(p)) continue;
                android.app.Notification no = sbn.getNotification();
                String ch = no.getChannelId() == null ? "" : no.getChannelId();
                CharSequence t = no.extras.getCharSequence(android.app.Notification.EXTRA_TITLE);
                String title = t == null ? "" : t.toString();
                if (title.toLowerCase(java.util.Locale.ROOT).contains("debug") || ch.toUpperCase(java.util.Locale.ROOT).contains("DEVELOPER")) continue;
                if ((ch.equalsIgnoreCase("USB") || title.contains("USB")) && no.contentIntent != null) { usbNoteTitle = title; return no.contentIntent; }
            }
        } catch (Exception e) { log("fast lane: couldn't read the USB notification: " + e); }
        return null;
    }

    /** The phone's own wording for "File transfer" (any language), from Settings; the English text if it has none. */
    private static String settingsText(android.content.Context c, String name, String fallback) {
        try {
            android.content.Context s = c.createPackageContext("com.android.settings", 0);
            int id = s.getResources().getIdentifier(name, "string", "com.android.settings");
            if (id != 0) return s.getString(id);
        } catch (Exception ignored) {}
        return fallback;
    }

    /** Opens the phone's USB choice for the fast lane. False: nothing to open yet (try again shortly) or not now. */
    static boolean pickUsbFiles(android.content.Context c, long size) { return pickUsbFiles(c, size, false); }
    /** person: the person taps (Ferry's own tap failed or can't work here): Ferry opens the choice and says what to tap,
     *  and leaves it open for 2 min. */
    static boolean pickUsbFiles(android.content.Context c, long size, boolean person) {
        String why = usbFilesBlocker(c);
        if (!why.isEmpty()) { log("fast lane: can't switch the phone to file mode (" + why + ")"); return false; }
        usbFilesLabel = settingsText(c, "usb_use_file_transfers", "File transfer").trim();
        android.app.PendingIntent pi = usbNotification();
        boolean opened = false;
        if (pi != null) {
            try {
                android.os.Bundle o = null;
                if (android.os.Build.VERSION.SDK_INT >= 34) o = android.app.ActivityOptions.makeBasic()
                        .setPendingIntentBackgroundActivityStartMode(android.app.ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED).toBundle();
                pi.send(c, 0, null, null, null, null, o);
                opened = true;
                log("fast lane: opened the phone's USB choice (its USB notification)");
            } catch (Exception e) { log("fast lane: the USB notification didn't open: " + e); }
        }
        if (!opened && usbScreenOpen(c)) {
            LinkService s = LinkService.instance;
            if (s != null) s.openFromBackground(usbScreen(), 0); else c.startActivity(usbScreen());
            opened = true;
            log("fast lane: opened USB Preferences");
        }
        if (!opened) return false;
        expectUsbFilesUntil = SystemClock.uptimeMillis() + (person ? 120_000 : 20_000);
        usbShadeTapped = false;
        personTaps = person;
        usbChoiceOpenedAt = SystemClock.elapsedRealtime(); usbSettleNoted = false;
        if (instance != null) { instance.usbLooks = 0; instance.h.postDelayed(instance.usbFilesTick, 300); }
        if (instance != null) { instance.h.removeCallbacks(instance.closeUsbChoice); instance.h.postDelayed(instance.closeUsbChoice, person ? 121_000 : 21_000); }
        if (person || !canTapUsbFiles()) {
            // The person taps: say exactly what, and why, over the pop-up (twice: one toast lasts only ~3.5 s).
            String mb = size > 0 ? String.format(java.util.Locale.ROOT, "%.1f GB", size / 1e9) : "your file";
            String say = "Ferry fast lane: tap \u201c" + usbFilesLabel + "\u201d. If the phone asks for your fingerprint or PIN, give it. "
                    + mb + " then goes to your Mac about 3\u00d7 faster.";
            android.widget.Toast.makeText(c, say, android.widget.Toast.LENGTH_LONG).show();
            new android.os.Handler(android.os.Looper.getMainLooper()).postDelayed(() -> {
                LinkService ls = LinkService.instance;
                if (ls == null || !ls.inFileMode()) android.widget.Toast.makeText(c, say, android.widget.Toast.LENGTH_LONG).show();
            }, 4000);
            log("fast lane: waiting for the person to tap " + usbFilesLabel);
        }
        return true;
    }

    private static String usbFilesLabel = "File transfer";
    private static String usbNoteTitle = "";
    private static boolean usbShadeTapped, usbSettleNoted, personTaps;
    private static long usbChoiceOpenedAt;
    /** Letters and digits only, lower case: "File transfer / Android Auto" with any slash or space Android uses. */
    private static String norm(CharSequence x) {
        StringBuilder b = new StringBuilder();
        for (int i = 0; i < x.length(); i++) { char c = x.charAt(i); if (Character.isLetterOrDigit(c)) b.append(Character.toLowerCase(c)); }
        return b.toString();
    }
    private static boolean isFileTransfer(CharSequence x, String want) {
        if (x == null) return false;
        String t = norm(x);
        if (t.isEmpty() || t.contains("ptp") || t.contains("photo") || t.contains("option")) return false;  // Photo transfer (PTP), "File transfer options" heading
        String w = norm(want);
        // The phone's own label (any language), or the English wordings: "File transfer", "File transfer / Android Auto".
        return (!w.isEmpty() && t.startsWith(w)) || t.startsWith("filetransfer") || t.equals("transferfiles");
    }
    /** Presses a choice the way a finger would. The row itself if it's clickable; else the radio button on the same
     *  row (realme's USB pop-up: the label is plain text beside a separate radio button); else a tap on the label. */
    private boolean pressRow(AccessibilityNodeInfo root, AccessibilityNodeInfo row) {
        AccessibilityNodeInfo c = row;
        for (int i = 0; i < 3 && c != null && !c.isClickable(); i++) c = c.getParent();
        if (c != null && c.isClickable() && c.isEnabled()) return selfClick(c);
        android.graphics.Rect rb = new android.graphics.Rect(); row.getBoundsInScreen(rb);
        AccessibilityNodeInfo radio = find(root, x -> {
            if (!(x.isCheckable() || String.valueOf(x.getClassName()).endsWith("RadioButton")) || !x.isEnabled()) return false;
            android.graphics.Rect b = new android.graphics.Rect(); x.getBoundsInScreen(b);
            return b.centerY() >= rb.top && b.centerY() <= rb.bottom;        // on the label's own row
        });
        if (radio != null) {
            AccessibilityNodeInfo rc = radio; while (rc != null && !rc.isClickable()) rc = rc.getParent();
            if (rc != null) return selfClick(rc);
        }
        lastMacInput = SystemClock.uptimeMillis();
        Path path = new Path(); path.moveTo(rb.exactCenterX(), rb.exactCenterY());
        return dispatchGesture(new GestureDescription.Builder().addStroke(new GestureDescription.StrokeDescription(path, 0, 60)).build(), null, h);
    }

    /** Nobody picked File transfer in time: put away the shade or pop-up Ferry opened. */
    private final Runnable closeUsbChoice = () -> {
        if (expectUsbFilesUntil == 0) return;
        expectUsbFilesUntil = 0;
        AccessibilityNodeInfo r = getRootInActiveWindow();
        String p = r == null ? "" : String.valueOf(r.getPackageName());
        if (p.equals("com.android.systemui") || p.contains("settings")) {
            // Back first: it closes the USB pop-up itself (realme's sits over the home screen, outside the shade, and
            // putting the shade away left it open: own run 12-13 14:37). Nothing was picked, so Back cancels nothing.
            performGlobalAction(GLOBAL_ACTION_BACK);
            h.postDelayed(() -> { if (android.os.Build.VERSION.SDK_INT >= 31) performGlobalAction(GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE); }, 300);
            log("fast lane: closed the USB choice (nothing picked)");
        }
    };
    private static boolean systemPkg(String p) { return p.contains("settings") || p.equals("com.android.systemui") || p.equals("android"); }
    private int usbLooks;
    private final Runnable usbFilesTick = () -> { h.removeCallbacks(this.usbFiles); h.post(this.usbFiles); };
    private final Runnable usbFiles = () -> {
        if (SystemClock.uptimeMillis() > expectUsbFilesUntil) return;
        // Stop polling as soon as unlocked File transfer is up (even when the person tapped it).
        LinkService lsNow = LinkService.instance;
        if (lsNow != null && lsNow.inFileMode()) {
            expectUsbFilesUntil = 0;
            h.removeCallbacks(closeUsbChoice);
            return;
        }
        // Don't wait for a screen event (some pop-ups send none Ferry hears): look again every half second.
        h.removeCallbacks(this.usbFilesTick); h.postDelayed(this.usbFilesTick, 500);
        String want = usbFilesLabel;
        // The USB choice is often its own pop-up window over the shade: look in every window, not just the focused one.
        AccessibilityNodeInfo row = null, root = null;
        java.util.List<AccessibilityNodeInfo> roots = new java.util.ArrayList<>();
        try { for (android.view.accessibility.AccessibilityWindowInfo w : getWindows()) { AccessibilityNodeInfo r = w.getRoot(); if (r != null) roots.add(r); } } catch (Exception ignored) {}
        AccessibilityNodeInfo active = getRootInActiveWindow();
        if (active != null) roots.add(0, active);
        for (AccessibilityNodeInfo r : roots) {
            if (!systemPkg(String.valueOf(r.getPackageName()))) continue;
            AccessibilityNodeInfo f = find(r, n -> isFileTransfer(n.getText(), want) || isFileTransfer(n.getContentDescription(), want));
            if (f != null) { row = f; root = r; break; }
            if (root == null) root = r;
        }
        if (++usbLooks == 4 || usbLooks == 16 || usbLooks == 36) {  // what Ferry sees (window kinds and counts only, no screen text)
            StringBuilder w = new StringBuilder();
            for (AccessibilityNodeInfo r : roots) w.append(r.getPackageName()).append(' ');
            try {
                for (android.view.accessibility.AccessibilityWindowInfo x : getWindows()) {
                    android.graphics.Rect b = new android.graphics.Rect(); x.getBoundsInScreen(b);
                    AccessibilityNodeInfo r = x.getRoot();
                    int[] k = new int[3];       // nodes, nodes with text, nodes whose text mentions "transfer"
                    if (r != null) find(r, n -> { k[0]++; CharSequence t = n.getText() != null ? n.getText() : n.getContentDescription();
                        if (t != null && t.length() > 0) { k[1]++; if (norm(t).contains("transfer")) k[2]++; } return false; });
                    w.append("[type ").append(x.getType()).append(" layer ").append(x.getLayer()).append(' ').append(b.height()).append("px ")
                     .append(r == null ? "no root" : r.getPackageName() + " " + k[0] + " nodes " + k[1] + " text " + k[2] + " transfer")
                     .append(x.isActive() ? " active" : "").append("] ");
                }
            } catch (Exception e) { w.append("(windows: ").append(e).append(") "); }
            log("fast lane: looking for the USB choice; windows: " + w.toString().trim() + "; shade note "
                    + (usbNoteTitle.isEmpty() ? "unknown" : "known") + (usbShadeTapped ? ", tapped" : ""));
        }
        if (root == null) return;
        String pkg = String.valueOf(root.getPackageName());
        if (row == null) {
            // Some phones (realme) only expand the shade: tap the USB notification there, once, as a finger would.
            String note = usbNoteTitle;
            if (usbShadeTapped || note.isEmpty() || !pkg.equals("com.android.systemui")) return;
            AccessibilityNodeInfo n = find(root, x -> x.getText() != null && x.getText().toString().trim().equals(note));
            AccessibilityNodeInfo c = n; while (c != null && !c.isClickable()) c = c.getParent();
            if (c != null && selfClick(c)) { usbShadeTapped = true; log("fast lane: tapped \"" + note + "\" in the shade"); }
            return;
        }
        // Wait until the phone's USB has come up in its default mode and stayed so for 1 s. Picked earlier, while it is
        // still coming up from the cable link, Android applies "data unlocked" without restarting its file service,
        // which then serves no storage at all (own runs 12-13: 4 of 4 early picks gave the Mac an empty phone for 15+ s;
        // 5 of 5 picks after the default mode came up showed storage in ~1 s). After 6 s, pick anyway.
        if (personTaps) return;          // the person taps it; Ferry only opened the choice
        long settled = LinkService.usbSettledAt, nowR = SystemClock.elapsedRealtime();
        long waited = nowR - usbChoiceOpenedAt;
        if ((settled == 0 || nowR - settled < 1000) && waited < 6000) {
            if (!usbSettleNoted) { usbSettleNoted = true; log("fast lane: USB choice found; waiting for the phone's USB to settle before picking"); }
            return;
        }
        boolean ok = pressRow(root, row);
        log("fast lane: picked " + want + " in the USB choice (" + pkg + "): " + ok
                + (settled == 0 ? " (USB never settled; picked after " + waited + " ms)" : " (USB settled " + (nowR - settled) + " ms)"));
        expectUsbFilesUntil = 0;
        h.removeCallbacks(closeUsbChoice);
        // Close what Ferry opened so the person is back where they were: a Settings page with Back (the choice is
        // already applied there). Never Back on System UI's pop-up: on realme that cancels the choice just made; the
        // pop-up closes itself, and the shade is put away only once the phone is really in file mode.
        if (pkg.contains("settings")) h.postDelayed(() -> {
            AccessibilityNodeInfo r = getRootInActiveWindow();
            if (r != null && pkg.equals(String.valueOf(r.getPackageName()))) performGlobalAction(GLOBAL_ACTION_BACK);
        }, 700);
        else h.postDelayed(() -> {
            LinkService ls = LinkService.instance;
            if (ls != null && ls.inFileMode() && android.os.Build.VERSION.SDK_INT >= 31) performGlobalAction(GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE);
        }, 2500);
    };

    // ------------------------------------------------------------------ hotspot from the Mac

    /** Android lets no app switch the hotspot on, so Ferry does what a finger would: Settings → hotspot → on. */
    static void hotspotOn(android.content.Context c) { hotspotSet(c, true); }
    static void hotspotSet(android.content.Context c, boolean on) {
        if (instance == null) { log("hotspot: control service off, asking on the phone"); return; }
        if (c.getSystemService(android.app.KeyguardManager.class).isKeyguardLocked()) log("hotspot: phone is locked, Settings opens after unlock");
        instance.switchPattern = HOTSPOT;
        instance.switchName = "hotspot"; instance.onlySwitch = false; instance.switchWant = on; instance.tether = false;
        expectHotspotUntil = SystemClock.uptimeMillis() + 15_000;
        instance.hotspotSteps = 0;
    }

    /** Ferry's own "Modify system settings" switch (so it can dim the screen while the Mac uses the phone). */
    static void allowWriteSettings(android.content.Context c) {
        FerryInput f = instance;
        if (f == null || android.provider.Settings.System.canWrite(c)) return;
        f.switchPattern = java.util.regex.Pattern.compile("(?i).*(modif|system setting|write).*");
        f.switchName = "modify system settings"; f.onlySwitch = true; f.switchWant = true; f.tether = false;
        expectHotspotUntil = SystemClock.uptimeMillis() + 12_000;
        f.hotspotSteps = 1;
        LinkService s = LinkService.instance;
        Intent go = new Intent(android.provider.Settings.ACTION_MANAGE_WRITE_SETTINGS, android.net.Uri.parse("package:" + c.getPackageName()))
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        if (s != null) s.openFromBackground(go, 0);
    }

    /** USB tethering as the phone really has it (not what a Settings switch shows): the sticky USB_STATE broadcast. */
    static int usbTetherState(android.content.Context c) {   // -1 no cable data, 0 off, 1 on
        Intent st = c.registerReceiver(null, new android.content.IntentFilter("android.hardware.usb.action.USB_STATE"));
        if (st == null || !st.getBooleanExtra("connected", false)) return -1;
        return st.getBooleanExtra("rndis", false) || st.getBooleanExtra("ncm", false) ? 1 : 0;
    }

    static void reportTether(android.content.Context c, String why) {
        int st = usbTetherState(c);
        LinkService s = LinkService.instance;
        log("usb tethering: now " + (st == 1 ? "on" : st == 0 ? "off" : "no USB data connection") + (why == null ? "" : " (" + why + ")"));
        if (s != null) s.send(LinkService.json("tether_state").put2("on", st == 1).put2("cable", st >= 0).put2("why", why == null ? "" : why));
    }

    /** Wired Internet: Android lets no app switch USB tethering on, so Ferry does what a finger would, once. */
    static boolean usbTether(android.content.Context c, boolean on) {
        int st = usbTetherState(c);
        if (st == -1 && on) { reportTether(c, "not plugged in"); return false; }
        if ((st == 1) == on) { reportTether(c, "already " + (on ? "on" : "off")); return true; }
        Intent go = new Intent("android.settings.TETHER_SETTINGS").addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        if (go.resolveActivity(c.getPackageManager()) == null) go = new Intent(android.provider.Settings.ACTION_WIRELESS_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        FerryInput f = instance;
        if (f != null) {
            // "USB tethering" on most phones; "USB modem", "USB internet sharing" on some.
            f.switchPattern = java.util.regex.Pattern.compile("(?i)(.*usb.*(tether|modem|internet|shar).*)|(.*(tether|modem|internet|shar).*usb.*)");
            f.switchName = "usb tethering"; f.onlySwitch = false; f.switchWant = on; f.tether = true;
            f.hotspotSteps = 0;   // pages opened beyond the first: Back closes exactly the pages Ferry opened
            expectHotspotUntil = SystemClock.uptimeMillis() + 12_000;
        }
        LinkService s = LinkService.instance;
        // Tell the Mac first: the USB connection goes away for a moment while tethering starts.
        if (s != null && on) s.send(LinkService.json("tether_state").put2("on", false).put2("cable", true).put2("why", "pending"));
        if (s != null && !(c instanceof android.app.Activity)) s.openFromBackground(go, 0); else c.startActivity(go);
        log("usb tethering: asked to turn " + (on ? "on" : "off") + (f == null ? " (control service off: the person taps the switch)" : ""));
        return f != null;
    }

    private boolean tether;
    private boolean switchWant = true;
    private int hotspotSteps;
    /** "Hotspot" as Settings says it in the main phone languages (never "tethering": that word is on the USB and
     *  Bluetooth rows too). Most languages simply keep the English word. */
    static final java.util.regex.Pattern HOTSPOT = java.util.regex.Pattern.compile("(?iu).*(hot ?spot|point d.acc[eè]s|punto de acceso|zona wi-?fi|ponto de acesso|ponto de acceso|roteador wi-?fi|punto di accesso|punkt dost[eę]pu|точка доступа|热点|熱點|ホットスポット|핫스팟|हॉटस्पॉट|হটস্পট|ஹாட்ஸ்பாட்|హాట్‌స్పాట్|erişim noktası|điểm phát|ฮอตสปอต|نقطة اتصال|נקודה חמה|σημείο πρόσβασης|titik akses).*");
    private java.util.regex.Pattern switchPattern = HOTSPOT;
    private String switchName = "hotspot";
    private boolean onlySwitch;
    private final Runnable hotspot = () -> {
        if (SystemClock.uptimeMillis() > expectHotspotUntil) return;
        AccessibilityNodeInfo root = getRootInActiveWindow();
        if (root == null || !String.valueOf(root.getPackageName()).contains("settings")) return;
        java.util.regex.Pattern hs = switchPattern;
        // A switch on a row that matches: turn it on.
        AccessibilityNodeInfo sw = switchFor(root, hs);
        if (sw == null && onlySwitch) sw = find(root, FerryInput::switchLike);
        if (sw != null) {
            // USB tethering: the phone's real state, not the switch's (some don't say whether they're on).
            boolean isOn = tether ? usbTetherState(this) == 1 : switchOn(sw);
            if (isOn != switchWant) {
                AccessibilityNodeInfo c = sw; while (c != null && !c.isClickable()) c = c.getParent();
                if (c != null && !c.isEnabled()) {
                    log(switchName + ": the switch is greyed out (USB tethering needs the cable plugged in)");
                    LinkService s = LinkService.instance;
                    if (s != null) s.send(LinkService.json("tether_state").put2("on", false).put2("why", "not plugged in"));
                } else {
                    boolean ok = c != null && selfClick(c);
                    log(switchName + ": switched " + (switchWant ? "on" : "off") + " in Settings: " + ok);
                }
            } else log(switchName + ": already " + (switchWant ? "on" : "off"));
            if (switchWant && !tether && !onlySwitch && switchPattern == HOTSPOT) sendHotspotCreds(root);
            expectHotspotUntil = 0;
            int back = hotspotSteps + 1;
            // Back only while Settings is in front: never close Ferry or whatever the person was in before.
            for (int i = 0; i < back; i++) h.postDelayed(() -> {
                AccessibilityNodeInfo r = getRootInActiveWindow();
                if (r != null && String.valueOf(r.getPackageName()).contains("settings")) performGlobalAction(GLOBAL_ACTION_BACK);
            }, 900 + i * 400L);
            if (tether) { tether = false; h.postDelayed(() -> reportTether(this, null), 3000); }
            return;
        }
        // Otherwise open the hotspot page (e.g. Tethering → Personal hotspot).
        if (hotspotSteps < 2 && !onlySwitch) {
            AccessibilityNodeInfo row = find(root, n -> n.getText() != null && hs.matcher(n.getText()).matches(), true);
            if (row != null && selfClick(row)) { hotspotSteps++; log("hotspot: opened " + row.getText()); }
        }
    };

    // ------------------------------------------------------------------ hotspot name and password

    private static final String NAME_L = "(?:hotspot name|wi-?fi hotspot name|network name|name|ssid|nombre de (?:la )?red|nombre|nom du réseau|nom|nome da rede|nome della rete|nome|netzwerkname|name des netzwerks|nazwa sieci|имя сети|название сети|网络名称|名称|ネットワーク名|네트워크 이름|नेटवर्क का नाम|ağ adı|tên mạng)";
    private static final String PASS_L = "(?:hotspot password|wi-?fi hotspot password|password|passwort|kennwort|mot de passe|contraseña|senha|palavra-passe|hasło|пароль|密码|密碼|パスワード|비밀번호|पासवर्ड|şifre|parola|mật khẩu|kata sandi)";
    private static final java.util.regex.Pattern NAME_ONLY = java.util.regex.Pattern.compile("(?iu)^\\s*" + NAME_L + "\\s*$");
    private static final java.util.regex.Pattern PASS_ONLY = java.util.regex.Pattern.compile("(?iu)^\\s*" + PASS_L + "\\s*$");
    private static final java.util.regex.Pattern NAME_KV = java.util.regex.Pattern.compile("(?iu)^\\s*" + NAME_L + "\\s*[:：]\\s*(.+?)\\s*$");
    private static final java.util.regex.Pattern PASS_KV = java.util.regex.Pattern.compile("(?iu)^\\s*" + PASS_L + "\\s*[:：]\\s*(.+?)\\s*$");

    /** Like Instant Hotspot: the hotspot page Ferry just used shows the hotspot's name and password; read them
     *  ("Name: X" in one line, or a "Hotspot name" row with the value under it) and send them to the Mac over the
     *  encrypted link so it can join with nothing typed. Never logged. A hidden password (dots) isn't sent. */
    private void sendHotspotCreds(AccessibilityNodeInfo root) {
        java.util.List<String> texts = new java.util.ArrayList<>();
        textsInOrder(root, texts, 0);
        String name = null, pass = null;
        for (int i = 0; i < texts.size(); i++) {
            for (String line : texts.get(i).split("\\n")) {
                java.util.regex.Matcher m;
                if (name == null && (m = NAME_KV.matcher(line)).matches()) name = m.group(1);
                if (pass == null && (m = PASS_KV.matcher(line)).matches()) pass = m.group(1);
            }
            String next = i + 1 < texts.size() ? texts.get(i + 1).trim() : null;
            if (next != null && !next.isEmpty()) {
                if (name == null && NAME_ONLY.matcher(texts.get(i)).matches() && !PASS_ONLY.matcher(next).matches()) name = next;
                if (pass == null && PASS_ONLY.matcher(texts.get(i)).matches() && !NAME_ONLY.matcher(next).matches()) pass = next;
            }
        }
        boolean hidden = pass != null && pass.matches("[•●*·∙\\u2022\\s]+");
        LinkService s = LinkService.instance;
        if (name != null && pass != null && !hidden && pass.length() >= 8 && s != null) {
            s.send(LinkService.json("hotspot_creds").put2("ssid", name).put2("pass", pass));
            log("hotspot: sent its name and password to the Mac");
        } else log("hotspot: couldn't read its name and password here (" + (name == null ? "no name" : "name ok") + ", "
                + (pass == null ? "no password" : hidden ? "password hidden" : "password ok") + ")");
    }
    private static void textsInOrder(AccessibilityNodeInfo n, java.util.List<String> out, int depth) {
        if (n == null || depth > 40 || out.size() > 300) return;
        CharSequence t = n.getText();
        if (t != null && t.length() > 0 && !n.isPassword()) out.add(t.toString());
        for (int i = 0; i < n.getChildCount(); i++) textsInOrder(n.getChild(i), out, depth + 1);
    }

    /** A switch, whatever the maker calls it (realme's USB tethering switch doesn't even say it's checkable). */
    static boolean switchLike(AccessibilityNodeInfo n) {
        String c = String.valueOf(n.getClassName());
        return n.isCheckable() || c.endsWith("Switch") || c.contains("SwitchCompat") || c.endsWith("ToggleButton") || c.endsWith("CheckBox");
    }
    static boolean switchOn(AccessibilityNodeInfo n) {
        if (n.isChecked()) return true;
        CharSequence st = android.os.Build.VERSION.SDK_INT >= 30 ? n.getStateDescription() : null;
        return "on".equalsIgnoreCase(String.valueOf(n.getText())) || (st != null && "on".equalsIgnoreCase(st.toString()));
    }
    private static boolean says(AccessibilityNodeInfo n, java.util.regex.Pattern p) {
        return (n.getText() != null && p.matcher(n.getText()).matches())
                || (n.getContentDescription() != null && p.matcher(n.getContentDescription()).matches());
    }
    /** The switch on the row whose title matches: the nearest box around the title that holds exactly one switch.
     *  (Climbing further would reach a neighbouring row's switch, e.g. Bluetooth tethering under USB tethering.) */
    private static AccessibilityNodeInfo switchFor(AccessibilityNodeInfo root, java.util.regex.Pattern p) {
        AccessibilityNodeInfo own = find(root, n -> switchLike(n) && says(n, p));
        if (own != null) return own;
        // Every title that matches, top to bottom: the first is often the page's own header ("Personal hotspot"),
        // which has no switch of its own; the row further down does.
        for (AccessibilityNodeInfo title : findAll(root, n -> !switchLike(n) && says(n, p))) {
            AccessibilityNodeInfo c = title.getParent();
            for (int i = 0; i < 4 && c != null; i++, c = c.getParent()) {
                java.util.List<AccessibilityNodeInfo> found = new java.util.ArrayList<>();
                collect(c, found);
                if (found.size() == 1) return found.get(0);
                if (found.size() > 1) break;
            }
        }
        return null;
    }
    private static java.util.List<AccessibilityNodeInfo> findAll(AccessibilityNodeInfo r, Test t) {
        java.util.List<AccessibilityNodeInfo> out = new java.util.ArrayList<>();
        if (r == null) return out;
        java.util.ArrayDeque<AccessibilityNodeInfo> q = new java.util.ArrayDeque<>();
        q.add(r);
        int seen = 0;
        while (!q.isEmpty() && seen++ < 2000 && out.size() < 8) {
            AccessibilityNodeInfo n = q.poll();
            if (t.ok(n)) out.add(n);
            for (int i = 0; i < n.getChildCount(); i++) { AccessibilityNodeInfo c = n.getChild(i); if (c != null) q.add(c); }
        }
        return out;
    }
    private static void collect(AccessibilityNodeInfo n, java.util.List<AccessibilityNodeInfo> out) {
        if (n == null || out.size() > 1) return;
        if (switchLike(n)) { out.add(n); return; }
        for (int i = 0; i < n.getChildCount(); i++) collect(n.getChild(i), out);
    }

    // ------------------------------------------------------------------ Ferry's own updates

    /** Install screens: Android's, and the security scan realme/OPPO/OnePlus (ColorOS) and vivo, Xiaomi put in front of it. */
    private static boolean installerPkg(String p) {
        return p.contains("packageinstaller") || p.equals("com.oplus.stdsp") || p.contains("securitycenter")
                || p.contains("com.coloros.safecenter") || p.contains("com.vivo.secime") || p.contains("com.miui.guardprovider");
    }
    private final Runnable install = this::pressInstall;
    /** Ferry is replaced by its own update, so the new copy finishes the job: close the maker's "Installed" screen. */
    private boolean justUpdated() {
        long at = LinkService.prefs(this).getLong("updateAt", 0);
        // Only the new copy (this process started after the update began): the old one sees the scan screen, which
        // can say "installed" before its Continue button shows, and Back there would cancel the update.
        return at > 0 && at < PROCESS_START && System.currentTimeMillis() - at < 3 * 60_000;
    }
    private static final long PROCESS_START = System.currentTimeMillis();

    private void pressInstall() {
        if (SystemClock.uptimeMillis() > expectInstallUntil && !justUpdated()) return;
        for (AccessibilityWindowInfo w : getWindows()) {
            AccessibilityNodeInfo root = w.getRoot();
            if (root == null || !installerPkg(String.valueOf(root.getPackageName()))) continue;
            // Only an installer screen naming exactly this app (SECURITY.md fix 2): "Ferry Wallpapers" never qualifies.
            if (!hasExactText(root, "Ferry")) { if (mentions(root, "Ferry")) log("update: an installer screen mentions Ferry but not as the app name: left alone"); continue; }
            if (justUpdated() && mentions(root, "Installed") && !mentions(root, "Continue installation")) {
                LinkService.prefs(this).edit().remove("updateAt").apply();
                boolean ok = performGlobalAction(GLOBAL_ACTION_BACK);
                log("update: closed " + root.getPackageName() + "'s Installed screen: " + ok);
                return;
            }
            // Stay armed: one prompt can lead to another. The window ends by itself, and the install replaces this
            // process anyway. Only a plain "Update"/"Install" on Android's own installer is pressed (InstallPrompt):
            // never past Play Protect or a maker's security scan; the person gets a notification and decides.
            java.util.List<String> texts = new java.util.ArrayList<>(), buttons = new java.util.ArrayList<>();
            screenTexts(root, texts, buttons, 0);
            String pkg = String.valueOf(root.getPackageName());
            InstallPrompt.Decision d = InstallPrompt.decide(InstallPrompt.androidInstaller(pkg), texts, buttons);
            if (d.action == InstallPrompt.Action.WARN) {
                if (!installWarned) {
                    installWarned = true;
                    log("update: " + pkg + " shows a warning or security scan; left to the person");
                    installNeedsYou(this, pkg);
                }
                return;
            }
            if (d.action == InstallPrompt.Action.PRESS) {
                AccessibilityNodeInfo b = key(root, d.button);
                if (b != null && b.isEnabled()) {
                    boolean ok = selfClick(b);
                    log("update: pressed \"" + d.button + "\" on " + pkg + ": " + ok);
                    if (!ok) h.postDelayed(install, 600);
                    return;
                }
            }
            h.postDelayed(install, 700);   // the scan screen's buttons appear when the scan finishes
        }
    }

    /** One warning notification per update attempt (reset when the Mac sends the next update). */
    static volatile boolean installWarned;

    /** Every text and content description on a window (up to 400 nodes); buttons gets the clickable ones' texts. */
    private static void screenTexts(AccessibilityNodeInfo n, java.util.List<String> texts, java.util.List<String> buttons, int depth) {
        if (n == null || depth > 30 || texts.size() > 400) return;
        CharSequence x = n.getText(), d = n.getContentDescription();
        if (x != null) texts.add(x.toString());
        if (d != null) texts.add(d.toString());
        if (n.isClickable() && n.isEnabled()) {
            if (x != null) buttons.add(x.toString().trim());
            else if (d != null) buttons.add(d.toString().trim());
        }
        for (int i = 0; i < n.getChildCount(); i++) screenTexts(n.getChild(i), texts, buttons, depth + 1);
    }

    /** Play Protect or a maker's scan stopped Ferry's update: the person decides, on the phone. */
    static void installNeedsYou(android.content.Context c, String pkg) {
        try {
            android.app.PendingIntent open = android.app.PendingIntent.getActivity(c, 117,
                    new android.content.Intent(c, MainActivity.class).addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK),
                    android.app.PendingIntent.FLAG_IMMUTABLE);
            c.getSystemService(android.app.NotificationManager.class).notify(117, new android.app.Notification.Builder(c, LinkService.CH_EVENTS)
                    .setSmallIcon(android.R.drawable.stat_sys_warning)
                    .setContentTitle("Ferry's update needs you")
                    .setStyle(new android.app.Notification.BigTextStyle().bigText("Your phone is showing a security warning about "
                            + "Ferry's update. Ferry doesn't answer these for you. Read it on the screen and choose: install it, "
                            + "or cancel and keep the version you have."))
                    .setContentText("Your phone shows a security warning. Ferry doesn't answer it for you.")
                    .setContentIntent(open).setAutoCancel(true).build());
        } catch (Exception e) { log("update: couldn't show the notification: " + e); }
        LinkService s = LinkService.instance;
        if (s != null) s.send(LinkService.json("update_result").put2("ok", false).put2("status", -2).put2("warning", true));
    }

    static volatile long expectBatteryUntil;
    /** Set just before Ferry itself asks Android for a permission (SECURITY.md fix 1): the auto-Allow answers only
     *  inside this window, so another app whose name contains "Ferry" never gets a permission from it. */
    static volatile long expectPermUntil;
    static void expectPermission() { expectPermUntil = SystemClock.uptimeMillis() + 20_000; }
    /** While Android's notification-access box is up (MainActivity, step 5): no auto-answer touches a Settings window. */
    static volatile long personAnswersUntil;
    private static final String[] ALLOW_IDS = {
            "com.android.permissioncontroller:id/permission_allow_foreground_only_button",
            "com.android.permissioncontroller:id/permission_allow_button",
            "com.google.android.permissioncontroller:id/permission_allow_foreground_only_button",
            "com.google.android.permissioncontroller:id/permission_allow_button",
            "com.android.packageinstaller:id/permission_allow_button"};
    private int permTries;
    private final Runnable permAllow = () -> {
        if (!LinkService.prefs(this).getBoolean("autoAllow", true)) return;
        for (AccessibilityWindowInfo w : getWindows()) {
            AccessibilityNodeInfo root = w.getRoot();
            if (root == null) continue;
            String pkg = String.valueOf(root.getPackageName());
            boolean perm = (pkg.contains("permissioncontroller") || pkg.contains("packageinstaller")) && SystemClock.uptimeMillis() < expectPermUntil;
            if (SystemClock.uptimeMillis() < personAnswersUntil && pkg.contains("settings")) continue;
            boolean battery = SystemClock.uptimeMillis() < expectBatteryUntil && pkg.contains("settings");
            if (!perm && !battery) continue;
            if (!mentionsFerryPrompt(root)) continue;                       // only Ferry's own prompt (rejects "Ferry Wallpapers" / lookalikes)
            AccessibilityNodeInfo b = null;
            if (perm) for (String id : ALLOW_IDS) {
                List<AccessibilityNodeInfo> l = root.findAccessibilityNodeInfosByViewId(id);
                if (l != null) for (AccessibilityNodeInfo n : l) if (n.isEnabled() && n.isVisibleToUser()) { b = n; break; }
                if (b != null) break;
            }
            // Battery: only the positive button of Android's own dialog (button1). A text match could press "OK" on
            // Force stop or Clear storage in a Settings window that names Ferry (review 12-11).
            if (b == null && perm) b = byText(root, new String[]{"While using the app", "Allow"});
            if (b == null && battery) {
                List<AccessibilityNodeInfo> l = root.findAccessibilityNodeInfosByViewId("android:id/button1");
                if (l != null) for (AccessibilityNodeInfo n : l) if (n.isEnabled() && n.isVisibleToUser()) { b = n; break; }
            }
            if (b != null) {
                boolean ok = selfClick(b);
                log("allow: answered Ferry's own " + (perm ? "permission" : "battery") + " prompt with \"" + b.getText() + "\": " + ok);
                if (battery && ok) {
                    expectBatteryUntil = 0;
                    // P1.6 finding 12-11: on the realme "Allow" was pressed yet the exemption stayed off; say which.
                    final android.content.Context app = getApplicationContext();
                    h.postDelayed(() -> log("allow: battery exemption after the press: " + (app.getSystemService(android.os.PowerManager.class)
                            .isIgnoringBatteryOptimizations(app.getPackageName()) ? "on" : "STILL OFF (" + pkg + ")")), 3000);
                }
                if (perm && ok) expectPermUntil = SystemClock.uptimeMillis() + 3_000;   // a request can hold a second box (e.g. SMS, then calls)
                permTries = 0;
                return;
            }
            if (++permTries == 3) log("allow: Ferry's prompt found but no Allow button: " + dump(root));
        }
    };
    private static AccessibilityNodeInfo byText(AccessibilityNodeInfo root, String[] texts) {
        for (String t : texts) {
            List<AccessibilityNodeInfo> l = root.findAccessibilityNodeInfosByText(t);
            if (l == null) continue;
            for (AccessibilityNodeInfo n : l) {
                CharSequence x = n.getText();
                if (x == null || !x.toString().trim().equalsIgnoreCase(t)) continue;
                AccessibilityNodeInfo c = n;
                while (c != null && !c.isClickable()) c = c.getParent();
                if (c != null && c.isEnabled()) return c;
            }
        }
        return null;
    }

    private int acceptTries;
    private final Runnable accept = () -> {
        // The consent is the person's (MirrorConsent): pressed only when they turned it on in Ferry, inside the short window.
        if (!MirrorConsent.mayPress(LinkService.prefs(this).getBoolean(MirrorConsent.PREF, MirrorConsent.DEFAULT),
                expectConsentUntil, SystemClock.uptimeMillis())) return;
        for (AccessibilityWindowInfo w : getWindows()) {
            AccessibilityNodeInfo root = w.getRoot();
            if (root == null) continue;
            String pkg = String.valueOf(root.getPackageName());
            if (pkg.equals(getPackageName())) continue;
            if (SystemClock.uptimeMillis() < personAnswersUntil && pkg.contains("settings")) continue;
            // Only the system's own prompt that names Ferry.
            if (!pkg.contains("systemui") && !pkg.contains("android") && !pkg.contains("oplus") && !pkg.contains("coloros")) continue;
            if (!mentionsFerryPrompt(root)) continue;
            AccessibilityNodeInfo start = findStart(root);
            if (start != null) {
                boolean ok = selfClick(start);
                log("input: pressed \"" + start.getText() + "\" on the screen-share prompt (" + pkg + "): " + ok);
                if (ok) { expectConsentUntil = 0; acceptTries = 0; }
                return;
            }
            if (++acceptTries == 3) log("input: screen-share prompt found but no Start button: " + dump(root));
        }
    };

    private static boolean hasExactText(AccessibilityNodeInfo n, String s) {
        List<AccessibilityNodeInfo> l = n.findAccessibilityNodeInfosByText(s);
        if (l != null) for (AccessibilityNodeInfo x : l) {
            CharSequence t = x.getText();
            if (t != null && t.toString().trim().equals(s)) return true;
        }
        return false;
    }

    private static boolean mentionsFerryPrompt(AccessibilityNodeInfo n) {
        if (hasExactText(n, "Ferry")) return true;
        List<AccessibilityNodeInfo> l = n.findAccessibilityNodeInfosByText("Ferry");
        if (l == null || l.isEmpty()) return false;
        for (AccessibilityNodeInfo x : l) {
            CharSequence t = x.getText(), d = x.getContentDescription();
            if ((t != null && MirrorConsent.isFerryPromptText(t.toString()))
                    || (d != null && MirrorConsent.isFerryPromptText(d.toString()))) return true;
        }
        return false;
    }

    private static boolean mentions(AccessibilityNodeInfo n, String s) {
        List<AccessibilityNodeInfo> l = n.findAccessibilityNodeInfosByText(s);
        if (l == null || l.isEmpty()) return false;
        java.util.regex.Pattern word = java.util.regex.Pattern.compile(
                "(?<![\\p{L}\\p{N}_])" + java.util.regex.Pattern.quote(s) + "(?![\\p{L}\\p{N}_])",
                java.util.regex.Pattern.CASE_INSENSITIVE | java.util.regex.Pattern.UNICODE_CASE);
        for (AccessibilityNodeInfo x : l) {
            CharSequence t = x.getText(), d = x.getContentDescription();
            if ((t != null && word.matcher(t).find()) || (d != null && word.matcher(d).find())) return true;
        }
        return false;
    }

    private static AccessibilityNodeInfo findStart(AccessibilityNodeInfo root) {
        List<AccessibilityNodeInfo> b = root.findAccessibilityNodeInfosByViewId("android:id/button1");
        if (b != null) for (AccessibilityNodeInfo n : b) if (n.isEnabled() && n.isVisibleToUser()) return n;
        for (String t : new String[]{"Start now", "Start", "Share screen", "Allow", "Next", "Begin", "OK"}) {
            List<AccessibilityNodeInfo> l = root.findAccessibilityNodeInfosByText(t);
            if (l == null) continue;
            for (AccessibilityNodeInfo n : l) {
                CharSequence x = n.getText();
                if (x == null || !x.toString().trim().equalsIgnoreCase(t)) continue;
                AccessibilityNodeInfo c = n;
                while (c != null && !c.isClickable()) c = c.getParent();
                if (c != null && c.isEnabled()) return c;
            }
        }
        return null;
    }

    private static String dump(AccessibilityNodeInfo n) {
        StringBuilder b = new StringBuilder();
        dump(n, b, 0);
        return b.length() > 1500 ? b.substring(0, 1500) : b.toString();
    }
    private static void dump(AccessibilityNodeInfo n, StringBuilder b, int depth) {
        if (n == null || depth > 25) return;
        CharSequence t = n.getText();
        if (t != null || n.getViewIdResourceName() != null)
            b.append('[').append(n.getViewIdResourceName()).append(' ').append(t).append(n.isClickable() ? " click" : "").append("] ");
        for (int i = 0; i < n.getChildCount(); i++) dump(n.getChild(i), b, depth + 1);
    }

    // ------------------------------------------------------------------ one live finger

    private GestureDescription.StrokeDescription stroke;   // the segment last dispatched
    private boolean down, inFlight, upPending, moved;
    private float lastX, lastY, tgtX, tgtY;
    private long lastAt;

    /** a: 0 down, 1 move, 2 up. x, y: 0…1 of the screen as it is shown now (current rotation). */
    static void touch(int a, double x, double y, int probe) {
        FerryInput f = instance;
        if (f != null) f.h.post(() -> { f.onProbe(a, probe); f.onTouch(a, x, y); });
    }

    /** Test only (the Mac's timed click, 3.16): when the down and up arrived and when the finger really lifted. */
    private int probeId;
    private long probeDownAt, probeUpAt, probeDownDone, probeUpSent;
    private void onProbe(int a, int probe) {
        if (probe == 0) { if (a == 0) probeId = 0; return; }
        long now = SystemClock.uptimeMillis();
        if (a == 0) { probeId = probe; probeDownAt = now; probeUpAt = 0; probeDownDone = 0; probeUpSent = 0; }
        else if (a == 2 && probe == probeId) probeUpAt = now;
    }
    private void probeLifted() {
        if (probeId == 0 || probeUpAt == 0) return;
        long now = SystemClock.uptimeMillis();
        LinkService s = LinkService.instance;
        // downdone: the down segment's onCompleted, after the down arrived. upsent: the last segment dispatched, after the up
        // arrived (it waits for the previous segment's onCompleted). Together they say where a late lift loses its time.
        if (s != null) s.send(LinkService.json("touch_done").put2("probe", probeId).put2("held", now - probeDownAt).put2("lift", now - probeUpAt)
                .put2("downdone", probeDownDone == 0 ? -1 : probeDownDone - probeDownAt).put2("upsent", probeUpSent == 0 ? -1 : probeUpSent - probeUpAt));
        probeId = 0;
    }

    private void onTouch(int a, double vx, double vy) {
        lastMacInput = SystemClock.uptimeMillis();
        Point p = new Point();
        getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY).getRealSize(p);
        float x = (float) Math.max(0, Math.min(p.x - 1, vx * (p.x - 1)));
        float y = (float) Math.max(0, Math.min(p.y - 1, vy * (p.y - 1)));
        long now = SystemClock.uptimeMillis();
        if (a == 0) {
            // A fresh gesture cancels whatever was still held (a lost "up").
            down = true; upPending = false; moved = false;
            lastX = tgtX = x; lastY = tgtY = y; lastAt = now;
            Path path = new Path(); path.moveTo(x, y);
            stroke = new GestureDescription.StrokeDescription(path, 0, 1, true);
            dispatch(stroke);
            return;
        }
        if (!down) return;
        tgtX = x; tgtY = y; moved = true;
        if (a == 2) upPending = true;
        pump();
    }

    /** Sends the next segment once the previous one has played: last point → newest point, over the real elapsed time. */
    private void pump() {
        if (inFlight || !down || stroke == null) return;
        if (!moved && !upPending) return;
        long now = SystemClock.uptimeMillis();
        // The finger has been held on the phone the whole time already, so a segment must not replay that time again
        // (it used to: every click arrived late by its own length, and a slow click became a long-press).
        // Standing still: lift (or stay) at once. Moving: a short segment, long enough for Android to read the speed.
        boolean still = tgtX == lastX && tgtY == lastY;
        long dur = still ? 1 : Math.max(8, Math.min(upPending ? 40 : 24, now - lastAt));
        Path path = new Path();
        path.moveTo(lastX, lastY);
        path.lineTo(tgtX, tgtY);
        boolean last = upPending;
        try {
            stroke = stroke.continueStroke(path, 0, dur, !last);
        } catch (Exception e) {
            Log.w(TAG, "input: continue failed", e);
            reset();
            return;
        }
        lastX = tgtX; lastY = tgtY; lastAt = now; moved = false;
        if (last) { down = false; upPending = false; if (probeId != 0 && probeUpAt != 0) probeUpSent = SystemClock.uptimeMillis(); }
        dispatch(stroke);
    }

    private void dispatch(GestureDescription.StrokeDescription s) {
        inFlight = true;
        boolean ok = dispatchGesture(new GestureDescription.Builder().addStroke(s).build(), new GestureResultCallback() {
            @Override public void onCompleted(GestureDescription g) {
                inFlight = false;
                if (probeId != 0 && probeDownDone == 0) probeDownDone = SystemClock.uptimeMillis();
                if (!s.willContinue()) { stroke = null; probeLifted(); }
                pump();
            }
            @Override public void onCancelled(GestureDescription g) {
                inFlight = false;
                if (stroke == s) reset();
            }
        }, h);
        if (!ok) { inFlight = false; reset(); }
    }

    private void reset() { down = false; upPending = false; moved = false; stroke = null; }

    // ------------------------------------------------------------------ Universal Control: the Mac's pointer on the phone

    private android.view.View pointerView;
    private final Runnable hidePointer = () -> onPointer(0, 0, 0);
    /** The Mac's mouse is on this phone: its clicks and scrolls are not someone's finger. */
    static volatile boolean ucOn;
    private long scrolledSentAt, edgeSentAt;
    /** On the cable (a real USB mouse): a strip two pixels wide down the left edge that feels Android's own pointer
     *  arriving there, and tells the Mac at what height, so the pointer crosses back exactly where it is. */
    private android.view.View edgeView, doorView;

    /** on: 1 show/move the pointer at x,y (0...1 of the screen as shown), 0 hide it, 2 just report the screen size. */
    static void pointer(int on, double x, double y) {
        FerryInput f = instance;
        if (f == null) { LinkService s = LinkService.instance; if (s != null) s.send(LinkService.json("uc_state").put2("ok", false)); return; }
        f.h.post(() -> f.onPointer(on, x, y));
    }

    private void onPointer(int on, double vx, double vy) {
        android.view.WindowManager wm = getSystemService(android.view.WindowManager.class);
        Point p = new Point();
        getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY).getRealSize(p);
        h.removeCallbacks(hidePointer);
        if (on == 0) {
            ucOn = false;
            if (pointerView != null) { try { wm.removeView(pointerView); } catch (Exception ignored) { } pointerView = null; }
            if (edgeView != null) { h.removeCallbacks(sendEdge); try { wm.removeView(edgeView); } catch (Exception ignored) { } edgeView = null; }
            if (doorView != null) { try { wm.removeView(doorView); } catch (Exception ignored) { } doorView = null; }
            return;
        }
        if (on == 3) { ucOn = true; lastMacInput = SystemClock.uptimeMillis(); showEdge(wm, p); hint(); return; }
        if (on == 1) h.postDelayed(hidePointer, 60_000);     // no Mac movement for a minute: hide it (comes back on the next move)
        if (on == 2 || pointerView == null) {
            LinkService s = LinkService.instance;
            if (s != null) s.send(LinkService.json("uc_state").put2("ok", true).put2("w", p.x).put2("h", p.y));
            if (on == 2) return;
        }
        lastMacInput = SystemClock.uptimeMillis();
        ucOn = true;
        // Android's own pointer picture where the phone has one (the same arrow a USB mouse shows), else a close copy.
        if (USE_SYSTEM_ARROW && sysArrow == null && !sysArrowTried) {
            sysArrowTried = true;
            android.content.res.Resources r = android.content.res.Resources.getSystem();
            for (String n : new String[] { "pointer_arrow_vector", "pointer_arrow" }) {
                try {
                    int id = r.getIdentifier(n, "drawable", "android");
                    if (id != 0) { sysArrow = r.getDrawable(id, null); if (sysArrow != null && sysArrow.getIntrinsicWidth() > 0) { log("pointer: Android's own arrow (" + n + ")"); break; } }
                } catch (Exception e) { sysArrow = null; }
                sysArrow = null;
            }
        }
        final android.graphics.drawable.Drawable sys = sysArrow;
        // The system arrow at its own size (its tip a fifth of the way in), or ours at 28 dp (tip at 2/28).
        int size = sys != null ? Math.max(sys.getIntrinsicWidth(), sys.getIntrinsicHeight()) : Math.round(28 * getResources().getDisplayMetrics().density);
        int tip = sys != null ? Math.round(size * 5 / 24f) : Math.round(2 * size / 28f);
        if (pointerView == null) {
            pointerView = new android.view.View(this) {
                final android.graphics.Paint fill = new android.graphics.Paint(android.graphics.Paint.ANTI_ALIAS_FLAG);
                final android.graphics.Path arrow = new android.graphics.Path();
                @Override protected void onDraw(android.graphics.Canvas c) {
                    if (sys != null) { sys.setBounds(0, 0, sys.getIntrinsicWidth(), sys.getIntrinsicHeight()); sys.draw(c); return; }
                    float u = getWidth() / 28f;
                    arrow.reset(); arrow.moveTo(2 * u, 2 * u); arrow.lineTo(2 * u, 22 * u); arrow.lineTo(7.5f * u, 17 * u);
                    arrow.lineTo(11 * u, 25 * u); arrow.lineTo(14.5f * u, 23.5f * u); arrow.lineTo(11 * u, 16 * u); arrow.lineTo(18 * u, 16 * u); arrow.close();
                    fill.setStyle(android.graphics.Paint.Style.FILL); fill.setColor(0xFFFFFFFF); c.drawPath(arrow, fill);   // Android's own pointer: white, dark edge
                    fill.setStyle(android.graphics.Paint.Style.STROKE); fill.setStrokeWidth(1.3f * u); fill.setColor(0xFF202020); c.drawPath(arrow, fill);
                }
            };
            android.view.WindowManager.LayoutParams lp = new android.view.WindowManager.LayoutParams(size, size,
                    android.view.WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                    android.view.WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE | android.view.WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE
                            | android.view.WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN | android.view.WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                    android.graphics.PixelFormat.TRANSLUCENT);
            lp.gravity = android.view.Gravity.TOP | android.view.Gravity.START;
            lp.layoutInDisplayCutoutMode = android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
            try { wm.addView(pointerView, lp); } catch (Exception e) { log("pointer: " + e); pointerView = null; return; }
            hint();
            log("pointer: shown");
        }
        android.view.WindowManager.LayoutParams lp = (android.view.WindowManager.LayoutParams) pointerView.getLayoutParams();
        lp.x = (int) Math.round(Math.max(0, Math.min(1, vx)) * (p.x - 1)) - tip;
        lp.y = (int) Math.round(Math.max(0, Math.min(1, vy)) * (p.y - 1)) - tip;
        try { wm.updateViewLayout(pointerView, lp); } catch (Exception ignored) { }
    }
    /** Off until one look confirms where the system picture's tip is (a click must land on the visible tip). */
    private static final boolean USE_SYSTEM_ARROW = false;
    private android.graphics.drawable.Drawable sysArrow;
    private boolean sysArrowTried;

    /** Say what just happened, at most every 10 minutes. */
    private void hint() {
        long now = SystemClock.uptimeMillis();
        if (now - pointerHintAt > 10 * 60_000L || pointerHintAt == 0) {
            pointerHintAt = now;
            android.widget.Toast.makeText(this, "Your Mac's mouse and keyboard are on this phone. Push left past the edge to go back.", android.widget.Toast.LENGTH_LONG).show();
        }
    }

    private boolean edgeLastIn; private double edgeLastY;
    private final Runnable sendEdge = () -> {
        edgeSentAt = SystemClock.uptimeMillis();
        LinkService s = LinkService.instance;
        if (s != null) s.send(LinkService.json("uc_edge").put2("in", edgeLastIn).put2("y", edgeLastY));
    };

    /** 12-12 (owner: "portrait and landscape"): the phone turned while the Mac's mouse is on it: tell the Mac the new
     *  size, so moves, drags and scrolls keep their pace and direction instead of using the old orientation's. */
    @Override public void onConfigurationChanged(android.content.res.Configuration c) {
        super.onConfigurationChanged(c);
        if (!ucOn) return;
        h.postDelayed(() -> {
            Point p = new Point();
            getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY).getRealSize(p);
            LinkService s = LinkService.instance;
            if (s != null) s.send(LinkService.json("uc_state").put2("ok", true).put2("w", p.x).put2("h", p.y));
            log("pointer: the phone turned, now " + p.x + "x" + p.y);
        }, 150);
    }

    private void showEdge(android.view.WindowManager wm, Point p) {
        if (edgeView != null) return;
        edgeView = new android.view.View(this);
        edgeView.setOnHoverListener((v, ev) -> {
            int a = ev.getActionMasked();
            long now = SystemClock.uptimeMillis();
            boolean in = a != android.view.MotionEvent.ACTION_HOVER_EXIT;
            int hgt = v.getRootView().getHeight();
            edgeLastIn = in; edgeLastY = hgt > 0 ? ev.getRawY() / hgt : 0.5;
            h.removeCallbacks(sendEdge);
            // At most every 25 ms, and always the last one (the place the pointer stopped is the one that matters).
            if (in && a == android.view.MotionEvent.ACTION_HOVER_MOVE && now - edgeSentAt < 25) h.postDelayed(sendEdge, 25 - (now - edgeSentAt));
            else sendEdge.run();
            return true;
        });
        android.view.WindowManager.LayoutParams lp = new android.view.WindowManager.LayoutParams(2, android.view.WindowManager.LayoutParams.MATCH_PARENT,
                android.view.WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                android.view.WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | android.view.WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN
                        | android.view.WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                android.graphics.PixelFormat.TRANSLUCENT);
        lp.gravity = android.view.Gravity.TOP | android.view.Gravity.START;
        lp.layoutInDisplayCutoutMode = android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        try { wm.addView(edgeView, lp); log("pointer: edge sensor on"); } catch (Exception e) { log("pointer: edge sensor: " + e); edgeView = null; }
        // 12-12 (owner: "it should clearly know where it is"): a soft glowing line on this edge while the Mac's mouse is
        // here, the way back to the Mac (its own right edge glows too). Only a sign: it takes no touch or hover.
        if (doorView == null) {
            doorView = new android.view.View(this);
            doorView.setBackground(new android.graphics.drawable.GradientDrawable(android.graphics.drawable.GradientDrawable.Orientation.LEFT_RIGHT,
                    new int[] { 0xE04C8DF6, 0x004C8DF6 }));
            int dw = Math.round(6 * getResources().getDisplayMetrics().density);
            android.view.WindowManager.LayoutParams dl = new android.view.WindowManager.LayoutParams(dw, android.view.WindowManager.LayoutParams.MATCH_PARENT,
                    android.view.WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
                    android.view.WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE | android.view.WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
                            | android.view.WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN | android.view.WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
                    android.graphics.PixelFormat.TRANSLUCENT);
            dl.gravity = android.view.Gravity.TOP | android.view.Gravity.START;
            dl.layoutInDisplayCutoutMode = android.view.WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
            try { wm.addView(doorView, dl); } catch (Exception e) { doorView = null; }
        }
    }

    // ------------------------------------------------------------------ buttons and typing

    private long noFieldAt, pointerHintAt;
    /** Typing from the Mac with no text box selected on the phone: say so once, instead of dropping keys silently. */
    private void noField() {
        long now = SystemClock.uptimeMillis();
        if (now - noFieldAt < 4000) return;
        noFieldAt = now;
        android.widget.Toast.makeText(this, "Click a text box on the phone first", android.widget.Toast.LENGTH_SHORT).show();
        log("input: typing with no text box selected (hint shown)");
    }

    static void key(String k) {
        FerryInput f = instance;
        if (f != null) f.h.post(() -> f.onKey(k));
    }

    private void onKey(String k) {
        lastMacInput = SystemClock.uptimeMillis();
        switch (k) {
            case "back": performGlobalAction(GLOBAL_ACTION_BACK); return;
            case "home": performGlobalAction(GLOBAL_ACTION_HOME); return;
            case "closeshade": performGlobalAction(GLOBAL_ACTION_DISMISS_NOTIFICATION_SHADE); return;
            case "recents": performGlobalAction(GLOBAL_ACTION_RECENTS); return;
            case "notifications": performGlobalAction(GLOBAL_ACTION_NOTIFICATIONS); return;
            case "lock": performGlobalAction(GLOBAL_ACTION_LOCK_SCREEN); return;
            default: break;
        }
        AccessibilityNodeInfo n = findFocus(AccessibilityNodeInfo.FOCUS_INPUT);
        if (n == null) { if (!k.equals("enter")) noField(); return; }
        switch (k) {
            case "enter":
                if (!n.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.getId())) insert(n, "\n");
                break;
            case "backspace": edit(n, -1); break;
            case "delete": edit(n, +1); break;
            case "paste": n.performAction(AccessibilityNodeInfo.ACTION_PASTE); break;
            case "copy": n.performAction(AccessibilityNodeInfo.ACTION_COPY); break;
            case "cut": n.performAction(AccessibilityNodeInfo.ACTION_CUT); break;
            case "selectall": {
                CharSequence t = text(n);
                Bundle b = new Bundle();
                b.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, 0);
                b.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, t.length());
                n.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, b);
                break;
            }
            case "left": case "right": {
                int s = Math.max(0, n.getTextSelectionStart());
                int to = Math.max(0, Math.min(text(n).length(), s + (k.equals("left") ? -1 : 1)));
                select(n, to, to);
                break;
            }
            case "home_key": select(n, 0, 0); break;
            case "end_key": { int len = text(n).length(); select(n, len, len); break; }
            case "up": case "down": {
                CharSequence t = text(n);
                int s = Math.max(0, Math.min(t.length(), n.getTextSelectionStart()));
                if (k.equals("up")) {
                    int nl = t.toString().lastIndexOf('\n', Math.max(0, s - 1));
                    select(n, nl >= 0 ? nl : 0, nl >= 0 ? nl : 0);
                } else {
                    int nl = t.toString().indexOf('\n', s);
                    int to = nl >= 0 ? Math.min(t.length(), nl + 1) : t.length();
                    select(n, to, to);
                }
                break;
            }
            case "tab": {
                AccessibilityNodeInfo next = n.focusSearch(android.view.View.FOCUS_FORWARD);
                if (next != null) next.performAction(AccessibilityNodeInfo.ACTION_FOCUS);
                else insert(n, "\t");
                break;
            }
            case "pageup": case "pagedown": {
                int act = k.equals("pageup") ? AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD : AccessibilityNodeInfo.ACTION_SCROLL_FORWARD;
                AccessibilityNodeInfo p = n;
                while (p != null && !p.performAction(act)) p = p.getParent();
                break;
            }
            default: break;
        }
    }

    static void text(String s) {
        FerryInput f = instance;
        if (f != null) f.h.post(() -> {
            lastMacInput = SystemClock.uptimeMillis();
            AccessibilityNodeInfo n = f.findFocus(AccessibilityNodeInfo.FOCUS_INPUT);
            if (n != null) f.insert(n, s); else f.noField();
        });
    }

    private static CharSequence text(AccessibilityNodeInfo n) {
        CharSequence t = n.getText();
        return t == null || n.isShowingHintText() ? "" : t;
    }

    private void insert(AccessibilityNodeInfo n, String s) {
        CharSequence t = text(n);
        int a = n.getTextSelectionStart(), b = n.getTextSelectionEnd();
        if (a < 0 || b < 0 || a > t.length() || b > t.length()) { a = b = t.length(); }
        if (a > b) { int c = a; a = b; b = c; }
        String out = t.subSequence(0, a) + s + t.subSequence(b, t.length());
        setText(n, out, a + s.length());
    }

    private void edit(AccessibilityNodeInfo n, int dir) {
        CharSequence t = text(n);
        int a = n.getTextSelectionStart(), b = n.getTextSelectionEnd();
        if (a < 0 || b < 0 || a > t.length() || b > t.length()) { a = b = t.length(); }
        if (a > b) { int c = a; a = b; b = c; }
        if (a == b) {
            if (dir < 0 && a > 0) a = Character.isLowSurrogate(t.charAt(a - 1)) && a > 1 ? a - 2 : a - 1;
            else if (dir > 0 && b < t.length()) b = Character.isHighSurrogate(t.charAt(b)) && b + 1 < t.length() ? b + 2 : b + 1;
            else return;
        }
        setText(n, t.subSequence(0, a).toString() + t.subSequence(b, t.length()), a);
    }

    private void setText(AccessibilityNodeInfo n, String s, int cursor) {
        Bundle b = new Bundle();
        b.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, s);
        n.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, b);
        n.refresh();
        select(n, cursor, cursor);
    }

    private static void select(AccessibilityNodeInfo n, int a, int b) {
        Bundle sel = new Bundle();
        sel.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_START_INT, a);
        sel.putInt(AccessibilityNodeInfo.ACTION_ARGUMENT_SELECTION_END_INT, b);
        n.performAction(AccessibilityNodeInfo.ACTION_SET_SELECTION, sel);
    }

    // ------------------------------------------------------------------ unlocking from the Mac

    /**
     * The phone is locked and the Mac's user typed the PIN or password into Ferry's box on the Mac: bring up the
     * lock screen's keypad and enter it there, the same keys a finger would press. The code is never stored or logged.
     */
    static void unlock(String code) {
        FerryInput f = instance;
        if (f == null) { sendUnlock(false, "Turn on Ferry: use from Mac on the phone first"); return; }
        f.h.post(() -> f.startUnlock(code));
    }

    private void startUnlock(String code) {
        android.app.KeyguardManager km = getSystemService(android.app.KeyguardManager.class);
        if (!km.isKeyguardLocked()) { sendUnlock(true, ""); return; }
        // A dark screen has no keypad: wake it first, at the lowest brightness so it barely lights up.
        // 12-12 owner: "kind of slow", and once "no keypad" after 3 swipes 800 ms apart. Now it looks every 150 ms and
        // swipes again every 1.2 s, up to 5 times: faster when the pad comes quickly, more patient when it doesn't.
        long wait = wakeDim() ? 250 : 0;
        h.postDelayed(() -> findPad(code, 0, 0), wait);
    }

    private void findPad(String code, int swipes, int polls) {
        if (keypad() != null) { enterCode(code, 3); return; }
        if (polls == 0 || polls >= 8) {
            if (swipes >= 5) { enterCode(code, 3); return; }      // logs what the screen shows and tells the Mac
            swipeUp();
            h.postDelayed(() -> findPad(code, swipes + 1, 1), 300);
            return;
        }
        h.postDelayed(() -> findPad(code, swipes, polls + 1), 150);
    }

    /** Answers as soon as Android says unlocked (it waited a fixed 1.35 s); presses Enter once for PINs that need it. */
    private void waitUnlocked(AccessibilityNodeInfo pad, int polls) {
        boolean locked = getSystemService(android.app.KeyguardManager.class).isKeyguardLocked();
        if (!locked || polls >= 16) { checkUnlocked(); return; }
        if (polls == 3 && pad != null) pressEnter(pad);
        h.postDelayed(() -> waitUnlocked(pad, polls + 1), 150);
    }

    /** Turns the screen on (dimmed) if it is off. True if it had to. */
    private boolean wakeDim() {
        android.os.PowerManager pm = getSystemService(android.os.PowerManager.class);
        if (pm.isInteractive()) return false;
        MirrorService.dimScreen(this);
        android.os.PowerManager.WakeLock w = pm.newWakeLock(android.os.PowerManager.SCREEN_DIM_WAKE_LOCK
                | android.os.PowerManager.ACQUIRE_CAUSES_WAKEUP, "ferry:unlock");
        w.acquire(8000);
        return true;
    }

    /** Test from the Mac: wake the phone and find its keypad, pressing no key. */
    static void probeUnlock() {
        FerryInput f = instance;
        if (f == null) return;
        f.h.post(() -> {
            if (!f.getSystemService(android.app.KeyguardManager.class).isKeyguardLocked()) { log("unlock probe: phone is not locked, nothing to do"); return; }
            boolean woke = f.wakeDim();
            f.h.postDelayed(() -> {
                if (f.keypad() == null) f.swipeUp();
                f.h.postDelayed(() -> {
                    AccessibilityNodeInfo k = f.keypad();
                    int digits = 0;
                    AccessibilityNodeInfo root = null;
                    for (AccessibilityWindowInfo w : f.getWindows()) { AccessibilityNodeInfo r = w.getRoot(); if (r != null && key(r, "5") != null) root = r; }
                    if (root != null) for (int i = 0; i <= 9; i++) if (key(root, String.valueOf(i)) != null) digits++;
                    log("unlock probe: woke=" + woke + " screenOn=" + f.getSystemService(android.os.PowerManager.class).isInteractive()
                            + " keypad=" + (k != null) + " digits=" + digits + "/10"
                            + (k != null && k.isPassword() ? " passwordField" : "") + (k == null ? " " + f.shape() : ""));
                    MirrorService.restoreBrightness(f);
                }, 900);
            }, woke ? 600 : 0);
        });
    }

    private void swipeUp() {
        Point p = new Point();
        getSystemService(DisplayManager.class).getDisplay(Display.DEFAULT_DISPLAY).getRealSize(p);
        Path path = new Path();
        path.moveTo(p.x / 2f, p.y * 0.85f);
        path.lineTo(p.x / 2f, p.y * 0.30f);
        dispatchGesture(new GestureDescription.Builder().addStroke(new GestureDescription.StrokeDescription(path, 0, 220)).build(), null, h);
    }

    // Secondary VirtualDisplay touch routing (API 30+, minSdk 33) for floating Mac app windows.
    private static final java.util.Map<Integer, float[]> vdDownXY = new java.util.concurrent.ConcurrentHashMap<>();
    static boolean dispatchOnDisplay(int displayId, int action, float nx, float ny, int width, int height) {
        FerryInput f = instance;
        if (f == null || displayId <= Display.DEFAULT_DISPLAY || width <= 0 || height <= 0) return false;
        float x = Math.max(0f, Math.min(width - 1f, nx * width));
        float y = Math.max(0f, Math.min(height - 1f, ny * height));
        if (action == 0) {
            vdDownXY.put(displayId, new float[]{x, y});
            return true;
        }
        if (action == 2) {
            float[] start = vdDownXY.remove(displayId);
            if (start == null) start = new float[]{x, y};
            Path p = new Path();
            p.moveTo(start[0], start[1]);
            float dx = Math.abs(x - start[0]), dy = Math.abs(y - start[1]);
            long dur = (dx < 6f && dy < 6f) ? 45L : 160L;
            if (dur > 45L) p.lineTo(x, y);
            GestureDescription g = new GestureDescription.Builder()
                    .setDisplayId(displayId)
                    .addStroke(new GestureDescription.StrokeDescription(p, 0, dur))
                    .build();
            return f.dispatchGesture(g, null, f.h);
        }
        return false;
    }

    static void clearDisplayTouch(int displayId) {
        vdDownXY.remove(displayId);
    }

    /** The lock screen's PIN/password entry: the password field, or the "5" key of the PIN pad. */
    private AccessibilityNodeInfo keypad() {
        for (AccessibilityWindowInfo w : getWindows()) {
            AccessibilityNodeInfo r = w.getRoot();
            if (r == null) continue;
            AccessibilityNodeInfo n = find(r, x -> x.isPassword() && x.isEditable());
            if (n != null) return n;
            n = key(r, "5");
            if (n != null) return n;
        }
        return null;
    }

    private void enterCode(String code, int attempt) {
        AccessibilityNodeInfo pw = null;
        AccessibilityNodeInfo root = null;
        for (AccessibilityWindowInfo w : getWindows()) {
            AccessibilityNodeInfo r = w.getRoot();
            if (r == null) continue;
            AccessibilityNodeInfo n = find(r, x -> x.isPassword() && x.isEditable());
            if (n != null) { pw = n; root = r; break; }
            if (key(r, "5") != null) { root = r; break; }
        }
        if (root == null) {
            if (attempt < 3) { swipeUp(); h.postDelayed(() -> enterCode(code, attempt + 1), 800); return; }
            log("unlock: no keypad on the lock screen; " + shape());
            sendUnlock(false, "Couldn't find the phone's keypad. Unlock the phone by hand once, then try again.");
            return;
        }
        if (pw != null && !code.chars().allMatch(Character::isDigit) || pw != null && key(root, "5") == null) {
            Bundle b = new Bundle();
            b.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, code);
            pw.performAction(AccessibilityNodeInfo.ACTION_FOCUS);
            pw.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, b);
            if (!pw.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.getId())) pressEnter(root);
            h.postDelayed(() -> waitUnlocked(null, 0), 150);
            return;
        }
        final AccessibilityNodeInfo pad = root;
        for (int i = 0; i < code.length(); i++) {
            String d = String.valueOf(code.charAt(i));
            if (key(pad, d) == null) { log("unlock: the keypad has no key for one of the characters; " + shape()); sendUnlock(false, "The phone's keypad doesn't match. Unlock the phone by hand this time."); return; }
        }
        typeKeys(pad, code, 0);
    }

    private void typeKeys(AccessibilityNodeInfo pad, String code, int i) {
        if (i == code.length()) { h.postDelayed(() -> waitUnlocked(pad, 0), 150); return; }   // Enter at ~0.6 s if still locked
        AccessibilityNodeInfo k = key(pad, String.valueOf(code.charAt(i)));
        if (k != null) selfClick(k);
        h.postDelayed(() -> typeKeys(pad, code, i + 1), 70);
    }

    private void pressEnter(AccessibilityNodeInfo root) {
        for (String t : new String[]{"Enter", "OK", "Done", "Confirm", "Unlock", "Go", "Next"}) {
            AccessibilityNodeInfo k = key(root, t);
            if (k != null) { selfClick(k); return; }
        }
    }

    private void checkUnlocked() {
        boolean locked = getSystemService(android.app.KeyguardManager.class).isKeyguardLocked();
        if (!locked) LinkService.relockWhenDone = true;     // the Mac unlocked it: lock it again when the Mac is done
        log("unlock: " + (locked ? "still locked" : "unlocked"));
        if (locked) MirrorService.restoreBrightness(this);
        sendUnlock(!locked, locked ? "Wrong PIN or password? Check it and try again." : "");
        // P1.7 12-12: unlocked by the Mac's PIN box: start sharing here too (the unlock broadcast didn't on ColorOS).
        LinkService s = LinkService.instance;
        if (!locked && s != null && LinkService.macWantsMirror && MirrorService.instance == null) {
            log("mirror: unlocked from the Mac, sharing the screen");
            h.postDelayed(() -> { if (LinkService.macWantsMirror && MirrorService.instance == null) s.askMirror(); }, 400);
        }
    }

    private static void sendUnlock(boolean ok, String why) {
        LinkService s = LinkService.instance;
        if (s != null) s.send(LinkService.json("unlock_result").put2("ok", ok).put2("why", why));
    }

    /** A clickable node whose text or description is exactly t (case-insensitive), or whose own label starts with it. */
    private static AccessibilityNodeInfo key(AccessibilityNodeInfo root, String t) {
        return find(root, n -> {
            CharSequence x = n.getText(), d = n.getContentDescription();
            boolean match = (x != null && x.toString().trim().equalsIgnoreCase(t))
                    || (d != null && (d.toString().trim().equalsIgnoreCase(t) || d.toString().trim().startsWith(t + ",") || d.toString().trim().startsWith(t + " ")));
            if (!match) return false;
            AccessibilityNodeInfo c = n;
            while (c != null && !c.isClickable()) c = c.getParent();
            return c != null;
        }, true);
    }

    private interface Test { boolean ok(AccessibilityNodeInfo n); }
    private static AccessibilityNodeInfo find(AccessibilityNodeInfo r, Test t) { return find(r, t, false); }
    /** Depth-first search; with clickableParent the match is returned as its nearest clickable ancestor. */
    private static AccessibilityNodeInfo find(AccessibilityNodeInfo r, Test t, boolean clickableParent) {
        if (r == null) return null;
        java.util.ArrayDeque<AccessibilityNodeInfo> q = new java.util.ArrayDeque<>();
        q.add(r);
        int seen = 0;
        while (!q.isEmpty() && seen++ < 2000) {
            AccessibilityNodeInfo n = q.poll();
            if (t.ok(n)) {
                if (!clickableParent) return n;
                AccessibilityNodeInfo c = n;
                while (c != null && !c.isClickable()) c = c.getParent();
                return c;
            }
            for (int i = 0; i < n.getChildCount(); i++) { AccessibilityNodeInfo c = n.getChild(i); if (c != null) q.add(c); }
        }
        return null;
    }

    /** What the lock screen looks like, for the log: view ids and short labels only (never notification text). */
    private String shape() {
        StringBuilder b = new StringBuilder();
        for (AccessibilityWindowInfo w : getWindows()) {
            AccessibilityNodeInfo r = w.getRoot();
            if (r == null) continue;
            b.append("{").append(r.getPackageName()).append(": ");
            java.util.ArrayDeque<AccessibilityNodeInfo> q = new java.util.ArrayDeque<>();
            q.add(r);
            int seen = 0;
            while (!q.isEmpty() && seen++ < 400 && b.length() < 2500) {
                AccessibilityNodeInfo n = q.poll();
                CharSequence x = n.getText(), d = n.getContentDescription();
                String id = n.getViewIdResourceName();
                String lab = x != null && x.length() <= 8 ? x.toString() : d != null && d.length() <= 12 ? d.toString() : null;
                if (id != null || (lab != null && n.isClickable()))
                    b.append(id == null ? "" : id.replaceAll(".*:id/", "")).append(lab == null ? "" : "=" + lab).append(n.isClickable() ? "*" : "").append(n.isPassword() ? "(pw)" : "").append(' ');
                for (int i = 0; i < n.getChildCount(); i++) { AccessibilityNodeInfo c = n.getChild(i); if (c != null) q.add(c); }
            }
            b.append("} ");
        }
        return b.toString();
    }

    /** Logs here and on the Mac (Ferry's log), so it can be read without a cable. */
    /** Lines logged while no link was up (or as one died): the Mac hears them at the next session, so a cable
     *  session's last words are not lost. */
    /** Kept until a session is known to have reached the Mac (HeldLog): a session the Mac turns away loses nothing. */
    static final HeldLog held = new HeldLog();
    private static String timed(String m) { return new java.text.SimpleDateFormat("HH:mm:ss", java.util.Locale.US).format(new java.util.Date()) + " " + m; }
    static void log(String m) { log(m, false); }
    static void log(String m, boolean dying) {
        Log.i(TAG, m);
        LinkService s = LinkService.instance;
        Object l = s == null ? null : s.currentLink();
        if (s != null && !dying && l != null && s.linkUp()) {
            if (held.unconfirmed(l)) held.sentLive(l, timed(m));     // not surely at the Mac yet: kept too
            s.send(LinkService.json("log").put2("m", m)); return;
        }
        held.hold(timed(m));
    }
    /** At a session: every held line goes into it, and stays held until the session is confirmed (or comes back). */
    static void flushHeld(Object session) {
        LinkService s = LinkService.instance;
        if (s == null) return;
        for (String t : held.flush(session)) s.send(LinkService.json("log").put2("m", "earlier (" + t + ")"));
    }
}
