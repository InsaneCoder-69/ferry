package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.content.Context;
import android.content.pm.PackageManager;
import android.database.Cursor;
import android.net.Uri;
import android.os.Bundle;
import android.provider.CallLog;
import android.provider.ContactsContract;
import android.telecom.TelecomManager;
import android.telephony.PhoneStateListener;
import android.telephony.TelephonyCallback;
import android.telephony.TelephonyManager;

import org.json.JSONObject;

import java.util.function.Consumer;

/**
 * Watches phone calls for the Mac and lets the Mac answer, decline or place them.
 * Call audio stays on the phone.
 *
 * Sends {"t":"call","state":"ringing"|"offhook"|"idle","number":"...","name":"..."}.
 * "name" is only present when the contact is found and READ_CONTACTS is granted.
 *
 * Methods that need a permission return false (or do nothing) when it is missing.
 * Nothing here throws to the caller.
 */
final class CallMonitor {

    private static final String STATE_RINGING = "ringing";
    private static final String STATE_OFFHOOK = "offhook";
    private static final String STATE_IDLE = "idle";

    // Set by start(), cleared by stop().
    private static Context appContext;
    private static Consumer<JSONObject> sender;
    private static TelephonyCallback telephonyCallback;   // gives the state (needs READ_PHONE_STATE)
    private static PhoneStateListener legacyListener;     // gives the incoming number (needs READ_CALL_LOG)

    // Last message sent, as "state|number". Used to drop duplicates.
    private static String lastKey;
    // Number of the current incoming call, or null if not known yet.
    private static String ringNumber;
    // True once the current call has rung. Used to decide whether to check the call log.
    private static boolean sawRinging;

    private CallMonitor() {}

    /**
     * Starts listening and passes each call update to {@code send}. Idempotent: a second
     * call just replaces the sender. Does nothing if READ_PHONE_STATE is not granted.
     */
    static synchronized void start(Context c, Consumer<JSONObject> send) {
        sender = send;
        if (telephonyCallback != null) {
            // Already listening: a new session (the Mac may have restarted) still hears about a call that's going on.
            String k = lastKey;
            if (k != null && !k.startsWith("idle|")) {
                String[] p = k.split("\\|", 2);
                String number = p.length > 1 ? p[1] : "";
                String name = null;
                try { if (!isEmpty(number)) name = lookupName(number); } catch (Exception ignored) { }
                emit(p[0], number, name);
            }
            return;
        }
        try {
            if (granted(c, Manifest.permission.READ_PHONE_STATE) == false) {
                return;
            }
            Context app = c.getApplicationContext();
            TelephonyManager tm = app.getSystemService(TelephonyManager.class);
            if (tm == null) {
                return;
            }
            appContext = app;

            // Callbacks run on the main thread, so handle() never runs concurrently with itself.
            StateCallback cb = new StateCallback();
            tm.registerTelephonyCallback(app.getMainExecutor(), cb);
            telephonyCallback = cb;

            // The deprecated listener is the only one that passes the incoming number.
            legacyListener = new NumberListener(app.getMainExecutor());
            tm.listen(legacyListener, PhoneStateListener.LISTEN_CALL_STATE);
        } catch (Exception e) {
            // Missing permission or no telephony: stay quiet and leave the monitor off.
        }
    }

    /** Stops listening and forgets the current call. Safe to call when not started. */
    static synchronized void stop(Context c) {
        try {
            TelephonyManager tm = c.getApplicationContext().getSystemService(TelephonyManager.class);
            if (tm != null) {
                if (telephonyCallback != null) {
                    tm.unregisterTelephonyCallback(telephonyCallback);
                }
                if (legacyListener != null) {
                    tm.listen(legacyListener, PhoneStateListener.LISTEN_NONE);
                }
            }
        } catch (Exception e) {
            // Ignore: we are shutting down anyway.
        }
        telephonyCallback = null;
        legacyListener = null;
        sender = null;
        lastKey = null;
        ringNumber = null;
        sawRinging = false;
    }

