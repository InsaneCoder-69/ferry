package io.github.ferry_mtp.ferry;

/** Same vectors as LogRedact.vectors in Sources/LinkCore/LogRedact.swift. */
public class LogRedactTest {
    public static void main(String[] a) {
        String[][] v = {
            {"2026-12-11T17:03:47Z session open (version 151, 0.4.138)", "", "2026-12-11T17:03:47Z session open (version 151, 0.4.138)"},
            {"paired with Pat's MacBook Air over wifi", "Pat's MacBook Air", "paired with <name> over wifi"},
            {"joining \u201CHome Net 5G\u201D (back on Home Net 5G at 17:05)", "Home Net 5G", "joining \u201C<text>\u201D (back on <name> at 17:05)"},
            {"phone at 192.168.1.23:50443, mac fe80::1c2b:3a4d%en0, bssid 12:34:56:78:9a:bc", "", "phone at <ip>:50443, mac <ip6>, bssid <hw>"},
            {"sms from +91 98765 43210 and 9876543210, mail a.b@example.com", "", "sms from <number> and <number>, mail <email>"},
            {"saved /Users/someone/Downloads/x.txt; hotspot AndroidShare_1234 up", "", "saved /Users/<user>/Downloads/x.txt; hotspot <net> up"},
            {"battery: 87%, charge 4123 mAh, current -312 mA; ble rssi -61", "", "battery: 87%, charge 4123 mAh, current -312 mA; ble rssi -61"},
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
