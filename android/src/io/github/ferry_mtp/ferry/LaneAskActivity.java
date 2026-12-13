package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.content.Intent;
import android.os.Bundle;
import android.widget.Button;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;

/**
 * 12-13 (owner): before a big file goes to the Mac over the cable, the person picks the lane, as on the Mac: "Fast lane"
 * (the Mac pulls it over the phone's file mode) or "Cable link". A small dialog; back or tapping outside is the cable
 * link (everything keeps working). Opened by LinkService (laneAsk), or from its notification.
 */
public class LaneAskActivity extends Activity {
    private String key;
    private boolean answered;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        Intent i = getIntent();
        key = i.getStringExtra("key");
        setTitle(i.getStringExtra("title"));
        int pad = (int) (20 * getResources().getDisplayMetrics().density);
        LinearLayout col = new LinearLayout(this);
        col.setOrientation(LinearLayout.VERTICAL);
        col.setPadding(pad, pad / 2, pad, pad / 2);
        TextView t = new TextView(this);
        t.setText(i.getStringExtra("text"));
        t.setTextSize(15);
        col.addView(t);
        LinearLayout row = new LinearLayout(this);
        row.setOrientation(LinearLayout.HORIZONTAL);
        row.setGravity(android.view.Gravity.END);
        row.setPadding(0, pad / 2, 0, 0);
        row.addView(button(PhoneLane.LINK, false));
        row.addView(button(PhoneLane.FAST, true));
        col.addView(row);
        ScrollView sv = new ScrollView(this);
        sv.addView(col);
        setContentView(sv);
        setFinishOnTouchOutside(true);
    }

    private Button button(String label, boolean fast) {
        Button b = new Button(this, null, android.R.attr.buttonBarButtonStyle);
        b.setText(label);
        b.setOnClickListener(v -> answer(fast));
        return b;
    }

    private void answer(boolean fast) {
        if (answered) return;
        answered = true;
        startService(new Intent(this, LinkService.class).setAction(LinkService.ACTION_LANE).putExtra("key", key).putExtra("fast", fast));
        finish();
    }

    /** Back or a tap outside without a pick: the cable link. */
    @Override public void finish() { if (!answered) { answered = true; startService(new Intent(this, LinkService.class)
            .setAction(LinkService.ACTION_LANE).putExtra("key", key).putExtra("fast", false)); } super.finish(); }
}
