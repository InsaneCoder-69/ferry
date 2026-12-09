package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.database.Cursor;
import android.provider.ContactsContract.CommonDataKinds.Phone;
import android.util.Log;
import java.util.LinkedHashMap;
import java.util.Map;
import org.json.JSONArray;
import org.json.JSONObject;

/** The phone's contacts for the Mac's Contacts window: read live when the Mac asks (the window is open), never stored
 *  on either side. Names and numbers only. Needs READ_CONTACTS, which Ferry asks for (and answers itself when its one
 *  switch is on) the first time the window opens. */
final class Contacts {
    private Contacts() {}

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
                    p = new JSONObject().put("name", c.getString(1) == null ? num : c.getString(1))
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
