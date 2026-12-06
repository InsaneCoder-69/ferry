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
import android.view.Gravity;
import android.view.View;
import android.widget.Button;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import java.util.LinkedHashMap;
import java.util.Map;

/** Pairing and setup. Everything else runs in LinkService. Plain Views: no AndroidX, keeps the APK tiny. */
public class MainActivity extends Activity {
    private static MainActivity visible;
    private TextView status;
    private LinearLayout macs;
    private EditText code, host;
    private LinearLayout pairBox, setup;
    private final Map<String, String> found = new LinkedHashMap<>();
    private NsdManager.DiscoveryListener discovery;

    static void refreshIfVisible() { if (visible != null) visible.refresh(); }

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != 0)
            requestPermissions(new String[]{Manifest.permission.POST_NOTIFICATIONS}, 1);
        startForegroundService(new Intent(this, LinkService.class));

        int pad = (int) (20 * getResources().getDisplayMetrics().density);
        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(pad, pad * 2, pad, pad);
        TextView title = new TextView(this); title.setText("Ferry"); title.setTextSize(28); col.addView(title);
        status = new TextView(this); status.setTextSize(16); status.setPadding(0, pad / 4, 0, pad / 2); col.addView(status);

        // Everything the phone can start, one tap each.
        col.addView(label("Send to your Mac"));
        col.addView(row(tile("📋  Clipboard", v -> startActivity(new Intent(this, ClipActivity.class))),
                        tile("📄  A file", v -> startActivityForResult(new Intent(Intent.ACTION_OPEN_DOCUMENT)
                                .addCategory(Intent.CATEGORY_OPENABLE).setType("*/*").putExtra(Intent.EXTRA_ALLOW_MULTIPLE, true), PICK_FILE))));
        col.addView(row(tile("🖥  This screen", v -> startActivity(new Intent(this, MirrorActivity.class))),
                        tile("📡  Quick Share", v -> startActivity(new Intent().setComponent(new ComponentName("com.google.android.gms",
                                "com.google.android.gms.nearby.sharing.main.MainActivity")).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)))));
        col.addView(row(tile("📶  Hotspot", v -> startActivity(HotspotHelper.settingsIntent(this))),
                        tile("🔗  Pair a Mac", v -> pairBox.setVisibility(pairBox.getVisibility() == View.VISIBLE ? View.GONE : View.VISIBLE))));
        col.addView(label("From the Mac's menu bar you can also: see this screen and control it, use this camera, ring the phone, send texts, answer calls, share the hotspot, and lock the Mac when you walk away."));

        pairBox = new LinearLayout(this); pairBox.setOrientation(LinearLayout.VERTICAL);
        pairBox.addView(label("Pair with a Mac: on the Mac, click Ferry in the menu bar → Pair New Phone…, then pick it here and enter the code."));
        macs = new LinearLayout(this); macs.setOrientation(LinearLayout.VERTICAL); pairBox.addView(macs);
        host = new EditText(this); host.setHint("Or type the Mac's IP address"); host.setInputType(InputType.TYPE_CLASS_PHONE); pairBox.addView(host);
        code = new EditText(this); code.setHint("6-digit code"); code.setInputType(InputType.TYPE_CLASS_NUMBER); pairBox.addView(code);
        pairBox.addView(button("Pair", v -> pair(host.getText().toString().trim())));
        pairBox.setVisibility(LinkService.isPaired(this) ? View.GONE : View.VISIBLE);
        col.addView(pairBox);

        // Setup checklist: each line shows ✓ once granted; tap to grant.
        col.addView(label("Setup"));
        setup = new LinearLayout(this); setup.setOrientation(LinearLayout.VERTICAL); col.addView(setup);

        ScrollView sv = new ScrollView(this); sv.addView(col);
        // Android 15+ draws apps edge to edge: keep the content clear of the status and navigation bars.
        if (getActionBar() != null) getActionBar().hide();
        sv.setFitsSystemWindows(true);
        setContentView(sv);

        handlePairIntent(getIntent());
    }

    @Override protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        android.util.Log.i(LinkService.TAG, "onNewIntent extras=" + (i.getExtras() == null ? "none" : i.getExtras().keySet()));
        setIntent(i);
        handlePairIntent(i);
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

    @Override protected void onResume() { super.onResume(); visible = this; refresh(); discover(); }
    @Override protected void onPause() { super.onPause(); visible = null; stopDiscover(); }

    void refresh() {
        if (status != null) status.setText(LinkService.status);
        if (setup == null) return;
        if (LinkService.isPaired(this) && LinkService.status.startsWith("Connected")) pairBox.setVisibility(View.GONE);
        setup.removeAllViews();
        PowerManager pm = getSystemService(PowerManager.class);
        boolean listener = getSystemService(android.app.NotificationManager.class)
                .isNotificationListenerAccessGranted(new ComponentName(this, NotifListener.class));
        step(listener, "Mirror notifications to the Mac", v -> startActivity(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS)
                .putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME, new ComponentName(this, NotifListener.class).flattenToString())));
        step(pm.isIgnoringBatteryOptimizations(getPackageName()), "Stay connected in the background", v ->
                startActivity(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:" + getPackageName()))));
        step(Settings.canDrawOverlays(this), "Let the Mac open screen sharing and the camera directly", v ->
                startActivity(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:" + getPackageName()))));
        step(has(Manifest.permission.RECEIVE_SMS, Manifest.permission.SEND_SMS), "Text messages: codes to the Mac, send texts from it", v ->
                requestPermissions(new String[]{Manifest.permission.RECEIVE_SMS, Manifest.permission.SEND_SMS}, 2));
        step(has(CallMonitor.permissions()), "Calls: see who's calling, answer or call from the Mac", v -> requestPermissions(CallMonitor.permissions(), 3));
        step(has(PresenceBeacon.permissions()), "Lock the Mac when you walk away (Bluetooth)", v -> requestPermissions(PresenceBeacon.permissions(), 4));
        step(has(Manifest.permission.CAMERA), "Use this camera as the Mac's webcam", v -> requestPermissions(new String[]{Manifest.permission.CAMERA}, 5));
    }

    private boolean has(String... perms) { for (String p : perms) if (checkSelfPermission(p) != 0) return false; return true; }

    private void step(boolean done, String text, View.OnClickListener grant) {
        Button b = button((done ? "✓  " : "○  ") + text, done ? null : grant);
        b.setEnabled(!done); setup.addView(b);
    }

    private static final int PICK_FILE = 9;

    /** A picked file goes through the same path as Android's share sheet → Send to Mac. */
    @Override protected void onActivityResult(int req, int res, Intent data) {
        super.onActivityResult(req, res, data);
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

    private LinearLayout row(View a, View b) {
        LinearLayout r = new LinearLayout(this); r.setOrientation(LinearLayout.HORIZONTAL);
        LinearLayout.LayoutParams lp = new LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1);
        r.addView(a, lp); r.addView(b, new LinearLayout.LayoutParams(lp));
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
        status.setText("Pairing…");
    }

    private void discover() {
        NsdManager nsd = getSystemService(NsdManager.class);
        discovery = new NsdManager.DiscoveryListener() {
            public void onServiceFound(NsdServiceInfo s) {
                nsd.resolveService(s, new NsdManager.ResolveListener() {
                    public void onResolveFailed(NsdServiceInfo s, int e) { }
                    public void onServiceResolved(NsdServiceInfo s) {
                        String name = s.getServiceName(), addr = s.getHost().getHostAddress();
                        runOnUiThread(() -> { if (found.put(name, addr) == null) macs.addView(button("💻 " + name, v -> {
                            host.setText(addr); code.requestFocus(); })); });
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
        TextView t = new TextView(this); t.setText(s); t.setPadding(0, 40, 0, 10); return t;
    }

    @Override public void onRequestPermissionsResult(int req, String[] p, int[] r) {
        super.onRequestPermissionsResult(req, p, r);
        LinkService s = LinkService.instance;
        if (req == 3 && s != null) s.startCalls();
        refresh();
    }

    private Button button(String s, View.OnClickListener l) {
        Button b = new Button(this); b.setText(s); b.setGravity(Gravity.START | Gravity.CENTER_VERTICAL); b.setAllCaps(false);
        b.setOnClickListener(l); return b;
    }
}
