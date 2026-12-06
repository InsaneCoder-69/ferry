package io.github.ferry_mtp.ferry;

import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.service.quicksettings.TileService;

/** Quick Settings tile "Send to Mac": one tap sends the phone's clipboard. */
public class ClipTile extends TileService {
    @Override public void onClick() {
        Intent i = new Intent(this, ClipActivity.class).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        startActivityAndCollapse(PendingIntent.getActivity(this, 0, i, PendingIntent.FLAG_IMMUTABLE));
    }

    /** Restarts the link after a reboot or an app update, if a Mac is paired. */
    public static class Boot extends BroadcastReceiver {
        @Override public void onReceive(Context c, Intent i) {
            if (LinkService.isPaired(c)) c.startForegroundService(new Intent(c, LinkService.class));
        }
    }
}
