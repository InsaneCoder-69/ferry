package io.github.ferry_mtp.ferry;

/** Same vectors as LogRedact.vectors in Sources/LinkCore/LogRedact.swift. */
public class LogRedactTest {
    public static void main(String[] a) {
        String[][] v = {
            {"2026-12-11T17:03:47Z session open (version 151, 0.4.138)", "", "2026-12-11T17:03:47Z session open (version 151, 0.4.138)"},
            {"paired with Pat's MacBook Air over wifi", "Pat's MacBook Air", "paired with <name> over wifi"},
            {"joining \u201CHome Net 5G\u201D; back on Home Net 5G (17:05)", "Home Net 5G", "joining \u201C<text>\u201D; back on <net> (17:05)"},
            {"hotspot: Could not find network Sam's GT 5G. hsscan: near match: Sam's GT  ch 6", "", "hotspot: Could not find network <net> "},
            {"privnet: leaving Home Net for the phone's network; back on the Mac's own network 3.1 s after", "", "privnet: leaving <home> for the phone's network; back on the Mac's own network 3.1 s after"},
            {"Sam\u2019s phone paired; sampling on; SAM left", "Sam", "<name>\u2019s phone paired; sampling on; <name> left"},
            {"notification from Chat App (reply: true); removed on phone: 0|com.example.chat|-27|Ab+C/x9=|10417", "", "notification from <app> (reply: true); removed on phone: <notification>"},
            {"live: Chat App started; one-time code found in com.example.chat (6 digits); clip to phone: file Photo 2026-12-08.jpg", "", "live: <app> started; one-time code found in <app> (6 digits); clip to phone: file <file>"},
            {"removed on phone: 0|com.example.chat|1|Zm9v+YmFy/= (device id=431E1492-B709-4A2A-80FC-356F4E1F4707 key=eab01cef", "", "removed on phone: <notification> (device id=<id> key=eab01cef"},
            {"phone at 192.168.1.23:50443, mac fe80::1c2b:3a4d%en0, bssid 12:34:56:78:9a:bc", "", "phone at <ip>:50443, mac <ip6>, bssid <hw>"},
            {"sms from +91 98765 43210 and 9876543210, mail a.b@example.com", "", "sms from <number> and <number>, mail <email>"},
            {"saved /Users/someone/Downloads/x.txt; hotspot AndroidShare_1234 up", "", "saved /Users/<user>/Downloads/x.txt; hotspot <net> up"},
            {"battery: 87%, charge 4123 mAh, current -312 mA; ble rssi -61", "", "battery: 87%, charge 4123 mAh, current -312 mA; ble rssi -61"},
            {"handoff: phone is on shop.example.co.in; handoff: phone is on a page", "", "handoff: phone is on <site>; handoff: phone is on <site> page"},
            {"file saved: Trip Photos.zip (925496 bytes); can't save Budget 2027.xlsx; can't keep clip My Plan.pdf", "", "file saved: <file> (925496 bytes); can't save <file>; can't keep clip <file>"},
            {"file received: Holiday Plan (final).pdf (52311 bytes); file sent: My Notes 2026.txt 0.9 MB in 0.45 s (2.0 MB/s)", "", "file received: <file> (52311 bytes); file sent: <file> 0.9 MB in 0.45 s (2.0 MB/s)"},
            {"file send: the phone couldn't keep Scan 3.png; sending it whole again; file send: resuming big video.mov at 1048576 of 9000000 bytes", "", "file send: the phone couldn't keep <file>; sending it whole again; file send: resuming <file> at 1048576 of 9000000 bytes"},
            {"file DISCARDED: report.docx got 10 of 20 bytes; files: resuming IMG_0042.HEIC", "", "file DISCARDED: <file> got 10 of 20 bytes; files: resuming <file>"},
            {"fs get Download/My Plan.pdf: 2.0 MB in 0.50 s (4.0 MB/s); fs get /sdcard/Download/a b.bin: /storage/emulated/0/sdcard/Download/a b.bin: open failed; fs deleted Download/x y.bin; files: half file kept for a resume: Trip 1.mov (10 of 20 bytes); saved to /storage/emulated/0/DCIM/IMG_1.jpg", "", "fs get <file>: 2.0 MB in 0.50 s (4.0 MB/s); fs get <file>: open failed; fs deleted <file>; files: half file kept for a resume: <file> (10 of 20 bytes); saved to <path>"},
            {"usb seen: 18d1:2d00 a82625a8 [ff/ff]; usb: session=usb serial=a82625a8; usb: serial=-", "", "usb seen: 18d1:2d00 <serial> [ff/ff]; usb: session=usb serial=<serial>; usb: serial=-"},
            {"fs list /Download: Secret.pdf, Resume.docx", "", "fs list <file>: <entries>"},
            {"appstream: opened /DCIM/Camera/IMG_1.jpg; memstats: rss=18.2 MB foot=14.1 MB", "", "appstream: opened <path>; memstats: rss=18.2 MB foot=14.1 MB"},
            {"foldersync: synced /storage/emulated/0/Documents/notes.md -> /Users/alice/Sync/notes.md", "", "foldersync: synced <path> -> /Users/<user>/Sync/notes.md"},
            {"test: Downloads/ferrytest-e2e-2m.bin: not there", "", "test: <path>: not there"},
        };
        int bad = 0;
        for (String[] t : v) {
            String got = LogRedact.clean(t[0], t[1].isEmpty() ? new String[0] : new String[]{t[1]});
            if (!got.equals(t[2])) { bad++; System.out.println("LogRedactTest FAIL: " + t[0] + "\n  got  " + got + "\n  want " + t[2]); }
        }
        if (bad > 0) { System.out.println("LogRedactTest: " + bad + " failed"); System.exit(1); }
        System.out.println("LogRedactTest: " + v.length + " checks passed (matches the Mac's vectors)");
    }
}
