package io.github.ferry_mtp.ferry;

import android.content.Context;
import android.util.Log;

import com.google.firebase.FirebaseApp;
import com.google.firebase.FirebaseOptions;
import com.google.firebase.messaging.FirebaseMessaging;

/**
 * Starts Firebase by hand (no google-services.json, no Gradle plugin, no FirebaseInitProvider) with the values
 * build.sh compiled in from android/push.properties (PushConfig). Without them push is off and logged once.
 */
final class FcmStart {
    private FcmStart() {}
    static final String TAG = "FerryPush";

    /** Makes the default FirebaseApp if configured; true when Firebase is ready. Safe to call more than once. */
    static synchronized boolean init(Context c) {
        if (!PushConfig.ENABLED) return false;
        try {
            if (FirebaseApp.getApps(c).isEmpty()) {
                FirebaseApp.initializeApp(c, new FirebaseOptions.Builder()
                        .setApplicationId(PushConfig.APP_ID).setApiKey(PushConfig.API_KEY)
                        .setProjectId(PushConfig.PROJECT_ID).setGcmSenderId(PushConfig.SENDER_ID).build());
            }
            return true;
        } catch (Throwable t) {
            Log.w(TAG, "firebase init failed: " + t);
            FerryInput.log("push: Firebase didn't start (" + t.getClass().getSimpleName() + ": " + t.getMessage() + ")");
            return false;
        }
    }

    /** Initializes Firebase and asks for the current token (stored by FerryPush.tokenIs). */
    static boolean start(Context c) {
        if (!init(c)) {
            if (!PushConfig.ENABLED && !LinkService.prefs(c).getBoolean("fcmOffLogged", false)) {
                LinkService.prefs(c).edit().putBoolean("fcmOffLogged", true).apply();
                FerryInput.log("push: this build has no Firebase settings (push.properties); using UnifiedPush if installed");
            }
            return false;
        }
        FerryInput.log("push: asking Firebase for a token");
        try {
            FirebaseMessaging.getInstance().getToken().addOnCompleteListener(t -> {
                if (t.isSuccessful() && t.getResult() != null) FerryPush.tokenIs(c, t.getResult());
                else { Log.i(TAG, "no FCM token yet: " + t.getException()); FerryInput.log("push: no FCM token (" + t.getException() + ")"); }
            });
            return true;
        } catch (Throwable t) {
            Log.w(TAG, "fcm token request failed: " + t);
            FerryInput.log("push: FCM token request failed (" + t + ")");
            return false;
        }
    }
}
