package io.github.ferry_mtp.ferry;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.provider.Telephony;
import android.telephony.SmsMessage;
import android.util.Log;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * One-time codes from incoming SMS go to the Mac as a "Copy code" banner. Android 15+ hides codes in notification
 * text, so the ordinary notification mirror shows them redacted; reading the SMS itself (RECEIVE_SMS, user-granted) does not.
 * Nothing else from the SMS is sent: the notification mirror already shows the message.
 */
public class SmsReceiver extends BroadcastReceiver {
    // A 4-8 digit group (optionally split as 123-456 or 123 456) in a message that talks about a code.
    private static final Pattern HINT = Pattern.compile("(?i)(?:\\b(?:otp|code|passcode|password|verification|verify|pin|one[- ]time|security|login|token|código|codigo|clave|vérification|bestätigungscode|codice)\\b|कोड|ओटीपी|인증|認証|验证码|驗證碼)");
    private static final Pattern CODE = Pattern.compile("(?<![\\d₹$.,])(\\d{3}[- ]\\d{3}|\\d{4,8})(?![\\d.,]\\d)");

    @Override public void onReceive(Context c, Intent i) {
        if (!Telephony.Sms.Intents.SMS_RECEIVED_ACTION.equals(i.getAction())) return;
        SmsMessage[] parts = Telephony.Sms.Intents.getMessagesFromIntent(i);
        if (parts == null || parts.length == 0) return;
        StringBuilder body = new StringBuilder();
        for (SmsMessage p : parts) body.append(p.getMessageBody());
        LinkService ls = LinkService.instance;   // an open Messages window on the Mac re-reads (the phone writes the text a moment later)
        if (ls != null) ls.main.postDelayed(() -> ls.send(LinkService.json("sms_changed")), 1500);
        String code = findCode(body.toString());
        if (code == null) return;
        LinkService s = LinkService.instance;
        Log.i(LinkService.TAG, "sms: one-time code found (" + code.length() + " digits)" + (s == null ? ", no link" : ""));
        codeAt = android.os.SystemClock.elapsedRealtime();
        if (s != null) s.send(LinkService.json("otp").put2("code", code).put2("from", parts[0].getDisplayOriginatingAddress()));
    }

    /** When the last code was sent to the Mac (elapsedRealtime), so its hidden notification copy can be dropped. */
    static volatile long codeAt;

    static String findCode(String body) {
        Matcher h = HINT.matcher(body);
        if (!h.find()) return null;
        // The number right after the word "code" is the code ("call 555-0199 … your code is 482913"); else the first one.
        Matcher m = CODE.matcher(body);
        String first = null;
        while (m.find()) {
            if (first == null) first = m.group(1);
            if (m.start() >= h.end()) return m.group(1).replaceAll("[- ]", "");
        }
        return first == null ? null : first.replaceAll("[- ]", "");
    }
}
