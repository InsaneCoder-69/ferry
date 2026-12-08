package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.content.Intent;
import android.net.wifi.WifiNetworkSuggestion;
import android.os.Bundle;
import android.provider.Settings;
import java.util.ArrayList;

/**
 * Wi-Fi password sharing (Mac → phone): opens Android's own "Save this network?" screen (Android 11+, every brand),
 * which saves the network to the phone like typing the password in Settings would. That screen only answers an app
 * that waits for its result, hence this invisible activity. Ferry's control service presses Save when it's on.
 */
public class WifiAddActivity extends Activity {
    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        Intent in = getIntent();
        String ssid = in.getStringExtra("ssid"), pass = in.getStringExtra("pass"), sec = in.getStringExtra("sec");
        if (ssid == null || ssid.isEmpty()) { finish(); return; }
        try {
            WifiNetworkSuggestion.Builder s = new WifiNetworkSuggestion.Builder().setSsid(ssid);
            if ("wpa3".equals(sec)) s.setWpa3Passphrase(pass);
            else if (!"open".equals(sec) && pass != null && !pass.isEmpty()) s.setWpa2Passphrase(pass);
            ArrayList<WifiNetworkSuggestion> list = new ArrayList<>();
            list.add(s.build());
            FerryInput.expectWifiSave(ssid);
            startActivityForResult(new Intent(Settings.ACTION_WIFI_ADD_NETWORKS)
                    .putParcelableArrayListExtra(Settings.EXTRA_WIFI_NETWORK_LIST, list), 1);
            FerryInput.log("wifi share: asking to save a network");
        } catch (Exception e) {
            report(false, "the phone could not open its Wi-Fi save screen: " + e.getMessage());
            finish();
        }
    }

    @Override protected void onActivityResult(int req, int result, Intent data) {
        FerryInput.expectWifiSaveUntil = 0;
        boolean ok = false;
        if (result == RESULT_OK && data != null) {
            ArrayList<Integer> r = data.getIntegerArrayListExtra(Settings.EXTRA_WIFI_NETWORK_RESULT_LIST);
            ok = r != null && !r.isEmpty() && (r.get(0) == Settings.ADD_WIFI_RESULT_SUCCESS || r.get(0) == Settings.ADD_WIFI_RESULT_ALREADY_EXISTS);
            report(ok, ok ? (r.get(0) == Settings.ADD_WIFI_RESULT_ALREADY_EXISTS ? "already saved" : "saved") : "not saved");
        } else report(false, "not saved on the phone");
        finish();
    }

    private static void report(boolean ok, String why) {
        FerryInput.log("wifi share: " + why);
        LinkService s = LinkService.instance;
        // Saving a network can make Android re-check Wi-Fi and drop the link for a few seconds, so the result is also
        // kept for a minute and sent again when the next session opens.
        LinkService.pendingWifiResult = LinkService.json("wifi_add_result").put2("ok", ok).put2("why", why);
        LinkService.pendingWifiResultAt = android.os.SystemClock.uptimeMillis();
        if (s != null) s.send(LinkService.pendingWifiResult);
    }
}
