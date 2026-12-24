import AppKit
import Foundation
import Security
import CoreWLAN
import CoreLocation

/// Joins this Mac to the Android phone's Wi-Fi hotspot.
///
/// The SSID lives in UserDefaults; the password lives in the login Keychain.
/// All system calls go through /usr/sbin/networksetup with an argument array,
/// never a shell string. This file logs nothing itself: callers pass a log closure.
final class HotspotJoin {
    var cancelled = false        // a newer join (the phone's own name and password) took over
    /// macOS shows Wi-Fi names only to apps allowed Location; without it a new network can't be found by name.
    static var canSeeNames: Bool {
        let st = CLLocationManager().authorizationStatus
        return st == .authorizedAlways || st == .authorized
    }

    static let defaultsKey = "hotspotSSID"
    private static let keychainService = "io.github.ferry-mtp.hotspot"
    private static let networksetupPath = "/usr/sbin/networksetup"

    // MARK: - Saved credentials

    /// The saved SSID and its password, or nil if either is missing.
    static func saved() -> (ssid: String, password: String)? {
        guard let ssid = UserDefaults.standard.string(forKey: defaultsKey), !ssid.isEmpty,
              let password = keychainPassword(for: ssid) else { return nil }
        return (ssid, password)
    }

    /// Saves the password to the login Keychain and the SSID to UserDefaults.
    /// Returns false (and saves nothing) if the Keychain write fails.
    @discardableResult
    static func save(ssid: String, password: String) -> Bool {
        let identity: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: ssid,
        ]
        // Remove any older item for this service and account. Not-found is fine.
        SecItemDelete(identity as CFDictionary)

        var item = identity
        item[kSecValueData as String] = Data(password.utf8)
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { return false }

