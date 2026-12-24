package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.net.Uri;
import android.provider.ContactsContract;
import android.provider.Telephony;
import android.util.Log;
import java.io.InputStream;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import org.json.JSONArray;
import org.json.JSONObject;

/** Text message threads for the Mac's Messages window. Read only when the Mac asks (the window is open), never stored,
 *  and only with READ_SMS, which the user grants on the phone. Covers plain texts (SMS) and picture/group messages
 *  (MMS), from Android's own message store, which every phone's messaging app writes to. Chat (RCS) messages live
 *  inside the messaging app and are not readable by other apps on any Android. */
final class SmsThreads {
    private SmsThreads() {}

    static boolean allowed(Context c) { return c.checkSelfPermission(Manifest.permission.READ_SMS) == 0; }

    private static final Uri CONVERSATIONS = Uri.parse("content://mms-sms/conversations?simple=true");
    private static final Uri CANONICAL = Uri.parse("content://mms-sms/canonical-addresses");
    private static final Uri MMS = Uri.parse("content://mms");
    private static final Uri MMS_PART = Uri.parse("content://mms/part");

    /** The newest {@code n} conversations: one "sms_threads" message with the latest text of each. */
    static void threads(LinkService s, int n) {
        n = Math.max(1, Math.min(n, 100));
        if (!allowed(s)) { s.send(LinkService.json("sms_threads").put2("need", true)); return; }
        s.watchMessages();
        JSONArray a = null;
        try { a = fromConversations(s, n); } catch (Exception e) { Log.w(LinkService.TAG, "sms threads: conversations: " + e.getClass().getSimpleName()); }
        boolean fallback = a == null || a.length() == 0;
        if (fallback) a = fromSms(s, n);
        s.send(LinkService.json("sms_threads").put2("items", a));
        Log.i(LinkService.TAG, "sms threads: " + a.length() + " sent" + (fallback ? " (texts only)" : ""));
    }

    /** Android's conversation list (texts and picture/group messages alike), as messaging apps read it. */
    private static JSONArray fromConversations(Context c, int n) {
        List<Object[]> rows = new ArrayList<>();
        Set<String> ids = new HashSet<>();
        try (Cursor k = c.getContentResolver().query(CONVERSATIONS, new String[]{"_id", "date", "recipient_ids", "snippet", "read"},
                null, null, "date DESC")) {
            while (k != null && k.moveToNext() && rows.size() < n) {
                String rec = k.getString(2) == null ? "" : k.getString(2).trim();
                if (rec.isEmpty()) continue;                                  // a draft with no one to send to
                rows.add(new Object[]{k.getLong(0), k.getLong(1), rec, k.getString(3), k.getInt(4)});
                for (String id : rec.split(" ")) if (!id.isEmpty()) ids.add(id);
            }
        }
        if (rows.isEmpty()) return null;
        Map<String, String> addrOf = new HashMap<>();
        StringBuilder in = new StringBuilder();
        for (String id : ids) if (id.matches("\\d+")) in.append(in.length() == 0 ? "" : ",").append(id);
        if (in.length() > 0) try (Cursor k = c.getContentResolver().query(CANONICAL, new String[]{"_id", "address"}, "_id IN (" + in + ")", null, null)) {
            while (k != null && k.moveToNext()) addrOf.put(Long.toString(k.getLong(0)), k.getString(1) == null ? "" : k.getString(1));
        }
        Map<Long, Integer> unread = unreadCounts(c);
        Map<String, String> names = new HashMap<>();
        JSONArray a = new JSONArray();
        for (Object[] r : rows) {
            long tid = (Long) r[0];
            String[] rec = ((String) r[2]).split(" ");
            List<String> addrs = new ArrayList<>(), who = new ArrayList<>();
            for (String id : rec) { String ad = addrOf.get(id); if (ad != null && !ad.isEmpty()) addrs.add(ad); }
            if (addrs.isEmpty()) continue;
            for (String ad : addrs) { String nm = name(c, ad, names); who.add(nm.isEmpty() ? ad : nm); }
            String snippet = r[3] == null ? "" : (String) r[3];
            JSONObject t = new JSONObject();
            try {
                t.put("thread", tid).put("addr", addrs.get(0)).put("date", (Long) r[1] / 1000.0)
                 .put("name", addrs.size() > 1 ? String.join(", ", who) : name(c, addrs.get(0), names))
                 .put("text", snippet.isEmpty() ? "Picture or attachment" : clip(snippet, 140))
                 .put("unread", unread.containsKey(tid) ? unread.get(tid) : ((Integer) r[4] == 0 ? 1 : 0));
                if (addrs.size() > 1) t.put("group", true).put("members", addrs.size());
            } catch (Exception ignored) {}
            a.put(t);
        }
        return a;
    }

