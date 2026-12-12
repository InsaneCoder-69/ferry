import Foundation
import LinkCore

/// CMF 12-12: Phone Screen froze twice for 3.7 s ("waits for the Mac"), and the log could not say why. A background
/// thread pings the main thread every 0.5 s; a ping answered more than 1 s late is logged. In a test launch
/// (FERRY_QUIET) a stall also saves `sample` of this process (at most every 10 min) next to the log, naming the culprit.
enum StallWatch {
    private static var started = false
    static func start() {
        guard !started else { return }
        started = true
        let t = Thread {
            var lastSample = Date.distantPast
            while true {
                let sent = ProcessInfo.processInfo.systemUptime      // stops while the Mac sleeps: a sleep is not a stall
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                if answered.wait(timeout: .now() + 1.0) == .timedOut {
                    // Still stuck: catch it in the act once, then wait for the answer to time the stall.
                    if ProcessInfo.processInfo.environment["FERRY_QUIET"] != nil, Date().timeIntervalSince(lastSample) > 600 {
                        lastSample = Date()
                        let out = FileManager.default.homeDirectoryForCurrentUser
                            .appendingPathComponent("Ferry-backups/reports/stall-\(Int(Date().timeIntervalSince1970)).txt").path
                        let p = Process()
                        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                        p.arguments = ["\(ProcessInfo.processInfo.processIdentifier)", "1", "-file", out]
                        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
                        try? p.run()
                        linkLog("stall: main thread busy over 1 s; sampling to \((out as NSString).lastPathComponent)")
                    }
                    answered.wait()
                    linkLog(String(format: "stall: the main thread was blocked %.1f s", ProcessInfo.processInfo.systemUptime - sent))
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
        t.name = "ferry.stallwatch"; t.qualityOfService = .utility
        t.start()
    }
}
