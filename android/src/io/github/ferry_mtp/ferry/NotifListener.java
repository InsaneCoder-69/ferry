package io.github.ferry_mtp.ferry;

import android.app.Notification;
import android.app.RemoteInput;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.os.Bundle;
import android.service.notification.NotificationListenerService;
import android.service.notification.StatusBarNotification;
import android.util.Log;

/** Mirrors the phone's notifications to the Mac and performs replies and dismissals sent back from it. */
public class NotifListener extends NotificationListenerService {
    static volatile NotifListener instance;

    @Override public void onListenerConnected() { instance = this; LinkService.ensure(this); }
    @Override public void onListenerDisconnected() { instance = null; }

    static boolean mirrorable(StatusBarNotification sbn) {
        Notification n = sbn.getNotification();
        return !sbn.getPackageName().equals("io.github.ferry_mtp.ferry")
                && (n.flags & (Notification.FLAG_ONGOING_EVENT | Notification.FLAG_GROUP_SUMMARY | Notification.FLAG_FOREGROUND_SERVICE)) == 0
                && sbn.isClearable();
    }

    @Override public void onNotificationPosted(StatusBarNotification sbn) {
        LinkService s = LinkService.instance;
        if (s == null || !mirrorable(sbn)) return;
        Notification n = sbn.getNotification();
        Bundle x = n.extras;
        CharSequence title = x.getCharSequence(Notification.EXTRA_TITLE);
        CharSequence text = x.getCharSequence(Notification.EXTRA_BIG_TEXT);
        if (text == null) text = x.getCharSequence(Notification.EXTRA_TEXT);
        if (title == null && text == null) return;
        String appName = sbn.getPackageName();
        try {
            PackageManager pm = getPackageManager();
            appName = pm.getApplicationLabel(pm.getApplicationInfo(sbn.getPackageName(), 0)).toString();
        } catch (Exception ignored) { }
        s.send(LinkService.json("notif").put2("key", sbn.getKey()).put2("app", sbn.getPackageName())
                .put2("appName", appName).put2("title", title == null ? "" : title.toString())
                .put2("text", text == null ? "" : text.toString()).put2("reply", replyAction(n) != null)
                .put2("when", sbn.getPostTime()).put2("resend", resending));
    }

    @Override public void onNotificationRemoved(StatusBarNotification sbn) {
        LinkService s = LinkService.instance;
        if (s != null && mirrorable(sbn)) s.send(LinkService.json("notif_rm").put2("key", sbn.getKey()));
    }

    static Notification.Action replyAction(Notification n) {
        if (n.actions == null) return null;
        for (Notification.Action a : n.actions) {
            RemoteInput[] r = a.getRemoteInputs();
            if (r != null) for (RemoteInput ri : r) if (ri.getAllowFreeFormInput()) return a;
        }
        return null;
    }

    /** Sends everything currently on the phone, so a fresh connection starts in sync. */
    /** True while the phone resends what is already in its shade (on each reconnect): the Mac shows those quietly. */
    private static boolean resending;

    static void resendActive() {
        NotifListener l = instance;
        if (l == null) return;
        resending = true;
        try { for (StatusBarNotification sbn : l.getActiveNotifications()) l.onNotificationPosted(sbn); } catch (Exception ignored) { }
        finally { resending = false; }
    }

    static void reply(String key, String text) {
        NotifListener l = instance;
        if (l == null) return;
        try {
            for (StatusBarNotification sbn : l.getActiveNotifications()) {
                if (!sbn.getKey().equals(key)) continue;
                Notification.Action a = replyAction(sbn.getNotification());
                if (a == null) { Log.w(LinkService.TAG, "reply: notification has no reply action"); return; }
                Intent i = new Intent();
                Bundle results = new Bundle();
                for (RemoteInput ri : a.getRemoteInputs()) results.putCharSequence(ri.getResultKey(), text);
                RemoteInput.addResultsToIntent(a.getRemoteInputs(), i, results);
                a.actionIntent.send(l, 0, i);
                Log.i(LinkService.TAG, "replied to " + sbn.getPackageName());
                return;
            }
            Log.w(LinkService.TAG, "reply: notification no longer on the phone: " + key);
        } catch (Exception e) { Log.w(LinkService.TAG, "reply failed", e); }
    }

    static void dismiss(String key) {
        NotifListener l = instance;
        if (l != null) try { l.cancelNotification(key); Log.i(LinkService.TAG, "dismissed " + key); } catch (Exception e) { Log.w(LinkService.TAG, "dismiss failed", e); }
    }
}
