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
        boolean auto = ACTION_PULL.equals(getIntent().getAction());
        String r = pull(this, auto);
        if (!auto) {
            if (r.equals(SENT)) toast("Clipboard sent to Mac");
            else if (r.equals(EMPTY)) toast("Clipboard is empty");
        }
        finish();
        if (auto) overridePendingTransition(0, 0);
    }

    static final String SENT = "sent", EMPTY = "empty", SKIPPED = "skipped";

    /**
     * Reads the clipboard (the caller must have window focus) and sends it to the Mac. auto: after a copy Ferry noticed,
     * or a catch-up when Ferry's own screen opens; then a copy marked sensitive (a password) stays on the phone, and a
     * copy that isn't newer than the last one sent or received is not sent again (so an old copy never replaces the
     * Mac's newer one). A tap on Send to Mac sends what is there.
     */
    static String pull(android.content.Context ctx, boolean auto) { return pull(ctx, auto, 0); }
    /** maxAgeMs > 0: an automatic send only for a copy made in that time (the catch-up when Ferry opens: after Ferry
     *  itself restarted it can't tell which side copied last, so it sends only a recent copy). */
    static String pull(android.content.Context ctx, boolean auto, long maxAgeMs) {
        ClipboardManager cm = ctx.getSystemService(ClipboardManager.class);
        if (auto) {
            // The description first: reading it doesn't show Android's "pasted from your clipboard" note, so a copy that
            // won't be sent (old, or sensitive) is never read at all.
            android.content.ClipDescription pd = cm.getPrimaryClipDescription();
            if (pd == null) return EMPTY;
            android.os.PersistableBundle ex = pd.getExtras();
            if (ex != null && ex.getBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, false)) {
                FerryInput.log("clip: the copy is marked sensitive, not sent");
                return SKIPPED;
            }
            // Ferry's own copy of the Mac's clipboard: never sent back.
            if ("From Mac".contentEquals(pd.getLabel() == null ? "" : pd.getLabel())) { FerryInput.log("clip: skipped, it came from the Mac"); return SKIPPED; }
            if (!LinkService.newerThanLastSync(pd.getTimestamp())) { FerryInput.log("clip: skipped, not newer than the last one synced"); return SKIPPED; }
            if (maxAgeMs > 0 && !CopySignal.recent(pd.getTimestamp(), System.currentTimeMillis(), maxAgeMs)) { FerryInput.log("clip: skipped, older than " + maxAgeMs / 60_000 + " min"); return SKIPPED; }
        }
        ClipData c = cm.getPrimaryClip();
        ClipData.Item it = c != null && c.getItemCount() > 0 ? c.getItemAt(0) : null;
        if (it == null) return EMPTY;
        android.content.ClipDescription d = c.getDescription();
        // A copied picture or file: its bytes go to the Mac clipboard (not the content:// address as text).
        Uri u = it.getText() == null ? it.getUri() : null;
        if (u != null && "content".equals(u.getScheme())) {
            if (ClipProvider.AUTHORITY.equals(u.getAuthority())) return SKIPPED;   // came from the Mac
            ctx.startService(new Intent(ctx, LinkService.class).setAction(LinkService.ACTION_SEND_FILE).setData(u)
                    .putExtra("clip", true).putExtra("auto", auto).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
            LinkService.clipSynced(d.getTimestamp());
            FerryInput.log("clip: copied " + d.getMimeType(0) + " sent to the Mac");
            return SENT;
        }
        CharSequence t = it.coerceToText(ctx);
        if (t == null || t.length() == 0) return EMPTY;
        if (auto) FerryInput.log("clip: pulled after a copy (" + t.length() + " chars)");
        ctx.startService(new Intent(ctx, LinkService.class).setAction(LinkService.ACTION_SEND_TEXT).putExtra("text", t.toString()).putExtra("auto", auto));
        LinkService.clipSynced(d.getTimestamp());
        return SENT;
    }

    /** Started by FerryInput right after something is copied on the phone: read it while in front, send it, vanish. */
    static final String ACTION_PULL = "io.github.ferry_mtp.ferry.PULL_CLIP";

    private void sendText(String t) { sendText(t, false); }
    private void sendText(String t, boolean auto) {
        startService(new Intent(this, LinkService.class).setAction(LinkService.ACTION_SEND_TEXT).putExtra("text", t).putExtra("auto", auto));
    }

    private void toast(String s) { Toast.makeText(this, s, Toast.LENGTH_SHORT).show(); }
}
