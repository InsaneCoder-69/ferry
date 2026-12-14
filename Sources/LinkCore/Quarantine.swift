import Foundation

/// The com.apple.quarantine mark Ferry puts on files it receives, so macOS checks them the way it checks a browser's
/// downloads: Gatekeeper asks before an app or script from the phone (or a nearby Quick Share sender) first runs, and
/// Finder shows "downloaded from". Pure formatting, so the harness can check it without a Mac's file system.
public enum Quarantine {
    public static let attribute = "com.apple.quarantine"
    /// The agent name macOS shows as the downloader.
    public static let agent = "Ferry"

    /// The attribute's value: "flags;seconds since 1970 in hex;agent;event id". Flags 0081 is what browsers write for a
    /// download (Gatekeeper checks it on first open). The agent loses any ";" or line break, which would break the format.
    public static func value(agent: String = agent, at date: Date, eventID: String = "") -> String {
        let secs = UInt32(clamping: Int64(max(0, date.timeIntervalSince1970.rounded(.down))))
        let hex = String(secs, radix: 16)
        let padded = String(repeating: "0", count: max(0, 8 - hex.count)) + hex
        let safe = agent.filter { $0 != ";" && !$0.isNewline }
        let ev = eventID.filter { $0.isHexDigit || $0 == "-" }
        return "0081;\(padded);\(safe.isEmpty ? Self.agent : safe);\(ev)"
    }

    /// Parses a value back into (flags, date, agent); nil when it isn't one.
    public static func parse(_ v: String) -> (flags: UInt16, date: Date, agent: String)? {
        let p = v.split(separator: ";", omittingEmptySubsequences: false)
        guard p.count >= 3, let f = UInt16(p[0], radix: 16), let t = UInt32(p[1], radix: 16) else { return nil }
        return (f, Date(timeIntervalSince1970: TimeInterval(t)), String(p[2]))
    }
}
