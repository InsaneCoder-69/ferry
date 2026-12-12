import Foundation
import LinkCore

/// The night standby hint (P1.1): the phone's "night_cut" message and the Mac's Needs-you line.
func nightCutTests() {
    test("night cut: the Mac's line from the phone's message") {
        let utc = TimeZone(identifier: "UTC")!
        let at = 1_765_000_000_000.0 + 58 * 60_000   // any instant; checked in UTC
        let m: [String: Any] = ["t": "night_cut", "at": NSNumber(value: at), "min": 105, "doze": true,
                                "setting": "“Sleep standby optimisation” (Battery → More settings)"]
        guard let n = NightCutNote(message: m) else { check(false, "parsed"); return }
        check(n.minutes == 105 && n.doze, "minutes and Doze")
        let f = DateFormatter(); f.timeZone = utc; f.dateFormat = "HH:mm"
        let hhmm = f.string(from: Date(timeIntervalSince1970: at / 1000))
        check(n.line(timeZone: utc) == "Your phone turned off its network at night (from \(hhmm) for 105 min), so the Mac lost it. On the phone, turn off “Sleep standby optimisation” (Battery → More settings).", n.line(timeZone: utc))
        check(NightCutNote(message: ["at": NSNumber(value: at), "min": 9]) == nil, "under 10 min: no line")
        check(NightCutNote(message: ["min": 30]) == nil, "no time: no line")
        let g = NightCutNote(message: ["at": NSNumber(value: at), "min": 12])
        check(g?.line(timeZone: utc).hasSuffix("turn off the phone's night battery setting.") == true, "no setting named: generic words")
        let long = NightCutNote(message: ["at": NSNumber(value: at), "min": 12, "setting": String(repeating: "x", count: 500)])
        check(long?.setting == "the phone's night battery setting", "an odd setting text is not shown")
        let d = try? JSONEncoder().encode(n)
        check(d.flatMap { try? JSONDecoder().decode(NightCutNote.self, from: $0) } == n, "kept across launches")
    }
}
