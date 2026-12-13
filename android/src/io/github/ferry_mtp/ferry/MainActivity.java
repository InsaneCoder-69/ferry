package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.app.Activity;
import android.content.ComponentName;
import android.content.Intent;
import android.net.Uri;
import android.net.nsd.NsdManager;
import android.net.nsd.NsdServiceInfo;
import android.os.Bundle;
import android.os.PowerManager;
import android.provider.Settings;
import android.text.InputType;
import android.util.Log;
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import android.widget.Toast;
import java.util.LinkedHashMap;
import java.util.Map;

/** Pairing and setup. Everything else runs in LinkService. Plain Views: no AndroidX, keeps the APK tiny. */
public class MainActivity extends Activity {
    private static MainActivity visible;
    private TextView status;
    private LinearLayout macs;
    private EditText code, host;
    private LinearLayout pairBox, setup;
    private TextView statusDetail;
    private Button setupHeader;
    private boolean setupOpen, night;
    private float dp = 1;
    private final Map<String, String> found = new LinkedHashMap<>();
    private NsdManager.DiscoveryListener discovery;

    static void refreshIfVisible() { if (visible != null) visible.refresh(); }

    /** The Mac's Recent Photos asked for access. */
    private void askPhotosIfAsked(Intent i) {
        if (i != null && i.getBooleanExtra("askPhotos", false) && !RecentPhotos.allowed(this))
            askPermissions(new String[]{Manifest.permission.READ_MEDIA_IMAGES}, 6);
        String[] want = i == null ? null : i.getStringArrayExtra("askPerms");      // a feature used from the Mac needs these
        if (want != null && !has(want)) {
            Toast.makeText(this, i.getStringExtra("why") != null ? i.getStringExtra("why") : "Allow this for the feature you used", Toast.LENGTH_LONG).show();
            askPermissions(want, 8);
        }
        if (i != null && i.getBooleanExtra("askSms", false) && !SmsThreads.allowed(this))
            // The whole SMS group at once: Android shows it as one dialog, and RECEIVE_SMS is what brings one-time codes to
            // the Mac on Android 15+, where code notifications reach Ferry with their text hidden.
            askPermissions(new String[]{Manifest.permission.READ_SMS, Manifest.permission.RECEIVE_SMS, Manifest.permission.SEND_SMS,
                    Manifest.permission.READ_CONTACTS}, 7);
    }

