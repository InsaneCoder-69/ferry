package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.os.Bundle;

/** Turns the screen on (over the lock screen) so the Mac's mirror has a picture; closes itself at once. */
public class WakeActivity extends Activity {
    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        setShowWhenLocked(true);
        setTurnScreenOn(true);
        getWindow().getDecorView().postDelayed(this::finish, 400);
    }
}
