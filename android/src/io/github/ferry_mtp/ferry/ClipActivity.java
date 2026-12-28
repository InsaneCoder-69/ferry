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
    private final android.os.Handler safetyHandler = new android.os.Handler(android.os.Looper.getMainLooper());
    private final Runnable safetyFinish = () -> {
        if (!isFinishing()) {
            FerryInput.log("clip: invisible pull timed out waiting for focus");
            finish();
            overridePendingTransition(0, 0);
        }
    };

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
            return;
        }
        // Guard against split-screen / lock-screen / overlay cases where focus never arrives.
        safetyHandler.postDelayed(safetyFinish, 2000);
    }

    @Override protected void onDestroy() {
        safetyHandler.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    private boolean retriedPull;
    private boolean hasWindowFocusNow;

    @Override public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        hasWindowFocusNow = hasFocus;
        if (!hasFocus || isFinishing()) return;
        safetyHandler.removeCallbacks(safetyFinish);
        boolean auto = ACTION_PULL.equals(getIntent().getAction());
        String r = pull(this, auto);
        // Samsung One UI / WebView JS copy buttons sometimes finish writing the clipboard ~150-450 ms after the tap;
        // retry once silently if the description timestamp was still stale (no paste toast is shown for stale checks).
        if (auto && STALE.equals(r) && !retriedPull) {
            retriedPull = true;
            safetyHandler.postDelayed(() -> {
                if (isFinishing()) return;
                if (hasWindowFocusNow) pull(this, true);
                finish();
                overridePendingTransition(0, 0);
            }, 300);
            return;
        }
        if (!auto) {
            if (r.equals(SENT)) toast("Clipboard sent to Mac");
            else if (r.equals(EMPTY)) toast("Clipboard is empty");
        }
        finish();
        if (auto) overridePendingTransition(0, 0);
    }

    static final String SENT = "sent", EMPTY = "empty", SKIPPED = "skipped", STALE = "stale";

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
            if (pd == null) { FerryInput.log("clip: clipboard description unavailable (empty or blocked)"); return EMPTY; }
            android.os.PersistableBundle ex = pd.getExtras();
            if (ex != null && ex.getBoolean(android.content.ClipDescription.EXTRA_IS_SENSITIVE, false)) {
                FerryInput.log("clip: the copy is marked sensitive, not sent");
                return SKIPPED;
            }
            // Ferry's own copy of the Mac's clipboard: never sent back.
            if ("From Mac".contentEquals(pd.getLabel() == null ? "" : pd.getLabel())) { FerryInput.log("clip: skipped, it came from the Mac"); return SKIPPED; }
            if (!LinkService.newerThanLastSync(ctx, pd.getTimestamp())) { FerryInput.log("clip: skipped, not newer than the last one synced"); return STALE; }
            if (maxAgeMs > 0 && !CopySignal.recent(pd.getTimestamp(), System.currentTimeMillis(), maxAgeMs)) { FerryInput.log("clip: skipped, older than " + maxAgeMs / 60_000 + " min"); return SKIPPED; }
        }
        ClipData c = cm.getPrimaryClip();
        ClipData.Item it = c != null && c.getItemCount() > 0 ? c.getItemAt(0) : null;
        if (it == null) {
            if (auto) FerryInput.log("clip: clipboard read returned empty");
            return EMPTY;
        }
        android.content.ClipDescription d = c.getDescription();
        // A copied picture or file (even if the source app also set text/label metadata): send its bytes, not the URI string.
        Uri u = it.getUri();
        if (u != null && "content".equals(u.getScheme())) {
            if (ClipProvider.AUTHORITY.equals(u.getAuthority())) return SKIPPED;   // came from the Mac
            ctx.startService(new Intent(ctx, LinkService.class).setAction(LinkService.ACTION_SEND_FILE).setData(u)
                    .putExtra("clip", true).putExtra("auto", auto).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION));
            LinkService.clipSynced(ctx, d.getTimestamp());
            FerryInput.log("clip: copied " + d.getMimeType(0) + " sent to the Mac");
            return SENT;
        }
        CharSequence t = it.coerceToText(ctx);
        if (t == null || t.length() == 0) return EMPTY;
        if (auto) FerryInput.log("clip: pulled after a copy (" + t.length() + " chars)");
        // In-process handoff avoids Android's ~1 MB Binder Intent extra limit for large text copies.
        LinkService.enqueueText(ctx, t.toString(), auto);
        LinkService.clipSynced(ctx, d.getTimestamp());
        return SENT;
    }

    /** Started by FerryInput right after something is copied on the phone: read it while in front, send it, vanish. */
    static final String ACTION_PULL = "io.github.ferry_mtp.ferry.PULL_CLIP";

    private void sendText(String t) { sendText(t, false); }
    private void sendText(String t, boolean auto) {
        LinkService.enqueueText(this, t, auto);
    }

    private void toast(String s) { Toast.makeText(this, s, Toast.LENGTH_SHORT).show(); }
}
