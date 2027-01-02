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
    private View clipTile;
    private TextView clipTileTitle, clipTileDetail;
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

        dp = getResources().getDisplayMetrics().density;
        int pad = (int) (20 * dp);
        night = (getResources().getConfiguration().uiMode & android.content.res.Configuration.UI_MODE_NIGHT_MASK) == android.content.res.Configuration.UI_MODE_NIGHT_YES;
        pal = new Pal(this, night);
        LinearLayout col = new LinearLayout(this); this.col = col;
        col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(pad, (int) (28 * dp), pad, (int) (36 * dp));

        // Header: the name, and one line on what Ferry is.
        LinearLayout head = new LinearLayout(this); head.setOrientation(LinearLayout.VERTICAL);
        TextView title = text("Ferry", 34, pal.text, BOLD); title.setLetterSpacing(-0.02f); head.addView(title);
        title.setAccessibilityHeading(true);
        head.addView(text("Your phone and your Mac, working as one", 14.5f, pal.text2, REGULAR));
        col.addView(head);

        // Connection card: which Mac, and whether it's live. Its colours change with the link (heroColors).
        LinearLayout card = new LinearLayout(this); card.setOrientation(LinearLayout.VERTICAL); statusCard = card;
        heroBg = new android.graphics.drawable.GradientDrawable(android.graphics.drawable.GradientDrawable.Orientation.TL_BR, pal.hero(false));
        heroBg.setCornerRadius(24 * dp); heroBg.setStroke((int) Math.max(1, dp), pal.stroke);
        card.setBackground(heroBg); card.setPadding(pad, (int) (18 * dp), pad, (int) (18 * dp));
        LinearLayout top = new LinearLayout(this); top.setGravity(Gravity.CENTER_VERTICAL);
        android.widget.FrameLayout dotBox = new android.widget.FrameLayout(this);
        halo = circle(pal.green); dot = circle(pal.text3);
        int ds = (int) (10 * dp);
        dotBox.addView(halo, new android.widget.FrameLayout.LayoutParams(ds, ds, Gravity.CENTER));
        dotBox.addView(dot, new android.widget.FrameLayout.LayoutParams(ds, ds, Gravity.CENTER));
        halo.setAlpha(0f); dotBox.setClipChildren(false); top.setClipChildren(false); card.setClipChildren(false);
        top.addView(dotBox, new LinearLayout.LayoutParams((int) (22 * dp), (int) (22 * dp)));
        status = text("", 18, pal.text, MEDIUM);
        LinearLayout.LayoutParams sLp = new LinearLayout.LayoutParams(0, -2, 1); sLp.setMarginStart((int) (8 * dp));
        top.addView(status, sLp);
        card.addView(top);
        statusDetail = text("", 13.5f, pal.text2, REGULAR); statusDetail.setLineSpacing(2 * dp, 1f);
        statusDetail.setPadding((int) (30 * dp), (int) (4 * dp), 0, 0);
        card.addView(statusDetail);
        LinearLayout.LayoutParams cardLp = new LinearLayout.LayoutParams(-1, -2); cardLp.setMargins(0, (int) (20 * dp), 0, 0);
        col.addView(card, cardLp);
        buildTransfers();
        col.addView(xferBox);

        col.addView(label("CLIPBOARD & FILES"));
        clipTile = tile(R.drawable.ui_clip, pal.green, "Clipboard sync", "Checking auto-sync status…", v -> onClipTileTap());
        LinearLayout clipCol = (LinearLayout) clipTile;
        clipTileTitle = (TextView) clipCol.getChildAt(1);
        clipTileDetail = (TextView) clipCol.getChildAt(2);
        col.addView(row(clipTile,
                        tile(R.drawable.ui_file, pal.green, "Files", "Pick any files to send", v -> startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT)
                                .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), PICK_FILE))));
        col.addView(row(tile(R.drawable.ui_screen, pal.blue, "This screen", "Show it on the Mac and control it there", v -> macOpen("screen")),
                        tile(R.drawable.ui_share, pal.green, "Quick Share", "Send to any device nearby", v -> openQuickShare())));
        col.addView(label("OPEN ON YOUR MAC"));
        col.addView(row(tile(R.drawable.ui_chat, pal.blue, "Messages", "Read and send texts on the Mac", v -> macOpen("messages")),
                        tile(R.drawable.ui_people, pal.orange, "Contacts", "Call or text anyone from the Mac", v -> macOpen("contacts"))));
        col.addView(row(tile(R.drawable.ui_photo, pal.blue, "Photos", "This phone's newest photos on the Mac", v -> macOpen("photos")),
                        tile(R.drawable.ui_folder, pal.blue, "Phone files", "Browse this phone from the Mac", v -> macOpen("files"))));
        col.addView(label("YOUR MAC"));
        col.addView(row(tile(R.drawable.ui_mac, pal.orange, "Ring my Mac", "Play a sound on the Mac to find it", v -> ringMac()),
                        tile(R.drawable.ui_tune, pal.blue, "Mac media", "Play, pause or skip what plays on the Mac", v -> macMediaBox())));
        TextView contLbl = label("CONTINUITY"); M3Theme.markHeading(contLbl); col.addView(contLbl);
        boolean isTablet = getResources().getConfiguration().smallestScreenWidthDp >= 600;
        col.addView(row(tile(R.drawable.ui_clip, pal.purple, "Sketch", "Draw or mark up and send to Mac", v -> startActivity(new Intent(this, SketchActivity.class))),
                        tile(R.drawable.ui_share, pal.green, "Phone Mic", "Use this phone as your Mac's mic", v -> startActivity(new Intent(this, AudioCaptureActivity.class).putExtra(AudioCaptureActivity.EXTRA_MODE, "mic").putExtra(AudioCaptureActivity.EXTRA_SR, 48000).putExtra(AudioCaptureService.EXTRA_CODEC, AudioBridge.CODEC_PCM16_MONO)))));
        col.addView(row(tile(R.drawable.ui_hotspot, pal.blue, "Guest Wi-Fi QR", "Share Wi-Fi with a scannable QR", v -> showWifiQrDialog()),
                        isTablet
                                ? tile(R.drawable.ui_screen, pal.orange, "Tablet Sidecar", "Extend your Mac onto this tablet", v -> {
                                    LinkService ls = LinkService.instance;
                                    if (ls != null) {
                                        ls.send(LinkService.json("sidecar_request"));
                                        Toast.makeText(this, "Asking your Mac to extend its screen…", Toast.LENGTH_SHORT).show();
                                    } else {
                                        Toast.makeText(this, "Connect to your Mac first.", Toast.LENGTH_SHORT).show();
                                    }
                                })
                                : tile(R.drawable.ui_tune, pal.orange, "Phone Audio", "Stream audio to Mac speakers", v -> startActivity(new Intent(this, AudioCaptureActivity.class).putExtra(AudioCaptureActivity.EXTRA_MODE, "playback").putExtra(AudioCaptureActivity.EXTRA_SR, 48000).putExtra(AudioCaptureService.EXTRA_CODEC, AudioBridge.CODEC_PCM16_MONO)))));
        col.addView(label("ON THIS PHONE"));
        col.addView(row(tile(R.drawable.ui_plug, pal.purple, "Wired internet", "Share this phone's internet with the Mac over the cable", v -> {
                            int st = FerryInput.usbTetherState(this);
                            String say = st == -1 ? "Plug this phone into the Mac with a USB cable first."
                                    : st == 1 ? "Wired internet is already on. The Mac is using this phone's internet."
                                    : !FerryInput.on() ? "Turn on \"USB tethering\" here. Ferry on the Mac does the rest." : null;
                            if (say != null) android.widget.Toast.makeText(this, say, android.widget.Toast.LENGTH_LONG).show();
                            if (st == 0) FerryInput.usbTether(this, true);
                        }),
                        tile(R.drawable.ui_hotspot, pal.purple, "Hotspot", "Turn it on here, or join it from the Mac in one click", v -> startActivity(HotspotHelper.settingsIntent(this)))));
        Button pairRow = item(twoLine("Pair a Mac", "Add a Mac, or switch to another"), R.drawable.ui_link, pal.purple, pal.text, true, v -> {
            boolean open = pairBox.getVisibility() != View.VISIBLE;
            pairBox.setVisibility(open ? View.VISIBLE : View.GONE);
            if (open) reveal(pairBox);
        });
        pairRow.setContentDescription("Pair a Mac. Add a Mac, or switch to another");
        col.addView(pairRow, itemLp());

        // Pairing: three short numbered steps, the Macs found on this Wi-Fi, the code, and one clear Pair button.
        pairBox = new LinearLayout(this); pairBox.setOrientation(LinearLayout.VERTICAL);
        pairBox.setBackground(card(pal.surface, pal.stroke, 22)); int pp = (int) (18 * dp); pairBox.setPadding(pp, pp, pp, pp);
        TextView pt = text("Pair with your Mac", 17, pal.text, MEDIUM); pt.setAccessibilityHeading(true); pairBox.addView(pt);
        pairBox.addView(numbered(1, "On your Mac, open Ferry → Pair a Phone"));
        pairBox.addView(numbered(2, "Tap your Mac below, or type its IP address"));
        pairBox.addView(numbered(3, "Type the 6-digit code it shows, then Pair"));
        macs = new LinearLayout(this); macs.setOrientation(LinearLayout.VERTICAL); macs.setPadding(0, (int) (8 * dp), 0, 0); pairBox.addView(macs);
        host = field("Or type the Mac's IP address", InputType.TYPE_CLASS_PHONE); pairBox.addView(host, fieldLp());
        code = field("6-digit code", InputType.TYPE_CLASS_NUMBER); codeStyle(code); pairBox.addView(code, fieldLp());
        Button pairBtn = primary("Pair", v -> pair(host.getText().toString().trim()));
        pairBox.addView(pairBtn, fieldLp());
        // Device keyring: no code; the Mac asks its person to confirm with the number shown here.
        TextView nc = text("No code? Tap your Mac above, then Join. Click Add on the Mac when both show the same number.", 13.5f, pal.text2, REGULAR);
        nc.setLineSpacing(2 * dp, 1f); nc.setPadding(0, (int) (16 * dp), 0, 0); pairBox.addView(nc);
        pairBox.addView(secondary("Join without a code", v -> join(host.getText().toString().trim())), fieldLp());
        TextView after = text("Once paired, Android asks " + (needsNotifAsk() ? "to let Ferry show notifications (the link's status and what the Mac sends), then " : "")
                + "to let it run in the background, so it stays connected while the phone sleeps.", 12.5f, pal.text3, REGULAR);
        after.setLineSpacing(2 * dp, 1f); after.setPadding(0, (int) (14 * dp), 0, 0); pairBox.addView(after);
        pairBox.setVisibility(LinkService.isPaired(this) ? View.GONE : View.VISIBLE);
        LinearLayout.LayoutParams pbLp = new LinearLayout.LayoutParams(-1, -2); pbLp.setMargins(0, (int) (12 * dp), 0, 0);
        pairBox.setLayoutParams(pbLp);
        // Not paired yet: nothing else here works, so pairing comes first, right under the status card.
        if (LinkService.isPaired(this)) col.addView(pairBox); else col.addView(pairBox, col.indexOfChild(card) + 1);

        col.addView(label("FROM THE MAC, NO TAPS NEEDED"));
        col.addView(autoCard(new String[]{"Notifications appear on the Mac; reply from there", "Clipboard and files both ways",
                "See and control this screen", "Incoming calls and texts; one-time codes too once Text messages is allowed",
                "Ring this phone; lock the Mac when you walk away", "Continue on the Mac the page this phone's browser has open",
                "Do Not Disturb follows between this phone and the Mac",
                "Use this phone from the Mac's keyboard and mouse past the screen's right edge (the Mac's one switch)"}));

        // What the person still has to do, then the optional extras: one group that moves (refresh) as steps get done.
        setupGroup = new LinearLayout(this); setupGroup.setOrientation(LinearLayout.VERTICAL);
        setupGroup.setPadding(0, (int) (20 * dp), 0, 0);
        setupHeader = item("", 0, 0, pal.text, false, v -> { setupOpen = !setupOpen; refresh(); if (setup.getVisibility() == View.VISIBLE) reveal(setup); });
        setupHeader.setTypeface(MEDIUM);
        setupGroup.addView(setupHeader, itemLp());
        setup = new LinearLayout(this); setup.setOrientation(LinearLayout.VERTICAL); setupGroup.addView(setup);
        extrasHeader = item("", 0, 0, pal.text2, false, v -> { extrasOpen = !extrasOpen; refresh(); if (extrasOpen) reveal(extras); });
        setupGroup.addView(extrasHeader, itemLp());
        extras = new LinearLayout(this); extras.setOrientation(LinearLayout.VERTICAL); setupGroup.addView(extras);
        col.addView(setupGroup);

        footer = new LinearLayout(this); footer.setOrientation(LinearLayout.VERTICAL);
        TextView moreLbl = label("MORE"); M3Theme.markHeading(moreLbl); footer.addView(moreLbl);
        Button settingsRow = item(twoLine("Settings", "Privacy, direct path, handoff, push & prompts"), R.drawable.ui_tune, pal.blue, pal.text, true, v -> showSettingsDialog());
        footer.addView(settingsRow, itemLp());
        Button macsRow = item(twoLine("Paired Macs", "View or remove individual Macs"), R.drawable.ui_mac, pal.purple, pal.text, true, v -> showPairedMacsDialog());
        footer.addView(macsRow, itemLp());
        Button doctorRow = item(twoLine(getString(R.string.btn_setup_doctor), "Check background limits for " + OemDoctor.manufacturerLabel()), R.drawable.ui_check, pal.green, pal.text, true, v -> showSetupDoctor());
        footer.addView(doctorRow, itemLp());
        Button lg = item(getString(R.string.btn_export_log), R.drawable.ui_log, pal.text2, pal.text, true, v -> shareLog());
        footer.addView(lg, itemLp());
        // Screen-share consent: Ferry answers it by default (owner's no-prompts decision); the person can turn that off here.
        mirrorAutoBtn = item(mirrorAutoLabel(), R.drawable.ui_screen, pal.blue, pal.text, false, v -> toggleMirrorAuto((Button) v));
        mirrorAutoBtn.setContentDescription(mirrorAutoSpoken());
        footer.addView(mirrorAutoBtn, itemLp());
        Button fg = item(twoLine("Forget every Mac", "If a Mac was lost or stolen"), R.drawable.ui_delete, pal.red, pal.red, false, v -> confirmForget());
        fg.setContentDescription("Forget every Mac, if a Mac was lost or stolen");
        footer.addView(fg, itemLp());
        String ver = "";
        try { ver = " " + getPackageManager().getPackageInfo(getPackageName(), 0).versionName; } catch (Exception ignored) { }
        TextView about = text("Ferry" + ver + "  ·  open source  ·  encrypted end to end", 12, pal.text3, REGULAR);
        about.setGravity(Gravity.CENTER); about.setPadding(0, (int) (22 * dp), 0, 0); footer.addView(about);
        col.addView(footer);

        ScrollView sv = new ScrollView(this); sv.addView(col); scroll = sv;
        sv.setBackgroundColor(pal.bg); sv.setOverScrollMode(View.OVER_SCROLL_IF_CONTENT_SCROLLS);
        // Android 15+ draws apps edge to edge: keep the content clear of the status and navigation bars.
        if (getActionBar() != null) getActionBar().hide();
        sv.setFitsSystemWindows(true);
        setContentView(sv);
        styleWindow();
        if (b == null) enter(col);

        handlePairIntent(getIntent());
        showTransfersIfAsked(getIntent());
        showWifiQrIfAsked(getIntent());
    }

    @Override protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        android.util.Log.i(LinkService.TAG, "onNewIntent extras=" + (i.getExtras() == null ? "none" : i.getExtras().keySet()));
        setIntent(i);
        handlePairIntent(i);
        askPhotosIfAsked(i);
        showTransfersIfAsked(i);
        showWifiQrIfAsked(i);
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

    /** Ferry in front: a copy made on the phone that hasn't reached the Mac yet goes now (the catch-up for copies
     *  Ferry couldn't notice, for example while its control switch was off). Only a copy newer than the last one sent
     *  or received and made in the last 10 minutes, never one marked sensitive (ClipActivity.pull). */
    private void onClipTileTap() {
        if (!FerryInput.on()) {
            openInputSwitch();
            return;
        }
        if (LinkService.isPaired(this)) {
            try { ClipActivity.pull(this, true, 10 * 60_000L); } catch (Exception e) { FerryInput.log("clip: catch-up failed: " + e); }
        }
        Toast.makeText(this, "Clipboard sync is automatic both ways", Toast.LENGTH_SHORT).show();
    }

    @Override public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus && LinkService.isPaired(this)) {
            try { ClipActivity.pull(this, true, 10 * 60_000L); } catch (Exception e) { FerryInput.log("clip: catch-up failed: " + e); }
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
        if (!LinkService.board.busy()) xferWanted = false; stopPulse(); }    // "No transfers running" doesn't stay on the main screen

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
            status.setText(LinkService.status); heroState(on);
            status.setContentDescription(LinkService.status);            // TalkBack: the words, not the dot's colour name
            String macBattery = on ? MacSide.batteryLine(LinkService.macPct, LinkService.macCharging) : null;
            boolean autoClipOn = FerryInput.on();
            boolean pausedPay = FerryInput.pausedForPayment(this);
            statusDetail.setText(on
                    ? (autoClipOn ? "Notifications, clipboard and files sync automatically."
                        : pausedPay ? "Auto clipboard (phone → Mac) paused for a payment app. Tap Clipboard below to resume."
                        : "Auto clipboard (phone → Mac) is off. Tap Clipboard below to turn it on.")
                        + (macBattery != null ? "\n" + macBattery + "." : "")
                    : LinkService.isPaired(this) ? FarGuard.notConnectedDetail(Companion.mine(this) != null) : "Not paired yet: pair with your Mac just below.");
        }
        if (clipTile != null && clipTileTitle != null && clipTileDetail != null) {
            boolean autoClipOn = FerryInput.on();
            boolean pausedPay = FerryInput.pausedForPayment(this);
            String ct = autoClipOn ? "Clipboard sync" : pausedPay ? "Clipboard paused" : "Enable clipboard";
            String cd = autoClipOn ? "Automatic both ways" : pausedPay ? "Tap to resume after paying" : "Tap to turn on auto sync";
            clipTileTitle.setText(ct);
            clipTileDetail.setText(cd);
            clipTile.setContentDescription(ct + ". " + cd);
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
            into.addView(warn(presence + (perm ? "" : "\nOpen Bluetooth settings"), v -> {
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
            into.addView(warn(line + "\nShow me", v -> {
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
        step(FerryInput.on(), "Control this phone from the Mac\n" + (FerryInput.pausedForPayment(this) ? "Paused for a payment: turn it back on. " : "Recommended. ")
                + "Copies on the phone go to the Mac by themselves; Phone Screen starts with no prompts; mouse, keyboard and hotspot work. Pauses itself while you pay. "
                + "(Accessibility → Ferry: use from Mac)" + (FerryInput.on() ? "" : r),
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
        extrasHeader.setText(twoLine("Extras", "Not needed: features ask when used · " + xOn + " of " + extras.getChildCount() + " on"));
        extrasHeader.setCompoundDrawablesRelative(icon(R.drawable.ui_tune, pal.text2, 22), null, icon(extrasOpen ? R.drawable.ui_expand : R.drawable.ui_chevron, pal.text3, 20), null);
        extrasHeader.setContentDescription("Extras, not needed; features ask when used. " + xOn + " of " + extras.getChildCount() + " on. "
                + (extrasOpen ? "Expanded" : "Collapsed"));
        extras.setVisibility(extrasOpen ? View.VISIBLE : View.GONE);
        int done = 0;
        for (int i = 0; i < setup.getChildCount(); i++) if (!setup.getChildAt(i).isEnabled()) done++;
        int all = setup.getChildCount();
        boolean show = setupOpen || done < all;
        boolean complete = done == all;
        setupHeader.setText(complete ? "Setup complete · " + done + " of " + all : "Needs you · " + done + " of " + all + " done");
        setupHeader.setTextColor(complete ? pal.text : pal.accent);
        setupHeader.setBackground(pressBg(complete ? card(pal.surface, pal.stroke, 16) : card(Pal.alpha(pal.accent, night ? 0x22 : 0x14), Pal.alpha(pal.accent, 0x40), 16)));
        setupHeader.setCompoundDrawablesRelative(icon(complete ? R.drawable.ui_done : R.drawable.ui_todo, complete ? pal.green : pal.accent, 22), null,
                icon(show ? R.drawable.ui_expand : R.drawable.ui_chevron, complete ? pal.text3 : pal.accent, 20), null);
        setupHeader.setContentDescription((done == all ? "Setup complete, " : "Needs you: ") + done + " of " + all + " done. " + (show ? "Expanded" : "Collapsed"));
        setup.setVisibility(show ? View.VISIBLE : View.GONE);
        // Owner's rule: a step only the person can do must be obvious. While any is left it sits right under the
        // connection card; once all are done it moves to the bottom.
        if (col != null && setupGroup.getParent() == col) {
            boolean pairFirst = pairBox.getParent() == col && pairBox.getVisibility() == View.VISIBLE && !LinkService.isPaired(this);
            int at = col.indexOfChild(setupGroup);
            boolean ok = complete ? at == col.indexOfChild(footer) - 1 : at == (pairFirst ? col.indexOfChild(pairBox) + 1 : 2);
            if (!ok) {
                col.removeView(setupGroup);
                col.addView(setupGroup, complete ? col.indexOfChild(footer) : pairFirst ? col.indexOfChild(pairBox) + 1 : 2);
            }
        }
    }

    private android.graphics.drawable.GradientDrawable rounded(int color) {
        android.graphics.drawable.GradientDrawable g = new android.graphics.drawable.GradientDrawable();
        g.setColor(color); g.setCornerRadius(14 * dp); return g;
    }

    /** A card: an icon in a tinted badge, a title and a short explanation. */
    private View tile(int iconId, int color, String t, String d, View.OnClickListener l) {
        LinearLayout v = new LinearLayout(this); v.setOrientation(LinearLayout.VERTICAL);
        int p = (int) (16 * dp); v.setPadding(p, p, p, p);
        v.setBackground(pressBg(card(pal.surface, pal.stroke, 20)));
        android.widget.ImageView i = new android.widget.ImageView(this);
        i.setImageDrawable(icon(iconId, color, 22)); i.setScaleType(android.widget.ImageView.ScaleType.CENTER);
        i.setBackground(card(Pal.alpha(color, night ? 0x2B : 0x1C), 0, 12));
        // P5.6: TalkBack reads the tile as one button, "Clipboard. What you copied, now on the Mac", not the icon.
        i.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        int s = (int) (40 * dp); v.addView(i, new LinearLayout.LayoutParams(s, s));
        v.setContentDescription(t + ". " + d);
        asButton(v);
        TextView a = text(t, 15.5f, pal.text, MEDIUM); a.setPadding(0, (int) (12 * dp), 0, 0); v.addView(a);
        TextView b = text(d, 13, pal.text2, REGULAR); b.setLineSpacing(1.5f * dp, 1f); b.setPadding(0, (int) (3 * dp), 0, 0); v.addView(b);
        v.setClickable(true); v.setOnClickListener(haptic(l)); v.setMinimumHeight((int) (128 * dp)); pressable(v);
        return v;
    }

    // ---------------------------------------------------------------- look (one palette for light and dark)

    /**
     * Every colour Ferry's screen uses, set by Ferry itself: the theme's colours and dimmed alphas looked different on
     * each phone maker's skin, and washed out in dark mode. Section colours match the Mac's Ferry window.
     */
    static final class Pal {
        final int bg, surface, surface2, stroke, text, text2, text3, accent, onAccent, ripple, green, blue, orange, purple, red;
        final boolean night;
        Pal(android.content.Context c, boolean n) {
            night = n;
            int dynAccent = M3Theme.accent(c);
            bg       = n ? 0xFF0B0D12 : 0xFFF3F4F7;
            surface  = n ? 0xFF151922 : 0xFFFFFFFF;
            surface2 = M3Theme.surfaceCard(c);
            stroke   = n ? 0x17FFFFFF : 0x14101828;
            text     = n ? 0xFFF2F4F8 : 0xFF11141A;
            text2    = n ? 0xFFA8B0BE : 0xFF545C6A;
            text3    = n ? 0xFF7A8394 : 0xFF7B8392;
            accent   = dynAccent;
            onAccent = n ? 0xFF08101F : 0xFFFFFFFF;
            ripple   = n ? 0x26FFFFFF : 0x1A0B1A3A;
            green    = n ? 0xFF4ADE9A : 0xFF14A04B;
            blue     = dynAccent;
            orange   = n ? 0xFFFFB25C : 0xFFE26E06;
            purple   = n ? 0xFFC792FF : 0xFF8B3CE0;
            red      = n ? 0xFFFF7A7A : 0xFFD42A2A;
        }
        /** The connection card: green-teal while linked, quiet grey while not. */
        int[] hero(boolean on) {
            if (on) return night ? new int[]{0xFF0E3A2C, 0xFF0D2636} : new int[]{0xFFD9F6E8, 0xFFDDEBFF};
            return night ? new int[]{0xFF1A1F29, 0xFF141821} : new int[]{0xFFEDF0F5, 0xFFF8F9FB};
        }
        static int alpha(int c, int a) { return (c & 0x00FFFFFF) | (a << 24); }
    }

    private Pal pal;
    private android.graphics.drawable.GradientDrawable heroBg;
    private View dot, halo;
    private LinearLayout setupGroup, footer;
    private Boolean heroOn;
    private android.animation.ObjectAnimator pulse;
    private Button selectedMac;
    private static final android.graphics.Typeface REGULAR = android.graphics.Typeface.create("sans-serif", android.graphics.Typeface.NORMAL),
            MEDIUM = android.graphics.Typeface.create("sans-serif-medium", android.graphics.Typeface.NORMAL),
            BOLD = android.graphics.Typeface.create("sans-serif", android.graphics.Typeface.BOLD);

    /** Status and navigation bars in the page's own colour, with dark icons on the light page. */
    private void styleWindow() {
        getWindow().setStatusBarColor(pal.bg); getWindow().setNavigationBarColor(pal.bg);
        getWindow().getDecorView().setBackgroundColor(pal.bg);
        android.view.WindowInsetsController c = getWindow().getInsetsController();
        int m = android.view.WindowInsetsController.APPEARANCE_LIGHT_STATUS_BARS | android.view.WindowInsetsController.APPEARANCE_LIGHT_NAVIGATION_BARS;
        if (c != null) c.setSystemBarsAppearance(night ? 0 : m, m);
    }

    private static boolean motion() { return android.animation.ValueAnimator.areAnimatorsEnabled(); }

    /** First open: the page settles in, top to bottom. Off when the person turned animations off. */
    private void enter(LinearLayout col) {
        if (!motion()) return;
        for (int i = 0; i < col.getChildCount(); i++) {
            View c = col.getChildAt(i);
            c.setAlpha(0f); c.setTranslationY(18 * dp);
            c.animate().alpha(1f).translationY(0).setStartDelay(Math.min(i, 9) * 38L).setDuration(460)
                    .setInterpolator(new android.view.animation.DecelerateInterpolator(2.2f)).start();
        }
    }

    /** Something that just opened fades and slides into place. */
    private void reveal(View v) {
        if (!motion()) return;
        v.setAlpha(0f); v.setTranslationY(-6 * dp);
        v.animate().alpha(1f).translationY(0).setStartDelay(0).setDuration(240).setInterpolator(new android.view.animation.DecelerateInterpolator()).start();
    }

    /** Presses sink a little and spring back; a light tick under the finger. */
    @android.annotation.SuppressLint("ClickableViewAccessibility")
    private void pressable(View v) {
        v.setOnTouchListener((x, e) -> {
            if (!x.isEnabled() || !motion()) return false;
            switch (e.getActionMasked()) {
                case android.view.MotionEvent.ACTION_DOWN:
                    x.animate().scaleX(0.965f).scaleY(0.965f).setStartDelay(0).setDuration(110).setInterpolator(new android.view.animation.DecelerateInterpolator()).start();
                    break;
                case android.view.MotionEvent.ACTION_UP: case android.view.MotionEvent.ACTION_CANCEL:
                    x.animate().scaleX(1f).scaleY(1f).setStartDelay(0).setDuration(260).setInterpolator(new android.view.animation.OvershootInterpolator(2.4f)).start();
                    break;
            }
            return false;
        });
    }

    private View.OnClickListener haptic(View.OnClickListener l) {
        return l == null ? null : v -> { v.performHapticFeedback(android.view.HapticFeedbackConstants.CONTEXT_CLICK); l.onClick(v); };
    }

    private TextView text(String s, float size, int color, android.graphics.Typeface face) {
        TextView t = new TextView(this); t.setText(s); t.setTextSize(size); t.setTextColor(color); t.setTypeface(face);
        return t;
    }

    private android.graphics.drawable.GradientDrawable card(int fill, int stroke, float radius) {
        android.graphics.drawable.GradientDrawable g = new android.graphics.drawable.GradientDrawable();
        g.setColor(fill); g.setCornerRadius(radius * dp); if (stroke != 0) g.setStroke((int) Math.max(1, dp), stroke); return g;
    }

    private android.graphics.drawable.Drawable pressBg(android.graphics.drawable.Drawable base) {
        return new android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(pal.ripple), base, null);
    }

    private View circle(int color) {
        View v = new View(this);
        android.graphics.drawable.GradientDrawable g = new android.graphics.drawable.GradientDrawable();
        g.setShape(android.graphics.drawable.GradientDrawable.OVAL); g.setColor(color); v.setBackground(g);
        return v;
    }

    private android.graphics.drawable.Drawable icon(int id, int color, float size) {
        android.graphics.drawable.Drawable d = getDrawable(id).mutate(); d.setTint(color);
        int s = (int) (size * dp); d.setBounds(0, 0, s, s); return d;
    }

    /** "Title" over a smaller, quieter second line, in one button. */
    private CharSequence twoLine(String title, String sub) {
        android.text.SpannableString s = new android.text.SpannableString(title + "\n" + sub);
        int a = title.length() + 1;
        s.setSpan(new android.text.style.RelativeSizeSpan(0.86f), a, s.length(), 0);
        s.setSpan(new android.text.style.ForegroundColorSpan(pal.text2), a, s.length(), 0);
        return s;
    }

    /** A full-width row: icon, text, and a chevron when it opens something. */
    private Button item(CharSequence s, int iconId, int iconColor, int textColor, boolean chevron, View.OnClickListener l) {
        Button b = new Button(this); b.setText(s); b.setAllCaps(false); b.setTextSize(15); b.setTextColor(textColor); b.setTypeface(REGULAR);
        b.setGravity(Gravity.START | Gravity.CENTER_VERTICAL); b.setStateListAnimator(null);
        b.setBackground(pressBg(card(pal.surface, pal.stroke, 16)));
        int h = (int) (16 * dp), v = (int) (14 * dp); b.setPadding(h, v, h, v);
        b.setMinHeight((int) (56 * dp)); b.setMinimumHeight((int) (56 * dp)); b.setLineSpacing(2 * dp, 1f);
        b.setCompoundDrawablePadding((int) (14 * dp));
        b.setCompoundDrawablesRelative(iconId == 0 ? null : icon(iconId, iconColor, 22), null, chevron ? icon(R.drawable.ui_chevron, pal.text3, 20) : null, null);
        b.setOnClickListener(haptic(l)); pressable(b); b.setLayoutParams(itemLp());
        return b;
    }

    private LinearLayout.LayoutParams itemLp() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2); lp.setMargins(0, (int) (5 * dp), 0, (int) (5 * dp)); return lp;
    }

    private LinearLayout.LayoutParams fieldLp() {
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2); lp.setMargins(0, (int) (10 * dp), 0, 0); return lp;
    }

    /** The one main action of a section: filled with the accent colour. */
    private Button primary(String s, View.OnClickListener l) {
        Button b = new Button(this); b.setText(s); b.setAllCaps(false); b.setTextSize(16); b.setTypeface(MEDIUM);
        b.setTextColor(pal.onAccent); b.setStateListAnimator(null); b.setGravity(Gravity.CENTER);
        b.setBackground(new android.graphics.drawable.RippleDrawable(android.content.res.ColorStateList.valueOf(0x33FFFFFF), card(pal.accent, 0, 14), null));
        b.setMinHeight((int) (52 * dp)); b.setMinimumHeight((int) (52 * dp));
        b.setOnClickListener(haptic(l)); pressable(b); return b;
    }

    /** A second choice next to a primary one: tinted, not filled. */
    private Button secondary(String s, View.OnClickListener l) {
        Button b = primary(s, l); b.setTextColor(pal.accent);
        b.setBackground(pressBg(card(Pal.alpha(pal.accent, night ? 0x24 : 0x16), 0, 14)));
        return b;
    }

    /** A small text-only action (Cancel on a transfer). */
    private Button textButton(String s, int color, View.OnClickListener l) {
        Button b = new Button(this); b.setText(s); b.setAllCaps(false); b.setTextSize(14); b.setTypeface(MEDIUM); b.setTextColor(color);
        b.setStateListAnimator(null); b.setBackground(pressBg(card(0x00000000, 0, 10)));
        int h = (int) (12 * dp); b.setPadding(h, 0, h, 0); b.setMinHeight((int) (44 * dp)); b.setMinimumHeight((int) (44 * dp)); b.setMinWidth(0); b.setMinimumWidth(0);
        b.setOnClickListener(haptic(l)); return b;
    }

    /** Something only the person can fix (walk-away lock off, night cut-off): amber, at the top of the steps. */
    private Button warn(String s, View.OnClickListener l) {
        Button b = item(s, R.drawable.ui_warn, pal.orange, pal.text, l != null, l);
        b.setBackground(pressBg(card(Pal.alpha(pal.orange, night ? 0x1F : 0x17), Pal.alpha(pal.orange, 0x40), 16)));
        return b;
    }

    /** A text box: filled, rounded, and outlined in the accent colour while typing in it. */
    private EditText field(String hint, int type) {
        EditText e = new EditText(this); e.setHint(hint); e.setInputType(type); e.setTextSize(16);
        e.setTextColor(pal.text); e.setHintTextColor(pal.text3); e.setTypeface(REGULAR); e.setSingleLine(true);
        android.graphics.drawable.Drawable idle = card(pal.surface2, pal.stroke, 14), on = card(pal.surface2, 0, 14);
        ((android.graphics.drawable.GradientDrawable) on).setStroke((int) (2 * dp), pal.accent);
        e.setBackground(idle); int h = (int) (16 * dp); e.setPadding(h, (int) (15 * dp), h, (int) (15 * dp));
        e.setOnFocusChangeListener((v, f) -> v.setBackground(f ? on : idle));
        return e;
    }

    /** The code box: big, spaced digits once typing starts; six at most. */
    private void codeStyle(EditText e) {
        // Strip spaces/non-digits before capping at 6 so pasting "123 456" from the Mac keeps all 6 digits.
        android.text.InputFilter digitsOnly = (src, start, end, dest, dstart, dend) -> {
            StringBuilder out = new StringBuilder();
            for (int i = start; i < end; i++) {
                char ch = src.charAt(i);
                if (ch >= '0' && ch <= '9') out.append(ch);
            }
            return out.length() == (end - start) ? null : out;
        };
        e.setFilters(new android.text.InputFilter[]{digitsOnly, new android.text.InputFilter.LengthFilter(6)});
        e.addTextChangedListener(new android.text.TextWatcher() {
            public void beforeTextChanged(CharSequence s, int a, int b, int c) { }
            public void onTextChanged(CharSequence s, int a, int b, int c) { }
            public void afterTextChanged(android.text.Editable s) {
                boolean any = s.length() > 0;
                e.setLetterSpacing(any ? 0.42f : 0f); e.setTextSize(any ? 22 : 16); e.setTypeface(any ? MEDIUM : REGULAR);
            }
        });
    }

    /** A numbered step: the number in a small accent circle, then the words. */
    private View numbered(int n, String s) {
        LinearLayout r = new LinearLayout(this); r.setGravity(Gravity.CENTER_VERTICAL); r.setPadding(0, (int) (10 * dp), 0, 0);
        TextView num = text(String.valueOf(n), 12.5f, pal.accent, MEDIUM); num.setGravity(Gravity.CENTER);
        android.graphics.drawable.GradientDrawable g = new android.graphics.drawable.GradientDrawable();
        g.setShape(android.graphics.drawable.GradientDrawable.OVAL); g.setColor(Pal.alpha(pal.accent, night ? 0x2E : 0x1C)); num.setBackground(g);
        num.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        int s22 = (int) (24 * dp); r.addView(num, new LinearLayout.LayoutParams(s22, s22));
        TextView t = text(s, 14.5f, pal.text, REGULAR); t.setPadding((int) (12 * dp), 0, 0, 0);
        r.addView(t, new LinearLayout.LayoutParams(0, -2, 1));
        r.setContentDescription("Step " + n + ": " + s);
        return r;
    }

    /** What works from the Mac without a tap here: a quiet card with a green check per line. */
    private View autoCard(String[] lines) {
        LinearLayout c = new LinearLayout(this); c.setOrientation(LinearLayout.VERTICAL);
        c.setBackground(card(pal.surface, pal.stroke, 20)); int p = (int) (16 * dp); c.setPadding(p, (int) (6 * dp), p, (int) (14 * dp));
        for (String s : lines) {
            TextView t = text(s, 14, pal.text2, REGULAR); t.setLineSpacing(2 * dp, 1f);
            t.setCompoundDrawablesRelative(icon(R.drawable.ui_check, pal.green, 18), null, null, null);
            t.setCompoundDrawablePadding((int) (12 * dp)); t.setPadding(0, (int) (10 * dp), 0, 0);
            c.addView(t);
        }
        return c;
    }

    /** Linked: green dot with a slow ripple and the green card; not linked: grey. Colours cross-fade on a change. */
    private void heroState(boolean on) {
        if (heroBg == null) return;
        ((android.graphics.drawable.GradientDrawable) dot.getBackground()).setColor(on ? pal.green : pal.text3);
        if (heroOn == null || !motion()) heroBg.setColors(pal.hero(on));
        else if (heroOn != on) {
            int[] from = pal.hero(heroOn), to = pal.hero(on);
            android.animation.ValueAnimator a = android.animation.ValueAnimator.ofFloat(0f, 1f); a.setDuration(520);
            android.animation.ArgbEvaluator ev = new android.animation.ArgbEvaluator();
            a.addUpdateListener(x -> { float f = (float) x.getAnimatedValue();
                heroBg.setColors(new int[]{(int) ev.evaluate(f, from[0], to[0]), (int) ev.evaluate(f, from[1], to[1])}); });
            a.start();
        }
        heroBg.setStroke((int) Math.max(1, dp), on ? Pal.alpha(pal.green, night ? 0x38 : 0x40) : pal.stroke);
        heroOn = on;
        if (on && visible == this && motion()) {
            if (pulse == null) {
                pulse = android.animation.ObjectAnimator.ofPropertyValuesHolder(halo,
                        android.animation.PropertyValuesHolder.ofFloat(View.SCALE_X, 1f, 2.8f),
                        android.animation.PropertyValuesHolder.ofFloat(View.SCALE_Y, 1f, 2.8f),
                        android.animation.PropertyValuesHolder.ofFloat(View.ALPHA, 0.55f, 0f));
                pulse.setDuration(1900); pulse.setRepeatCount(android.animation.ValueAnimator.INFINITE);
                pulse.setInterpolator(new android.view.animation.DecelerateInterpolator());
            }
            if (!pulse.isStarted()) pulse.start();
        } else stopPulse();
    }

    private void stopPulse() { if (pulse != null) pulse.cancel(); if (halo != null) halo.setAlpha(0f); }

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
        Intent target = OemDoctor.bestIntent(this);
        startActivity(target);
        boolean appInfo = Settings.ACTION_APPLICATION_DETAILS_SETTINGS.equals(target.getAction());
        Toast.makeText(this, appInfo
                ? "Battery usage → Allow background activity (and Auto launch, if your phone lists it)"
                : "Find Ferry here and allow it", Toast.LENGTH_LONG).show();
    }

    private LinearLayout col;
    private LinearLayout statusCard;
    private String sentCode;      // the pairing code last sent, cleared from the box once paired
    private LinearLayout extras, into;
    private Button extrasHeader;
    private boolean extrasOpen;
    private void step(boolean done, String text, View.OnClickListener grant) {
        int nl = text.indexOf('\n');      // "Title\nmore": the title, then the rest smaller and quieter
        CharSequence shown = nl > 0 ? twoLine(text.substring(0, nl), text.substring(nl + 1)) : text;
        Button b = item(shown, done ? R.drawable.ui_done : R.drawable.ui_todo, done ? pal.green : pal.accent, done ? pal.text2 : pal.text, !done, done ? null : grant);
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

    /** Ring my Mac (MacSide): over the link, or Bluetooth when there is none, so a Mac nearby can be found. */
    private void ringMac() {
        LinkService s = LinkService.instance;
        if (s == null || !LinkService.isPaired(this)) { Toast.makeText(this, "Pair with your Mac first", Toast.LENGTH_SHORT).show(); return; }
        s.ringMac(true);
        new android.app.AlertDialog.Builder(this).setTitle("Ringing your Mac")
                .setMessage("It plays a sound for " + MacSide.RING_SECONDS + " seconds, or until you stop it here or on the Mac.")
                .setPositiveButton("Stop", (d, w) -> { LinkService ls = LinkService.instance; if (ls != null) ls.ringMac(false); })
                .setNegativeButton("Close", null).show();
    }

    /** Play, pause or skip what plays on the Mac; the box stays open so you can skip several tracks. */
    private void macMediaBox() {
        LinkService s = LinkService.instance;
        if (s == null || !LinkService.status.startsWith("Connected")) { Toast.makeText(this, "Connect to your Mac first", Toast.LENGTH_SHORT).show(); return; }
        LinearLayout box = new LinearLayout(this); box.setOrientation(LinearLayout.HORIZONTAL);
        int pad = (int) (12 * dp); box.setPadding(pad, pad, pad, pad);
        String[][] keys = {{"Previous", "previous"}, {"Play / Pause", "play_pause"}, {"Next", "next"}};
        for (String[] k : keys) {
            Button b = new Button(this); b.setText(k[0]); b.setAllCaps(false);
            b.setOnClickListener(v -> { LinkService ls = LinkService.instance;
                if (ls == null || !ls.macMedia(k[1])) Toast.makeText(this, "Connect to your Mac first", Toast.LENGTH_SHORT).show(); });
            box.addView(b, new LinearLayout.LayoutParams(0, -2, 1));
        }
        new android.app.AlertDialog.Builder(this).setTitle("Media on your Mac").setView(box).setPositiveButton("Done", null).show();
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
        String c = code.getText().toString().replaceAll("\\D", "");
        if (h.isEmpty()) {
            FerryInput.log("pair: blocked (no Mac host/IP selected)");
            status.setText("Pick a Mac (or type its IP) first.");
            return;
        }
        if (c.length() != 6) {
            FerryInput.log("pair: blocked (code has " + c.length() + " digits)");
            status.setText("Enter all 6 digits shown on your Mac.");
            return;
        }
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
        final java.util.ArrayDeque<NsdServiceInfo> queue = new java.util.ArrayDeque<>();
        final boolean[] resolving = {false};
        final Runnable[] pump = new Runnable[1];
        pump[0] = () -> {
            if (resolving[0] || queue.isEmpty()) return;
            resolving[0] = true;
            NsdServiceInfo next = queue.poll();
            if (next == null) { resolving[0] = false; return; }
            nsd.resolveService(next, new NsdManager.ResolveListener() {
                public void onResolveFailed(NsdServiceInfo s, int e) {
                    runOnUiThread(() -> { resolving[0] = false; pump[0].run(); });
                }
                public void onServiceResolved(NsdServiceInfo s) {
                    String name = s.getServiceName(), addr = LinkService.pickHost(s);
                    runOnUiThread(() -> {
                        if (addr != null && !addr.isEmpty() && found.put(name, addr) == null) {
                            Button b = item(name, R.drawable.ui_mac, pal.blue, pal.text, false, v -> { host.setText(addr); code.requestFocus(); pickMac((Button) v); });
                            b.setContentDescription("Mac: " + name); macs.addView(b);
                        }
                        resolving[0] = false;
                        pump[0].run();
                    });
                }
            });
        };
        discovery = new NsdManager.DiscoveryListener() {
            public void onServiceFound(NsdServiceInfo s) {
                runOnUiThread(() -> { queue.add(s); pump[0].run(); });
            }
            public void onServiceLost(NsdServiceInfo s) { }
            public void onDiscoveryStarted(String t) { }
            public void onDiscoveryStopped(String t) { }
            public void onStartDiscoveryFailed(String t, int e) { }
            public void onStopDiscoveryFailed(String t, int e) { }
        };
        nsd.discoverServices("_ferrylink._tcp", NsdManager.PROTOCOL_DNS_SD, discovery);
    }

    /** The Mac tapped in the list: outlined and ticked, so it's clear which one the code goes to. */
    private void pickMac(Button b) {
        if (selectedMac != null) { selectedMac.setBackground(pressBg(card(pal.surface, pal.stroke, 16)));
            selectedMac.setCompoundDrawablesRelative(icon(R.drawable.ui_mac, pal.blue, 22), null, null, null); }
        android.graphics.drawable.GradientDrawable g = card(Pal.alpha(pal.accent, night ? 0x1C : 0x10), 0, 16); g.setStroke((int) (2 * dp), pal.accent);
        b.setBackground(pressBg(g)); b.setCompoundDrawablesRelative(icon(R.drawable.ui_mac, pal.blue, 22), null, icon(R.drawable.ui_check, pal.accent, 20), null);
        selectedMac = b;
    }

    private void stopDiscover() {
        if (discovery != null) try { getSystemService(NsdManager.class).stopServiceDiscovery(discovery); } catch (Exception ignored) { }
        discovery = null;
    }

    private TextView label(String s) {
        boolean head = s.equals(s.toUpperCase());
        TextView t = text(s, head ? 12.5f : 14, head ? pal.text3 : pal.text2, head ? MEDIUM : REGULAR);
        t.setPadding((int) ((head ? 4 : 0) * dp), (int) ((head ? 28 : 10) * dp), 0, (int) ((head ? 10 : 6) * dp));
        t.setLineSpacing(2 * dp, 1f);
        if (head) {
            t.setLetterSpacing(0.1f);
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
    private boolean mirrorAuto() { return LinkService.prefs(this).getBoolean(MirrorConsent.PREF, MirrorConsent.DEFAULT); }
    private CharSequence mirrorAutoLabel() {
        return twoLine("Start screen sharing without asking: " + (mirrorAuto() ? "On" : "Off"),
                mirrorAuto() ? "Ferry presses Start on Android's box when your Mac asks" : "You press Start on Android's box each time");
    }
    private String mirrorAutoSpoken() {
        return "Start screen sharing without asking, " + (mirrorAuto() ? "on" : "off") + ". Double tap to change.";
    }
    private void toggleMirrorAuto(Button b) {
        Runnable apply = () -> { b.setText(mirrorAutoLabel()); b.setContentDescription(mirrorAutoSpoken()); };
        if (mirrorAuto()) {
            LinkService.prefs(this).edit().putBoolean(MirrorConsent.PREF, false).apply();
            FerryInput.expectConsentUntil = 0;
            FerryInput.log("mirror: auto-start turned off on the phone");
            apply.run();
            return;
        }
        new android.app.AlertDialog.Builder(this)
                .setTitle("Start screen sharing without asking?")
                .setMessage("Android asks before any app shares your screen. With this on, Ferry presses Start for you on that box, "
                        + "for a few seconds after a Mac you paired asks to show this phone. Anyone using that Mac could then see "
                        + "your screen without touching the phone. You can turn it off here any time.")
                .setPositiveButton("Turn on", (d, w) -> {
                    LinkService.prefs(this).edit().putBoolean(MirrorConsent.PREF, true).apply();
                    FerryInput.log("mirror: auto-start turned on by the person on the phone");
                    apply.run();
                })
                .setNegativeButton("Cancel", null).show();
    }

    private Button mirrorAutoBtn;
    private void confirmForget() {
        new android.app.AlertDialog.Builder(this)
                .setTitle("Forget every Mac?")
                .setMessage("This phone stops trusting all your Macs and Ferry devices. Use it if a Mac was lost or stolen. "
                        + "To use Ferry again, pair with a code from the Mac.")
                .setPositiveButton("Forget", (d, w) -> { LinkService.forgetAllMacs(this); refresh(); })
                .setNegativeButton("Cancel", null).show();
    }

    private void showSettingsDialog() {
        android.content.SharedPreferences p = LinkService.prefs(this);
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        int pad = (int) (18 * dp);
        box.setPadding(pad, (int) (10 * dp), pad, (int) (6 * dp));
        addPrefSwitch(box, p, "autoAllow", true, "Auto-allow Ferry prompts",
                "Lets Ferry answer its own permission and update prompts while the control service is on.");
        addPrefSwitch(box, p, MirrorConsent.PREF, MirrorConsent.DEFAULT, "Auto-start screen sharing",
                "Answers Android's screen-sharing box when your paired Mac asks.", () -> {
                    if (mirrorAutoBtn != null) {
                        mirrorAutoBtn.setText(mirrorAutoLabel());
                        mirrorAutoBtn.setContentDescription(mirrorAutoSpoken());
                    }
                    if (!mirrorAuto()) FerryInput.expectConsentUntil = 0;
                });
        addPrefSwitch(box, p, "directPath", false, "Direct peer-to-peer path",
                "Tries a direct encrypted UDP link when far apart instead of sending everything through the relay.", () -> {
                    LinkService ls = LinkService.instance;
                    if (ls != null) ls.sendInfo();
                });
        addPrefSwitch(box, p, "handoff", true, "Browser handoff",
                "Offers the page open in your phone's browser on the Mac (never private tabs).");
        addPrefSwitch(box, p, "autoSaveWifi", true, "Auto-save Mac Wi-Fi",
                "Accepts Wi-Fi networks shared by your paired Mac.");
        addPrefSwitch(box, p, "payPause", true, "Pause control while paying",
                "Pauses the accessibility service automatically while banking or wallet apps are open.");
        java.util.List<String> dists = UnifiedPushReceiver.listDistributors(this);
        if (!dists.isEmpty()) {
            String cur = p.getString("upDistributor", dists.get(0));
            Button pick = secondary("Push distributor: " + cur, v -> showDistributorPicker(dists, (Button) v));
            LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2);
            lp.setMargins(0, (int) (14 * dp), 0, 0);
            box.addView(pick, lp);
        }
        ScrollView sv = new ScrollView(this);
        sv.addView(box);
        new android.app.AlertDialog.Builder(this)
                .setTitle("Ferry Settings")
                .setView(sv)
                .setPositiveButton("Done", null)
                .show();
    }

    private void addPrefSwitch(LinearLayout box, android.content.SharedPreferences p, String key, boolean def, String title, String sub) {
        addPrefSwitch(box, p, key, def, title, sub, null);
    }

    private void addPrefSwitch(LinearLayout box, android.content.SharedPreferences p, String key, boolean def, String title, String sub, Runnable after) {
        android.widget.Switch sw = new android.widget.Switch(this);
        sw.setText(twoLine(title, sub));
        sw.setTextColor(pal.text);
        sw.setChecked(p.getBoolean(key, def));
        sw.setPadding(0, (int) (10 * dp), 0, (int) (10 * dp));
        sw.setOnCheckedChangeListener((b, on) -> {
            p.edit().putBoolean(key, on).apply();
            if (after != null) after.run();
        });
        box.addView(sw);
    }

    private void showDistributorPicker(java.util.List<String> dists, Button target) {
        String[] arr = dists.toArray(new String[0]);
        String cur = LinkService.prefs(this).getString("upDistributor", arr[0]);
        int checked = Math.max(0, dists.indexOf(cur));
        new android.app.AlertDialog.Builder(this)
                .setTitle("UnifiedPush distributor")
                .setSingleChoiceItems(arr, checked, (d, idx) -> {
                    String chosen = arr[idx];
                    UnifiedPushReceiver.chooseDistributor(this, chosen);
                    target.setText("Push distributor: " + chosen);
                    Toast.makeText(this, "Switched push distributor to " + chosen, Toast.LENGTH_SHORT).show();
                    d.dismiss();
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    private void showPairedMacsDialog() {
        java.util.List<Keyring.Member> macList = new java.util.ArrayList<>();
        Keyring kr = LinkService.keyring(this);
        if (kr != null) {
            for (Keyring.Member m : kr.list().live()) {
                if ("mac".equals(m.kind)) macList.add(m);
            }
        }
        String activeId = LinkService.prefs(this).getString("macId", null);
        String activeName = LinkService.prefs(this).getString("macName", "Your Mac");
        if (macList.isEmpty() && activeId == null) {
            new android.app.AlertDialog.Builder(this).setTitle("Paired Macs")
                    .setMessage("No Macs are paired yet.")
                    .setPositiveButton("OK", null).show();
            return;
        }
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        int pad = (int) (18 * dp);
        box.setPadding(pad, (int) (8 * dp), pad, (int) (8 * dp));
        android.app.AlertDialog[] holder = new android.app.AlertDialog[1];
        if (!macList.isEmpty()) {
            for (Keyring.Member m : macList) {
                String label = m.name + (m.id.equals(activeId) ? " (active)" : "") + "\nKey " + m.fp().substring(0, 8);
                Button b = item(label, R.drawable.ui_mac, pal.blue, pal.text, false, v -> confirmRemoveMac(m.id, m.name, holder[0]));
                b.setContentDescription("Remove " + m.name);
                box.addView(b);
            }
        } else {
            Button b = item(activeName + " (active)", R.drawable.ui_mac, pal.blue, pal.text, false, v -> confirmRemoveMac(activeId, activeName, holder[0]));
            box.addView(b);
        }
        TextView hint = text("Tap a Mac to remove it from this phone.", 12.5f, pal.text3, REGULAR);
        hint.setPadding(0, (int) (8 * dp), 0, 0);
        box.addView(hint);
        holder[0] = new android.app.AlertDialog.Builder(this)
                .setTitle("Paired Macs")
                .setView(box)
                .setPositiveButton("Close", null)
                .show();
    }

    private void confirmRemoveMac(String id, String name, android.app.AlertDialog parent) {
        new android.app.AlertDialog.Builder(this)
                .setTitle("Remove " + name + "?")
                .setMessage("This phone will stop trusting " + name + " until you pair or join it again.")
                .setPositiveButton("Remove", (d, w) -> {
                    LinkService.forgetMac(this, id);
                    if (parent != null) parent.dismiss();
                    refresh();
                })
                .setNegativeButton("Cancel", null)
                .show();
    }

    private void showSetupDoctor() {
        new android.app.AlertDialog.Builder(this)
                .setTitle(getString(R.string.btn_setup_doctor) + " · " + OemDoctor.manufacturerLabel())
                .setMessage(OemDoctor.onboardingChecklist(this) + "\n\n" + OemDoctor.healthReport(this))
                .setPositiveButton(getString(R.string.btn_open_settings), (d, w) -> openAutostart())
                .setNegativeButton(getString(R.string.btn_done), null)
                .show();
    }

    static final String ACTION_SHOW_WIFI_QR = "io.github.ferry_mtp.ferry.SHOW_WIFI_QR";

    private void showWifiQrIfAsked(Intent i) {
        if (i == null || !ACTION_SHOW_WIFI_QR.equals(i.getAction())) return;
        String ssid = i.getStringExtra("ssid");
        String pass = i.getStringExtra("pass");
        String sec = i.getStringExtra("sec");
        if (ssid == null || ssid.isEmpty()) return;
        displayWifiQrModal(ssid, pass == null ? "" : pass, "open".equals(sec) ? "nopass" : "WPA");
    }

    private void displayWifiQrModal(String name, String pass, String sec) {
        int pad = (int) (18 * dp);
        String payload = QrMatrix.wifiPayload(name, pass, sec, false);
        boolean[][] m = QrMatrix.encode(payload);
        if (m == null) {
            android.app.AlertDialog.Builder b = new android.app.AlertDialog.Builder(this)
                    .setTitle(name)
                    .setMessage(pass.isEmpty()
                            ? "Open network (too long for compact phone QR encoder)."
                            : "Network name + password is too long for compact QR (max 78 B). You can copy the password or save it directly.")
                    .setPositiveButton(getString(R.string.btn_done), null);
            if (!pass.isEmpty()) {
                b.setNeutralButton("Copy Password", (d, w) -> {
                    android.content.ClipboardManager cm = getSystemService(android.content.ClipboardManager.class);
                    if (cm != null) cm.setPrimaryClip(android.content.ClipData.newPlainText("Wi-Fi password", pass));
                    Toast.makeText(this, "Password copied", Toast.LENGTH_SHORT).show();
                });
            }
            b.show();
            return;
        }
        int scale = 8, quiet = 4;
        int side = (m.length + quiet * 2) * scale;
        android.graphics.Bitmap bmp = android.graphics.Bitmap.createBitmap(side, side, android.graphics.Bitmap.Config.RGB_565);
        android.graphics.Canvas c = new android.graphics.Canvas(bmp);
        c.drawColor(android.graphics.Color.WHITE);
        android.graphics.Paint pt = new android.graphics.Paint();
        pt.setColor(android.graphics.Color.BLACK);
        for (int r = 0; r < m.length; r++) {
            for (int col = 0; col < m.length; col++) {
                if (m[r][col]) {
                    float x = (col + quiet) * scale, y = (r + quiet) * scale;
                    c.drawRect(x, y, x + scale, y + scale, pt);
                }
            }
        }
        android.widget.ImageView iv = new android.widget.ImageView(this);
        iv.setImageBitmap(bmp);
        iv.setAdjustViewBounds(true);
        iv.setPadding(pad, pad, pad, pad);
        android.app.AlertDialog.Builder db = new android.app.AlertDialog.Builder(this)
                .setTitle(name)
                .setView(iv)
                .setPositiveButton(getString(R.string.btn_done), null);
        if (!pass.isEmpty()) {
            db.setNeutralButton("Copy Password", (d, w) -> {
                android.content.ClipboardManager cm = getSystemService(android.content.ClipboardManager.class);
                if (cm != null) cm.setPrimaryClip(android.content.ClipData.newPlainText("Wi-Fi password", pass));
                Toast.makeText(this, "Password copied", Toast.LENGTH_SHORT).show();
            });
        }
        android.app.AlertDialog qrDlg = db.create();
        qrDlg.setOnDismissListener(x -> { if (!bmp.isRecycled()) bmp.recycle(); });
        qrDlg.show();
    }

    /** Offers instant system Wi-Fi / Hotspot QR settings (shows Android's saved password QR with zero typing!)
     *  plus a local custom-network QR generator using pure-Java QrMatrix (Versions 1-4, ≤ 78 B payload). */
    private void showWifiQrDialog() {
        String[] choices = {"Share current Wi-Fi (Android QR)", "Share Hotspot QR (Settings)", "Create custom Wi-Fi QR…"};
        new android.app.AlertDialog.Builder(this)
                .setTitle("Guest Wi-Fi QR")
                .setItems(choices, (d, which) -> {
                    if (which == 0) {
                        try { startActivity(new Intent(android.provider.Settings.ACTION_WIFI_SETTINGS)); }
                        catch (Throwable ignored) {}
                    } else if (which == 1) {
                        try { startActivity(HotspotHelper.settingsIntent(this)); }
                        catch (Throwable ignored) {}
                    } else {
                        showCustomWifiQrInput();
                    }
                })
                .setNegativeButton(getString(R.string.btn_cancel), null)
                .show();
    }

    private void showCustomWifiQrInput() {
        LinearLayout box = new LinearLayout(this);
        box.setOrientation(LinearLayout.VERTICAL);
        int pad = (int) (18 * dp);
        box.setPadding(pad, pad / 2, pad, pad / 2);
        android.widget.EditText ssid = new android.widget.EditText(this);
        ssid.setHint("Wi-Fi name (SSID)");
        android.widget.EditText pass = new android.widget.EditText(this);
        pass.setHint("Password (blank for open)");
        pass.setInputType(android.text.InputType.TYPE_CLASS_TEXT | android.text.InputType.TYPE_TEXT_VARIATION_PASSWORD);
        box.addView(ssid);
        box.addView(pass);
        new android.app.AlertDialog.Builder(this)
                .setTitle("Guest Wi-Fi QR")
                .setMessage("Generated on this phone only. Nothing leaves your device.")
                .setView(box)
                .setPositiveButton("Show QR", (d, w) -> {
                    String name = ssid.getText().toString().trim();
                    if (name.isEmpty()) return;
                    String p = pass.getText().toString();
                    displayWifiQrModal(name, p, p.isEmpty() ? "nopass" : "WPA");
                })
                .setNegativeButton(getString(R.string.btn_cancel), null)
                .show();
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
        xferCancelAll = textButton("Cancel all transfers", pal.red, v -> {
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
        card.setBackground(card(pal.surface, pal.stroke, 18)); card.setPadding((int) (16 * dp), p, (int) (8 * dp), p / 2);
        TextView title = text("", 15, pal.text, MEDIUM);
        title.setText((it.toMac ? "↑  To your Mac: " : "↓  From your Mac: ") + it.name);
        title.setSingleLine(true); title.setEllipsize(android.text.TextUtils.TruncateAt.MIDDLE);
        title.setContentDescription((it.toMac ? "Sending to your Mac: " : "Receiving from your Mac: ") + it.name);
        card.addView(title);
        TextView detail = text("", 13, pal.text2, REGULAR); detail.setPadding(0, (int) (2 * dp), 0, 0); card.addView(detail);
        android.widget.ProgressBar bar = new android.widget.ProgressBar(this, null, android.R.attr.progressBarStyleHorizontal);
        bar.setMax(100); bar.setProgressTintList(android.content.res.ColorStateList.valueOf(pal.accent));
        bar.setIndeterminateTintList(android.content.res.ColorStateList.valueOf(pal.accent));
        bar.setProgressBackgroundTintList(android.content.res.ColorStateList.valueOf(pal.surface2));
        LinearLayout.LayoutParams bl = new LinearLayout.LayoutParams(-1, -2); bl.setMargins(0, (int) (8 * dp), (int) (8 * dp), 0);
        card.addView(bar, bl);
        String key = it.key;
        Button cancel = textButton("Cancel", pal.red, v -> {
            LinkService s = LinkService.instance;
            if (s == null) { Toast.makeText(this, "Ferry isn't running", Toast.LENGTH_SHORT).show(); return; }
            v.setEnabled(false);
            s.cancelTransfer(key);
        });
        cancel.setContentDescription("Cancel " + it.name);
        LinearLayout.LayoutParams cl = new LinearLayout.LayoutParams(-2, -2); cl.gravity = Gravity.END;
        card.addView(cancel, cl);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(-1, -2); lp.setMargins(0, (int) (5 * dp), 0, (int) (5 * dp));
        card.setLayoutParams(lp);
        return new View[]{card, title, detail, bar};
    }

    private Button button(String s, View.OnClickListener l) {
        return item(s, 0, 0, pal.text, false, l);
    }
}