    /** Answers the ringing call. Needs ANSWER_PHONE_CALLS. */
    static boolean answer(Context c) {
        try {
            TelecomManager tm = c.getSystemService(TelecomManager.class);
            if (tm == null) {
                return false;
            }
            tm.acceptRingingCall();
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    /**
     * Ends the current call (or rejects the ringing one). endCall() is deprecated but
     * works for apps that hold ANSWER_PHONE_CALLS. Returns the platform's result.
     */
    @SuppressWarnings("deprecation")
    static boolean decline(Context c) {
        try {
            TelecomManager tm = c.getSystemService(TelecomManager.class);
            return tm != null && tm.endCall();
        } catch (Exception e) {
            return false;
        }
    }

    /** Places a call to {@code number}. Needs CALL_PHONE. */
    static boolean dial(Context c, String number) {
        if (isEmpty(number)) {
            return false;
        }
        try {
            TelecomManager tm = c.getSystemService(TelecomManager.class);
            if (tm == null) {
                return false;
            }
            tm.placeCall(Uri.fromParts("tel", number, null), new Bundle());
            return true;
        } catch (Exception e) {
            return false;
        }
    }

    /** True while the phone-state watcher runs (READ_PHONE_STATE granted); otherwise NotifListener reports calls. */
    static boolean watching() { return telephonyCallback != null; }

    /** The runtime permissions this feature uses. Request the ones not yet granted. */
    static String[] permissions() {
        return new String[] {
            Manifest.permission.READ_PHONE_STATE,
            Manifest.permission.READ_CALL_LOG,
            Manifest.permission.ANSWER_PHONE_CALLS,
            Manifest.permission.CALL_PHONE,
            Manifest.permission.READ_CONTACTS,
        };
    }

    // ---- state handling ----

    /** Called by both listeners. {@code incomingNumber} is null when it came from the TelephonyCallback. */
    private static synchronized void handle(int state, String incomingNumber) {
        try {
            String stateName = stateName(state);
            if (stateName == null) {
                return;
            }

            if (state == TelephonyManager.CALL_STATE_RINGING) {
                sawRinging = true;
                if (!isEmpty(incomingNumber)) {
                    ringNumber = incomingNumber;
                }
            } else if (ringNumber == null && sawRinging) {
                // The call rang but no number came with it. The call log usually has it by now.
                ringNumber = lastIncomingFromCallLog();
            }

            String number = ringNumber == null ? "" : ringNumber;
            String key = stateName + "|" + number;
            if (!key.equals(lastKey)) {
                lastKey = key;
                emit(stateName, number, isEmpty(number) ? null : lookupName(number));
            }

            if (state == TelephonyManager.CALL_STATE_IDLE) {
                ringNumber = null;
                sawRinging = false;
            }
        } catch (Exception e) {
            // Never let a telephony callback crash the app.
        }
    }

    private static void emit(String state, String number, String name) {
        if (sender == null) {
            return;
        }
        try {
            JSONObject msg = new JSONObject()
                    .put("t", "call")
                    .put("state", state)
                    .put("number", number);
            if (name != null) {
                msg.put("name", name);
            }
            sender.accept(msg);
        } catch (Exception e) {
            // Bad JSON or a failing sender: drop this update.
        }
    }

    private static String stateName(int state) {
        switch (state) {
            case TelephonyManager.CALL_STATE_RINGING: return STATE_RINGING;
            case TelephonyManager.CALL_STATE_OFFHOOK: return STATE_OFFHOOK;
            case TelephonyManager.CALL_STATE_IDLE:    return STATE_IDLE;
            default: return null;
        }
    }

    // ---- lookups ----

    /** The number of the most recent incoming call in the call log, or null. Needs READ_CALL_LOG. */
    private static String lastIncomingFromCallLog() {
        if (granted(appContext, Manifest.permission.READ_CALL_LOG) == false) {
            return null;
        }
        try (Cursor cur = appContext.getContentResolver().query(
                CallLog.Calls.CONTENT_URI,
                new String[] {CallLog.Calls.NUMBER},
                CallLog.Calls.TYPE + " = ?",
                new String[] {String.valueOf(CallLog.Calls.INCOMING_TYPE)},
                CallLog.Calls.DATE + " DESC")) {
            if (cur != null && cur.moveToFirst()) {
                String n = cur.getString(0);
                return isEmpty(n) ? null : n;
            }
        } catch (Exception e) {
            // No log access or query failed: no number.
        }
        return null;
    }

    /** The contact name for {@code number}, or null. Needs READ_CONTACTS. */
    private static String lookupName(String number) {
        if (granted(appContext, Manifest.permission.READ_CONTACTS) == false) {
            return null;
        }
        Uri uri = Uri.withAppendedPath(
                ContactsContract.PhoneLookup.CONTENT_FILTER_URI, Uri.encode(number));
        try (Cursor cur = appContext.getContentResolver().query(
                uri, new String[] {ContactsContract.PhoneLookup.DISPLAY_NAME}, null, null, null)) {
            if (cur != null && cur.moveToFirst()) {
                String name = cur.getString(0);
                return isEmpty(name) ? null : name;
            }
        } catch (Exception e) {
            // No contact or query failed: omit the name.
        }
        return null;
    }

    // ---- small helpers ----

    private static boolean granted(Context c, String permission) {
        return c.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED;
    }

    private static boolean isEmpty(String s) {
        return s == null || s.isEmpty();
    }

    /** TelephonyCallback that gets the call state (no number). */
    private static final class StateCallback extends TelephonyCallback
            implements TelephonyCallback.CallStateListener {
        @Override
        public void onCallStateChanged(int state) {
            handle(state, null);
        }
    }

    /** Deprecated PhoneStateListener that also gets the incoming number. */
    @SuppressWarnings("deprecation")
    private static final class NumberListener extends PhoneStateListener {
        NumberListener(java.util.concurrent.Executor executor) {
            super(executor);
        }

        @Override
        public void onCallStateChanged(int state, String phoneNumber) {
            handle(state, phoneNumber);
        }
    }
}
