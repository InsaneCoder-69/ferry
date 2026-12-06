package io.github.ferry_mtp.ferry;

import android.app.Activity;
import android.hardware.usb.UsbAccessory;
import android.hardware.usb.UsbManager;
import android.os.Bundle;

/** Android opens this when the Mac switches the phone into Ferry's USB accessory mode; it hands the cable to the link. */
public class UsbAccessoryActivity extends Activity {
    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        UsbAccessory a = getIntent().getParcelableExtra(UsbManager.EXTRA_ACCESSORY, UsbAccessory.class);
        if (a != null) LinkService.usbAttached(this, a);
        finish();
    }
}
