import Foundation

/// The night standby hint (MASTER-PLAN P1.1, 3.25 c): the phone reports a real night cut ("night_cut") once on the next
/// link; the Mac shows it under Needs you until a night without one ("night_ok") or until dismissed.
public struct NightCutNote: Equatable, Codable {
    public let at: Date, minutes: Int, doze: Bool, setting: String

    /// From the phone's message: {"t":"night_cut","at": ms, "min": N, "doze": bool, "setting": text}. nil if malformed.
    public init?(message m: [String: Any]) {
        guard let ms = (m["at"] as? NSNumber)?.doubleValue, ms > 0, let min = (m["min"] as? NSNumber)?.intValue, min >= 10 else { return nil }
        at = Date(timeIntervalSince1970: ms / 1000); minutes = min; doze = m["doze"] as? Bool ?? false
        let s = (m["setting"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        setting = s.isEmpty || s.count > 120 ? "the phone's night battery setting" : s
    }

    /// The Needs-you line, local time.
    public func line(timeZone: TimeZone = .current) -> String {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = timeZone; f.dateFormat = "HH:mm"
        return "Your phone turned off its network at night (from \(f.string(from: at)) for \(minutes) min), so the Mac lost it. On the phone, turn off \(setting)."
    }
}
