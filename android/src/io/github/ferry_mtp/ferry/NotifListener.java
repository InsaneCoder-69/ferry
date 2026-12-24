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

    @Override public void onListenerConnected() { instance = this; LinkService.ensure(this); MediaBridge.start(this); }
    @Override public void onListenerDisconnected() { instance = null; MediaBridge.stop(); }

    // ------------------------------------------------------------------ Focus: Do Not Disturb both ways

    @Override public void onInterruptionFilterChanged(int f) { sendFocus(); }

    static void sendFocus() {
        NotifListener l = instance; LinkService s = LinkService.instance;
        if (l == null || s == null) return;
        int f = l.getCurrentInterruptionFilter();
        s.send(LinkService.json("focus").put2("on", f != INTERRUPTION_FILTER_ALL && f != INTERRUPTION_FILTER_UNKNOWN));
    }

    /** The Mac asked: priority only (the phone's own Do Not Disturb rules) or everything. */
    static void setFocus(boolean on) {
        NotifListener l = instance;
        if (l == null) { FerryInput.log("focus: notification access is off, can't change Do Not Disturb"); return; }
        l.requestInterruptionFilter(on ? INTERRUPTION_FILTER_PRIORITY : INTERRUPTION_FILTER_ALL);
        FerryInput.log("focus: Do Not Disturb " + (on ? "on" : "off") + " from the Mac");
    }

    /** Each notification's message time, title and text as last seen, to tell a bare re-post from a new message. */
    private static final java.util.Map<String, String> seenWhen = new java.util.concurrent.ConcurrentHashMap<>();

    /** {sender, text} of the received SMS whose time is the notification's message time, else null. */
    private String[] newestText(long when) {
        try (android.database.Cursor c = getContentResolver().query(android.provider.Telephony.Sms.Inbox.CONTENT_URI,
                new String[]{"body", "date", "address"}, "date >= ? AND date <= ?",
                new String[]{String.valueOf(when - 5000), String.valueOf(when + 5000)}, "date DESC LIMIT 1")) {
            if (c != null && c.moveToFirst()) {
                String from = c.getString(2) == null ? "" : c.getString(2), name = null;
                if (!from.isEmpty() && checkSelfPermission(android.Manifest.permission.READ_CONTACTS) == 0) {
                    try (android.database.Cursor p = getContentResolver().query(android.net.Uri.withAppendedPath(
                            android.provider.ContactsContract.PhoneLookup.CONTENT_FILTER_URI, android.net.Uri.encode(from)),
                            new String[]{android.provider.ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
                        if (p != null && p.moveToFirst()) name = p.getString(0);
                    } catch (Exception ignored) { }
                }
                return new String[]{name == null || name.isEmpty() ? from : name, c.getString(0)};
            }
        } catch (Exception e) { FerryInput.log("notif: couldn't read the newest text: " + e.getClass().getSimpleName()); }
        return null;
    }

    private static boolean sensitiveWarned;
    private boolean sensitive(StatusBarNotification sbn) {
        try {
            NotificationListenerService.Ranking r = new NotificationListenerService.Ranking();
            if (!getCurrentRanking().getRanking(sbn.getKey(), r)) return false;
            return (Boolean) NotificationListenerService.Ranking.class.getMethod("hasSensitiveContent").invoke(r);
        } catch (Throwable t) {
            if (!sensitiveWarned) { sensitiveWarned = true; FerryInput.log("notif: can't tell hidden code texts apart here (" + t.getClass().getSimpleName() + ")"); }
            return false;
        }
    }

    // ------------------------------------------------------------------ calls without the phone permission
    // Android's own call notification (CallStyle, Android 12+) names the caller and carries Answer/Decline buttons, so the
    // Mac can show a ring and answer or decline it with no extra permission. With READ_PHONE_STATE granted, CallMonitor
    // reports calls instead (it also has the number); the buttons stay here as the fallback for Answer and Decline.
    private static volatile android.app.PendingIntent answerPi, declinePi;
    private static String callKey, callState;

    private boolean callNotif(LinkService s, StatusBarNotification sbn) {
        Notification n = sbn.getNotification();
        if (android.os.Build.VERSION.SDK_INT < 31) return false;
        int type = Notification.CATEGORY_CALL.equals(n.category) ? n.extras.getInt(Notification.EXTRA_CALL_TYPE, 0) : 0;
        if (type != 0) {
            answerPi = n.extras.getParcelable(Notification.EXTRA_ANSWER_INTENT, android.app.PendingIntent.class);
            declinePi = n.extras.getParcelable(type == Notification.CallStyle.CALL_TYPE_INCOMING || type == Notification.CallStyle.CALL_TYPE_SCREENING
                    ? Notification.EXTRA_DECLINE_INTENT : Notification.EXTRA_HANG_UP_INTENT, android.app.PendingIntent.class);
        } else {
            // Dialers that skip Android's call template (seen: Google Dialer on the Android 14 image; many makers' dialers):
            // a call-category or call-channel notification with plain Answer / Decline buttons. Never a missed-call one.
            String ch = n.getChannelId() == null ? "" : n.getChannelId().toLowerCase(java.util.Locale.ROOT);
            boolean call = Notification.CATEGORY_CALL.equals(n.category) || (ch.contains("call") && !ch.contains("miss"));
            if (!call || ch.contains("miss")) return false;
            boolean ringing = n.fullScreenIntent != null || ch.contains("incoming");
            boolean ongoing = (n.flags & Notification.FLAG_ONGOING_EVENT) != 0;
            if (!ringing && !ongoing) return false;
            type = ringing ? Notification.CallStyle.CALL_TYPE_INCOMING : Notification.CallStyle.CALL_TYPE_ONGOING;
            answerPi = null; declinePi = null;
            if (n.actions != null) for (Notification.Action a : n.actions) {
                String t = a.title == null ? "" : a.title.toString().toLowerCase(java.util.Locale.ROOT);
                if (t.matches(".*(answer|accept|pick up|répondre|repondre|annehmen|contestar|atender|rispondi|antwoord|接听|接聽|応答|उत्तर|উত্তর|cevapla|ответить|odbierz).*")) answerPi = a.actionIntent;
                else if (t.matches(".*(decline|reject|hang up|end call|refuser|raccrocher|ablehnen|auflegen|rechazar|colgar|recusar|desligar|rifiuta|riaggancia|weiger|拒绝|拒絕|挂断|掛斷|拒否|終了|अस्वीकार|reddet|отклонить|завершить|odrzuć|rozłącz).*")) declinePi = a.actionIntent;
            }
            if (n.actions != null && n.actions.length == 2) {         // one recognised: the other button is its opposite
                if (answerPi != null && declinePi == null) declinePi = n.actions[0].actionIntent == answerPi ? n.actions[1].actionIntent : n.actions[0].actionIntent;
                else if (declinePi != null && answerPi == null && ringing) answerPi = n.actions[0].actionIntent == declinePi ? n.actions[1].actionIntent : n.actions[0].actionIntent;
            }
        }
        callKey = sbn.getKey();
        if (CallMonitor.watching()) return true;
        String st = type == Notification.CallStyle.CALL_TYPE_ONGOING ? "offhook" : "ringing";
        if (st.equals(callState)) return true;
        callState = st;
        CharSequence t = n.extras.getCharSequence(Notification.EXTRA_TITLE);
        String who = t == null ? "" : t.toString().replaceAll("[\\u202A-\\u202E\\u2066-\\u2069]", "").trim();
        boolean num = who.matches("[+\\d ()\\-.]{3,}");
        try {
            s.sendObj(new org.json.JSONObject().put("t", "call").put("state", st).put("number", num ? who : "").put("name", num ? "" : who));
        } catch (Exception ignored) { }
        FerryInput.log("call: " + st + " (from the call notification; phone permission off)");
        return true;
    }

    private static void callGone(String key) {
        if (key == null || !key.equals(callKey)) return;
        callKey = null; answerPi = null; declinePi = null;
        LinkService s = LinkService.instance;
        if (callState != null && !CallMonitor.watching() && s != null) {
            try { s.sendObj(new org.json.JSONObject().put("t", "call").put("state", "idle").put("number", "")); } catch (Exception ignored) { }
        }
        callState = null;
    }

    /** Presses the call notification's Answer (or Decline / Hang up) button; false when there is none. */
    static boolean pressCall(boolean answer) {
        android.app.PendingIntent pi = answer ? answerPi : declinePi;
        if (pi == null) return false;
        try {
            if (android.os.Build.VERSION.SDK_INT >= 34) {
                android.app.ActivityOptions o = android.app.ActivityOptions.makeBasic();
                o.setPendingIntentBackgroundActivityStartMode(android.app.ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED);
                pi.send(null, 0, null, null, null, null, o.toBundle());
            } else pi.send();
            FerryInput.log("call: pressed " + (answer ? "Answer" : "Decline") + " on the call notification");
            return true;
        } catch (Exception e) { FerryInput.log("call: the call notification's button failed: " + e); return false; }
    }

    static boolean mirrorable(StatusBarNotification sbn) {
        Notification n = sbn.getNotification();
        return !sbn.getPackageName().equals("io.github.ferry_mtp.ferry")
                && (n.flags & (Notification.FLAG_ONGOING_EVENT | Notification.FLAG_GROUP_SUMMARY | Notification.FLAG_FOREGROUND_SERVICE)) == 0
                && sbn.isClearable();
    }

    // ------------------------------------------------------------------ live status (timers, rides, deliveries)

    /** An ongoing notification worth seeing on the Mac: a running clock, a progress bar, or a "live" category. */
    static boolean live(StatusBarNotification sbn) {
        Notification n = sbn.getNotification();
        String p = sbn.getPackageName();
        if (p.equals("io.github.ferry_mtp.ferry") || p.equals("android") || p.equals("com.android.systemui")) return false;
        if ((n.flags & Notification.FLAG_ONGOING_EVENT) == 0 && (n.flags & Notification.FLAG_FOREGROUND_SERVICE) == 0) return false;
        String c = n.category == null ? "" : n.category;
        if (c.equals(Notification.CATEGORY_TRANSPORT) || c.equals(Notification.CATEGORY_CALL) || c.equals(Notification.CATEGORY_SERVICE)
                || c.equals(Notification.CATEGORY_SYSTEM) || c.equals(Notification.CATEGORY_STATUS)) return false;
        if (n.extras.containsKey(Notification.EXTRA_MEDIA_SESSION)) return false;
        boolean promoted = android.os.Build.VERSION.SDK_INT >= 36 && (n.flags & 0x40000 /* FLAG_PROMOTED_ONGOING */) != 0;
        boolean clock = n.extras.getBoolean(Notification.EXTRA_SHOW_CHRONOMETER);
        boolean progress = n.extras.getInt(Notification.EXTRA_PROGRESS_MAX) > 0 || n.extras.getBoolean(Notification.EXTRA_PROGRESS_INDETERMINATE);
        boolean kind = c.equals(Notification.CATEGORY_STOPWATCH) || c.equals(Notification.CATEGORY_NAVIGATION)
                || c.equals(Notification.CATEGORY_PROGRESS) || c.equals(Notification.CATEGORY_WORKOUT) || c.equals(Notification.CATEGORY_ALARM)
                || c.equals(Notification.CATEGORY_LOCATION_SHARING);
        return promoted || clock || kind || (progress && (n.flags & Notification.FLAG_FOREGROUND_SERVICE) == 0);
    }

    private static final java.util.Map<String, String> liveSent = new java.util.HashMap<>();
    private static final java.util.Map<String, Long> liveAt = new java.util.HashMap<>();

    private void sendLive(LinkService s, StatusBarNotification sbn) {
        Notification n = sbn.getNotification();
        Bundle x = n.extras;
        CharSequence title = x.getCharSequence(Notification.EXTRA_TITLE), text = x.getCharSequence(Notification.EXTRA_TEXT);
        if (title == null && text == null) return;
        int max = x.getInt(Notification.EXTRA_PROGRESS_MAX), cur = x.getInt(Notification.EXTRA_PROGRESS);
        boolean clock = x.getBoolean(Notification.EXTRA_SHOW_CHRONOMETER), down = x.getBoolean(Notification.EXTRA_CHRONOMETER_COUNT_DOWN);
        String sig = title + "|" + text + "|" + (max > 0 ? cur * 20 / max : -1) + "|" + clock + n.when + down;
        long now = android.os.SystemClock.uptimeMillis();
        // Rides and downloads update many times a second: send a change, but at most every 2 s.
        if (sig.equals(liveSent.get(sbn.getKey())) || (now - liveAt.getOrDefault(sbn.getKey(), 0L) < 2000 && !resending)) return;
        liveSent.put(sbn.getKey(), sig); liveAt.put(sbn.getKey(), now);
        s.send(LinkService.json("live").put2("key", sbn.getKey()).put2("app", sbn.getPackageName()).put2("appName", label(sbn.getPackageName()))
                .put2("title", title == null ? "" : title.toString()).put2("text", text == null ? "" : text.toString())
                .put2("max", max).put2("cur", cur).put2("clock", clock).put2("down", down).put2("when", n.when));
    }

    private String label(String pkg) {
        try { PackageManager pm = getPackageManager(); return pm.getApplicationLabel(pm.getApplicationInfo(pkg, 0)).toString(); }
        catch (Exception e) { return pkg; }
    }

    @Override public void onNotificationPosted(StatusBarNotification sbn) {
        LinkService s = LinkService.instance;
        if (s != null && callNotif(s, sbn)) return;
        if (s != null && live(sbn)) { sendLive(s, sbn); return; }
        if (s == null || !mirrorable(sbn)) return;
        // An app re-posting a notification with the same message time (Messages re-posts every conversation after a
        // reply, for one) has nothing new: forwarding it would banner old texts and codes again on the Mac.
        long when = sbn.getNotification().when;
        Bundle ex = sbn.getNotification().extras;
        String seen = when + "\u001F" + ex.getCharSequence(Notification.EXTRA_TITLE) + "\u001F" + ex.getCharSequence(Notification.EXTRA_TEXT)
                + "\u001F" + ex.getCharSequence(Notification.EXTRA_BIG_TEXT);
        String before = seenWhen.put(sbn.getKey(), seen);
        if (!resending && when != 0 && seen.equals(before)) return;
        // Seen before and about a message over 10 minutes old: an app refreshing its shade, not news.
        if (!resending && when != 0 && before != null && System.currentTimeMillis() - when > 10 * 60_000) return;
        // Android 15+ hides a text's content from Ferry when it holds a one-time code. With the SMS permission the code
        // reaches the Mac as its own "Code …" banner, so the hidden copy would only be a second, empty banner.
        // Only right after a code banner: a conversation that once held a code stays "sensitive" for its later texts.
        // (With READ_SMS the real text is filled in below and the Mac drops the repeat of a code it already showed.)
        if (android.os.Build.VERSION.SDK_INT >= 35 && !SmsThreads.allowed(this) && android.os.SystemClock.elapsedRealtime() - SmsReceiver.codeAt < 15_000
                && sensitive(sbn) && sbn.getPackageName().equals(android.provider.Telephony.Sms.getDefaultSmsPackage(this))) {
            FerryInput.log("notif: a text with a one-time code; its code banner stands in for it");
            return;
        }
        Notification n = sbn.getNotification();
        Bundle x = n.extras;
        CharSequence title = x.getCharSequence(Notification.EXTRA_TITLE);
        CharSequence text = x.getCharSequence(Notification.EXTRA_BIG_TEXT);
        if (text == null) text = x.getCharSequence(Notification.EXTRA_TEXT);
        if (title == null && text == null) return;
        // Android 15+ hides texts in a conversation that held a code. With READ_SMS (granted for Messages on the Mac) the
        // newest received text is read from the phone's message store instead, so the Mac shows what actually arrived.
        if (android.os.Build.VERSION.SDK_INT >= 35 && sensitive(sbn) && SmsThreads.allowed(this)
                && sbn.getPackageName().equals(android.provider.Telephony.Sms.getDefaultSmsPackage(this))) {
            String[] t = newestText(when);
            if (t != null) { text = t[1]; title = t[0]; }
        }
        String appName = sbn.getPackageName();
        try {
            PackageManager pm = getPackageManager();
            appName = pm.getApplicationLabel(pm.getApplicationInfo(sbn.getPackageName(), 0)).toString();
        } catch (Exception ignored) { }
        // One-time codes from the notification text: works without the SMS permission, and for codes sent by apps.
        // The text first: a title is often the sender's number, which must never be taken for the code.
        // A code only for a fresh message: an old one is useless and must not banner again when an app re-posts it.
        boolean fresh = when == 0 || Math.abs(System.currentTimeMillis() - when) < 120_000;
        String code = text == null || !fresh ? null : SmsReceiver.findCode(text.toString());
        if (code == null && fresh && title != null && text != null && SmsReceiver.findCode(text + " " + title) != null)
            code = SmsReceiver.findCode(title.toString());
        if (code != null && !resending) FerryInput.log("notif: one-time code found in " + sbn.getPackageName() + " (" + code.length() + " digits)");
        boolean canReply = replyAction(n) != null;
        org.json.JSONArray actions = safeActions(n);
        LinkService.JSONX msg = LinkService.json("notif").put2("key", sbn.getKey()).put2("app", sbn.getPackageName())
                .put2("appName", appName).put2("title", title == null ? "" : title.toString())
                .put2("text", text == null ? "" : text.toString()).put2("reply", canReply)
                .put2("code", code)
                .put2("when", sbn.getPostTime()).put2("resend", resending);
        if (actions.length() > 0) msg.put2("actions", actions);
        if (!resending && code == null && !(android.os.Build.VERSION.SDK_INT >= 35 && sensitive(sbn))) {
            String thumb = previewThumbBase64(x);
            if (!thumb.isEmpty()) msg.put2("img", thumb);
        }
        s.send(msg);
    }

    /** Downsamples BigPictureStyle EXTRA_PICTURE to ≤ 320 px JPEG (≤ 48 KB). Copies HARDWARE bitmaps safely & recycles. */
    private static String previewThumbBase64(Bundle extras) {
        if (extras == null) return "";
        android.graphics.Bitmap src = null, soft = null, scaled = null;
        try {
            Object raw = extras.get(Notification.EXTRA_PICTURE);
            if (!(raw instanceof android.graphics.Bitmap)) return "";
            src = (android.graphics.Bitmap) raw;
            if (src.isRecycled() || src.getWidth() <= 0 || src.getHeight() <= 0) return "";
            soft = src.getConfig() == android.graphics.Bitmap.Config.HARDWARE
                    ? src.copy(android.graphics.Bitmap.Config.ARGB_8888, false) : src;
            if (soft == null) return "";
            float sc = Math.min(1f, 320f / Math.max(soft.getWidth(), soft.getHeight()));
            scaled = sc < 1f ? android.graphics.Bitmap.createScaledBitmap(soft, Math.max(1, Math.round(soft.getWidth() * sc)),
                    Math.max(1, Math.round(soft.getHeight() * sc)), true) : soft;
            java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream(8192);
            scaled.compress(android.graphics.Bitmap.CompressFormat.JPEG, 72, bos);
            byte[] jpeg = bos.toByteArray();
            if (jpeg.length == 0 || jpeg.length > 48 * 1024) return "";
            return android.util.Base64.encodeToString(jpeg, android.util.Base64.NO_WRAP);
        } catch (Throwable ignored) {
            return "";
        } finally {
            if (scaled != null && scaled != soft && scaled != src && !scaled.isRecycled()) scaled.recycle();
            if (soft != null && soft != src && !soft.isRecycled()) soft.recycle();
        }
    }

    @Override public void onNotificationRemoved(StatusBarNotification sbn) {
        LinkService s = LinkService.instance;
        callGone(sbn.getKey());
        seenWhen.remove(sbn.getKey());
        if (s != null && liveSent.remove(sbn.getKey()) != null) s.send(LinkService.json("live_rm").put2("key", sbn.getKey()));
        else if (s != null && mirrorable(sbn)) s.send(LinkService.json("notif_rm").put2("key", sbn.getKey()));
    }

    static boolean isFreeFormReply(Notification.Action a) {
        RemoteInput[] r = a.getRemoteInputs();
        if (r != null) for (RemoteInput ri : r) if (ri.getAllowFreeFormInput()) return true;
        return false;
    }

    static Notification.Action replyAction(Notification n) {
        if (n.actions == null) return null;
        for (Notification.Action a : n.actions) if (isFreeFormReply(a)) return a;
        return null;
    }

    /** Up to 3 safe non-reply action buttons (e.g., Mark as read, Archive, Mute) to show natively on macOS. */
    static org.json.JSONArray safeActions(Notification n) {
        org.json.JSONArray out = new org.json.JSONArray();
        if (n.actions == null) return out;
        for (int i = 0; i < n.actions.length && out.length() < 3 && i < 16; i++) {
            Notification.Action a = n.actions[i];
            if (a == null || a.actionIntent == null || a.title == null || isFreeFormReply(a)) continue;
            String title = a.title.toString().replaceAll("\\s+", " ").trim();
            if (title.isEmpty()) continue;
            if (title.length() > 28) title = title.substring(0, 27) + "…";
            try { out.put(new org.json.JSONObject().put("idx", i).put("title", title)); } catch (Exception ignored) { }
        }
        return out;
    }

    static void pressAction(String key, int idx) {
        NotifListener l = instance;
        if (l == null || idx < 0 || idx >= 16) return;
        try {
            for (StatusBarNotification sbn : l.getActiveNotifications()) {
                if (!sbn.getKey().equals(key)) continue;
                Notification.Action[] acts = sbn.getNotification().actions;
                if (acts == null || idx >= acts.length) return;
                Notification.Action a = acts[idx];
                if (a == null || a.actionIntent == null || isFreeFormReply(a)) return;
                if (android.os.Build.VERSION.SDK_INT >= 34) {
                    android.app.ActivityOptions o = android.app.ActivityOptions.makeBasic();
                    o.setPendingIntentBackgroundActivityStartMode(android.app.ActivityOptions.MODE_BACKGROUND_ACTIVITY_START_ALLOWED);
                    a.actionIntent.send(l, 0, null, null, null, null, o.toBundle());
                } else a.actionIntent.send();
                Log.i(LinkService.TAG, "action " + idx + " pressed on " + sbn.getPackageName());
                return;
            }
            Log.w(LinkService.TAG, "action: notification no longer on the phone: " + key);
        } catch (Exception e) { Log.w(LinkService.TAG, "action failed", e); }
    }

    /** Sends everything currently on the phone, so a fresh connection starts in sync. */
    /** True while the phone resends what is already in its shade (on each reconnect): the Mac shows those quietly. */
    private static boolean resending;

    static void resendActive() {
        NotifListener l = instance;
        if (l == null) return;
        sendFocus();
        MediaBridge.update(true);           // a fresh session hears what plays, too
        resending = true;
        liveSent.clear();
        LinkService s = LinkService.instance;
        if (s != null) s.send(LinkService.json("live_reset"));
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

    /** Returns the active media notification's large icon (album art cached offline by Android/player). */
    static android.graphics.drawable.Icon mediaArtIcon(android.media.session.MediaSession.Token token, String pkg) {
        NotifListener l = instance;
        if (l == null) return null;
        try {
            StatusBarNotification[] list = l.getActiveNotifications();
            if (list == null) return null;
            android.graphics.drawable.Icon pkgFallback = null;
            for (StatusBarNotification sbn : list) {
                Notification n = sbn.getNotification();
                if (n == null || n.extras == null) continue;
                android.media.session.MediaSession.Token t = n.extras.getParcelable(
                        Notification.EXTRA_MEDIA_SESSION, android.media.session.MediaSession.Token.class);
                if (t == null) continue;
                android.graphics.drawable.Icon icon = n.getLargeIcon();
                if (icon == null) continue;
                if (token != null && token.equals(t)) return icon;
                if (pkgFallback == null && pkg != null && pkg.equals(sbn.getPackageName())) pkgFallback = icon;
            }
            return pkgFallback;
        } catch (Throwable ignored) {
            return null;
        }
    }
}