    private static Map<Long, Integer> unreadCounts(Context c) {
        Map<Long, Integer> m = new HashMap<>();
        try (Cursor k = c.getContentResolver().query(Telephony.Sms.CONTENT_URI, new String[]{Telephony.Sms.THREAD_ID},
                Telephony.Sms.READ + "=0 AND " + Telephony.Sms.TYPE + "=1", null, null)) {
            while (k != null && k.moveToNext()) m.merge(k.getLong(0), 1, Integer::sum);
        } catch (Exception ignored) {}
        try (Cursor k = c.getContentResolver().query(MMS, new String[]{"thread_id"}, "read=0 AND msg_box=1", null, null)) {
            while (k != null && k.moveToNext()) m.merge(k.getLong(0), 1, Integer::sum);
        } catch (Exception ignored) {}
        return m;
    }

    /** The old way, texts only: for a phone whose message store has no conversation list. */
    private static JSONArray fromSms(LinkService s, int n) {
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
        return a;
    }

    /** The newest {@code n} messages in one conversation (texts and picture messages), oldest first. */
    static void messages(LinkService s, long thread, int n) {
        n = Math.max(1, Math.min(n, 300));
        if (!allowed(s)) { s.send(LinkService.json("sms_threads").put2("need", true)); return; }
        List<JSONObject> all = new ArrayList<>();
        String[] cols = {Telephony.Sms._ID, Telephony.Sms.BODY, Telephony.Sms.DATE, Telephony.Sms.TYPE, Telephony.Sms.ADDRESS};
        try (Cursor c = s.getContentResolver().query(Telephony.Sms.CONTENT_URI, cols, Telephony.Sms.THREAD_ID + "=? AND " + Telephony.Sms.TYPE + "!=3",   // not drafts
                new String[]{Long.toString(thread)}, Telephony.Sms.DATE + " DESC")) {
            while (c != null && c.moveToNext() && all.size() < n) {
                int type = c.getInt(3);
                JSONObject m = new JSONObject();
                m.put("id", c.getLong(0)).put("text", clip(c.getString(1), 4000)).put("date", c.getLong(2) / 1000.0)
                 .put("out", type != 1).put("failed", type == 5).put("pending", type == 4 || type == 6);
                all.add(m);
            }
        } catch (Exception e) { Log.w(LinkService.TAG, "sms messages: " + e.getClass().getSimpleName()); }
        int mms = 0;
        Map<String, String> names = new HashMap<>();
        try (Cursor c = s.getContentResolver().query(MMS, new String[]{"_id", "date", "msg_box"}, "thread_id=? AND msg_box!=3",
                new String[]{Long.toString(thread)}, "date DESC")) {
            while (c != null && c.moveToNext() && mms < n) {
                long id = c.getLong(0); int box = c.getInt(2);
                JSONObject m = new JSONObject();
                String words = mmsText(s, id);
                JSONArray parts = mmsParts(s, id);
                m.put("mms", id).put("text", words.isEmpty() ? "[Message with nothing to show here] (open on the phone)" : words).put("date", (double) c.getLong(1))     // MMS dates are in seconds
                 .put("out", box != 1).put("failed", box == 5).put("pending", box == 4);
                if (parts.length() > 0) m.put("parts", parts);
                if (box == 1) { String from = mmsFrom(s, id); if (!from.isEmpty()) { String nm = name(s, from, names); m.put("from", nm.isEmpty() ? from : nm); } }
                all.add(m); mms++;
            }
        } catch (Exception e) { Log.w(LinkService.TAG, "sms messages: picture messages: " + e.getClass().getSimpleName()); }
        all.sort((x, y) -> Double.compare(x.optDouble("date"), y.optDouble("date")));      // oldest first
        JSONArray asc = new JSONArray();
        for (int i = Math.max(0, all.size() - n); i < all.size(); i++) asc.put(all.get(i));
        s.send(LinkService.json("sms_messages").put2("thread", thread).put2("items", asc));
        Log.i(LinkService.TAG, "sms messages: " + asc.length() + " sent (" + mms + " picture/group)");
    }

