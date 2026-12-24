package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.content.ContentUris;
import android.content.Context;
import android.content.Intent;
import android.database.Cursor;
import android.graphics.Bitmap;
import android.net.Uri;
import android.os.Bundle;
import android.provider.MediaStore;
import android.util.Base64;
import android.util.Size;

import java.io.ByteArrayOutputStream;

/** The phone's latest photos for the Mac: small previews on request, the full photo when one is picked. Nothing is sent
 *  unless the Mac asks, and nothing is kept on the Mac but what the user picks. */
final class RecentPhotos {
    private RecentPhotos() { }

    static boolean allowed(Context c) {
        return c.checkSelfPermission(Manifest.permission.READ_MEDIA_IMAGES) == 0
                || c.checkSelfPermission("android.permission.READ_MEDIA_VISUAL_USER_SELECTED") == 0
                || android.os.Environment.isExternalStorageManager();
    }

    /** Sends up to n previews starting at offset, newest first: "photo" messages, then "photos_done" (with hasMore). */
    static void list(LinkService s, int n) { list(s, n, 0); }

    static void list(LinkService s, int n, int offset) {
        if (!allowed(s)) { s.send(LinkService.json("photos_done").put2("n", 0).put2("offset", 0).put2("need", true)); return; }
        int limit = Math.max(1, Math.min(n, 60));
        int off = Math.max(0, offset);
        Bundle q = new Bundle();
        q.putStringArray(android.content.ContentResolver.QUERY_ARG_SORT_COLUMNS, new String[]{MediaStore.Images.Media.DATE_ADDED});
        q.putInt(android.content.ContentResolver.QUERY_ARG_SORT_DIRECTION, android.content.ContentResolver.QUERY_SORT_DIRECTION_DESCENDING);
        q.putInt(android.content.ContentResolver.QUERY_ARG_LIMIT, limit + 1);
        q.putInt(android.content.ContentResolver.QUERY_ARG_OFFSET, off);
        int sent = 0;
        boolean hasMore = false;
        try (Cursor c = s.getContentResolver().query(MediaStore.Images.Media.EXTERNAL_CONTENT_URI,
                new String[]{MediaStore.Images.Media._ID, MediaStore.Images.Media.DISPLAY_NAME, MediaStore.Images.Media.DATE_ADDED,
                        MediaStore.Images.Media.SIZE}, q, null)) {
            while (c != null && c.moveToNext()) {
                if (sent >= limit) { hasMore = true; break; }
                long id = c.getLong(0);
                Uri u = ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id);
                String jpg;
                try {
                    Bitmap b = s.getContentResolver().loadThumbnail(u, new Size(320, 320), null);
                    ByteArrayOutputStream o = new ByteArrayOutputStream();
                    b.compress(Bitmap.CompressFormat.JPEG, 72, o);
                    jpg = Base64.encodeToString(o.toByteArray(), Base64.NO_WRAP);
                } catch (Exception e) { continue; }
                s.send(LinkService.json("photo").put2("id", id).put2("name", c.getString(1)).put2("date", c.getLong(2))
                        .put2("size", c.getLong(3)).put2("jpg", jpg));
                sent++;
            }
        } catch (Exception e) { FerryInput.log("photos: " + e.getClass().getSimpleName()); }
        s.send(LinkService.json("photos_done").put2("n", sent).put2("offset", off).put2("more", hasMore));
    }

    static Uri uri(long id) { return ContentUris.withAppendedId(MediaStore.Images.Media.EXTERNAL_CONTENT_URI, id); }

    /** The Mac asked and access is off: open Ferry on the phone, which asks. */
    static void ask(Context c) {
        c.startActivity(new Intent(c, MainActivity.class).putExtra("askPhotos", true).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
    }
}
