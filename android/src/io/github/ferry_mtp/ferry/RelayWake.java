package io.github.ferry_mtp.ferry;

/**
 * P3.8, 12-13: the wake push and the data rooms may be on different relays (only the project's Worker has the FCM key;
 * rooms can be anyone's). The Mac's "relay" message carries both: "url" for rooms, "wake" for pushes. A Mac from before
 * 12-13 sends no "wake": then the wake address is the room relay, as before. Same rules and vectors as the Mac's
 * LinkCore/RelayWake.swift (RelayWakeTest).
 */
final class RelayWake {
    private RelayWake() {}

    /** The wake address to keep from a "relay" message: its "wake" (when present and usable), else its "url". */
    static String fromMessage(String url, boolean hasWake, String wake, java.util.function.Predicate<String> allowed) {
        if (hasWake && wake != null && allowed.test(wake)) return wake;
        return url != null && allowed.test(url) ? url : "";
    }

    static String keptAfterSet(String stored, String newRelay) {
        if (stored != null && !stored.isEmpty()) return stored;
        if (newRelay != null && !newRelay.isEmpty()) return newRelay;
        return null;
    }

    static String address(String stored, String relay) {
        if (stored != null && !stored.isEmpty()) return stored;
        if (relay != null && !relay.isEmpty()) return relay;
        return null;
    }

    /** wss → https, ws → http; null for anything else. */
    static String http(String base, String path) {
        String scheme;
        if (base.startsWith("wss://")) scheme = "https://"; else if (base.startsWith("ws://")) scheme = "http://"; else return null;
        String rest = base.substring(base.indexOf("://") + 3);
        while (rest.endsWith("/")) rest = rest.substring(0, rest.length() - 1);
        if (rest.isEmpty()) return null;
        return scheme + rest + "/" + path;
    }
}
