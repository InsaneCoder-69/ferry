import Foundation
import LinkCore

/// Received files get a browser-style quarantine mark (plan step 5). Mac-only: the phone never writes this attribute.
func quarantineTests() {
    test("quarantine: value format matches a browser download") {
        let d = Date(timeIntervalSince1970: 1_765_708_800)      // 0x693e9400
        let v = Quarantine.value(at: d)
        check(v == "0081;693e9400;Ferry;", "plain value (got \(v))")
        check(Quarantine.value(at: Date(timeIntervalSince1970: 255)) == "0081;000000ff;Ferry;", "padded to 8 hex digits")
        check(Quarantine.value(at: Date(timeIntervalSince1970: -5)) == "0081;00000000;Ferry;", "before 1970 clamps to 0")
        check(Quarantine.value(agent: "Fer;ry\n", at: Date(timeIntervalSince1970: 1)) == "0081;00000001;Ferry;", "agent can't break the format")
        check(Quarantine.value(at: Date(timeIntervalSince1970: 1), eventID: "AB-12;x") == "0081;00000001;Ferry;AB-12", "event id keeps hex and dashes only")
        let p = Quarantine.parse(v)
        check(p?.flags == 0x81 && p?.agent == "Ferry" && p?.date == d, "round trip")
        check(Quarantine.parse("nonsense") == nil && Quarantine.parse("zz;1;a") == nil, "junk refused")
    }
}
