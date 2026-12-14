import Foundation

/// First install of the phone app over the cable, with Google's free adb (plan, "First install over ADB from the Mac").
/// An install over adb is not a download from a browser or a file manager, so Play Protect's block on sideloaded apps
/// that ask for SMS, notification or Accessibility access (live in India and other markets) doesn't apply to it, and
/// Google's developer verification leaves adb installs unchanged (both from Google's own pages, as read 14 Dec 2026;
/// the first is inferred from which install sources the block names, not tested with Ferry).
/// Pure; FerryLink/AdbInstaller.swift runs adb. Ferry doesn't ship adb: it uses one already on the Mac.
public enum AdbInstall {
    /// Where adb usually is on a Mac, in order: Android Studio's SDK, Homebrew (Apple silicon, then Intel), ANDROID_HOME.
    public static func candidates(home: String, env: [String: String]) -> [String] {
        var c = ["\(home)/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
        for k in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let v = env[k], v.hasPrefix("/") { c.append((v.hasSuffix("/") ? String(v.dropLast()) : v) + "/platform-tools/adb") }
        }
        var seen = Set<String>()
        return c.filter { seen.insert($0).inserted }
    }

    /// How to get adb when the Mac has none (both free, from Google).
    public static let getAdb = "Install Google's free Android platform tools: with Homebrew, run “brew install --cask android-platform-tools” in Terminal; or download “SDK Platform-Tools for Mac” from developer.android.com and put the platform-tools folder in your home folder's Library/Android/sdk."

    public struct Device: Equatable {
        public let serial: String, state: String, model: String
        public init(serial: String, state: String, model: String) { self.serial = serial; self.state = state; self.model = model }
        /// A name for the person: "Pixel 8", else the serial.
        public var name: String { model.isEmpty ? serial : model.replacingOccurrences(of: "_", with: " ") }
    }

    /// `adb devices -l`: one line per device, "SERIAL  STATE  key:value ...". Header, daemon chatter and blank lines skipped.
    public static func devices(_ out: String) -> [Device] {
        var r: [Device] = []
        for raw in out.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("*") || line.hasPrefix("List of devices") || line.hasPrefix("adb ") { continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard parts.count >= 2 else { continue }
            var state = parts[1], rest = Array(parts.dropFirst(2))
            if state == "no", rest.first == "permissions" { state = "no permissions"; rest.removeFirst() }   // Linux-only, kept for safety
            let model = rest.first { $0.hasPrefix("model:") }.map { String($0.dropFirst(6)) } ?? ""
            r.append(Device(serial: parts[0], state: state, model: model))
        }
        return r
    }

    public enum Pick: Equatable {
        case none                       // no phone with USB debugging on
        case needsAllow(Device)         // the phone hasn't allowed this Mac yet ("Allow USB debugging?" on the phone)
        case offline(Device)
        case one(Device)
        case several([Device])          // more than one ready phone: the person picks
    }

    public static func pick(_ ds: [Device]) -> Pick {
        let ready = ds.filter { $0.state == "device" }
        if ready.count == 1 { return .one(ready[0]) }
        if ready.count > 1 { return .several(ready) }
        if let u = ds.first(where: { $0.state == "unauthorized" }) { return .needsAllow(u) }
        if let o = ds.first { return .offline(o) }
        return .none
    }

    /// The install: replace an older Ferry, nothing else (no -g: Android still asks for each permission; no -d: no downgrades).
    public static func installArgs(serial: String, apk: String) -> [String] { ["-s", serial, "install", "-r", apk] }

    public enum Outcome: Equatable {
        case installed
        case otherKey               // a Ferry signed with another key is already on the phone
        case newerThere             // the phone has a newer Ferry
        case noSpace
        case blockedByPhone         // the phone's maker setting blocks installs over USB
        case oldAndroid             // the phone's Android is older than Ferry needs
        case rejected               // the phone's own check refused the app
        case lostPhone              // the cable or USB debugging went away
        case failed(String)
    }

    public static func outcome(exit: Int32, output: String) -> Outcome {
        let o = output
        if o.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") || o.contains("INSTALL_FAILED_SHARED_USER_INCOMPATIBLE") { return .otherKey }
        if o.contains("INSTALL_FAILED_VERSION_DOWNGRADE") { return .newerThere }
        if o.contains("INSTALL_FAILED_INSUFFICIENT_STORAGE") { return .noSpace }
        if o.contains("INSTALL_FAILED_USER_RESTRICTED") { return .blockedByPhone }
        if o.contains("INSTALL_FAILED_OLDER_SDK") || o.contains("INSTALL_FAILED_DEPRECATED_SDK_VERSION") { return .oldAndroid }
        if o.contains("INSTALL_FAILED_VERIFICATION_FAILURE") || o.contains("INSTALL_FAILED_ABORTED") { return .rejected }
        // adb says "adb: device 'SERIAL' not found" (current platform-tools) or "error: device not found" (older ones).
        if o.contains("device not found") || (o.contains("device '") && o.contains("' not found")) || o.contains("device offline")
            || o.contains("no devices/emulators found") { return .lostPhone }
        if exit == 0 && o.contains("Success") { return .installed }
        let last = o.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty } ?? "adb exited with \(exit)"
        return .failed(String(last.prefix(200)))
    }

    /// What to tell the person, in plain words.
    public static func message(_ o: Outcome, phone: String) -> String {
        switch o {
        case .installed: return "Ferry is on \(phone). Open Ferry on the phone to pair it with this Mac. You can turn USB debugging off again now, in the phone's Developer options."
        case .otherKey: return "\(phone) has a Ferry signed with a different key (another build). Remove Ferry from the phone first, then try again."
        case .newerThere: return "\(phone) already has a newer Ferry than this Mac carries. Update Ferry on the Mac first."
        case .noSpace: return "\(phone) is out of storage. Free some space on the phone and try again."
        case .blockedByPhone: return "\(phone) blocked installing over USB. On some phones (Xiaomi, for one) there is an extra “Install via USB” switch in Developer options; turn it on and try again."
        case .oldAndroid: return "\(phone)'s Android is older than Ferry needs (Android 13 or newer)."
        case .rejected: return "\(phone) refused the install, or the question on its screen was declined. Check the phone's screen and try again."
        case .lostPhone: return "The phone went away during the install. Check the cable and that USB debugging is still on, then try again."
        case .failed(let why): return "The install didn't finish: \(why)"
        }
    }

    /// What to tell the person when no phone is ready.
    public static func message(_ p: Pick) -> String? {
        switch p {
        case .none: return "No phone with USB debugging is on the cable. On the phone: Settings → About phone → tap Build number seven times, then Settings → System → Developer options → turn on USB debugging. Then plug it in with a data cable."
        case .needsAllow(let d): return "Unlock \(d.name) and tap Allow on “Allow USB debugging?”, then try again."
        case .offline(let d): return "\(d.name) isn't answering. Unplug it, plug it back in, and try again."
        case .one, .several: return nil
        }
    }
}
