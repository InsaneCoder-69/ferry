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
        String token = SecretBox.get(p, "upToken");
        if (token == null) {
            token = UUID.randomUUID().toString();
            SharedPreferences.Editor e = p.edit();
            LinkService.putSecret(e, "upToken", token);
            e.apply();
        }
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

    static java.util.List<String> listDistributors(Context c) {
        java.util.List<String> out = new java.util.ArrayList<>();
        List<ResolveInfo> l = c.getPackageManager().queryBroadcastReceivers(new Intent(DIST_REGISTER), 0);
        for (ResolveInfo r : l) {
            if (r.activityInfo == null) continue;
            String pkg = r.activityInfo.packageName;
            if (!pkg.equals(c.getPackageName()) && !out.contains(pkg)) out.add(pkg);
        }
        return out;
    }

    static void chooseDistributor(Context c, String pkg) {
        SharedPreferences p = LinkService.prefs(c);
        String old = p.getString("upDistributor", null);
        String tok = SecretBox.get(p, "upToken");
        if (old != null && !old.equals(pkg) && tok != null) {
            try { c.sendBroadcast(new Intent(DIST_UNREGISTER).setPackage(old).putExtra("token", tok)); } catch (Exception ignored) { }
        }
        p.edit().putString("upDistributor", pkg).remove("pushEndpoint").remove("pushNoneLogged").apply();
        LinkService.pushTokenChanged(c);
        register(c);
    }

    static String pickDistributor(Context c, String saved) {
        java.util.List<String> dists = listDistributors(c);
        if (saved != null && dists.contains(saved)) return saved;
        return dists.isEmpty() ? null : dists.get(0);
    }

    @Override public void onReceive(Context c, Intent i) {
        Context app = c.getApplicationContext();
        SharedPreferences p = LinkService.prefs(app);
        String mine = SecretBox.get(p, "upToken");
        String token = i.getStringExtra("token");
        boolean ok = mine != null && token != null && java.security.MessageDigest.isEqual(
                mine.getBytes(StandardCharsets.UTF_8), token.getBytes(StandardCharsets.UTF_8));
        if (!ok) { Log.w(TAG, "unifiedpush: ignored a broadcast without Ferry's token"); return; }
        String a = String.valueOf(i.getAction());
        switch (a) {
            case NEW_ENDPOINT: {
                String ep = i.getStringExtra("endpoint");
                if (ep == null || !ep.startsWith("https://") || ep.length() > 2048) { Log.w(TAG, "unifiedpush: endpoint refused (https only)"); return; }
                if (ep.equals(SecretBox.get(p, "pushEndpoint"))) return;
                SharedPreferences.Editor ee = p.edit();
                LinkService.putSecret(ee, "pushEndpoint", ep);
                ee.apply();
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
