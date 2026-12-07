import AppKit
import LinkCore

/// Whether a Focus (Do Not Disturb, Sleep, Work…) is on, on this Mac. macOS keeps that private, but shows a Focus item in
/// the menu bar while one is on: Ferry reads Control Center's menu-bar items through Accessibility, which it already has.
enum MacFocus {
    /// The identifiers of Control Center's menu-bar items (diagnostics).
    static func items() -> [String] {
        var out: [String] = []
        for bid in ["com.apple.controlcenter", "com.apple.systemuiserver"] {
            guard let cc = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first else { out.append(bid + ": not running"); continue }
            let app = AXUIElementCreateApplication(cc.processIdentifier)
            var names: CFArray?
            AXUIElementCopyAttributeNames(app, &names)
            out.append(bid + " attrs: " + ((names as? [String]) ?? []).joined(separator: ","))
            for k in children(app, kAXChildrenAttribute) { out.append("  child " + (string(k, kAXRoleAttribute) ?? "?") + " " + (string(k, kAXTitleAttribute) ?? "")) }
        }
        guard let cc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first else { return out }
        let app = AXUIElementCreateApplication(cc.processIdentifier)
        for bar in children(app, kAXExtrasMenuBarAttribute) + children(app, kAXMenuBarAttribute) {
            for it in children(bar, kAXChildrenAttribute) {
                let id = string(it, "AXIdentifier") ?? "-", d = string(it, kAXDescriptionAttribute) ?? string(it, kAXTitleAttribute) ?? ""
                out.append(id + (d.isEmpty ? "" : " (\(d))"))
            }
        }
        return out
    }

    /// nil when it can't tell (no Accessibility, Control Center not running).
    static var isOn: Bool? {
        guard AXIsProcessTrusted(), let cc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter").first else { return nil }
        let app = AXUIElementCreateApplication(cc.processIdentifier)
        for bar in children(app, kAXExtrasMenuBarAttribute) {
            for it in children(bar, kAXChildrenAttribute) where (string(it, "AXIdentifier") ?? "").lowercased().contains("focus") { return true }
        }
        return false
    }

    private static func children(_ e: AXUIElement, _ attr: String) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success, let v else { return [] }
        if CFGetTypeID(v) == AXUIElementGetTypeID() { return [v as! AXUIElement] }
        return (v as? [AXUIElement]) ?? []
    }
    private static func string(_ e: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }
}
