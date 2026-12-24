import Foundation

/// Owner 12-15: people should hear when a new Ferry ships. Once a day the Mac asks GitHub for the latest release
/// (api.github.com, no account, nothing about the person sent) and offers it in a notification and the menu.
/// The phone needs nothing: the Mac already updates the phone app it carries. Pure decisions here (harness tests);
/// the request and the notification are in FerryLink/Updater.swift.
public enum UpdateCheck {
    public static let latestURL = URL(string: "https://api.github.com/repos/InsaneCoder-69/ferry/releases/latest")!
    public static let installURL = "https://raw.githubusercontent.com/InsaneCoder-69/ferry/main/install.sh"
    /// Checks at most this often (UserDefaults "updateCheckedAt").
    public static let interval: TimeInterval = 24 * 3600

    public struct Release: Equatable {
        public let version: String     // "2.2.0", without the "v"
        public let page: String        // the release's html_url
        public init(version: String, page: String) { self.version = version; self.page = page }
    }

    /// "v2.1.1" or "2.1.1" -> [2, 1, 1]; nil for anything else (pre-release tags such as "link-preview-1").
    public static func parts(_ tag: String) -> [Int]? {
        var t = Substring(tag.trimmingCharacters(in: .whitespaces))
        if t.hasPrefix("v") || t.hasPrefix("V") { t = t.dropFirst() }
        let p = t.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(p.count) else { return nil }
        var out: [Int] = []
        for s in p {
            guard !s.isEmpty, s.count <= 6, s.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(s) else { return nil }
            out.append(n)
        }
        return out
    }

    /// True only when `tag` is a plain version strictly above `current` (missing parts count as 0).
    public static func isNewer(_ tag: String, than current: String) -> Bool {
        guard let a = parts(tag), let b = parts(current) else { return false }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// GitHub's /releases/latest answer; drafts and pre-releases never count.
    public static func parse(_ data: Data) -> Release? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let tag = o["tag_name"] as? String, let p = parts(tag) else { return nil }
        if o["draft"] as? Bool == true || o["prerelease"] as? Bool == true { return nil }
        let page = (o["html_url"] as? String).flatMap { $0.hasPrefix("https://github.com/InsaneCoder-69/ferry/") ? $0 : nil }
            ?? "https://github.com/InsaneCoder-69/ferry/releases/latest"
        return Release(version: p.map(String.init).joined(separator: "."), page: page)
    }

    /// A check is due when switched on and the last one is a day old (or in the future: the clock moved).
    public static func due(on: Bool, last: Date?, now: Date) -> Bool {
        guard on else { return false }
        guard let last else { return true }
        return now.timeIntervalSince(last) >= interval || last > now.addingTimeInterval(60)
    }

    /// One notification per new version: none again for the version already told about.
    public static func shouldNotify(_ r: Release, current: String, told: String?) -> Bool {
        isNewer(r.version, than: current) && r.version != told
    }

    /// The shell line the Update button runs after Ferry quits: waits for Ferry to be gone (the installer refuses a
    /// running Ferry), downloads the installer to a temp file over TLS 1.2+, and runs it (which checks SHA256SUMS and
    /// the pinned signing certificate before replacing Ferry.app).
    public static func installCommand(log: String) -> String {
        let q = log.replacingOccurrences(of: "'", with: "'\\''")
        return "set -o pipefail; for i in $(seq 1 120); do pgrep -xq Ferry || break; sleep 0.5; done; "
            + "{ t=$(mktemp) && trap 'rm -f \"$t\"' EXIT && curl -fsSL --proto '=https' --tlsv1.2 \(installURL) -o \"$t\" && /bin/bash \"$t\"; } > '\(q)' 2>&1"
    }
}
