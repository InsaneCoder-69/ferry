import Foundation

/// The log a person exports for a bug report (P6.7), with personal fields removed. The phone's `LogRedact.java` applies
/// the same rules in the same order; `ferry-harness` and `LogRedactTest.java` check the same vectors.
/// Removed: names this device knows (its own, the paired device's, the user's, Wi-Fi names), anything in quotes,
/// e-mail addresses, hardware (MAC/BSSID) addresses, IPv6 and IPv4 addresses, phone numbers, home folders and the
/// phone's own hotspot names. Kept: times, versions, states and reasons, which is what a bug report needs.
public enum LogRedact {
    static let rules: [(String, String)] = [
        (#"[\w.+-]+@[\w-]+(?:\.[\w-]+)+"#, "<email>"),
        (#"(?<![\w:])(?:[0-9A-Fa-f]{2}[-:]){5}[0-9A-Fa-f]{2}(?![\w:])"#, "<hw>"),
        (#"(?<![\w:])(?:[0-9A-Fa-f]{1,4}:){1,6}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?(?:%\w+)?"#, "<ip6>"),
        (#"(?<![\w:])(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}(?:%\w+)?"#, "<ip6>"),
        (#"(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?![\w.])"#, "<ip>"),
        (#"(?<![\w.:-])\+\d{1,3}[ -]?\d{3,5}[ -]?\d{3,5}(?:[ -]?\d{1,5})?(?![\w.])"#, "<number>"),
        (#"(?<![\w.:-])\d{10,13}(?![\w.])"#, "<number>"),
        (#"“[^”\n]{0,80}”"#, "“<text>”"),
        (#"‘[^’\n]{0,80}’"#, "‘<text>’"),
        (#""[^"\n]{0,80}""#, "\"<text>\""),
        (#"/Users/[^/\s]+"#, "/Users/<user>"),
        (#"(?:AndroidShare|DIRECT)[-_][\w-]+"#, "<net>"),
    ]
    static let compiled: [(NSRegularExpression, String)] = rules.map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// `names`: strings this device knows are personal (device names, the user's name, Wi-Fi names). Matched as
    /// plain text, ignoring case, longest first; names shorter than 3 characters are left alone (too likely a word).
    public static func clean(_ text: String, names: [String] = []) -> String {
        var s = text
        for n in Set(names.map { $0.trimmingCharacters(in: .whitespaces) }).filter({ $0.count >= 3 }).sorted(by: { $0.count > $1.count }) {
            s = s.replacingOccurrences(of: n, with: "<name>", options: .caseInsensitive)
        }
        for (re, with) in compiled {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: NSRegularExpression.escapedTemplate(for: with))
        }
        return s
    }

    /// Shared test vectors: input, names, expected. The phone's test has the same list.
    public static let vectors: [(String, [String], String)] = [
        ("2026-12-11T17:03:47Z session open (version 151, 0.4.138)", [], "2026-12-11T17:03:47Z session open (version 151, 0.4.138)"),
        ("paired with Pat's MacBook Air over wifi", ["Pat's MacBook Air"], "paired with <name> over wifi"),
        ("joining “Home Net 5G” (back on Home Net 5G at 17:05)", ["Home Net 5G"], "joining “<text>” (back on <name> at 17:05)"),
        ("phone at 192.168.1.23:50443, mac fe80::1c2b:3a4d%en0, bssid 12:34:56:78:9a:bc", [],
         "phone at <ip>:50443, mac <ip6>, bssid <hw>"),
        ("sms from +91 98765 43210 and 9876543210, mail a.b@example.com", [], "sms from <number> and <number>, mail <email>"),
        ("saved /Users/someone/Downloads/x.txt; hotspot AndroidShare_1234 up", [], "saved /Users/<user>/Downloads/x.txt; hotspot <net> up"),
        ("battery: 87%, charge 4123 mAh, current -312 mA; ble rssi -61", [], "battery: 87%, charge 4123 mAh, current -312 mA; ble rssi -61"),
    ]
}

/// The last lines `linkLog` wrote, for the export. Bounded; lines are kept as written (redaction happens on export).
public enum LogRing {
    static let lock = NSLock()
    static var lines: [String] = []
    static let keep = 6000
    public static func add(_ line: String) {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
        if lines.count > keep + 500 { lines.removeFirst(lines.count - keep) }
    }
    public static func snapshot() -> String {
        lock.lock(); defer { lock.unlock() }
        return lines.joined()
    }
}