        UserDefaults.standard.set(ssid, forKey: defaultsKey)
        return true
    }

    private static func keychainPassword(for ssid: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: ssid,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - networksetup helpers

    /// Runs networksetup and returns its exit status and its output (stdout and stderr together).
    private static func runNetworksetup(_ arguments: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: networksetupPath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        // Read to EOF before waiting so the child cannot block on a full pipe.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The BSD device name of the Wi-Fi port (e.g. "en0"), or nil if there is none.
    /// True when the interface has an IPv4 address (ipconfig getifaddr prints nothing otherwise).
    static func hasAddress(_ iface: String) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/ipconfig"); p.arguments = ["getifaddr", iface]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return !(String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func wifiInterface() -> String? {
        // Output is blocks of "Hardware Port: X" followed by "Device: Y" lines.
        let output = runNetworksetup(["-listallhardwareports"]).output
        var inWiFiBlock = false
        for line in output.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("Hardware Port:") {
                inWiFiBlock = (text == "Hardware Port: Wi-Fi")
            } else if inWiFiBlock, text.hasPrefix("Device:") {
                let device = text.dropFirst("Device:".count).trimmingCharacters(in: .whitespaces)
                return device.isEmpty ? nil : device
            }
        }
        return nil
    }

    /// This Mac's default router address (from `route -n get default`), or nil.
    static func defaultGateway() -> String? {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/sbin/route"); p.arguments = ["-n", "get", "default"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); p.waitUntilExit()
        for line in out.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("gateway:") { let g = t.dropFirst(8).trimmingCharacters(in: .whitespaces); return g.isEmpty ? nil : g }
        }
        return nil
    }

    /// The network the interface is associated with, or nil.
    /// When not connected, networksetup prints "You are not associated with an AirPort network."
    static func currentSSID(interface: String) -> String? {
        let output = runNetworksetup(["-getairportnetwork", interface]).output
        let prefix = "Current Wi-Fi Network:"
        for line in output.components(separatedBy: .newlines) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix(prefix) {
                let name = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? nil : name
            }
        }
        return nil
    }

    // MARK: - Joining

    /// Tries to join \`ssid\` until it succeeds or \`timeout\` seconds pass.
    /// Runs on a background queue. \`log\` is called on that queue; \`completion\` on the main queue.
    /// `remember` false (the phone's one-time private network, step 4): join without adding it to the Mac's Known
    /// Networks or its password to the System keychain, where it would pile up (a new random name every round).
    func join(ssid: String, password: String, timeout: TimeInterval, remember: Bool = true, firstLookAfter: TimeInterval = 0,
              log: @escaping (String) -> Void,
              completion: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            if firstLookAfter > 0 { Thread.sleep(forTimeInterval: firstLookAfter) }
            func finish(_ ok: Bool, _ message: String) {
                DispatchQueue.main.async { completion(ok, message) }
            }

            // The password must never reach the log: mask it in anything we print.
            func redact(_ text: String) -> String {
                password.isEmpty ? text : text.replacingOccurrences(of: password, with: "********")
            }

            guard let iface = HotspotJoin.wifiInterface() else {
                finish(false, "This Mac has no Wi-Fi interface to join the hotspot with.")
                return
            }
            let deadline = Date().addingTimeInterval(timeout), started = Date()
            func at() -> String { String(format: "+%.1f s", Date().timeIntervalSince(started)) }
            var notSeen = 0, attempt = 0, leftHome = false, wideFirst = false
            // Phones often name the hotspot with a curly apostrophe (“Pat’s”) that reads as a straight one: try both.
            var names = [ssid]
            for v in [ssid.replacingOccurrences(of: "'", with: "\u{2019}"), ssid.replacingOccurrences(of: "\u{2019}", with: "'")] where !names.contains(v) { names.append(v) }
            // A failed join (wrong password) leaves the Mac on no Wi-Fi at all: turning Wi-Fi off and on lets macOS
            // rejoin its usual network by itself.
            func fail(_ message: String) {
                if leftHome { _ = HotspotJoin.runNetworksetup(["-setairportpower", iface, "off"]); Thread.sleep(forTimeInterval: 2)
                              _ = HotspotJoin.runNetworksetup(["-setairportpower", iface, "on"]); log("back to this Mac's usual Wi-Fi") }
                finish(false, message)
            }

            while true {
                if self.cancelled { if leftHome { fail("cancelled") }; return }
                let ssid = names[attempt % names.count]; attempt += 1
                // With Location allowed: Apple's Wi-Fi framework, in this process (names visible to it).
                if HotspotJoin.canSeeNames, let cw = CWWiFiClient.shared().interface() {
                    // Match as a person would: a screen can hide a trailing space, a curly apostrophe or capitals,
                    // so take the exact name, else the one that differs only in those.
                    let key = { (x: String) in x.lowercased().filter { $0.isLetter || $0.isNumber } }
                    // macOS gives an app one live scan per 10 s (counted from the end of its last one) and answers the rest
                    // from its cache; another process gets the same cache (12-11, airportd log). So the live slot goes to a
                    // scan for this very name (a directed probe), and the wildcard one after it reads the cache, which other
                    // scans on the Mac may have refreshed meanwhile.
                    // P1.4 (12-12): some phones never answer the name probe (the realme's 2.4 GHz hotspot: 9 live probes,
                    // 0 answers, while the menu bar's full scan listed it), and the cache then never refreshes. So the live
                    // slot alternates: name probe, then a full scan, then the name probe...
                    var all: [CWNetwork] = [], took = 0.0, scan = ""
                    func byName() {
                        let ts = Date(); let r = Array((try? cw.scanForNetworks(withName: ssid, includeHidden: true)) ?? [])
                        let t = Date().timeIntervalSince(ts); all += r; took = max(took, t)
                        scan += (scan.isEmpty ? "" : "; ") + String(format: "by name %.1f s, %d found", t, r.count)
                    }
                    func wide() {
                        let tw = Date(); let r = Array((try? cw.scanForNetworks(withName: nil)) ?? [])
                        let t = Date().timeIntervalSince(tw); all += r; took = max(took, t)
                        scan += (scan.isEmpty ? "" : "; ") + String(format: "all %.1f s, %d networks", t, r.count)
                    }
                    if wideFirst { wide(); if !all.contains(where: { $0.ssid == ssid }) { byName() } }
                    else { byName(); if !all.contains(where: { $0.ssid == ssid }) { wide() } }
                    if took >= 0.5 { wideFirst.toggle() }     // a live scan happened: the next live slot goes to the other kind
                    if let net = all.first(where: { $0.ssid == ssid }) ?? all.first(where: { $0.ssid.map { key($0) == key(ssid) && !key(ssid).isEmpty } == true }) {
                        let ch = net.wlanChannel
                        let band = ch.map { $0.channelBand == .band5GHz ? "5 GHz" : $0.channelBand == .band2GHz ? "2.4 GHz" : $0.channelBand == .band6GHz ? "6 GHz" : "?" } ?? "?"
                        log("Looking for \"\(ssid)\" \(at()): seen (\(scan); channel \(ch?.channelNumber ?? 0), \(band), rssi \(net.rssiValue))")
                        do {
                            let ta = Date()
                            let how: String
                            if !remember, try HotspotJoin.associateWithoutRemembering(cw, net, password) { how = "not remembered" }
                            else { try cw.associate(to: net, password: password); how = remember ? "remembered" : "remembered: the no-remember call is missing" }
                            log(String(format: "associated in %.1f s (%@)", Date().timeIntervalSince(ta), how))
                            Thread.sleep(forTimeInterval: 3)
                            finish(true, "Joined \(ssid)"); return
                        } catch { log("join failed: \(error.localizedDescription)"); leftHome = true }
                    } else {
                        log("Looking for \"\(ssid)\" \(at()): not seen (\(scan))")
                        // Only a real look counts as a miss; cached answers run on until the deadline instead.
                        if took >= 0.5 { notSeen += 1 }
                        if notSeen >= 6 * names.count { fail(HotspotJoin.notFound); return }
                    }
                    if Date() >= deadline { fail("Could not join \(ssid) within \(Int(timeout)) seconds. Check the phone's hotspot is on."); return }
                    Thread.sleep(forTimeInterval: 2)
                    continue
                }
                log("Joining \"\(ssid)\" on \(iface)...")
                log("networksetup -setairportnetwork \(iface) \"\(ssid)\" ********")
                let result = HotspotJoin.runNetworksetup(["-setairportnetwork", iface, ssid, password])
                let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { log(redact(text)) }
                if !text.isEmpty, !text.contains("Could not find network") { leftHome = true }
                // The phone's hotspot shows up within seconds of turning on: a name still unseen after ~30 s is wrong.
                if text.contains("Could not find network") { notSeen += 1; if notSeen >= 10 * names.count { fail(HotspotJoin.notFound); return } }
                if result.status != 0 { log("networksetup exited with status \(result.status)") }

                // networksetup can exit 0 even when it fails, so the SSID check is the real test.
                let current = HotspotJoin.currentSSID(interface: iface)
                if current == ssid {
                    finish(true, "Joined \(ssid)")
                    return
                }
                // Recent macOS hides the network name from networksetup (location privacy), so current is nil even when
                // joined. Then trust a silent, successful networksetup plus an address on the interface.
                if current == nil, result.status == 0, text.isEmpty {
                    Thread.sleep(forTimeInterval: 4)
                    if HotspotJoin.hasAddress(iface) {
                        finish(true, "Joined \(ssid)")
                        return
                    }
                }
                if Date() >= deadline {
                    fail( "Could not join \(ssid) within \(Int(timeout)) seconds. Check the name and password, and that the phone's hotspot is on.")
                    return
                }
                Thread.sleep(forTimeInterval: 3)
            }
        }
    }

    // MARK: - Joining without a trace

    /// CoreWLAN's associateToNetwork:password:forceBSSID:remember:error: (not public; present on macOS 27.2) with
    /// remember NO. False when this macOS lacks it (the caller then joins the public way and forgets it afterwards).
    static func associateWithoutRemembering(_ cw: CWInterface, _ net: CWNetwork, _ password: String) throws -> Bool {
        let sel = NSSelectorFromString("associateToNetwork:password:forceBSSID:remember:error:")
        guard let m = class_getInstanceMethod(CWInterface.self, sel),
              String(cString: method_getTypeEncoding(m)!).hasPrefix("B48@0:8@16@24B32B36") else { return false }
        typealias Fn = @convention(c) (AnyObject, Selector, CWNetwork, NSString, ObjCBool, ObjCBool, AutoreleasingUnsafeMutablePointer<NSError?>?) -> ObjCBool
        var err: NSError?
        let ok = unsafeBitCast(method_getImplementation(m), to: Fn.self)(cw, sel, net, password as NSString, false, false, &err)
        if !ok.boolValue { throw err ?? NSError(domain: "CoreWLAN", code: -1, userInfo: [NSLocalizedDescriptionKey: "join refused"]) }
        return true
    }

    /// The Mac's Known Networks (networksetup's preferred list) on the interface.
    static func knownNetworks(_ iface: String) -> [String] {
        runNetworksetup(["-listpreferredwirelessnetworks", iface]).output.components(separatedBy: "\n")
            .filter { $0.hasPrefix("\t") }.map { String($0.dropFirst()) }
    }

    /// Takes a network out of Known Networks (no admin needed). Returns what happened, for the log.
    static func forget(_ ssid: String, iface: String) -> String {
        guard knownNetworks(iface).contains(ssid) else { return "not in Known Networks" }
        let r = runNetworksetup(["-removepreferredwirelessnetwork", iface, ssid])
        if !knownNetworks(iface).contains(ssid) { return "removed from Known Networks" }
        return "COULD NOT remove it from Known Networks: " + r.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Asking the user

    /// Shows an alert asking for the hotspot name and password.
    /// Must be called on the main thread. Returns nil if cancelled or either field is empty.
    static let notFound = "not found"
    static func askCredentials(defaultSSID: String?, note: String? = nil) -> (String, String)? {
        dispatchPrecondition(condition: .onQueue(.main))

        let alert = NSAlert()
        alert.messageText = "Join phone hotspot"
        alert.informativeText = note ?? "Enter the network name and password shown on your phone's hotspot screen (phone: Settings → Hotspot)."
        alert.addButton(withTitle: "Join")
        alert.addButton(withTitle: "Cancel")

        // Accessory view: name field on top, password field below, laid out by hand.
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 56))
        let nameField = NSTextField(frame: NSRect(x: 0, y: 34, width: 300, height: 22))
        nameField.stringValue = defaultSSID ?? ""
        nameField.placeholderString = "Network name"
        let passwordField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
        passwordField.placeholderString = "Password"
        container.addSubview(nameField)
        container.addSubview(passwordField)
        alert.accessoryView = container

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }

        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let password = passwordField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !password.isEmpty else { return nil }
        return (name, password)
    }
}