    /** A picture message's words, plus what else it carries ("[Picture]", "[2 pictures]", "[Video]"…). */
    private static String mmsText(Context c, long id) {
        StringBuilder text = new StringBuilder();
        int pics = 0, video = 0, audio = 0, other = 0;
        try (Cursor p = c.getContentResolver().query(MMS_PART, new String[]{"_id", "ct", "text"}, "mid=?", new String[]{Long.toString(id)}, null)) {
            while (p != null && p.moveToNext()) {
                String ct = p.getString(1) == null ? "" : p.getString(1).toLowerCase(java.util.Locale.ROOT);
                if (ct.equals("text/plain")) {
                    String t = p.getString(2);
                    if (t == null) t = readPart(c, p.getLong(0));
                    if (t != null && !t.isEmpty()) text.append(text.length() == 0 ? "" : "\n").append(t);
                } else if (ct.startsWith("image/")) pics++;
                else if (ct.startsWith("video/")) video++;
                else if (ct.startsWith("audio/")) audio++;
                else if (!ct.equals("application/smil")) other++;
            }
        } catch (Exception ignored) {}
        StringBuilder att = new StringBuilder();
        if (pics > 0) att.append(pics == 1 ? "[Picture]" : "[" + pics + " pictures]");
        if (video > 0) att.append(att.length() == 0 ? "" : " ").append("[Video]");
        if (audio > 0) att.append(att.length() == 0 ? "" : " ").append("[Audio]");
        if (other > 0) att.append(att.length() == 0 ? "" : " ").append("[Attachment]");
        if (att.length() > 0) att.append(" (open on the phone)");
        String t = clip(text.toString(), 4000);
        return att.length() == 0 ? t : t.isEmpty() ? att.toString() : t + "\n" + att;
    }

    private static String readPart(Context c, long partId) {
        try (InputStream in = c.getContentResolver().openInputStream(Uri.parse("content://mms/part/" + partId))) {
            if (in == null) return null;
            byte[] b = in.readNBytes(16_000);
            return new String(b, StandardCharsets.UTF_8);
        } catch (Exception e) { return null; }
    }

    /** Metadata list for MMS non-text attachments (lazy: bytes are fetched only when the user views/downloads). */
    private static JSONArray mmsParts(Context c, long mmsId) {
        JSONArray out = new JSONArray();
        try (Cursor p = c.getContentResolver().query(MMS_PART, new String[]{"_id", "ct", "name"}, "mid=?", new String[]{Long.toString(mmsId)}, null)) {
            while (p != null && p.moveToNext() && out.length() < 8) {
                String ct = p.getString(1) == null ? "" : p.getString(1).toLowerCase(java.util.Locale.ROOT);
                if (ct.equals("text/plain") || ct.equals("application/smil") || ct.isEmpty()) continue;
                JSONObject o = new JSONObject();
                o.put("id", p.getLong(0)).put("ct", ct).put("name", p.getString(2) == null ? "" : p.getString(2));
                out.put(o);
            }
        } catch (Exception ignored) {}
        return out;
    }

