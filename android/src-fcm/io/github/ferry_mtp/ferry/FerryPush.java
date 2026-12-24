package io.github.ferry_mtp.ferry;

import android.content.Context;
import android.util.Log;

import com.google.firebase.messaging.FirebaseMessagingService;
import com.google.firebase.messaging.RemoteMessage;

/**
 * FCM receiver (P3.3, github build only). The relay sends a high-priority data message {t: "wake"} and nothing else:
 * no content ever goes through Google. Logs sizes and kinds only, never the token.
 */
public class FerryPush extends FirebaseMessagingService {
    static final String TAG = "FerryPush";

    @Override public void onCreate() {
        super.onCreate();
        FcmStart.init(getApplicationContext());
    }

    @Override public void onNewToken(String token) {
        tokenIs(getApplicationContext(), token);
    }

    @Override public void onMessageReceived(RemoteMessage m) {
        String t = m.getData().get("t");
        Log.i(TAG, "push: message, priority " + m.getPriority() + "/" + m.getOriginalPriority() + ", t=" + t);
        if (!"wake".equals(t)) return;
        Context app = getApplicationContext();
        LinkService.ensure(app);
        LinkService.wakeFromPush(app, "fcm");
    }

    /** Stores a new or changed token and tells the relay (through LinkService). */
    static void tokenIs(Context c, String token) {
        if (token == null || token.isEmpty() || token.equals(SecretBox.get(LinkService.prefs(c), "pushToken"))) return;
        android.content.SharedPreferences.Editor e = LinkService.prefs(c).edit();
        LinkService.putSecret(e, "pushToken", token);
        e.apply();
        FerryInput.log("push: FCM token ready (" + token.length() + " chars)");
        LinkService.pushTokenChanged(c);
    }
}
