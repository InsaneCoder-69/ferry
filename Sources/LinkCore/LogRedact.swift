import Foundation

/// The log a person exports for a bug report (P6.7), with personal fields removed. The phone's `LogRedact.java` applies
/// the same rules in the same order; `ferry-harness` and `LogRedactTest.java` check the same vectors.
/// Removed: names this device knows (its own, the paired device's, the user's, Wi-Fi names), anything in quotes,
/// e-mail addresses, hardware (MAC/BSSID) addresses, IPv6 and IPv4 addresses, phone numbers, home folders and the
/// phone's own hotspot names. Kept: times, versions, states and reasons, which is what a bug report needs.
public enum LogRedact {
    static let rules: [(String, String)] = [
        (#"[\w.+-]+@[\w-]+(?:\.[\w-]+)+"#, "<email>"),
        // Android notification keys (user|package|id|tag|uid: the tag can hold a chat or user id) and the app's name.
        (#"-?\d+\|[\w.]+\|-?\d+\|[^|\s]*(?:\|\d+)?"#, "<notification>"),
        (#"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}"#, "<id>"),
        (#"notification from [^(\n]*\("#, "notification from <app> ("),
        (#"live: [^\n]*? (started|ended)"#, "live: <app> $1"),
        (#"(code found in) [\w.]+"#, "$1 <app>"),
        (#"(handoff: phone is on) [^\s;]+"#, "$1 <site>"),
        (#"(clip to phone: file|half-received file left from before:) [^\n]*"#, "$1 <file>"),
        // 12-12 (P6.7 gap): file names in transfer lines, up to the size, "(", " got", " at", ";" or the line end.
        (#"(file sent:|file received:|file saved:|can't save|can't keep clip|file DISCARDED:|file send: the phone couldn't keep|file send: resuming|file send gave up: the link changed 6 times:|file send[^:\n]{0,40}:|file: could not name|file: no half of|file: resuming|file to Mac failed:|file to Mac: gave up on|file to Mac: resuming|file to Mac: can't skip ahead in|file to Mac: the Mac couldn't (?:continue|keep)|files: couldn't resume|files: resuming|partial file kept for a resume:|half file kept for a resume:|clip from phone: file) (?:[^\n]+?)(?= \d+(?:\.\d+)? [KMG]?B in| \(\d| got \d| at \d|; |\n|$)"#, "$1 <file>"),
        // 12-13 (P6.7 check over that day's logs): phone file paths in the Mac's fs lines, and Android storage paths.
        (#"(fs (?:get|put|deleted|delete|list|read|mkdir|rename)) [^\n]+?(?=: [0-9A-Za-z]|; |\n|$)"#, "$1 <file>"),
        (#"(fs list <file>:) [^\n]*"#, "$1 <entries>"),
        (#"(usb seen: [0-9A-Fa-f]{4}:[0-9A-Fa-f]{4} )[^\s\[]+"#, "$1<serial>"),
        (#"(serial=)(?!-)[^\s,;]+"#, "$1<serial>"),
        (#"/(?:storage/emulated/\d+|sdcard)(?:/[^\s:;]+)+"#, "<path>"),
        (#"(?<![\w/])/(?:DCIM|Download|Downloads|Pictures|Movies|Documents|Music|Android/media)(?:/[^\s:;]+)+"#, "<path>"),
        (#"(?<![\w/])(?:Download|Downloads)/[^\s:;]+"#, "<path>"),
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
        // Wi-Fi names the system tools and the join code print without quotes (same lines as the kit's redact.sed).
        (#"(Could not find network|Connected to|Couldn['’]t join|Joined|back on(?! the Mac's own network)|near match:|saved name as code:) [^(\n]*"#, "$1 <net> "),
        (#"leaving [^\n]* for the phone's network"#, "leaving <home> for the phone's network"),
    ]
    static let compiled: [(NSRegularExpression, String)] = rules.map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// `names`: strings this device knows are personal (device names, the user's name, Wi-Fi names). Matched as
    /// whole words, ignoring case, longest first; names shorter than 3 characters are left alone (too likely a word).
    public static func clean(_ text: String, names: [String] = []) -> String {
        var s = text
        for n in Set(names.map { $0.trimmingCharacters(in: .whitespaces) }).filter({ $0.count >= 3 }).sorted(by: { $0.count > $1.count }) {
            let re = try! NSRegularExpression(pattern: #"(?<!\w)"# + NSRegularExpression.escapedPattern(for: n) + #"(?!\w)"#, options: .caseInsensitive)
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "<name>")
        }
        for (re, with) in compiled {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: with)
        }
        return s
    }

    /// Shared test vectors: input, names, expected. The phone's test has the same list.
    public static let vectors: [(String, [String], String)] = [
        ("2026-12-11T17:03:47Z session open (version 151, 0.4.138)", [], "2026-12-11T17:03:47Z session open (version 151, 0.4.138)"),
        ("paired with Pat's MacBook Air over wifi", ["Pat's MacBook Air"], "paired with <name> over wifi"),
        ("joining “Home Net 5G”; back on Home Net 5G (17:05)", ["Home Net 5G"], "joining “<text>”; back on <net> (17:05)"),
        ("hotspot: Could not find network Sam's GT 5G. hsscan: near match: Sam's GT  ch 6", [], "hotspot: Could not find network <net> "),
        ("privnet: leaving Home Net for the phone's network; back on the Mac's own network 3.1 s after",
         [], "privnet: leaving <home> for the phone's network; back on the Mac's own network 3.1 s after"),
        ("Sam’s phone paired; sampling on; SAM left", ["Sam"], "<name>’s phone paired; sampling on; <name> left"),
        ("notification from Chat App (reply: true); removed on phone: 0|com.example.chat|-27|Ab+C/x9=|10417", [],
         "notification from <app> (reply: true); removed on phone: <notification>"),
        ("live: Chat App started; one-time code found in com.example.chat (6 digits); clip to phone: file Photo 2026-12-08.jpg", [],
         "live: <app> started; one-time code found in <app> (6 digits); clip to phone: file <file>"),
        ("removed on phone: 0|com.example.chat|1|Zm9v+YmFy/= (device id=431E1492-B709-4A2A-80FC-356F4E1F4707 key=eab01cef", [],
         "removed on phone: <notification> (device id=<id> key=eab01cef"),
        ("phone at 192.168.1.23:50443, mac fe80::1c2b:3a4d%en0, bssid 12:34:56:78:9a:bc", [],
         "phone at <ip>:50443, mac <ip6>, bssid <hw>"),
        ("sms from +91 98765 43210 and 9876543210, mail a.b@example.com", [], "sms from <number> and <number>, mail <email>"),
        ("saved /Users/someone/Downloads/x.txt; hotspot AndroidShare_1234 up", [], "saved /Users/<user>/Downloads/x.txt; hotspot <net> up"),
        ("battery: 87%, charge 4123 mAh, current -312 mA; ble rssi -61", [], "battery: 87%, charge 4123 mAh, current -312 mA; ble rssi -61"),
        ("handoff: phone is on shop.example.co.in; handoff: phone is on a page", [], "handoff: phone is on <site>; handoff: phone is on <site> page"),
        ("file saved: Trip Photos.zip (925496 bytes); can't save Budget 2027.xlsx; can't keep clip My Plan.pdf", [], "file saved: <file> (925496 bytes); can't save <file>; can't keep clip <file>"),
        ("file received: Holiday Plan (final).pdf (52311 bytes); file sent: My Notes 2026.txt 0.9 MB in 0.45 s (2.0 MB/s)", [], "file received: <file> (52311 bytes); file sent: <file> 0.9 MB in 0.45 s (2.0 MB/s)"),
        ("file send: the phone couldn't keep Scan 3.png; sending it whole again; file send: resuming big video.mov at 1048576 of 9000000 bytes", [], "file send: the phone couldn't keep <file>; sending it whole again; file send: resuming <file> at 1048576 of 9000000 bytes"),
        ("file DISCARDED: report.docx got 10 of 20 bytes; files: resuming IMG_0042.HEIC", [], "file DISCARDED: <file> got 10 of 20 bytes; files: resuming <file>"),
        ("fs get Download/My Plan.pdf: 2.0 MB in 0.50 s (4.0 MB/s); fs get /sdcard/Download/a b.bin: /storage/emulated/0/sdcard/Download/a b.bin: open failed; fs deleted Download/x y.bin; files: half file kept for a resume: Trip 1.mov (10 of 20 bytes); saved to /storage/emulated/0/DCIM/IMG_1.jpg", [], "fs get <file>: 2.0 MB in 0.50 s (4.0 MB/s); fs get <file>: open failed; fs deleted <file>; files: half file kept for a resume: <file> (10 of 20 bytes); saved to <path>"),
        ("usb seen: 18d1:2d00 a82625a8 [ff/ff]; usb: session=usb serial=a82625a8; usb: serial=-", [], "usb seen: 18d1:2d00 <serial> [ff/ff]; usb: session=usb serial=<serial>; usb: serial=-"),
        ("fs list /Download: Secret.pdf, Resume.docx", [], "fs list <file>: <entries>"),
        ("appstream: opened /DCIM/Camera/IMG_1.jpg; memstats: rss=18.2 MB foot=14.1 MB", [], "appstream: opened <path>; memstats: rss=18.2 MB foot=14.1 MB"),
        ("foldersync: synced /storage/emulated/0/Documents/notes.md -> /Users/alice/Sync/notes.md", [], "foldersync: synced <path> -> /Users/<user>/Sync/notes.md"),
        ("test: Downloads/ferrytest-e2e-2m.bin: not there", [], "test: <path>: not there"),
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
