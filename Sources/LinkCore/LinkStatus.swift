import Foundation

/// P5.3 "Plain status": the Ferry window's status line for each link state: what works now, and how to get the rest.
public enum LinkStatus {
    /// Linked: `kind` is the session's transport kind; `privateNet`: a Wi-Fi session over the phone's own network.
    public static func linked(kind: String, privateNet: Bool, overData: Bool, onTether: Bool = false) -> String {
        // 12-15: a link over Wired Internet is a Wi-Fi-kind session, but it runs on the cable: say so.
        if kind == "wifi" && onTether { return "Connected by cable (Wired Internet): everything works" }
        switch kind {
        case "usb": return "Connected by cable: everything works"
        case "relay": return "Connected far apart, through the relay: messages, clipboard and small files work. Phone Screen and big files wait until the phone is on the same Wi-Fi or the cable"
        case "direct":
            return overData ? "Connected far apart, directly: everything works; Phone Screen and big files use the phone's mobile data"
                            : "Connected far apart, directly: messages, clipboard and small files work. For Phone Screen and big files, bring the phone near or turn on “\(FarGuard.settingName)” in Ferry's menu"
        default:
            return privateNet ? "Connected over the phone's own network: everything works (this Mac's Wi-Fi is set aside while it lasts)"
                              : "Connected over Wi-Fi: everything works"
        }
    }

    /// Not linked.
    public static func notLinked(paired: Bool, bluetooth: Bool) -> String {
        if !paired { return "Click Pair a Phone, then open Ferry on your Android phone and type the code." }
        if bluetooth { return "Not linked right now. Over Bluetooth, Ring and Clipboard still work; the rest comes back when the phone is on the same Wi-Fi or the cable." }
        return "Not linked. Open Ferry on the phone and put it on the same Wi-Fi as this Mac, or plug in the cable."
    }
}
