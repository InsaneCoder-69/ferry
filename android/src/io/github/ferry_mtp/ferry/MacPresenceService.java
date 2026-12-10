package io.github.ferry_mtp.ferry;

import android.companion.AssociationInfo;
import android.companion.CompanionDeviceService;
import android.companion.DevicePresenceEvent;

/**
 * Android binds this while the associated Mac is nearby (Companion.observe). Appearing reconnects the link now
 * instead of waiting out the backoff or the next wake packet; disappearing is only logged. Both are logged with
 * the callback that fired: step 0 decides from these lines whether presence survives the Mac's address changes.
 *
 * Android 33–35 call onDeviceAppeared/onDeviceDisappeared; 36+ (watching by association id) call
 * onDevicePresenceEvent. All funnel into one place.
 */
public class MacPresenceService extends CompanionDeviceService {

    // Android 36+ calls both onDevicePresenceEvent and the old onDeviceAppeared for one arrival (seen on the realme,
    // 2026-12-10): the old callbacks count only below 36, so one arrival reconnects once.
    @Override public void onDeviceAppeared(AssociationInfo a) { if (android.os.Build.VERSION.SDK_INT < 36) appeared("onDeviceAppeared", a == null ? -1 : a.getId()); }

    @Override public void onDeviceDisappeared(AssociationInfo a) { if (android.os.Build.VERSION.SDK_INT < 36) gone("onDeviceDisappeared", a == null ? -1 : a.getId()); }

    @Override public void onDevicePresenceEvent(DevicePresenceEvent e) {
        int ev = e.getEvent();
        if (ev == DevicePresenceEvent.EVENT_BLE_APPEARED || ev == DevicePresenceEvent.EVENT_BT_CONNECTED) appeared("presence event " + ev, e.getAssociationId());
        else if (ev == DevicePresenceEvent.EVENT_BLE_DISAPPEARED) gone("presence event " + ev, e.getAssociationId());
        // A Bluetooth connection to the Mac ended: Ferry's own Bluetooth channel closing after 60 s idle fires this, with
        // the Mac still beside the phone. It used to count as "out of range", so the phone stopped listening for the Mac.
        else if (ev == DevicePresenceEvent.EVENT_BT_DISCONNECTED) FerryInput.log("companion: Bluetooth connection to the Mac ended (presence event 3; not out of range)");
        else FerryInput.log("companion: presence event " + ev + " (association " + e.getAssociationId() + ")");
    }

    private void appeared(String how, int id) {
        FerryInput.log("companion: Mac nearby (" + how + ", association " + id + ", link " + (LinkService.linked() ? "up" : "down") + ")");
        LinkService.macNear(this);
    }

    private void gone(String how, int id) {
        FerryInput.log("companion: Mac out of range (" + how + ", association " + id + ")");
        BleChannel.init(this); BleChannel.presence(false);
    }
}
