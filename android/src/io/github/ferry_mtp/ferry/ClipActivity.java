package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.content.ClipData;
import android.content.ClipboardManager;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.widget.Toast;
import java.util.ArrayList;

/**
 * Invisible activity. Android 10+ lets only the focused app read the clipboard, so this briefly takes focus,
 * reads it and hands it to LinkService. Also the share target: text goes to the Mac clipboard, files to its Downloads.
 */
public class ClipActivity extends Activity {
    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        Intent i = getIntent();
        String a = i.getAction();
        if (Intent.ACTION_SEND.equals(a) || Intent.ACTION_SEND_MULTIPLE.equals(a)) {
            ArrayList<Uri> uris = new ArrayList<>();
            if (Intent.ACTION_SEND_MULTIPLE.equals(a)) {
                ArrayList<Uri> l = i.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri.class);
                if (l != null) uris.addAll(l);
            } else {
                Uri u = i.getParcelableExtra(Intent.EXTRA_STREAM, Uri.class);
                if (u != null) uris.add(u);
            }
            if (!uris.isEmpty()) {
                // 12-13: one id per share, so a share of big files asks fast lane or cable link once (PhoneLane).
                String share = java.util.UUID.randomUUID().toString();
                for (Uri u : uris) startService(new Intent(this, LinkService.class).setAction(LinkService.ACTION_SEND_FILE)
                        .setData(u).putExtra("share", share).putExtra("shareN", uris.size()).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
                toast(uris.size() == 1 ? "Sending to Mac…" : "Sending " + uris.size() + " files to Mac…");
            } else {
                CharSequence t = i.getCharSequenceExtra(Intent.EXTRA_TEXT);
                if (t != null) { sendText(t.toString()); toast("Copied to Mac"); }
            }
            finish();
        }
    }

    @Override public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (!hasFocus || isFinishing()) return;
        ClipData c = getSystemService(ClipboardManager.class).getPrimaryClip();
        boolean auto = ACTION_PULL.equals(getIntent().getAction());
        // A copied picture or file: its bytes go to the Mac clipboard (not the content:// address as text).
        ClipData.Item it = c != null && c.getItemCount() > 0 ? c.getItemAt(0) : null;
        Uri u = it != null && it.getText() == null ? it.getUri() : null;
        if (u != null && "content".equals(u.getScheme())) {
            if (ClipProvider.AUTHORITY.equals(u.getAuthority())) { finish(); if (auto) overridePendingTransition(0, 0); return; }   // came from the Mac
            android.os.PersistableBundle ex = c.getDescription().getExtras();
            if (!(auto && ex != null && ex.getBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, false))) {
                startService(new Intent(this, LinkService.class).setAction(LinkService.ACTION_SEND_FILE).setData(u)
                        .putExtra("clip", true).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
                FerryInput.log("clip: copied " + c.getDescription().getMimeType(0) + " sent to the Mac");
                if (!auto) toast("Clipboard sent to Mac");
            }
            finish(); if (auto) overridePendingTransition(0, 0); return;
        }
        CharSequence t = it != null ? it.coerceToText(this) : null;
        if (auto) {
            android.os.PersistableBundle ex = c != null ? c.getDescription().getExtras() : null;
            if (ex != null && ex.getBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, false)) {
                FerryInput.log("clip: copied text is marked sensitive, not sent");
                finish(); overridePendingTransition(0, 0); return;
            }
            FerryInput.log("clip: pulled after a copy (" + (t == null ? 0 : t.length()) + " chars)");
        }
        if (t != null && t.length() > 0) { sendText(t.toString(), auto); if (!auto) toast("Clipboard sent to Mac"); }
        else if (!auto) toast("Clipboard is empty");
        finish();
        if (auto) overridePendingTransition(0, 0);
    }

    /** Started by FerryInput right after something is copied on the phone: read it while in front, send it, vanish. */
    static final String ACTION_PULL = "io.github.ferry_mtp.ferry.PULL_CLIP";

    private void sendText(String t) { sendText(t, false); }
    private void sendText(String t, boolean auto) {
        startService(new Intent(this, LinkService.class).setAction(LinkService.ACTION_SEND_TEXT).putExtra("text", t).putExtra("auto", auto));
    }

    private void toast(String s) { Toast.makeText(this, s, Toast.LENGTH_SHORT).show(); }
}
