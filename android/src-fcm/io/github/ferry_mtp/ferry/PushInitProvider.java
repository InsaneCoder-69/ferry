package io.github.ferry_mtp.ferry;

import android.content.ContentProvider;
import android.content.ContentValues;
import android.database.Cursor;
import android.net.Uri;

/**
 * Starts Firebase when Android starts Ferry's process, before any component runs (the job Gradle's
 * FirebaseInitProvider does from google-services.json). A push can start the process cold; Firebase's receiver then
 * needs the default FirebaseApp already made. Not exported; serves no data.
 */
public class PushInitProvider extends ContentProvider {
    @Override public boolean onCreate() {
        if (getContext() != null) FcmStart.init(getContext().getApplicationContext());
        return false;
    }
    @Override public Cursor query(Uri u, String[] p, String s, String[] a, String o) { return null; }
    @Override public String getType(Uri u) { return null; }
    @Override public Uri insert(Uri u, ContentValues v) { return null; }
    @Override public int delete(Uri u, String s, String[] a) { return 0; }
    @Override public int update(Uri u, ContentValues v, String s, String[] a) { return 0; }
}
