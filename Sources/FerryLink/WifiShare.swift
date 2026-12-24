import AppKit
import CoreImage
import CoreLocation
import CoreWLAN
import LinkCore

/// Wi-Fi password sharing, Mac → phone (Continuity's "Share password", the other way round). The Mac reads the
/// network it is on and that network's password from the System keychain (macOS asks the person itself, once per
/// share), and the phone saves it through Android's own "Save network?" screen. Phone → Mac isn't possible: Android
/// gives no app the passwords of saved networks; the phone's own hotspot covers that direction (Join Phone Hotspot).
final class WifiShare: NSObject, CLLocationManagerDelegate {
    private let location = CLLocationManager()
    private var afterLocation: (() -> Void)?

    struct Network { let ssid: String; let password: String; let security: String }

    /// The Wi-Fi network this Mac is on. macOS 14+ hides its name from apps without Location access, so the first
    /// share asks for that (once); if it's refused, the person types the name.
    func current(_ done: @escaping (String?, String) -> Void) {
        let i = CWWiFiClient.shared().interface()
        let sec = Self.security(i?.security() ?? .unknown)
        if let s = i?.ssid(), !s.isEmpty { return done(s, sec) }
        guard i?.powerOn() == true, i?.wlanChannel() != nil else { return done(nil, sec) }       // not on Wi-Fi at all
        if location.authorizationStatus == .notDetermined {
            location.delegate = self
            afterLocation = { done(CWWiFiClient.shared().interface()?.ssid(), sec) }
            location.requestWhenInUseAuthorization()
            return
        }
        done(nil, sec)
    }

    func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        guard m.authorizationStatus != .notDetermined, let f = afterLocation else { return }
        afterLocation = nil
        f()
    }

    static func security(_ s: CWSecurity) -> String {
        switch s {
        case .none, .OWE, .oweTransition: return "open"
        case .wpa3Personal, .wpa3Transition: return "wpa3"
        default: return "wpa2"
        }
    }

    /// The saved password for `ssid` (macOS shows its own keychain prompt; nil if refused or not saved).
    static func password(for ssid: String) -> String? {
        var pw: NSString?
        let st = CWKeychainFindWiFiPassword(.system, Data(ssid.utf8), &pw)
        if st == errSecSuccess, let p = pw as String?, !p.isEmpty { return p }
        let st2 = CWKeychainFindWiFiPassword(.user, Data(ssid.utf8), &pw)
        if st2 == errSecSuccess, let p = pw as String?, !p.isEmpty { return p }
        return nil
    }

    /// Asks for whatever the Mac couldn't read itself. Runs a modal: call from the run loop, never a main-queue block.
    static func ask(ssid: String?, phone: String) -> (String, String)? {
        let a = NSAlert()
        a.messageText = "Share Wi-Fi with \(phone)"
        a.informativeText = ssid == nil
            ? "Type the name and password of the Wi-Fi network to save on your phone."
            : "Ferry couldn't read the password of “\(ssid!)” from this Mac. Type it to save the network on your phone."
        a.addButton(withTitle: "Share"); a.addButton(withTitle: "Cancel")
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 56))
        let name = NSTextField(frame: NSRect(x: 0, y: 34, width: 300, height: 22)); name.placeholderString = "Network name"
        name.stringValue = ssid ?? ""
        let pass = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 22)); pass.placeholderString = "Password (empty for an open network)"
        box.addSubview(name); box.addSubview(pass); a.accessoryView = box
        a.window.initialFirstResponder = ssid == nil ? name : pass
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let n = name.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? nil : (n, pass.stringValue)
    }

    /// Generates a crisp guest Wi-Fi QR code image using macOS's built-in `CIQRCodeGenerator` (zero dependencies).
    static func qrImage(ssid: String, password: String, security: String = "WPA", size: CGFloat = 220) -> NSImage? {
        let payload = QrCode.wifiPayload(ssid: ssid, password: password, security: security)
        guard let data = payload.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let ci = filter.outputImage else { return nil }
        let scale = max(1, size / max(ci.extent.width, 1))
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
