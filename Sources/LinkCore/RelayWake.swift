import Foundation

/// P3.8, 12-13: the wake push and the data rooms may be on different relays. Pushes need the relay's FCM key, which
/// only the project's Worker has; the rooms can be anyone's. Live 12-13 13:52: the Mac was pointed at a second relay
/// without that key, posted its wakes there ("wake the phone: answer 0"), and a phone far apart with its screen off
/// could never be woken. Ferry ships no built-in relay address, so the wake address is the first relay ever set,
/// kept as "wakeURL"; setting another relay later changes only the data rooms. Pure rules; the phone's RelayWake.java
/// gives the same answers (RelayWakeTests / RelayWakeTest vectors).
public enum RelayWake {
    public static let defaultsKey = "wakeURL"

    /// The wake address to keep after the person sets the relay to `newRelay` (nil: far apart off): the one already
    /// kept, else this first relay.
    public static func keptAfterSet(stored: String?, newRelay: String?) -> String? {
        if let s = stored, !s.isEmpty { return s }
        if let n = newRelay, !n.isEmpty { return n }
        return nil
    }

    /// Where wakes and the phone's push target go: the kept wake address, else the data relay (a Mac from before
    /// 12-13, whose first relay is the one set).
    public static func address(stored: String?, relay: String?) -> String? {
        if let s = stored, !s.isEmpty { return s }
        if let r = relay, !r.isEmpty { return r }
        return nil
    }

    /// The relay's HTTP address for a path: wss → https, ws → http (tests on a local relay). Nil for anything else.
    public static func http(base: String, path: String) -> String? {
        let scheme: String
        if base.hasPrefix("wss://") { scheme = "https://" } else if base.hasPrefix("ws://") { scheme = "http://" } else { return nil }
        var rest = String(base.drop(while: { $0 != ":" }).dropFirst(3))
        while rest.hasSuffix("/") { rest.removeLast() }
        guard !rest.isEmpty else { return nil }
        return scheme + rest + "/" + path
    }

    /// Shared vectors: (stored, newRelay, kept), (stored, relay, address), (base, path, http).
    public static let keptVectors: [(String?, String?, String?)] = [
        (nil, "wss://a.example.dev", "wss://a.example.dev"),
        ("wss://a.example.dev", "wss://b.example.dev", "wss://a.example.dev"),
        ("wss://a.example.dev", nil, "wss://a.example.dev"),
        (nil, nil, nil),
        ("", "wss://b.example.dev", "wss://b.example.dev"),
    ]
    public static let addressVectors: [(String?, String?, String?)] = [
        ("wss://a.example.dev", "wss://b.example.dev", "wss://a.example.dev"),
        (nil, "wss://b.example.dev", "wss://b.example.dev"),
        ("", "", nil),
        (nil, nil, nil),
    ]
    public static let httpVectors: [(String, String, String?)] = [
        ("wss://ferry-relay.x.workers.dev", "v1/wake/r1", "https://ferry-relay.x.workers.dev/v1/wake/r1"),
        ("wss://ferry-relay.x.workers.dev/", "v1/push/r1", "https://ferry-relay.x.workers.dev/v1/push/r1"),
        ("ws://192.168.1.5:8787", "v1/wake/r1", "http://192.168.1.5:8787/v1/wake/r1"),
        ("https://x.dev", "v1/wake/r1", nil),
        ("wss://", "v1/wake/r1", nil),
    ]
}
