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
        status = new TextView(this); status.setTextSize(16); status.setPadding(0, pad / 2, 0, pad); col.addView(status);

        col.addView(label("Pair with a Mac: on the Mac, click Ferry in the menu bar → Pair New Phone…, then pick it here and enter the code."));
        macs = new LinearLayout(this); macs.setOrientation(LinearLayout.VERTICAL); col.addView(macs);
        host = new EditText(this); host.setHint("Or type the Mac's IP address"); host.setInputType(InputType.TYPE_CLASS_PHONE); col.addView(host);
        code = new EditText(this); code.setHint("6-digit code"); code.setInputType(InputType.TYPE_CLASS_NUMBER); col.addView(code);
        col.addView(button("Pair", v -> pair(host.getText().toString().trim())));

        col.addView(label("Setup"));
        col.addView(button("Allow notification mirroring", v ->
                startActivity(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_DETAIL_SETTINGS)
                        .putExtra(Settings.EXTRA_NOTIFICATION_LISTENER_COMPONENT_NAME, new ComponentName(this, NotifListener.class).flattenToString()))));
        col.addView(button("Keep connected in the background", v -> {
            if (!getSystemService(PowerManager.class).isIgnoringBatteryOptimizations(getPackageName()))
                startActivity(new Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:" + getPackageName())));
        }));
        col.addView(button("Send clipboard to Mac", v -> startActivity(new Intent(this, ClipActivity.class))));
        col.addView(button("Show this screen on the Mac", v -> startActivity(new Intent(this, MirrorActivity.class))));
        // Android blocks apps from opening screens from the background. "Display over other apps" is the user-granted
        // exemption: with it, the Mac's "Show Phone Screen" opens the sharing prompt directly instead of a notification.
        col.addView(button("Let the Mac open screen sharing directly (Display over other apps)", v ->
                startActivity(new Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION, Uri.parse("package:" + getPackageName())))));
        col.addView(button("Allow text messages (copy codes on the Mac, send texts from the Mac)", v ->
                requestPermissions(new String[]{Manifest.permission.RECEIVE_SMS, Manifest.permission.SEND_SMS}, 2)));
        col.addView(button("Allow calls (see who's calling on the Mac, answer, decline, call from the Mac)", v ->
                requestPermissions(CallMonitor.permissions(), 3)));
        col.addView(button("Let the Mac sense when you walk away (Nearby devices, Bluetooth)", v ->
                requestPermissions(PresenceBeacon.permissions(), 4)));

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

    void refresh() { if (status != null) status.setText(LinkService.status); }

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
    }

    private Button button(String s, View.OnClickListener l) {
        Button b = new Button(this); b.setText(s); b.setGravity(Gravity.START | Gravity.CENTER_VERTICAL); b.setAllCaps(false);
        b.setOnClickListener(l); return b;
    }
}
