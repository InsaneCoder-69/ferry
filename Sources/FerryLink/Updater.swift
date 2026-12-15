import AppKit
import LinkCore

/// Owner 12-15: "whenever we ship an update, they should know it". Once a day (on by default, Settings → Check for
/// Updates Automatically) the Mac asks GitHub for the latest release; a newer one is offered once in a notification
/// and stays in the menu. Update quits Ferry and runs the README's installer, which checks the download's signature.
final class Updater {
    private let d = UserDefaults.standard
    var on: Bool {
        get { !d.bool(forKey: "updateCheckOff") }
        set { d.set(!newValue, forKey: "updateCheckOff"); if newValue { tick() } }
    }
    private(set) var available: UpdateCheck.Release?
    /// A newer release to tell the person about (once per version), or nil after a manual check found nothing.
    var onResult: ((UpdateCheck.Release?, _ manual: Bool) -> Void)?
    private var timer: Timer?
    private var busy = false
    let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"

    func start() {
        // A minute after launch (the link comes first), then looked at every 3 h; the request itself is daily.
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.tick() }
        let t = Timer(timeInterval: 3 * 3600, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common); timer = t
    }

    private func tick() {
        let last = d.object(forKey: "updateCheckedAt") as? Date
        if UpdateCheck.due(on: on, last: last, now: Date()) { check(manual: false) }
    }

    func check(manual: Bool) {
        guard !busy else { return }
        busy = true
        var r = URLRequest(url: UpdateCheck.latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        r.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        r.setValue("Ferry/\(current)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: r) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200, let data, let rel = UpdateCheck.parse(data) else {
                    linkLog("update check: no answer (\(err.map { "\(($0 as NSError).code)" } ?? "HTTP \(code)"))")
                    if manual { self.onResult?(nil, true) }
                    return
                }
                self.d.set(Date(), forKey: "updateCheckedAt")
                let newer = UpdateCheck.isNewer(rel.version, than: self.current)
                self.available = newer ? rel : nil
                linkLog("update check: latest \(rel.version), this Mac \(self.current)" + (newer ? ": update available" : ""))
                let told = self.d.string(forKey: "updateToldVersion")
                if manual || UpdateCheck.shouldNotify(rel, current: self.current, told: told) {
                    if newer { self.d.set(rel.version, forKey: "updateToldVersion") }
                    self.onResult?(self.available, manual)
                }
            }
        }.resume()
    }

    /// Runs the installer once Ferry has quit, then quits. The installer opens the new Ferry when it's done.
    func install() {
        let logs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Ferry")
        try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", UpdateCheck.installCommand(log: logs.appendingPathComponent("update.log").path)]
        p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            linkLog("update: installer waiting for Ferry to quit")
            NSApp.terminate(nil)
        } catch {
            linkLog("update: couldn't start the installer (\((error as NSError).code))")
            if let a = available, let u = URL(string: a.page) { NSWorkspace.shared.open(u) }
        }
    }
}
