package io.github.ferry_mtp.ferry;

import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.content.pm.PackageInfo;
import android.content.pm.PackageInstaller;
import android.net.Uri;
import android.util.Log;
import java.io.File;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.io.OutputStream;

/**
 * Updates Ferry from an APK the Mac sends over the link: no cable, no browser. Once Ferry has installed itself one time,
 * Android lets it update itself without asking (Android 12+ "update ownership"); the very first time Android asks once.
 * Only APKs of this very app are accepted, and Android itself refuses any not signed with the same key.
 */
final class Updater {
    static final String TAG = LinkService.TAG;
    static final String DONE = "io.github.ferry_mtp.ferry.UPDATE_DONE";

    /** SHA-256 of each signing certificate of an APK file, or of this installed app when apk is null. */
    static java.util.List<String> signers(Context c, String apk) {
        java.util.List<String> out = new java.util.ArrayList<>();
        try {
            int f = android.content.pm.PackageManager.GET_SIGNING_CERTIFICATES;
            PackageInfo pi = apk == null ? c.getPackageManager().getPackageInfo(c.getPackageName(), f)
                                         : c.getPackageManager().getPackageArchiveInfo(apk, f);
            android.content.pm.SigningInfo si = pi == null ? null : pi.signingInfo;
            if (si == null) return out;
            android.content.pm.Signature[] sig = si.hasMultipleSigners() ? si.getApkContentsSigners() : si.getSigningCertificateHistory();
            // One signer: the newest certificate of its history is the one in force (index 0 is the original).
            if (!si.hasMultipleSigners() && sig != null && sig.length > 0) sig = new android.content.pm.Signature[]{sig[sig.length - 1]};
            if (sig != null) for (android.content.pm.Signature s : sig) out.add(SignerPin.sha256(s.toByteArray()));
        } catch (Exception e) { FerryInput.log("update: couldn't read signing certificates: " + e); }
        return out;
    }

