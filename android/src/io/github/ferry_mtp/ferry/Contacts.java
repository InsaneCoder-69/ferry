package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.content.ContentUris;
import android.content.Context;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.net.Uri;
import android.provider.ContactsContract;
import android.provider.ContactsContract.CommonDataKinds.Phone;
import android.util.Base64;
import android.util.Log;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import java.util.Iterator;
import java.util.LinkedHashMap;
import java.util.Map;
import org.json.JSONArray;
import org.json.JSONObject;

/** The phone's contacts for the Mac's Contacts window: read live when the Mac asks (the window is open), never stored
 *  on either side. Lazy avatars use a strictly bounded LRU cache (max 64 × 64×64 JPEG, ≤ 256 KB total). */
final class Contacts {
    private static final int MAX_AVATARS = 64;
    private static final int MAX_AVATAR_BYTES = 256 * 1024;
    private static final LinkedHashMap<Long, byte[]> avatarCache = new LinkedHashMap<>(16, 0.75f, true);
    private static int avatarBytes;

    private Contacts() {}

    static synchronized void clearCache() {
        avatarCache.clear();
        avatarBytes = 0;
    }

    static String avatarBase64(Context c, long contactId) {
        if (contactId <= 0 || c.checkSelfPermission(Manifest.permission.READ_CONTACTS) != 0) return "";
        synchronized (Contacts.class) {
            byte[] hit = avatarCache.get(contactId);
            if (hit != null) return Base64.encodeToString(hit, Base64.NO_WRAP);
        }
        Uri uri = ContentUris.withAppendedId(ContactsContract.Contacts.CONTENT_URI, contactId);
        Bitmap raw = null, scaled = null;
        try (InputStream in = ContactsContract.Contacts.openContactPhotoInputStream(c.getContentResolver(), uri, false)) {
            if (in == null) return "";
            raw = BitmapFactory.decodeStream(in);
            if (raw == null) return "";
            scaled = Bitmap.createScaledBitmap(raw, 64, 64, true);
            ByteArrayOutputStream bos = new ByteArrayOutputStream(2048);
            scaled.compress(Bitmap.CompressFormat.JPEG, 75, bos);
            byte[] jpeg = bos.toByteArray();
            if (jpeg.length <= 12 * 1024) {
                synchronized (Contacts.class) {
                    byte[] prev = avatarCache.remove(contactId);
                    if (prev != null) avatarBytes -= prev.length;
                    Iterator<Map.Entry<Long, byte[]>> it = avatarCache.entrySet().iterator();
                    while ((avatarCache.size() >= MAX_AVATARS || avatarBytes + jpeg.length > MAX_AVATAR_BYTES) && it.hasNext()) {
                        avatarBytes -= it.next().getValue().length;
                        it.remove();
                    }
                    avatarCache.put(contactId, jpeg);
                    avatarBytes += jpeg.length;
                }
            }
            return Base64.encodeToString(jpeg, Base64.NO_WRAP);
        } catch (Throwable ignored) {
            return "";
        } finally {
            if (scaled != null && scaled != raw && !scaled.isRecycled()) scaled.recycle();
            if (raw != null && !raw.isRecycled()) raw.recycle();
        }
    }

    static void list(LinkService s) {
        if (s.checkSelfPermission(Manifest.permission.READ_CONTACTS) != 0) {
            s.send(LinkService.json("contacts").put2("need", true));
            s.main.post(() -> s.askPerms(new String[]{Manifest.permission.READ_CONTACTS}, "Allow contacts so the Mac can show them to call or text"));
            return;
        }
        Map<Long, JSONObject> byId = new LinkedHashMap<>();
        String[] cols = {Phone.CONTACT_ID, Phone.DISPLAY_NAME, Phone.NUMBER, Phone.TYPE, Phone.LABEL, Phone.STARRED};
        try (Cursor c = s.getContentResolver().query(Phone.CONTENT_URI, cols, null, null, Phone.DISPLAY_NAME + " COLLATE NOCASE ASC")) {
            while (c != null && c.moveToNext() && byId.size() < 5000) {
                long id = c.getLong(0);
                String num = c.getString(2);
                if (num == null || num.trim().isEmpty()) continue;
                JSONObject p = byId.get(id);
                if (p == null) {
                    p = new JSONObject().put("cid", id).put("name", c.getString(1) == null ? num : c.getString(1))
                            .put("fav", c.getInt(5) == 1).put("nums", new JSONArray());
                    byId.put(id, p);
                }
                JSONArray nums = p.getJSONArray("nums");
                String clean = num.replaceAll("[^+0-9]", "");
                boolean dup = false;
                for (int i = 0; i < nums.length(); i++) if (nums.getJSONObject(i).optString("n").replaceAll("[^+0-9]", "").equals(clean)) dup = true;
                if (dup) continue;
                CharSequence label = Phone.getTypeLabel(s.getResources(), c.getInt(3), c.getString(4));
                nums.put(new JSONObject().put("n", num).put("l", label == null ? "" : label.toString()));
            }
        } catch (Exception e) { Log.w(LinkService.TAG, "contacts: " + e.getClass().getSimpleName()); }
        JSONArray a = new JSONArray();
        for (JSONObject p : byId.values()) a.put(p);
        s.send(LinkService.json("contacts").put2("items", a));
        Log.i(LinkService.TAG, "contacts: " + a.length() + " sent");
    }
}
