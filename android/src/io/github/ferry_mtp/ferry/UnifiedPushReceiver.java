package io.github.ferry_mtp.ferry;

import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.SharedPreferences;
import android.content.pm.ResolveInfo;
import android.util.Log;
import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.UUID;

/**
 * UnifiedPush connector (P3.6), written from the public connector/distributor broadcast protocol with no library:
 * Ferry registers with the first installed distributor app (ntfy and others) and gets an https endpoint; the relay
 * POSTs a wake to it; the distributor delivers it here as MESSAGE. Every broadcast must carry the random token Ferry
 * gave at registration, so another app can't feed Ferry a fake endpoint or a fake wake.
 */
public class UnifiedPushReceiver extends BroadcastReceiver {
    static final String TAG = "FerryPush";
    static final String DIST_REGISTER = "org.unifiedpush.android.distributor.REGISTER";
    static final String DIST_UNREGISTER = "org.unifiedpush.android.distributor.UNREGISTER";
    static final String DIST_ACK = "org.unifiedpush.android.distributor.MESSAGE_ACK";
    static final String NEW_ENDPOINT = "org.unifiedpush.android.connector.NEW_ENDPOINT";
    static final String MESSAGE = "org.unifiedpush.android.connector.MESSAGE";
    static final String UNREGISTERED = "org.unifiedpush.android.connector.UNREGISTERED";
    static final String FAILED = "org.unifiedpush.android.connector.REGISTRATION_FAILED";

    /** Registers with the saved distributor if it is still installed, else the first one installed. */
    static void register(Context c) {
        SharedPreferences p = LinkService.prefs(c);
        String dist = pickDistributor(c, p.getString("upDistributor", null));
        if (dist == null) { logOnce(c, "push: no UnifiedPush distributor installed; far-apart wake is off"); return; }
        String token = p.getString("upToken", null);
        if (token == null) { token = UUID.randomUUID().toString(); p.edit().putString("upToken", token).apply(); }
        p.edit().putString("upDistributor", dist).apply();
        Intent i = new Intent(DIST_REGISTER).setPackage(dist)
                .putExtra("token", token)
                .putExtra("application", c.getPackageName())
                .putExtra("message", "Ferry: wake the phone when the Mac is far away")
                // Lets newer distributors check which app is asking (the PendingIntent carries Ferry's identity).
                .putExtra("pi", PendingIntent.getBroadcast(c, 0, new Intent("io.github.ferry_mtp.ferry.UP_ID").setPackage(c.getPackageName()),
                        PendingIntent.FLAG_IMMUTABLE));
        c.sendBroadcast(i);
        Log.i(TAG, "unifiedpush: asked " + dist + " for an endpoint");
    }

    static String pickDistributor(Context c, String saved) {
        List<ResolveInfo> l = c.getPackageManager().queryBroadcastReceivers(new Intent(DIST_REGISTER), 0);
        String first = null;
        for (ResolveInfo r : l) {
            if (r.activityInfo == null) continue;
            String pkg = r.activityInfo.packageName;
            if (pkg.equals(c.getPackageName())) continue;
            if (pkg.equals(saved)) return pkg;
            if (first == null) first = pkg;
        }
        return first;
    }

    @Override public void onReceive(Context c, Intent i) {
        Context app = c.getApplicationContext();
        SharedPreferences p = LinkService.prefs(app);
        String mine = p.getString("upToken", null);
        String token = i.getStringExtra("token");
        if (mine == null || !mine.equals(token)) { Log.w(TAG, "unifiedpush: ignored a broadcast without Ferry's token"); return; }
        String a = String.valueOf(i.getAction());
        switch (a) {
            case NEW_ENDPOINT: {
                String ep = i.getStringExtra("endpoint");
                if (ep == null || !ep.startsWith("https://") || ep.length() > 2048) { Log.w(TAG, "unifiedpush: endpoint refused (https only)"); return; }
                if (ep.equals(p.getString("pushEndpoint", null))) return;
                p.edit().putString("pushEndpoint", ep).apply();
                FerryInput.log("push: UnifiedPush endpoint ready");
                LinkService.pushTokenChanged(app);
                break;
            }
            case MESSAGE: {
                byte[] b = i.getByteArrayExtra("bytesMessage");
                String m = b != null ? new String(b, StandardCharsets.UTF_8) : String.valueOf(i.getStringExtra("message"));
                String id = i.getStringExtra("id");
                String dist = p.getString("upDistributor", null);
                if (id != null && dist != null) {
                    c.sendBroadcast(new Intent(DIST_ACK).setPackage(dist).putExtra("token", token).putExtra("id", id));
                }
                if (isWake(m)) {
                    LinkService.ensure(app);
                    LinkService.wakeFromPush(app, "unifiedpush");
                }
                break;
            }
            case UNREGISTERED:
                p.edit().remove("pushEndpoint").apply();
                FerryInput.log("push: UnifiedPush distributor unregistered Ferry");
                LinkService.pushTokenChanged(app);
                break;
            case FAILED:
                FerryInput.log("push: UnifiedPush registration failed: " + i.getStringExtra("message"));
                break;
            default: break;
        }
    }

    /** The relay's wake body is {"t":"wake"}; nothing else is acted on. */
    static boolean isWake(String m) {
        if (m == null) return false;
        try { return "wake".equals(new org.json.JSONObject(m).optString("t")); } catch (Exception e) { return false; }
    }

    private static void logOnce(Context c, String m) {
        SharedPreferences p = LinkService.prefs(c);
        if (p.getBoolean("pushNoneLogged", false)) return;
        p.edit().putBoolean("pushNoneLogged", true).apply();
        FerryInput.log(m);
    }
}