    /** notFerry runs (on the main thread) when the APK is some other app: it is then an ordinary received file. */
    static void install(Context c, Uri apk, String name, Runnable notFerry) {
        FerryInput.installWarned = false;           // a new update attempt: a warning gets its own notification
        new Thread(() -> {
            File tmp = new File(c.getCacheDir(), "update-" + System.nanoTime() + ".apk");
            boolean receiverRegistered = false;
            try {
                try (InputStream in = c.getContentResolver().openInputStream(apk); OutputStream o = new FileOutputStream(tmp)) {
                    byte[] b = new byte[1 << 16]; int n;
                    while ((n = in.read(b)) > 0) o.write(b, 0, n);
                }
                PackageInfo pi = c.getPackageManager().getPackageArchiveInfo(tmp.getPath(), 0);
                if (pi == null || !c.getPackageName().equals(pi.packageName)) {
                    FerryInput.log("update: " + name + " is not a Ferry APK, left in Downloads");
                    tmp.delete();
                    new android.os.Handler(android.os.Looper.getMainLooper()).post(notFerry);
                    return;
                }
                PackageInfo ownPi = c.getPackageManager().getPackageInfo(c.getPackageName(), 0);
                if (pi.getLongVersionCode() < ownPi.getLongVersionCode()) {
                    FerryInput.log("update: refused downgrade " + pi.getLongVersionCode() + " < installed " + ownPi.getLongVersionCode());
                    tmp.delete();
                    LinkService ls = LinkService.instance;
                    if (ls != null) ls.send(LinkService.json("update_result").put2("ok", false).put2("status", -4).put2("downgrade", true));
                    return;
                }
                // Plan step 6: only an APK signed exactly like this installed Ferry goes any further (SignerPin).
                java.util.List<String> apkCerts = signers(c, tmp.getPath()), own = signers(c, null);
                if (!SignerPin.sameSigner(apkCerts, own)) {
                    FerryInput.log("update: " + name + " is signed with " + SignerPin.describe(apkCerts) + ", this Ferry with "
                            + SignerPin.describe(own) + ": not installed");
                    tmp.delete();
                    LinkService ls = LinkService.instance;
                    if (ls != null) ls.send(LinkService.json("update_result").put2("ok", false).put2("status", -3).put2("key", true));
                    return;
                }
                if (!c.getPackageManager().canRequestPackageInstalls()) {
                    FerryInput.log("update: allow Ferry to install apps first (asking on the phone)");
                    Intent go = new Intent(android.provider.Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:" + c.getPackageName()))
                            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                    try {
                        c.startActivity(go);
                    } catch (RuntimeException ex) {
                        FerryInput.log("update: couldn't open install-apps settings from background: " + ex.getMessage());
                        postOpenNotification(c, 4712, "Allow Ferry to install updates", "Tap to allow Ferry to update itself", go);
                    }
                    for (int i = 0; i < 90 && !c.getPackageManager().canRequestPackageInstalls(); i++) Thread.sleep(2000);
                    if (!c.getPackageManager().canRequestPackageInstalls()) {
                        FerryInput.log("update: not allowed to install, gave up");
                        tmp.delete();
                        return;
                    }
                }
                PackageInstaller inst = c.getPackageManager().getPackageInstaller();
                PackageInstaller.SessionParams p = new PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL);
                p.setAppPackageName(c.getPackageName());
                p.setRequireUserAction(PackageInstaller.SessionParams.USER_ACTION_NOT_REQUIRED);
                if (android.os.Build.VERSION.SDK_INT >= 34) p.setRequestUpdateOwnership(true);
                int id = inst.createSession(p);
                String doneAction = DONE + "." + id;
                try (PackageInstaller.Session s = inst.openSession(id)) {
                    try (OutputStream o = s.openWrite("ferry.apk", 0, tmp.length());
                         InputStream in = new java.io.FileInputStream(tmp)) {
                        byte[] b = new byte[1 << 16]; int n;
                        while ((n = in.read(b)) > 0) o.write(b, 0, n);
                        s.fsync(o);
                    }
                    c.getApplicationContext().registerReceiver(new BroadcastReceiver() {
                        @Override public void onReceive(Context x, Intent i) {
                            int st = i.getIntExtra(PackageInstaller.EXTRA_STATUS, -999);
                            if (st == PackageInstaller.STATUS_PENDING_USER_ACTION) {
                                FerryInput.log("update: Android asks to confirm this first update on the phone");
                                FerryInput.expectInstallUntil = android.os.SystemClock.uptimeMillis() + 10 * 60_000;
                                Intent confirm = i.getParcelableExtra(Intent.EXTRA_INTENT, Intent.class);
                                if (confirm != null) {
                                    confirm.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                                    try { x.startActivity(confirm); }
                                    catch (RuntimeException ex) {
                                        postOpenNotification(x, 4713, "Finish updating Ferry", "Tap to confirm the update", confirm);
                                    }
                                }
                                return;
                            }
                            String why = String.valueOf(i.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE));
                            FerryInput.log("update: " + (st == PackageInstaller.STATUS_SUCCESS ? "installed" : "failed " + st + " " + why));
                            // Only delete the Downloads copy after the update actually succeeds.
                            if (st == PackageInstaller.STATUS_SUCCESS) {
                                try { c.getContentResolver().delete(apk, null, null); } catch (Exception ignored) { }
                            } else {
                                LinkService ls = LinkService.instance;
                                boolean key = st == PackageInstaller.STATUS_FAILURE_CONFLICT
                                        && (why.contains("UPDATE_INCOMPATIBLE") || why.toLowerCase(java.util.Locale.ROOT).contains("signature"));
                                if (ls != null) ls.send(LinkService.json("update_result").put2("ok", false).put2("status", st).put2("key", key));
                            }
                            FerryInput.expectInstallUntil = 0;
                            try { x.unregisterReceiver(this); } catch (Exception ignored) { }
                            tmp.delete();
                        }
                    }, new IntentFilter(doneAction), Context.RECEIVER_NOT_EXPORTED);
                    receiverRegistered = true;
                    PendingIntent done = PendingIntent.getBroadcast(c, id, new Intent(doneAction).setPackage(c.getPackageName()),
                            PendingIntent.FLAG_MUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
                    FerryInput.log("update: installing " + name);
                    // Some makers (OPPO/OnePlus/realme "security scan", Xiaomi, vivo) put their own screen in front even of a
                    // silent self-update, without telling the app. Stay ready until the result comes back (never bypassing warnings).
                    FerryInput.expectInstallUntil = android.os.SystemClock.uptimeMillis() + 10 * 60_000;
                    LinkService.prefs(c).edit().putLong("updateAt", System.currentTimeMillis()).apply();
                    s.commit(done.getIntentSender());
                }
            } catch (Exception e) {
                if (!receiverRegistered) tmp.delete();
                Log.w(TAG, "update failed", e);
                FerryInput.log("update: failed " + e);
            }
        }, "updater").start();
    }

    private static void postOpenNotification(Context c, int nid, String title, String text, Intent go) {
        try {
            android.app.NotificationManager nm = c.getSystemService(android.app.NotificationManager.class);
            if (nm == null) return;
            PendingIntent pi = PendingIntent.getActivity(c, nid, go, PendingIntent.FLAG_IMMUTABLE | PendingIntent.FLAG_UPDATE_CURRENT);
            android.app.Notification n = new android.app.Notification.Builder(c, LinkService.CH_LINK)
                    .setSmallIcon(R.drawable.ic_ferry).setContentTitle(title).setContentText(text)
                    .setContentIntent(pi).setAutoCancel(true).build();
            nm.notify(nid, n);
        } catch (Exception ignored) { }
    }
}
