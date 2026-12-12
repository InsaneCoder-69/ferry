package io.github.ferry_mtp.ferry;

/** Ecosystem step 4 (private network): the phone's decisions, free of Android classes so build.sh can test them on the
 *  Mac (test/PrivNetRulesTest.java). PrivNet.java carries them out. Messages: docs/LINK-PROTOCOL.md, "Private network". */
final class PrivNetRules {
    private PrivNetRules() { }

    /** No word from the Mac (privnet_start, privnet_busy) for this long: the hotspot goes off. */
    static final long IDLE_MS = 120_000;
    /** The Mac's link over the hotspot ended and none came back within this: the Mac has left, the hotspot goes off. */
    static final long MAC_GONE_MS = 10_000;
    /** How long the phone waits for the person to allow "Nearby devices" (asked on first use only). */
    static final long PERMISSION_WAIT_MS = 60_000;

    /** Why to turn the hotspot off now, or null to keep it. Times are elapsed-realtime ms. */
    /** A stop names its round ("rd"); one from an earlier round (late over Bluetooth) must not end this one.
     *  Either side without "rd" (an older Mac or phone) keeps the old rule: every stop counts. */
    static boolean stopIsForThisRound(long stopRd, long currentRd) { return stopRd == 0 || currentRd == 0 || stopRd == currentRd; }

    static String stopReason(long now, long lastWord, boolean hadSession, boolean sessionUp, long sessionEndedAt) {
        if (hadSession && !sessionUp && sessionEndedAt > 0 && now - sessionEndedAt >= MAC_GONE_MS) return "mac_left";
        if (now - lastWord >= IDLE_MS) return "idle";
        return null;
    }

    /** WifiManager.LocalOnlyHotspotCallback.ERROR_* (1 no channel, 2 generic, 3 incompatible mode, 4 tethering
     *  disallowed) as the protocol's "why". Android also answers 3 when the app isn't in the foreground, so 3 with the
     *  phone's own hotspot off reads as "background". */
    static String failWhy(int reason, boolean ownHotspotOn) {
        switch (reason) {
            case 1: return "no_channel";
            case 3: return ownHotspotOn ? "incompatible" : "background";
            case 4: return "disallowed";
            default: return "generic";
        }
    }

    /** SoftApConfiguration.SECURITY_TYPE_*. */
    static String security(int t) {
        switch (t) {
            case 0: return "open";
            case 1: return "wpa2";
            case 2: return "wpa3-transition";
            case 3: return "wpa3";
            case 4: return "owe-transition";
            case 5: return "owe";
            default: return "unknown";
        }
    }

    /** SoftApConfiguration.BAND_* bits (1 = 2.4 GHz, 2 = 5, 4 = 6, 8 = 60) as "2.4+5"; 0 = "any". */
    static String band(int bits) {
        StringBuilder b = new StringBuilder();
        String[] names = {"2.4", "5", "6", "60"};
        for (int i = 0; i < names.length; i++) if ((bits & (1 << i)) != 0) b.append(b.length() == 0 ? "" : "+").append(names[i]);
        return b.length() == 0 ? "any" : b.toString();
    }

    /** The SSID bytes as a name the Mac can join, or null when they aren't valid UTF-8 (or empty). */
    static String ssidName(byte[] raw) {
        if (raw == null || raw.length == 0) return null;
        try {
            return java.nio.charset.StandardCharsets.UTF_8.newDecoder()
                    .onMalformedInput(java.nio.charset.CodingErrorAction.REPORT)
                    .onUnmappableCharacter(java.nio.charset.CodingErrorAction.REPORT)
                    .decode(java.nio.ByteBuffer.wrap(raw)).toString();
        } catch (java.nio.charset.CharacterCodingException e) { return null; }
    }

    /** A network the Mac can join with what the phone sends: a name, and a passphrase unless it's open. */
    static boolean joinable(String ssid, String pass, String sec) {
        if (ssid == null || ssid.isEmpty()) return false;
        if ("open".equals(sec)) return true;
        return pass != null && !pass.isEmpty() && !sec.startsWith("owe");
    }

    /** P1.13 (b), kept here with Ferry's other pure rules so the host test covers it. Ferry's own notifications are
     *  off: "ask" once; after it got them back once and they went off again, or after a refusal, leave it to the person.
     *  Without the control service nobody presses Allow, so Ferry waits for its own screen to be opened. */
    static String notifRegain(boolean askedBefore, boolean gotBack, boolean refused, boolean helperOn) {
        if (refused) return "refused before: left to the person";
        if (askedBefore && gotBack) return "turned off again after Ferry got it back: left to the person";
        if (askedBefore) return "asked once already: left to the person";
        if (!helperOn) return "control service off: asked when Ferry's screen opens";
        return "ask";
    }
}