    private boolean notifAsked;
    private boolean needsNotifAsk() {
        return android.os.Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != 0;
    }

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        askPhotosIfAsked(getIntent());
        // A new person is asked after pairing, when the pair section has said why (P1.9: the box came first, unexplained).
        if (needsNotifAsk() && LinkService.isPaired(this)) { notifAsked = true; askPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1); }
        startForegroundService(new Intent(this, LinkService.class));

        int pad = (int) (20 * getResources().getDisplayMetrics().density);
        dp = getResources().getDisplayMetrics().density;
        night = (getResources().getConfiguration().uiMode & android.content.res.Configuration.UI_MODE_NIGHT_MASK) == android.content.res.Configuration.UI_MODE_NIGHT_YES;
        LinearLayout col = new LinearLayout(this); this.col = col;
        col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(pad, pad * 2, pad, pad);
        TextView title = new TextView(this); title.setText("Ferry"); title.setTextSize(30); title.setTypeface(android.graphics.Typeface.DEFAULT_BOLD); col.addView(title);
        title.setAccessibilityHeading(true);

        // Connection card: which Mac, and whether it's live.
        LinearLayout card = new LinearLayout(this); card.setOrientation(LinearLayout.VERTICAL); statusCard = card;
        card.setBackground(rounded(night ? 0xFF22302A : 0xFFE6F2EC)); card.setPadding(pad, pad * 3 / 4, pad, pad * 3 / 4);
        status = new TextView(this); status.setTextSize(17); card.addView(status);
        statusDetail = new TextView(this); statusDetail.setTextSize(13); statusDetail.setAlpha(0.75f); card.addView(statusDetail);
        LinearLayout.LayoutParams cardLp = new LinearLayout.LayoutParams(-1, -2); cardLp.setMargins(0, pad / 2, 0, 0);
        col.addView(card, cardLp);
        buildTransfers();
        col.addView(xferBox);

        col.addView(label("SEND TO YOUR MAC"));
        col.addView(row(tile("📋", "Clipboard", "What you copied, now on the Mac", v -> startActivity(new Intent(this, ClipActivity.class))),
                        tile("📄", "Files", "Pick any files to send", v -> startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT)
                                .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), PICK_FILE))));
        col.addView(row(tile("🖥", "This screen", "Show it; control it from the Mac", v -> macOpen("screen")),
                        tile("📡", "Quick Share", "Send to any device nearby", v -> openQuickShare())));
        col.addView(label("OPEN ON YOUR MAC"));
        col.addView(row(tile("💬", "Messages", "Read and send texts on the Mac", v -> macOpen("messages")),
                        tile("👥", "Contacts", "Call or text anyone from the Mac", v -> macOpen("contacts"))));
        col.addView(row(tile("🖼", "Photos", "This phone's newest photos on the Mac", v -> macOpen("photos")),
                        tile("📁", "Phone files", "Browse this phone from the Mac", v -> macOpen("files"))));
        col.addView(label("ON THIS PHONE"));
        col.addView(row(tile("🔌", "Wired internet", "Share this phone's internet with the Mac over the USB cable", v -> {
                            int st = FerryInput.usbTetherState(this);
                            String say = st == -1 ? "Plug this phone into the Mac with a USB cable first."
                                    : st == 1 ? "Wired internet is already on. The Mac is using this phone's internet."
                                    : !FerryInput.on() ? "Turn on \"USB tethering\" here. Ferry on the Mac does the rest." : null;
                            if (say != null) android.widget.Toast.makeText(this, say, android.widget.Toast.LENGTH_LONG).show();
                            if (st == 0) FerryInput.usbTether(this, true);
                        }),
                        tile("📶", "Hotspot", "Turn it on here, or one click on the Mac (Join Phone Hotspot)", v -> startActivity(HotspotHelper.settingsIntent(this)))));
        col.addView(row(tile("🔗", "Pair a Mac", "Add or switch Mac", v -> pairBox.setVisibility(pairBox.getVisibility() == View.VISIBLE ? View.GONE : View.VISIBLE)),
                        new View(this)));

        pairBox = new LinearLayout(this); pairBox.setOrientation(LinearLayout.VERTICAL);
        pairBox.addView(label("On the Mac: Ferry → Pair a Phone. Then tap the Mac here and type the 6-digit code."
                + " Once paired, Android asks " + (needsNotifAsk() ? "to let Ferry show notifications (the link's status and what the Mac sends), then " : "")
                + "to let it run in the background, so it stays connected while the phone sleeps."));
        macs = new LinearLayout(this); macs.setOrientation(LinearLayout.VERTICAL); pairBox.addView(macs);
        host = new EditText(this); host.setHint("Or type the Mac's IP address"); host.setInputType(InputType.TYPE_CLASS_PHONE); pairBox.addView(host);
        code = new EditText(this); code.setHint("6-digit code"); code.setInputType(InputType.TYPE_CLASS_NUMBER); pairBox.addView(code);
        pairBox.addView(button("Pair", v -> pair(host.getText().toString().trim())));
        // Device keyring: no code; the Mac asks its person to confirm with the number shown here.
        pairBox.addView(label("No code? Tap the Mac, then Join. Click Add on the Mac when both show the same number."));
        pairBox.addView(button("Join without a code", v -> join(host.getText().toString().trim())));
        pairBox.setVisibility(LinkService.isPaired(this) ? View.GONE : View.VISIBLE);
        // Not paired yet: nothing else here works, so pairing comes first, right under the status card.
        if (LinkService.isPaired(this)) col.addView(pairBox); else col.addView(pairBox, col.indexOfChild(card) + 1);

        col.addView(label("FROM THE MAC, NO TAPS NEEDED"));
        col.addView(label("• Notifications appear on the Mac; reply from there\n• Clipboard and files both ways\n• See and control this screen\n• Incoming calls and texts; one-time codes too once Text messages is allowed\n• Ring this phone; lock the Mac when you walk away\n• Continue on the Mac the page this phone's browser has open\n• Do Not Disturb follows between this phone and the Mac\n• Use this phone from the Mac's keyboard and mouse past the screen's right edge (the Mac's one switch)"));

        setupHeader = new Button(this); setupHeader.setAllCaps(false); setupHeader.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        setupHeader.setOnClickListener(v -> { setupOpen = !setupOpen; refresh(); });
        LinearLayout.LayoutParams shLp = new LinearLayout.LayoutParams(-1, -2); shLp.setMargins(0, pad, 0, 0);
        col.addView(setupHeader, shLp);
        setup = new LinearLayout(this); setup.setOrientation(LinearLayout.VERTICAL); col.addView(setup);
        extrasHeader = new Button(this); extrasHeader.setAllCaps(false); extrasHeader.setGravity(Gravity.START | Gravity.CENTER_VERTICAL);
        extrasHeader.setAlpha(0.8f);
        extrasHeader.setOnClickListener(v -> { extrasOpen = !extrasOpen; refresh(); });
        col.addView(extrasHeader);
        extras = new LinearLayout(this); extras.setOrientation(LinearLayout.VERTICAL); col.addView(extras);
        Button lg = button("Share a log for a bug report", v -> shareLog()); lg.setAlpha(0.8f); col.addView(lg);
        Button fg = button("Forget every Mac (lost or stolen Mac)", v -> confirmForget()); fg.setAlpha(0.8f); col.addView(fg);

        ScrollView sv = new ScrollView(this); sv.addView(col); scroll = sv;
        // Android 15+ draws apps edge to edge: keep the content clear of the status and navigation bars.
        if (getActionBar() != null) getActionBar().hide();
        sv.setFitsSystemWindows(true);
        setContentView(sv);

        handlePairIntent(getIntent());
        showTransfersIfAsked(getIntent());
    }

    @Override protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        android.util.Log.i(LinkService.TAG, "onNewIntent extras=" + (i.getExtras() == null ? "none" : i.getExtras().keySet()));
        setIntent(i);
        handlePairIntent(i);
        askPhotosIfAsked(i);
        showTransfersIfAsked(i);
    }

    /**
     * Deep link (am start -n …/.MainActivity --es host 1.2.3.4 --es code 123456) only fills in the fields:
     * the user still taps Pair. Otherwise any app on the phone could re-pair Ferry to a "Mac" of its choosing.
     */
    private void handlePairIntent(Intent i) {
        if (i.getStringExtra("host") != null && i.getStringExtra("code") != null) {
            host.setText(i.getStringExtra("host"));
            code.setText(i.getStringExtra("code"));
            status.setText("Check the address and code, then tap Pair.");
        }
    }

    @Override protected void onResume() {
        super.onResume(); visible = this; notifBoxBack(); refresh(); discover();
        ticker.removeCallbacks(tick); ticker.post(tick);         // the transfers list, once a second while on screen
        LinkService s = LinkService.instance; if (s != null) s.sendBatteryMode();   // back from the battery pop-up: the Mac's line goes
    }

    // Ecosystem step 5 (owner's choice: no watch profile). With the step 1 association Android offers its own one-tap
    // box, "Allow notification access for Ferry?", instead of the Settings page. Nothing new is asked for. Android
    // gives no answer, so Ferry tries it: an error, or access still off when the person is back ("Don't allow", or
    // Android's "denied" box on 15+) mean: from then on the Settings page, as before. No box within 2.5 s (Android 14
    // QPR3+ refuses an app installed from a file that way until restricted settings are allowed; or a slow phone)
    // opens the Settings page this time; only a second miss in a row gives the box up, so one slow showing doesn't
    // lose the one-tap way for good, and a phone that never shows it doesn't make every tap wait 2.5 s.
    private int pauses;
    private long notifAskAt;
    /** How long Android's box may take to cover Ferry, and how many misses in a row give it up for good. */
    static final int NOTIF_BOX_WAIT_MS = 2500, NOTIF_BOX_MISSES = 2;

    /** True when the box will be tried on the next tap of the notification step. */
    private boolean notifBoxReady() {
        return !LinkService.prefs(this).getBoolean("notifBoxSpent", false) && Companion.mine(this) != null;
    }

    private void notifBox(View.OnClickListener otherwise) {
        android.companion.CompanionDeviceManager m = Companion.cdm(this);
        // Android's box is Settings' own window and names Ferry, which Ferry's auto-answers (battery pop-up, screen
        // share) would otherwise press. This answer is the person's: none of them touch a Settings window meanwhile.
        FerryInput.expectBatteryUntil = 0;
        FerryInput.personAnswersUntil = android.os.SystemClock.uptimeMillis() + 120_000;
        try {
            m.requestNotificationAccess(new ComponentName(this, NotifListener.class));
        } catch (Throwable e) {
            FerryInput.log("setup: Android's notification box refused (" + e.getClass().getSimpleName() + "); Settings page instead");
            LinkService.prefs(this).edit().putBoolean("notifBoxSpent", true).apply();
            otherwise.onClick(null);
            return;
        }
        FerryInput.log("setup: asked for notification access with Android's box (step 1 association)");
        notifAskAt = android.os.SystemClock.uptimeMillis();
        final int before = pauses;
        getWindow().getDecorView().postDelayed(() -> {
            if (pauses != before || visible != this) return;
            notifAskAt = 0; FerryInput.personAnswersUntil = 0;
            int misses = LinkService.prefs(this).getInt("notifBoxMisses", 0) + 1;
            boolean spent = misses >= NOTIF_BOX_MISSES;
            FerryInput.log("setup: Android showed no notification box within " + NOTIF_BOX_WAIT_MS + " ms (miss " + misses
                    + " of " + NOTIF_BOX_MISSES + "); Settings page " + (spent ? "from now on" : "this time"));
            LinkService.prefs(this).edit().putInt("notifBoxMisses", misses).putBoolean("notifBoxSpent", spent).apply();
            otherwise.onClick(null);
        }, NOTIF_BOX_WAIT_MS);
    }

    /** Back from Android's box: still off means it was declined or refused, so later taps use the Settings page. */
    private void notifBoxBack() {
        if (notifAskAt == 0) return;
        notifAskAt = 0; FerryInput.personAnswersUntil = 0;
        LinkService.prefs(this).edit().remove("notifBoxMisses").apply(); // a box showed: slow showings start over
        boolean on = getSystemService(android.app.NotificationManager.class)
                .isNotificationListenerAccessGranted(new ComponentName(this, NotifListener.class));
        FerryInput.log("setup: back from Android's notification box, access " + (on ? "on" : "still off; next tap opens the Settings page"));
        if (!on) LinkService.prefs(this).edit().putBoolean("notifBoxSpent", true).apply();
    }
    @Override protected void onPause() { super.onPause(); visible = null; stopDiscover(); pauses++; ticker.removeCallbacks(tick);
        if (!LinkService.board.busy()) xferWanted = false; }    // "No transfers running" doesn't stay on the main screen

    /** One tap of a greyed-out setup step: try the switch (Android then shows its block), then App info, then the switch. */
    private View.OnClickListener unblock(Runnable open) {
        return v -> {
            // CMF 12-12 (owner, as a new user): Android's "restricted setting" box with no warning first "feels like a
            // scam app". Say once, before Android does, why it appears and that it is expected.
            if (!LinkService.prefs(this).getBoolean("restrictedExplained", false)) {
                new android.app.AlertDialog.Builder(this)
                        .setTitle("Android will show a warning. That's expected.")
                        .setMessage("Ferry was installed from a file, not from the Play Store. For such apps Android locks the "
                                + "switches that read notifications or control the phone, until you unlock them once.\n\n"
                                + "1. Tap the grey Ferry switch. Android says \"Restricted setting\": close that box.\n"
                                + "2. Come back here and tap this step again: Ferry opens App info. Tap ⋮ (top right) → "
                                + "Allow restricted settings.\n3. Turn the switch on.\n\n"
                                + "Ferry only talks to your own Mac, and everything it sends is encrypted end to end.")
                        .setPositiveButton("Continue", (d, w) -> {
                            LinkService.prefs(this).edit().putBoolean("restrictedExplained", true).apply();
                            FerryInput.log("setup: restricted settings explained before the first try");
                            v.performClick();
                        })
                        .setNegativeButton("Later", null)
                        .show();
                return;
            }
            int st = LinkService.prefs(this).getInt("restrictedStage", 0);
            LinkService.prefs(this).edit().putInt("restrictedStage", Math.min(2, st + 1)).apply();
            FerryInput.log("setup: restricted step tapped at stage " + st);
            if (st == 1) {
                startActivity(LinkService.appInfo(this));
                Toast.makeText(this, "Tap ⋮ at the top right → Allow restricted settings, then come back", Toast.LENGTH_LONG).show();
            } else {
                open.run();
                if (st == 0) Toast.makeText(this, "Tap the grey Ferry line; Android says it was denied. Close that box (Close or OK), then come back here", Toast.LENGTH_LONG).show();
            }
        };
    }

    /** Straight to Ferry's own switch in Accessibility; the full list if this phone has no such page. */
    private void openInputSwitch() {
        startActivity(LinkService.accessibilityPage(this));
    }

    void refresh() {
        if (status != null) {
            boolean on = LinkService.status.startsWith("Connected");
            status.setText((on ? "🟢  " : "⚪️  ") + LinkService.status);
            status.setContentDescription(LinkService.status);            // TalkBack: the words, not the dot's colour name
            statusDetail.setText(on ? "Notifications, clipboard and files sync by themselves."
                    : LinkService.isPaired(this) ? FarGuard.notConnectedDetail(Companion.mine(this) != null) : "Not paired yet: pair with your Mac just below.");
        }
        if (setup == null) return;
        if (LinkService.isPaired(this) && LinkService.status.startsWith("Connected")) pairBox.setVisibility(View.GONE);
        // A used one-time code is no use left on screen: clear the one that was sent once it paired (never a code being
        // typed, e.g. for a second Mac while this one is away).
        if (sentCode != null && LinkService.isPaired(this) && LinkService.status.startsWith("Connected")) {
            if (sentCode.equals(code.getText().toString().trim())) code.setText("");
            sentCode = null;
        }
        if (!LinkService.isPaired(this)) {
            // Unpaired while open (removed from the devices, or "Forget every Mac"): the way back comes first, under the
            // status card, and an offer meant for a paired Mac goes away.
            if (companionDialog != null && companionDialog.isShowing()) { companionDialog.dismiss(); Companion.cancel(); }
            if (pairBox.getParent() == col && statusCard != null && col.indexOfChild(pairBox) != col.indexOfChild(statusCard) + 1) {
                col.removeView(pairBox); col.addView(pairBox, col.indexOfChild(statusCard) + 1);
            }
            pairBox.setVisibility(View.VISIBLE);
        }
        setup.removeAllViews(); extras.removeAllViews(); into = setup;
        PowerManager pm = getSystemService(PowerManager.class);
        boolean listener = getSystemService(android.app.NotificationManager.class)
                .isNotificationListenerAccessGranted(new ComponentName(this, NotifListener.class));
        // Installed from a file on Android 13+: these three switches stay grey until restricted settings are allowed.
        // Installed from a file: Android greys these switches out, and its "Allow restricted settings" menu in App info
        // only appears after the user has once tried a grey switch and seen Android's "denied" box. So the step walks
        // that order (stage 0: try the switch, 1: App info, 2: turn it on). Android 15+ won't let an app read the
        // state, so Ferry guesses from how it was installed; stage 2 keeps the way back to App info in its text.
        boolean restricted = LinkService.restrictedSettings(this);
        String r = restricted ? "\n" + LinkService.restrictedText(this) : "";
        // P1.13 (c): Ferry's own page in Notification access; phones without that page get the list.
        Runnable openListener = () -> {
            try { startActivity(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS)
                    .putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME, new ComponentName(this, NotifListener.class).flattenToString())); }
            catch (android.content.ActivityNotFoundException e) { startActivity(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)); }
        };
        // Owner's decision: one switch. "Ferry: use from Mac" (Accessibility) is the one thing Ferry asks for; with it
        // Ferry answers its own prompts (screen share, permissions) by itself. Notification access is Android's own
        // separate switch, so it stays a step until Ferry can flip it itself.
        View.OnClickListener settingsWay = restricted && !listener ? unblock(openListener) : v -> openListener.run();
        // Android's own box works even while Android 13 greys the switch, so its step skips the restricted walk text.
        boolean box = !listener && notifBoxReady();
        // Walk-away lock (P4.6): the beacon is off, so the Mac's lock can't work; gone once it runs.
        String presence = LinkService.isPaired(this) ? PresenceState.phoneLine(LinkService.presenceWhy) : null;
        if (presence != null) {
            boolean perm = "permission".equals(LinkService.presenceWhy);
            into.addView(button("⚠️  " + presence + (perm ? "" : "\nOpen Bluetooth settings"), v -> {
                try { startActivity(perm ? new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, android.net.Uri.parse("package:" + getPackageName()))
                                          : new Intent(Settings.ACTION_BLUETOOTH_SETTINGS)); }
                catch (Exception e) { try { startActivity(new Intent(Settings.ACTION_SETTINGS)); } catch (Exception ignored) { } }
            }));
        }
        // Night standby hint (P1.1): only after the phone really cut its network at night; dismissable.
        long nightAt = LinkService.prefs(this).getLong("nightHintAt", 0);
        if (nightAt != 0) {
            java.util.Calendar nc = java.util.Calendar.getInstance(); nc.setTimeInMillis(nightAt);
            String line = NightCut.phoneLine(android.os.Build.MANUFACTURER, nc.get(java.util.Calendar.HOUR_OF_DAY),
                    nc.get(java.util.Calendar.MINUTE), LinkService.prefs(this).getInt("nightHintMin", 0));
            into.addView(button("⚠️  " + line + "\nShow me", v -> {
                try { startActivity(LinkService.nightSettingsIntent(this)); }
                catch (Exception e) {
                    try { startActivity(new Intent(Settings.ACTION_SETTINGS)); } catch (Exception ignored) { }
                }
            }));
            into.addView(button("Hide this", v -> { LinkService.prefs(this).edit().remove("nightHintAt").remove("nightHintMin").apply(); refresh(); }));
        }
        step(listener, "Mirror notifications to the Mac" + (listener || box ? "" : r), box ? v -> notifBox(settingsWay) : settingsWay);
        // Owner's trust rule: no trips into Settings for normal use. Staying alive in the background is Android's own
        // one-tap pop-up, asked once by itself after pairing, not a to-do item.
        // Companion association first (ecosystem step 1): with it Android lets Ferry run in the background by itself,
        // so the battery pop-up below is not needed. Offered once, and only when it can work (Bluetooth on, connected).
        // Order: pairing, then the one switch (which may need the restricted-settings walk), then this offer, then
        // notifications: with the association they are Android's one-tap box instead of the Settings page (step 5).
        // D10: the control switch is optional now, so the offer no longer waits for it.
        // Just paired: Android's notification box first (the pair section said it comes), the companion offer on the
        // next refresh, after the box closes, so two boxes never stack.
        boolean boxUp = false;              // one Android box per refresh: the next comes when this one closes
        if (!notifAsked && needsNotifAsk() && LinkService.isPaired(this)) { notifAsked = true; boxUp = true; askPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1); }
        else if (Companion.shouldOffer(this)) offerCompanion();
        boolean battery = pm.isIgnoringBatteryOptimizations(getPackageName());
        if (!boxUp && !battery && !Companion.busy && LinkService.isPaired(this) && !LinkService.prefs(this).getBoolean("batteryAsked", false)) {
            LinkService.prefs(this).edit().putBoolean("batteryAsked", true).apply();
            FerryInput.expectBatteryUntil = android.os.SystemClock.uptimeMillis() + 15_000;
            try { startActivity(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:" + getPackageName()))); }
            catch (Exception ignored) {}
        }
        // D10 (owner, 12-11): payment apps won't pay while it is on, so Ferry pauses it by itself then. 12-12 (owner,
        // CMF as a new user): Phone Screen must not ask "Start recording?" every time, and only this switch lets Ferry
        // press Start, so it is a main step again (recommended), not an extra.
        step(FerryInput.on(), (FerryInput.pausedForPayment(this) ? "Paused for a payment: turn it back on. " : "Recommended: ")
                + "control this phone from the Mac. Phone Screen starts with no prompts; mouse, keyboard and hotspot work "
                + "(Accessibility → Ferry: use from Mac). Pauses itself while you pay" + (FerryInput.on() ? "" : r),
                restricted && !FerryInput.on() ? unblock(this::openInputSwitch) : v -> openInputSwitch());
        into = extras;
        step(battery, "Stay connected in the background", v ->
                startActivity(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:" + getPackageName()))));
        if (oemKiller() != null) step(LinkService.prefs(this).getBoolean("oemAutostartDone", false),
                "Only if Ferry keeps disconnecting: let it run by itself (" + oemKiller() + " phones stop apps in the background)", v -> openAutostart());
        step(Settings.System.canWrite(this), "Keep this screen dark while the Mac shows it (Modify system settings)", v ->
                startActivity(new Intent(Settings.ACTION_MANAGE_WRITE_SETTINGS, Uri.parse("package:" + getPackageName()))));
        step(Settings.canDrawOverlays(this), "Let the Mac open screen sharing directly", v ->
                startActivity(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:" + getPackageName()))));
        step(has(Manifest.permission.RECEIVE_SMS, Manifest.permission.SEND_SMS), "Text messages: codes to the Mac, send texts from it", v ->
                askPermissions(new String[]{Manifest.permission.READ_SMS, Manifest.permission.RECEIVE_SMS, Manifest.permission.SEND_SMS}, 2));
        step(has(CallMonitor.permissions()), "Calls: see who's calling, answer or call from the Mac", v -> askPermissions(CallMonitor.permissions(), 3));
        step(has(PresenceBeacon.permissions()), "Lock the Mac when you walk away (Bluetooth)", v -> askPermissions(PresenceBeacon.permissions(), 4));
        if (LinkService.isPaired(this) && Companion.cdm(this) != null)
            step(Companion.mine(this) != null, "Reconnect by itself when the Mac is near (Bluetooth on both)", v -> {
                if (!Companion.bluetoothOn(this)) Toast.makeText(this, "Turn on Bluetooth on this phone first", Toast.LENGTH_LONG).show();
                else if (!LinkService.status.startsWith("Connected")) Toast.makeText(this, "Connect to your Mac first", Toast.LENGTH_SHORT).show();
                else if (!Companion.busy) Companion.start(this);
            });
        int xOn = 0;
        for (int i = 0; i < extras.getChildCount(); i++) if (!extras.getChildAt(i).isEnabled()) xOn++;
        extrasHeader.setText("Extras (not needed; features ask when used): " + xOn + " of " + extras.getChildCount() + " on" + (extrasOpen ? "   ▾" : "   ▸"));
        extrasHeader.setContentDescription("Extras, not needed; features ask when used. " + xOn + " of " + extras.getChildCount() + " on. "
                + (extrasOpen ? "Expanded" : "Collapsed"));
        extras.setVisibility(extrasOpen ? View.VISIBLE : View.GONE);
        int done = 0;
        for (int i = 0; i < setup.getChildCount(); i++) if (!setup.getChildAt(i).isEnabled()) done++;
        int all = setup.getChildCount();
        boolean show = setupOpen || done < all;
        setupHeader.setText((done == all ? "✅  Setup complete (" : "👉  Needs you: ") + done + " of " + all + (done == all ? ")" : " done") + (show ? "   ▾" : "   ▸"));
        setupHeader.setContentDescription((done == all ? "Setup complete, " : "Needs you: ") + done + " of " + all + " done. " + (show ? "Expanded" : "Collapsed"));
        setup.setVisibility(show ? View.VISIBLE : View.GONE);
        // Owner's rule: a step only the person can do must be obvious. While any is left it sits right under the
        // connection card; once all are done it moves to the bottom.
        if (col != null && setupHeader.getParent() == col) {
            int want = done < all ? (pairBox.getParent() == col && pairBox.getVisibility() == View.VISIBLE && !LinkService.isPaired(this)
                    ? col.indexOfChild(pairBox) + 1 : 2) : col.getChildCount() - 2;
            if (col.indexOfChild(setupHeader) != want) {
                col.removeView(setupHeader); col.removeView(setup); col.removeView(extrasHeader); col.removeView(extras);
                // Not paired yet: the pairing box stays first, the steps go right under it.
                int at = pairBox.getParent() == col && pairBox.getVisibility() == View.VISIBLE && !LinkService.isPaired(this)
                        ? col.indexOfChild(pairBox) + 1 : 2;
                if (done < all) { col.addView(setupHeader, at); col.addView(setup, at + 1); col.addView(extrasHeader); col.addView(extras); }
                else { col.addView(setupHeader); col.addView(setup); col.addView(extrasHeader); col.addView(extras); }
            }
        }
    }

    private android.graphics.drawable.GradientDrawable rounded(int color) {
        android.graphics.drawable.GradientDrawable g = new android.graphics.drawable.GradientDrawable();
        g.setColor(color); g.setCornerRadius(14 * dp); return g;
    }

    /** A card: icon, title and a short explanation. */
    private View tile(String icon, String t, String d, View.OnClickListener l) {
        LinearLayout v = new LinearLayout(this); v.setOrientation(LinearLayout.VERTICAL);
        int p = (int) (14 * dp); v.setPadding(p, p, p, p);
        // Touch ripple: light on the dark tile, dark on the light one (a white ripple was invisible in light mode).
        v.setBackground(new android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(night ? 0x33FFFFFF : 0x22000000),
                rounded(night ? 0xFF2C2F33 : 0xFFF0F1F3), null));
        TextView i = new TextView(this); i.setText(icon); i.setTextSize(24); v.addView(i);
        // P5.6: TalkBack reads the tile as one button, "Clipboard. What you copied, now on the Mac", not the emoji's name.
        i.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        v.setContentDescription(t + ". " + d);
        asButton(v);
        TextView a = new TextView(this); a.setText(t); a.setTextSize(16); a.setTypeface(android.graphics.Typeface.DEFAULT_BOLD); a.setPadding(0, (int) (6 * dp), 0, 0); v.addView(a);
        TextView b = new TextView(this); b.setText(d); b.setTextSize(12.5f); b.setAlpha(0.7f); v.addView(b);
        v.setClickable(true); v.setOnClickListener(l); v.setMinimumHeight((int) (112 * dp));
        return v;
    }

    /** TalkBack says "button" for a clickable card, as for a real Button. */
    private static void asButton(View v) {
        v.setAccessibilityDelegate(new View.AccessibilityDelegate() {
            @Override public void onInitializeAccessibilityNodeInfo(View host, android.view.accessibility.AccessibilityNodeInfo info) {
                super.onInitializeAccessibilityNodeInfo(host, info);
                info.setClassName(Button.class.getName());
            }
        });
    }

    private boolean has(String... perms) { for (String p : perms) if (checkSelfPermission(p) != 0) return false; return true; }

    /** Phone makers whose battery savers stop background apps unless you allow them by hand (dontkillmyapp.com). */
    static String oemKiller() {
        String m = android.os.Build.MANUFACTURER.toLowerCase();
        for (String b : new String[]{"realme", "oppo", "oneplus", "xiaomi", "redmi", "poco", "vivo", "iqoo", "huawei", "honor", "samsung", "asus", "meizu", "tecno", "infinix"})
            if (m.contains(b)) return android.os.Build.MANUFACTURER.substring(0, 1).toUpperCase() + android.os.Build.MANUFACTURER.substring(1);
        return null;
    }

    /** The maker's own auto-start / background screen when it has one, else Ferry's app page (which has Battery there). */
    private void openAutostart() {
        LinkService.prefs(this).edit().putBoolean("oemAutostartDone", true).apply();
        String[][] screens = {
                {"com.oplus.battery", "com.oplus.startupapp.view.StartupAppListActivity"},
                {"com.coloros.safecenter", "com.coloros.safecenter.startupapp.StartupAppListActivity"},
                {"com.coloros.safecenter", "com.coloros.safecenter.permission.startup.StartupAppListActivity"},
                {"com.miui.securitycenter", "com.miui.permcenter.autostart.AutoStartManagementActivity"},
                {"com.vivo.permissionmanager", "com.vivo.permissionmanager.activity.BgStartUpManagerActivity"},
                {"com.iqoo.secure", "com.iqoo.secure.ui.phoneoptimize.BgStartUpManager"},
                {"com.huawei.systemmanager", "com.huawei.systemmanager.startupmgr.ui.StartupNormalAppListActivity"},
                {"com.hihonor.systemmanager", "com.hihonor.systemmanager.startupmgr.ui.StartupNormalAppListActivity"},
                {"com.samsung.android.lool", "com.samsung.android.sm.battery.ui.BatteryActivity"},
        };
        for (String[] c : screens) {
            try {
                startActivity(new Intent().setComponent(new ComponentName(c[0], c[1])).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
                Toast.makeText(this, "Find Ferry here and allow it", Toast.LENGTH_LONG).show();
                return;
            } catch (Exception ignored) { }   // not on this phone, or not exported
        }
        startActivity(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:" + getPackageName())));
        Toast.makeText(this, "Battery usage → Allow background activity (and Auto launch, if your phone lists it)", Toast.LENGTH_LONG).show();
    }

    private LinearLayout col;
    private LinearLayout statusCard;
    private String sentCode;      // the pairing code last sent, cleared from the box once paired
    private LinearLayout extras, into;
    private Button extrasHeader;
    private boolean extrasOpen;
    private void step(boolean done, String text, View.OnClickListener grant) {
        Button b = button((done ? "✓  " : "○  ") + text, done ? null : grant);
        b.setContentDescription((done ? "Done: " : "To do: ") + text);     // not "check mark" / "white circle"
        b.setEnabled(!done); into.addView(b);
    }

    private static final int PICK_FILE = 9;

    /** The one-time companion offer: one plain line, then Android's own one-tap dialog. Never asked again. */
    private android.app.AlertDialog companionDialog;
    @Override protected void onDestroy() {
        if (companionDialog != null && companionDialog.isShowing()) { companionDialog.dismiss(); Companion.cancel(); }
        else if (Companion.busy) Companion.cancel();
        super.onDestroy();
    }
    private void offerCompanion() {
        Companion.busy = true;
        LinkService.prefs(this).edit().putBoolean("cdmAsked", true).apply();
        FerryInput.log("companion: offered (once)");
        companionDialog = new android.app.AlertDialog.Builder(this)
                .setMessage("Let Android know your Mac so Ferry reconnects by itself.")
                .setPositiveButton("Continue", (d, w) -> Companion.start(this))
                .setNegativeButton("Not now", (d, w) -> { FerryInput.log("companion: not now"); Companion.busy = false; refresh(); })
                .setOnCancelListener(d -> { Companion.busy = false; refresh(); })
                .show();
    }

    /** A picked file goes through the same path as Android's share sheet → Send to Mac. */
    @Override protected void onActivityResult(int req, int res, Intent data) {
        super.onActivityResult(req, res, data);
        if (req == Companion.REQ) { Companion.result(this, res, data); return; }
        if (req != PICK_FILE || res != RESULT_OK || data == null) return;
        java.util.ArrayList<Uri> uris = new java.util.ArrayList<>();
        if (data.getClipData() != null) for (int i = 0; i < data.getClipData().getItemCount(); i++) uris.add(data.getClipData().getItemAt(i).getUri());
        else if (data.getData() != null) uris.add(data.getData());
        if (uris.isEmpty()) return;
        Intent s = new Intent(this, ClipActivity.class).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION);
        if (uris.size() == 1) s.setAction(Intent.ACTION_SEND).setType("*/*").putExtra(Intent.EXTRA_STREAM, uris.get(0));
        else s.setAction(Intent.ACTION_SEND_MULTIPLE).setType("*/*").putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris);
        startActivity(s);
    }

    /** Google's Quick Share screen; phones without Google services (or an older layout) get a plain answer, never a crash. */
    private void openQuickShare() {
        try {
            startActivity(new Intent().setComponent(new ComponentName("com.google.android.gms",
                    "com.google.android.gms.nearby.sharing.main.MainActivity")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
        } catch (Exception e) {
            Toast.makeText(this, "Quick Share isn't on this phone. Use Files to send to your Mac, or this phone's own Share button.", Toast.LENGTH_LONG).show();
        }
    }

    /** Opens a feature's window on the Mac (owner's rule: every feature reachable from both screens). */
    private void macOpen(String what) {
        LinkService s = LinkService.instance;
        if (s == null || !LinkService.status.startsWith("Connected")) {
            Toast.makeText(this, "Connect to your Mac first", Toast.LENGTH_SHORT).show(); return;
        }
        if ("screen".equals(what)) {                // P3.4: far apart, say so here instead of opening a waiting window on the Mac
            int far = FarGuard.screen(s.linkKind(), LinkService.prefs(this).getBoolean(FarGuard.PREF, false));
            if (far != FarGuard.ALLOW) {      // a box, not a toast: Android cuts a toast to 2 lines (owner, 12-12)
                new android.app.AlertDialog.Builder(this).setTitle("Phone Screen waits until you're near")
                        .setMessage(FarGuard.screenToast(far)).setPositiveButton("OK", null).show();
                return;
            }
        }
        s.send(LinkService.json("mac_open").put2("what", what));
        Toast.makeText(this, "Opening on your Mac", Toast.LENGTH_SHORT).show();
    }

    private LinearLayout row(View a, View b) {
        LinearLayout r = new LinearLayout(this); r.setOrientation(LinearLayout.HORIZONTAL);
        int m = (int) (5 * dp);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1); lp.setMargins(0, m, m, m);
        LinearLayout.LayoutParams lp2 = new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.MATCH_PARENT, 1); lp2.setMargins(m, m, 0, m);
        r.addView(a, lp); r.addView(b, lp2);
        return r;
    }

    private Button tile(String s, View.OnClickListener l) {
        Button b = new Button(this); b.setText(s); b.setAllCaps(false); b.setTextSize(16);
        int h = (int) (64 * getResources().getDisplayMetrics().density); b.setMinHeight(h);
        b.setOnClickListener(l); return b;
    }

    private void pair(String h) {
        String c = code.getText().toString().trim();
        if (h.isEmpty() || c.length() != 6) { status.setText("Pick a Mac (or type its IP) and enter the 6-digit code."); return; }
        startForegroundService(new Intent(this, LinkService.class).setAction(LinkService.ACTION_PAIR).putExtra("host", h).putExtra("code", c));
        sentCode = c;
        status.setText("Pairing…");
    }

    private void join(String h) {
        if (h.isEmpty()) { status.setText("Pick a Mac (or type its IP) first."); return; }
        startForegroundService(new Intent(this, LinkService.class).setAction(LinkService.ACTION_PAIR).putExtra("host", h));
        status.setText("Asking the Mac…");
    }

    private void discover() {
        NsdManager nsd = getSystemService(NsdManager.class);
        discovery = new NsdManager.DiscoveryListener() {
            public void onServiceFound(NsdServiceInfo s) {
                nsd.resolveService(s, new NsdManager.ResolveListener() {
                    public void onResolveFailed(NsdServiceInfo s, int e) { }
                    public void onServiceResolved(NsdServiceInfo s) {
                        String name = s.getServiceName(), addr = s.getHost().getHostAddress();
                        runOnUiThread(() -> { if (found.put(name, addr) == null) {
                            Button b = button("💻 " + name, v -> { host.setText(addr); code.requestFocus(); });
                            b.setContentDescription("Mac: " + name); macs.addView(b);
                        } });
                    }
                });
            }
            public void onServiceLost(NsdServiceInfo s) { }
            public void onDiscoveryStarted(String t) { }
            public void onDiscoveryStopped(String t) { }
            public void onStartDiscoveryFailed(String t, int e) { }
            public void onStopDiscoveryFailed(String t, int e) { }
        };
        nsd.discoverServices("_ferrylink._tcp", NsdManager.PROTOCOL_DNS_SD, discovery);
    }

    private void stopDiscover() {
        if (discovery != null) try { getSystemService(NsdManager.class).stopServiceDiscovery(discovery); } catch (Exception ignored) { }
        discovery = null;
    }

    private TextView label(String s) {
        TextView t = new TextView(this); t.setText(s); t.setPadding(0, (int) (18 * dp), 0, (int) (6 * dp));
        t.setTextSize(s.equals(s.toUpperCase()) ? 12 : 14); t.setAlpha(s.equals(s.toUpperCase()) ? 0.6f : 0.85f);
        if (s.equals(s.toUpperCase())) {
            t.setLetterSpacing(0.08f);
            // A section title: TalkBack can jump between headings, and reads it in normal case, not letter by letter.
            t.setAccessibilityHeading(true);
            t.setContentDescription(s.substring(0, 1) + s.substring(1).toLowerCase());
        }
        return t;
    }

    @Override public void onRequestPermissionsResult(int req, String[] p, int[] r) {
        super.onRequestPermissionsResult(req, p, r);
        LinkService s = LinkService.instance;
        if (req == 3 && s != null) s.startCalls();
        // An open Messages, Contacts or Photos window on the Mac fills in by itself once something was allowed.
        boolean any = false; for (int x : r) any |= x == 0;
        if (any && s != null) s.send(LinkService.json("perms_changed"));
        refresh();
    }

    /** P6.7: this phone's own recent log, personal fields removed; the person picks where it goes (Ferry sends nothing). */
    private void shareLog() {
        new Thread(() -> {
            String ver = "?";
            try { ver = getPackageManager().getPackageInfo(getPackageName(), 0).versionName; } catch (Exception ignored) { }
            String text;
            try {
                // Every name this phone knows: its own, the paired Mac's, and each device in the shared device list (P6.7 gap).
                java.util.List<String> names = new java.util.ArrayList<>();
                names.add(Settings.Global.getString(getContentResolver(), "device_name"));
                names.add(LinkService.prefs(this).getString("macName", null));
                try { for (Keyring.Member m : LinkService.keyring(this).list().live()) names.add(m.name); } catch (Throwable ignored) { }
                text = LogRedact.header(ver) + "Names, addresses, numbers and anything in quotes are removed. Read it before you share it.\n\n"
                    + LogRedact.clean(LogRedact.ownLog(), names.toArray(new String[0])); }
            catch (Throwable e) {        // never crash the app over a bug report
                Log.w(LinkService.TAG, "log share failed", e);
                runOnUiThread(() -> Toast.makeText(this, "Ferry couldn't prepare the log. Try again in a minute.", Toast.LENGTH_LONG).show());
                return;
            }
            runOnUiThread(() -> {
                Intent s = new Intent(Intent.ACTION_SEND).setType("text/plain")
                        .putExtra(Intent.EXTRA_SUBJECT, "Ferry phone log").putExtra(Intent.EXTRA_TEXT, text);
                try { startActivity(Intent.createChooser(s, "Share Ferry's log")); }
                catch (RuntimeException e) { Toast.makeText(this, "The log didn't open in the share sheet. Try again in a minute.", Toast.LENGTH_LONG).show(); }
            });
        }, "log-share").start();
    }

    /** Every permission Ferry asks for goes through here: it arms the helper's auto-Allow for this request only. */
    private void askPermissions(String[] p, int code) { FerryInput.expectPermission(); requestPermissions(p, code); }

    /** SECURITY.md fix 5: drop trust in every Mac (a lost or stolen Mac), after one confirmation. */
    private void confirmForget() {
        new android.app.AlertDialog.Builder(this)
                .setTitle("Forget every Mac?")
                .setMessage("This phone stops trusting all your Macs and Ferry devices. Use it if a Mac was lost or stolen. "
                        + "To use Ferry again, pair with a code from the Mac.")
                .setPositiveButton("Forget", (d, w) -> { LinkService.forgetAllMacs(this); refresh(); })
                .setNegativeButton("Cancel", null).show();
    }

    // ---------------------------------------------------------------- transfers with the Mac (file_cancel)

    private ScrollView scroll;
    private LinearLayout xferBox, xferRows;
    private TextView xferEmpty;
    private Button xferCancelAll;
    /** Opened from a transfer notification: the list shows even once nothing runs ("No transfers running"). */
    private boolean xferWanted;
    private final Map<String, View[]> xferViews = new LinkedHashMap<>();
    private final android.os.Handler ticker = new android.os.Handler(android.os.Looper.getMainLooper());
    private final Runnable tick = new Runnable() {
        @Override public void run() { refreshTransfers(); if (visible == MainActivity.this) ticker.postDelayed(this, 1000); }
    };

    static void refreshTransfersIfVisible() { if (visible != null) visible.refreshTransfers(); }

    /** Every file moving between this phone and the Mac: name, way, bytes, speed, link, and Cancel. */
    private void buildTransfers() {
        xferBox = new LinearLayout(this); xferBox.setOrientation(LinearLayout.VERTICAL);
        xferBox.addView(label("TRANSFERS WITH YOUR MAC"));
        xferRows = new LinearLayout(this); xferRows.setOrientation(LinearLayout.VERTICAL); xferBox.addView(xferRows);
        xferEmpty = label("No transfers running. Files sent either way show here while they move.");
        xferBox.addView(xferEmpty);
        xferCancelAll = button("Cancel all transfers", v -> {
            LinkService s = LinkService.instance;
            if (s == null) { Toast.makeText(this, "Ferry isn't running", Toast.LENGTH_SHORT).show(); return; }
            s.cancelAllTransfers();
        });
        xferCancelAll.setContentDescription("Cancel all transfers, on this phone and on the Mac");
        xferBox.addView(xferCancelAll);
        xferBox.setVisibility(View.GONE);
    }

    private void showTransfersIfAsked(Intent i) {
        if (i == null || !LinkService.ACTION_SHOW_XFERS.equals(i.getAction()) || xferBox == null) return;
        xferWanted = true;
        refreshTransfers();
        if (scroll != null) scroll.post(() -> scroll.smoothScrollTo(0, Math.max(0, xferBox.getTop() - (int) (12 * dp))));
    }

    private void refreshTransfers() {
        if (xferBox == null) return;
        java.util.List<Transfers.Item> list = LinkService.board.list();
        xferBox.setVisibility(list.isEmpty() && !xferWanted ? View.GONE : View.VISIBLE);
        java.util.Set<String> live = new java.util.HashSet<>();
        for (Transfers.Item it : list) live.add(it.key);
        for (java.util.Iterator<Map.Entry<String, View[]>> i = xferViews.entrySet().iterator(); i.hasNext(); ) {
            Map.Entry<String, View[]> e = i.next();
            if (!live.contains(e.getKey())) { xferRows.removeView(e.getValue()[0]); i.remove(); }
        }
        long now = android.os.SystemClock.elapsedRealtime();
        for (Transfers.Item it : list) {
            View[] v = xferViews.get(it.key);
            if (v == null) { v = transferRow(it); xferViews.put(it.key, v); xferRows.addView(v[0]); }
            ((TextView) v[2]).setText(Transfers.line(it, LinkService.board.speed(it, now)));
            android.widget.ProgressBar bar = (android.widget.ProgressBar) v[3];
            int pct = Transfers.percent(it);
            bar.setIndeterminate(pct < 0 || it.waiting);
            if (pct >= 0) bar.setProgress(pct);
        }
        xferEmpty.setVisibility(list.isEmpty() ? View.VISIBLE : View.GONE);
        xferCancelAll.setVisibility(list.isEmpty() ? View.GONE : View.VISIBLE);     // also stops files queued behind these
    }

    /** {card, title, detail, bar}: built once per transfer and updated in place, so a tap on Cancel is never lost. */
    private View[] transferRow(Transfers.Item it) {
        int p = (int) (12 * dp);
        LinearLayout card = new LinearLayout(this); card.setOrientation(LinearLayout.VERTICAL);
        card.setBackground(rounded(night ? 0xFF2C2F33 : 0xFFF0F1F3)); card.setPadding(p, p, p, p / 2);
        TextView title = new TextView(this); title.setTextSize(15); title.setTypeface(android.graphics.Typeface.DEFAULT_BOLD);
        title.setText((it.toMac ? "↑  To your Mac: " : "↓  From your Mac: ") + it.name);
        title.setSingleLine(true); title.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
        title.setContentDescription((it.toMac ? "Sending to your Mac: " : "Receiving from your Mac: ") + it.name);
        card.addView(title);
        TextView detail = new TextView(this); detail.setTextSize(13); detail.setAlpha(0.75f); card.addView(detail);
        android.widget.ProgressBar bar = new android.widget.ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        bar.setMax(100); card.addView(bar, new LinearLayout.LayoutParams(-1, -2));
        String key = it.key;
        Button cancel = button("Cancel", v -> {
            LinkService s = LinkService.instance;
            if (s == null) { Toast.makeText(this, "Ferry isn't running", Toast.LENGTH_SHORT).show(); return; }
            v.setEnabled(false);
            s.cancelTransfer(key);
        });
        cancel.setContentDescription("Cancel " + it.name);
        card.addView(cancel, new LinearLayout.LayoutParams(-2, -2));
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2); lp.setMargins(0, (int) (5 * dp), 0, (int) (5 * dp));
        card.setLayoutParams(lp);
        return new View[]{card, title, detail, bar};
    }

    private Button button(String s, View.OnClickListener l) {
        Button b = new Button(this); b.setText(s); b.setGravity(Gravity.START | Gravity.CENTER_VERTICAL); b.setAllCaps(false);
        b.setOnClickListener(l); return b;
    }
}
