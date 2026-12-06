package io.github.ferry_mtp.ferry;

import android.Manifest;
import android.bluetooth.BluetoothAdapter;
import android.bluetooth.BluetoothManager;
import android.bluetooth.le.AdvertiseCallback;
import android.bluetooth.le.AdvertiseData;
import android.bluetooth.le.AdvertiseSettings;
import android.bluetooth.le.BluetoothLeAdvertiser;
import android.content.Context;
import android.content.pm.PackageManager;
import android.os.ParcelUuid;
import android.util.Log;

import java.util.Arrays;

/**
 * Broadcasts the link session's random token over BLE so the Mac can tell the phone
 * is nearby (by RSSI) and lock when it walks away.
 *
 * Layout: the token is service data under SERVICE_UUID in the advertisement. The
 * service UUID itself goes in the scan response. A legacy advertisement has only
 * 31 bytes, and the UUID plus 8 bytes of service data does not fit in one packet.
 * No device name is sent.
 */
final class PresenceBeacon {

    private static final String TAG = "FerryLink";

    /** Must match BlePresence.swift on the Mac. */
    static final ParcelUuid SERVICE_UUID =
            ParcelUuid.fromString("7A1F0001-5C1B-4E2A-9F00-FE77E5ACE0A1");

    private static final int TOKEN_LENGTH = 8;

    // Current advertisement, all null when not advertising. Guarded by the class lock.
    private static BluetoothLeAdvertiser advertiser;
    private static AdvertiseCallback callback;
    private static byte[] currentToken;

    private PresenceBeacon() {}

    /**
     * Starts advertising {@code token8}. If already advertising a different token, restarts
     * with the new one. Returns false (and logs why) if the token is not 8 bytes, the
     * permission is missing, Bluetooth is off, or the device cannot advertise.
     */
    static synchronized boolean start(Context c, byte[] token8) {
        if (token8 == null || token8.length != TOKEN_LENGTH) {
            Log.w(TAG, "PresenceBeacon: token must be " + TOKEN_LENGTH + " bytes");
            return false;
        }
        if (c.checkSelfPermission(Manifest.permission.BLUETOOTH_ADVERTISE)
                != PackageManager.PERMISSION_GRANTED) {
            Log.w(TAG, "PresenceBeacon: BLUETOOTH_ADVERTISE not granted");
            return false;
        }
        if (callback != null && Arrays.equals(currentToken, token8)) {
            return true; // already advertising this token
        }
        try {
            BluetoothManager bm = c.getSystemService(BluetoothManager.class);
            BluetoothAdapter adapter = bm == null ? null : bm.getAdapter();
            if (adapter == null || !adapter.isEnabled()) {
                Log.w(TAG, "PresenceBeacon: Bluetooth is off or unavailable");
                return false;
            }
            BluetoothLeAdvertiser adv = adapter.getBluetoothLeAdvertiser();
            if (adv == null) {
                Log.w(TAG, "PresenceBeacon: this device cannot advertise over BLE");
                return false;
            }

            // Drop the old advertisement before starting a new token.
            stopQuietly();

            AdvertiseSettings settings = new AdvertiseSettings.Builder()
                    .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_LOW_POWER)
                    .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
                    .setConnectable(false)
                    .setTimeout(0) // run until stop()
                    .build();
            AdvertiseData data = new AdvertiseData.Builder()
                    .setIncludeDeviceName(false)
                    .addServiceData(SERVICE_UUID, token8)
                    .build();
            AdvertiseData scanResponse = new AdvertiseData.Builder()
                    .setIncludeDeviceName(false)
                    .addServiceUuid(SERVICE_UUID)
                    .build();

            AdvertiseCallback cb = new AdvertiseCallback() {
                @Override
                public void onStartSuccess(AdvertiseSettings s) {
                    Log.i(TAG, "PresenceBeacon: advertising");
                }

                @Override
                public void onStartFailure(int errorCode) {
                    Log.w(TAG, "PresenceBeacon: advertising failed, code " + errorCode);
                    // Forget this advertisement so a later start() can try again.
                    synchronized (PresenceBeacon.class) {
                        if (PresenceBeacon.callback == this) {
                            PresenceBeacon.callback = null;
                            PresenceBeacon.advertiser = null;
                            PresenceBeacon.currentToken = null;
                        }
                    }
                }
            };

            adv.startAdvertising(settings, data, scanResponse, cb);
            advertiser = adv;
            callback = cb;
            currentToken = token8.clone();
            return true;
        } catch (SecurityException e) {
            Log.w(TAG, "PresenceBeacon: BLUETOOTH_ADVERTISE denied", e);
            return false;
        } catch (RuntimeException e) {
            Log.w(TAG, "PresenceBeacon: could not start advertising", e);
            return false;
        }
    }

    /** Stops advertising. Safe to call when not advertising. */
    static synchronized void stop(Context c) {
        stopQuietly();
    }

    /** The runtime permissions this feature needs. Request any not yet granted. */
    static String[] permissions() {
        return new String[] { Manifest.permission.BLUETOOTH_ADVERTISE };
    }

    /** Stops the current advertisement, if any, and clears the state. Caller holds the class lock. */
    private static void stopQuietly() {
        try {
            if (advertiser != null && callback != null) {
                advertiser.stopAdvertising(callback);
            }
        } catch (SecurityException e) {
            Log.w(TAG, "PresenceBeacon: BLUETOOTH_ADVERTISE denied on stop", e);
        } catch (RuntimeException e) {
            Log.w(TAG, "PresenceBeacon: error on stop", e);
        }
        advertiser = null;
        callback = null;
        currentToken = null;
    }
}
