package io.github.ferry_mtp.ferry;

/** Walk-away lock (P4.6): why the phone's presence beacon is off, in the words both sides show. Pure Java (PresenceStateTest). */
final class PresenceState {
    private PresenceState() {}

    /** null when the beacon can run; else "permission", "bluetooth off" or "cannot advertise" (the Mac's PresenceHint keys). */
    static String why(boolean permitted, boolean bluetoothOn, boolean canAdvertise) {
        if (!permitted) return "permission";
        if (!bluetoothOn) return "bluetooth off";
        if (!canAdvertise) return "cannot advertise";
        return null;
    }

    /** The phone's line, or null. */
    static String phoneLine(String why) {
        if (why == null) return null;
        switch (why) {
            case "bluetooth off": return "Walk-away lock needs Bluetooth on: turn it on and the Mac's lock works again by itself.";
            case "permission": return "Walk-away lock needs “Nearby devices” allowed for Ferry.";
            case "cannot advertise": return "Walk-away lock can't work on this phone: it can't send the Bluetooth signal the Mac listens for.";
            default: return "Walk-away lock can't use Bluetooth on this phone right now.";
        }
    }

    /** Bluetooth turned on with a token from the Mac still current: restart the beacon. */
    static boolean restartOnBluetoothOn(boolean haveToken, boolean linked) { return haveToken && linked; }
}