    /** Fetches a single MMS attachment lazily: downsampled ≤ 320 px JPEG (≤ 48 KB) when thumb=true, else ≤ 2 MB bytes. */
    static void sendMmsPart(LinkService s, long partId, boolean thumb) {
        if (partId <= 0 || !allowed(s)) {
            s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", false));
            return;
        }
        String ct = "application/octet-stream";
        try (Cursor k = s.getContentResolver().query(Uri.parse("content://mms/part/" + partId), new String[]{"ct"}, null, null, null)) {
            if (k != null && k.moveToFirst() && k.getString(0) != null) ct = k.getString(0).toLowerCase(java.util.Locale.ROOT);
        } catch (Exception ignored) {}
        Uri uri = Uri.parse("content://mms/part/" + partId);
        if (thumb && ct.startsWith("image/")) {
            android.graphics.Bitmap raw = null, scaled = null;
            try (InputStream in = s.getContentResolver().openInputStream(uri)) {
                if (in == null) { s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", false)); return; }
                byte[] bytes = in.readNBytes(4 * 1024 * 1024);
                android.graphics.BitmapFactory.Options bo = new android.graphics.BitmapFactory.Options();
                bo.inJustDecodeBounds = true;
                android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.length, bo);
                int sample = 1;
                while (Math.max(bo.outWidth / sample, bo.outHeight / sample) > 640) sample *= 2;
                android.graphics.BitmapFactory.Options doOpts = new android.graphics.BitmapFactory.Options();
                doOpts.inSampleSize = sample;
                raw = android.graphics.BitmapFactory.decodeByteArray(bytes, 0, bytes.length, doOpts);
                if (raw == null) { s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", false)); return; }
                float sc = Math.min(1f, 320f / Math.max(raw.getWidth(), raw.getHeight()));
                scaled = sc < 1f ? android.graphics.Bitmap.createScaledBitmap(raw, Math.max(1, Math.round(raw.getWidth() * sc)),
                        Math.max(1, Math.round(raw.getHeight() * sc)), true) : raw;
                java.io.ByteArrayOutputStream bos = new java.io.ByteArrayOutputStream(8192);
                scaled.compress(android.graphics.Bitmap.CompressFormat.JPEG, 72, bos);
                byte[] jpeg = bos.toByteArray();
                if (jpeg.length > 48 * 1024) { s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", false)); return; }
                s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", true).put2("thumb", true)
                        .put2("ct", "image/jpeg").put2("data", android.util.Base64.encodeToString(jpeg, android.util.Base64.NO_WRAP)));
                return;
            } catch (Throwable ignored) {
                s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", false));
                return;
            } finally {
                if (scaled != null && scaled != raw && !scaled.isRecycled()) scaled.recycle();
                if (raw != null && !raw.isRecycled()) raw.recycle();
            }
        }
        try (InputStream in = s.getContentResolver().openInputStream(uri)) {
            if (in == null) { s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", false)); return; }
            byte[] bytes = in.readNBytes(2 * 1024 * 1024 + 1);
            if (bytes.length > 2 * 1024 * 1024) {
                s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", false).put2("reason", "too_large"));
                return;
            }
            s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", true).put2("thumb", false)
                    .put2("ct", ct).put2("data", android.util.Base64.encodeToString(bytes, android.util.Base64.NO_WRAP)));
        } catch (Throwable ignored) {
            s.send(LinkService.json("mms_part").put2("partId", partId).put2("ok", false));
        }
    }

    private static String mmsFrom(Context c, long id) {
        try (Cursor a = c.getContentResolver().query(Uri.parse("content://mms/" + id + "/addr"), new String[]{"address"}, "type=137", null, null)) {
            if (a != null && a.moveToFirst() && a.getString(0) != null && !a.getString(0).equals("insert-address-token")) return a.getString(0);
        } catch (Exception ignored) {}
        return "";
    }

    /** The SIM a conversation last used (texts or picture messages), so a reply from the Mac goes out the same way. -1 if unknown. */
    static int lastSim(Context c, long thread) {
        if (thread <= 0 || !allowed(c)) return -1;
        long best = -1; int sub = -1;
        try (Cursor k = c.getContentResolver().query(Telephony.Sms.CONTENT_URI, new String[]{Telephony.Sms.SUBSCRIPTION_ID, Telephony.Sms.DATE},
                Telephony.Sms.THREAD_ID + "=?", new String[]{Long.toString(thread)}, Telephony.Sms.DATE + " DESC")) {
            if (k != null && k.moveToFirst()) { sub = k.getInt(0); best = k.getLong(1); }
        } catch (Exception ignored) {}
        try (Cursor k = c.getContentResolver().query(MMS, new String[]{"sub_id", "date"}, "thread_id=?", new String[]{Long.toString(thread)}, "date DESC")) {
            if (k != null && k.moveToFirst() && k.getLong(1) * 1000 > best) sub = k.getInt(0);
        } catch (Exception ignored) {}
        return sub;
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
