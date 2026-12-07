package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.provider.ContactsContract;
import android.provider.Telephony;
import android.util.Log;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.Map;
import org.json.JSONArray;
import org.json.JSONObject;

/** Text message threads for the Mac's Messages window. Read only when the Mac asks (the window is open), never stored,
 *  and only with READ_SMS, which the user grants on the phone. */
final class SmsThreads {
    private SmsThreads() {}

    static boolean allowed(Context c) { return c.checkSelfPermission(Manifest.permission.READ_SMS) == 0; }

    /** The newest {@code n} conversations: one "sms_threads" message with the latest text of each. */
    static void threads(LinkService s, int n) {
        n = Math.max(1, Math.min(n, 100));
        if (!allowed(s)) { s.send(LinkService.json("sms_threads").put2("need", true)); return; }
        Map<Long, JSONObject> out = new LinkedHashMap<>();
        Map<String, String> names = new HashMap<>();
        String[] cols = {Telephony.Sms.THREAD_ID, Telephony.Sms.ADDRESS, Telephony.Sms.BODY, Telephony.Sms.DATE,
                         Telephony.Sms.TYPE, Telephony.Sms.READ};
        try (Cursor c = s.getContentResolver().query(Telephony.Sms.CONTENT_URI, cols, null, null,
                Telephony.Sms.DATE + " DESC")) {
            int seen = 0;
            while (c != null && c.moveToNext() && out.size() < n && seen++ < 3000) {
                long tid = c.getLong(0);
                JSONObject t = out.get(tid);
                if (t != null) { if (c.getInt(5) == 0 && c.getInt(4) == 1) t.put("unread", t.optInt("unread") + 1); continue; }
                String addr = c.getString(1) == null ? "" : c.getString(1);
                t = new JSONObject();
                t.put("thread", tid).put("addr", addr).put("name", name(s, addr, names))
                 .put("text", clip(c.getString(2), 140)).put("date", c.getLong(3) / 1000.0)
                 .put("out", c.getInt(4) != 1).put("unread", c.getInt(5) == 0 && c.getInt(4) == 1 ? 1 : 0);
                out.put(tid, t);
            }
        } catch (Exception e) { Log.w(LinkService.TAG, "sms threads: " + e.getClass().getSimpleName()); }
        JSONArray a = new JSONArray();
        for (JSONObject t : out.values()) a.put(t);
        s.send(LinkService.json("sms_threads").put2("items", a));
        Log.i(LinkService.TAG, "sms threads: " + a.length() + " sent");
    }

    /** The newest {@code n} texts in one conversation, oldest first. */
    static void messages(LinkService s, long thread, int n) {
        n = Math.max(1, Math.min(n, 200));
        if (!allowed(s)) { s.send(LinkService.json("sms_threads").put2("need", true)); return; }
        JSONArray a = new JSONArray();
        String[] cols = {Telephony.Sms._ID, Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.TYPE, Telephony.Sms.ADDRESS};
        try (Cursor c = s.getContentResolver().query(Telephony.Sms.CONTENT_URI, cols, Telephony.Sms.THREAD_ID + "=?",
                new String[]{Long.toString(thread)}, Telephony.Sms.DATE + " DESC")) {
            while (c != null && c.moveToNext() && a.length() < n) {
                int type = c.getInt(3);
                JSONObject m = new JSONObject();
                m.put("id", c.getLong(0)).put("text", clip(c.getString(1), 4000)).put("date", c.getLong(2) / 1000.0)
                 .put("out", type != 1).put("failed", type == 5).put("pending", type == 4 || type == 6);
                if (a.length() == 0) m.put("addr", c.getString(4));
                a.put(m);
            }
        } catch (Exception e) { Log.w(LinkService.TAG, "sms messages: " + e.getClass().getSimpleName()); }
        JSONArray asc = new JSONArray();
        for (int i = a.length() - 1; i >= 0; i--) asc.put(a.opt(i));
        s.send(LinkService.json("sms_messages").put2("thread", thread).put2("items", asc));
    }

    /** The Mac asked and access is off: open Ferry on the phone, which asks. */
    static void ask(Context c) {
        c.startActivity(new Intent(c, MainActivity.class).putExtra("askSms", true).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
    }

    private static String name(Context c, String addr, Map<String, String> cache) {
        if (addr.isEmpty() || c.checkSelfPermission(Manifest.permission.READ_CONTACTS) != 0) return "";
        String hit = cache.get(addr);
        if (hit != null) return hit;
        String name = "";
        try (Cursor k = c.getContentResolver().query(Uri.withAppendedPath(ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(addr)),
                new String[]{ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
            if (k != null && k.moveToFirst() && k.getString(0) != null) name = k.getString(0);
        } catch (Exception ignored) {}
        cache.put(addr, name);
        return name;
    }

    private static String clip(String s, int max) { return s == null ? "" : s.length() <= max ? s : s.substring(0, max) + "…"; }
}
