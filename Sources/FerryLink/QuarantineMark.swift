import Foundation
import CoreServices
import LinkCore

/// Marks a file Ferry received (from the phone or a nearby Quick Share sender) as downloaded, so macOS checks it like a
/// browser download: Gatekeeper asks before an app or script in it first runs. Launch Services' own API first (it also
/// records the download event); if that fails, the attribute is written directly.
enum QuarantineMark {
    static func mark(_ url: URL) {
        var u = url
        var rv = URLResourceValues()
        rv.quarantineProperties = [kLSQuarantineAgentNameKey as String: Quarantine.agent,
                                   kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        do { try u.setResourceValues(rv); return }
        catch { linkLog("quarantine: Launch Services refused \(url.lastPathComponent) (\(error)); writing the attribute") }
        let v = Quarantine.value(at: Date(), eventID: UUID().uuidString)
        let r = v.withCString { setxattr(url.path, Quarantine.attribute, $0, strlen($0), 0, 0) }
        if r != 0 { linkLog("quarantine: couldn't mark \(url.lastPathComponent) (errno \(errno))") }
    }
}
