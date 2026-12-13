import Foundation
import FerryCore
import FerryLink
import LinkCore
import MTPKit

/// Big files to the phone over the phone's own file mode (MTP, ~40 MB/s on USB 2.0) instead of the cable link
/// (~15 MB/s). While the copy runs the phone is in file mode, so the link moves to Wi-Fi by itself; when the copy
/// ends, the Mac switches the cable back and the link returns to it. Anything that doesn't line up (phone not on
/// this Mac's Wi-Fi, file mode doesn't come up, the copy fails) falls back to the plain link send.
final class FastLane {
    private let link: LinkController
    private let controller: PhoneController
    private let combined: CombinedProvider
    private var queue: [URL] = []
    private var running = false
    /// Files that skip the lane (their name is already on the phone) and partial copies to remove before resending.
    private var later: [URL] = []
    private var partials: [String] = []
    private var lastNudge = Date.distantPast, lockedSince: Date?
    private var names: [String] = [], retried = false

    /// "a.mkv" → "a (2).mkv", "a (3).mkv"… the first one not in `taken` (lowercased names).
    static func freeName(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name.lowercased()) else { return name }
        let ext = (name as NSString).pathExtension, base = (name as NSString).deletingPathExtension
        for i in 2... { let n = ext.isEmpty ? "\(base) (\(i))" : "\(base) (\(i)).\(ext)"; if !taken.contains(n.lowercased()) { return n } }
        return name
    }

    init(link: LinkController, controller: PhoneController, combined: CombinedProvider) {
        self.link = link; self.controller = controller; self.combined = combined
    }

    /// Set after a try where the phone didn't come up in file mode: every try costs two USB mode changes (each a
    /// chance for a weak cable to drop), so a phone that can't do it isn't asked again until one works.
    private static let failedKey = "fastLaneFailed"
    /// Expires after a day, so one bad try (phone busy, a slow System UI) doesn't switch the lane off for good.
    static var failedBefore: Bool {
        get { (UserDefaults.standard.object(forKey: failedKey) as? Date).map { Date().timeIntervalSince($0) < 86_400 } ?? false }
        set { if newValue { UserDefaults.standard.set(Date(), forKey: failedKey) } else { UserDefaults.standard.removeObject(forKey: failedKey) } }
    }

    /// Main queue. True: the fast lane took the file (it may still hand it to the link later).
    func send(_ url: URL) -> Bool {
        if running { queue.append(url); return true }
        guard !controller.hasActiveTransfers, !Self.failedBefore else { return false }
        running = true; queue = [url]
        link.phoneOnSameWifi { [weak self] ok in
            guard let self else { return }
            if !ok {
                // P1.14 D: no Wi-Fi in common: over the cable link so the rest keeps working; the person may pick the
                // faster lane for this copy (LinkController.offerFasterLane).
                linkLog("fast lane: no Wi-Fi in common; sending over the cable link and offering the faster lane")
                self.link.offerFasterLane(self.queue)
                return self.fallBack()
            }
            let size = self.queue.reduce(Int64(0)) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? NSNumber)?.int64Value ?? 0) }
            self.link.askPhoneForFileMode(size: size)
            self.link.fastLane = true
            if !self.link.phoneTapsFileMode {        // the person has to tap: say so here too, not only on the phone
                self.link.fastLaneAsk = String(format: "On the phone, tap “File transfer” in the USB pop-up: %.1f GB goes 2× faster. Nothing else stops; if you don't, it goes the normal way in 35 s.", Double(size) / 1e9)
            }
            self.waitForFileMode(since: Date())
        }
        return true
    }

    /// True while a file-mode copy runs or waits (LinkController.fileModeCopying).
    var busy: Bool { running }

    /// P1.14 A: the person picked File transfer, so file mode is up already: copy over it, no switching.
    func sendInFileMode(_ url: URL) -> Bool {
        if running { queue.append(url); return true }
        running = true; queue = [url]
        waitForFileMode(since: Date())
        return true
    }

    /// P1.14 D: the person chose the faster lane with no Wi-Fi in common: the phone goes to file mode for these files,
    /// every other feature pauses until the copy ends (the status says so), then the cable link comes back.
    func sendWithoutWifi(_ urls: [URL]) {
        guard !running, !urls.isEmpty else { return }
        running = true; queue = urls
        let size = urls.reduce(Int64(0)) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? NSNumber)?.int64Value ?? 0) }
        link.askPhoneForFileMode(size: size)
        link.fastLane = true
        link.fastLaneAsk = CableCopy.pausedLine + (link.phoneTapsFileMode ? "" : " On the phone, tap “File transfer” in the USB pop-up.")
        waitForFileMode(since: Date())
    }

    private func waitForFileMode(since: Date) {
        // Ready on the USB file-mode phone itself, not the same phone over the link (that copy would go over Wi-Fi).
        if let id = combined.usbPhoneID, controller.phoneID == id, case .ready = controller.state, !controller.storages.isEmpty {
            if link.fastLaneAsk != nil && !link.fastLanePausesAll { link.fastLaneAsk = nil }
            return findDownload()
        }
        // The phone leaves the cable link within a second or two; file mode, when it comes, follows in ~4 s more.
        // Ferry's own tap takes a few seconds; a person reading the hint gets longer.
        // The phone's USB notification can take ~8 s to appear after the link ends; a person reading the hint, longer.
        // The phone is in file mode on the USB, but Phone Files still talks to it over the link (it stays on a route
        // while a copy runs; 12-13 13:38: the next copy waited 35 s and went over Wi-Fi). Move it now, when idle.
        if let id = combined.usbPhoneID, controller.phoneID != id, !controller.hasActiveTransfers,
           Date().timeIntervalSince(lastNudge) > 8 {      // each nudge reopens the file connection: not every 2 s (12-13 14:37)
            lastNudge = Date()
            linkLog("fast lane: the phone's file mode is on the USB; moving Phone Files onto it")
            controller.devicesChanged()
        }
        let auto = link.phoneTapsFileMode, limit: TimeInterval = auto ? 30 : 35
        if Date().timeIntervalSince(since) > limit {
            if auto {
                linkLog("fast lane: the phone didn't come up in file mode within \(Int(limit)) s; not trying again on this phone; sending over the link instead")
                Self.failedBefore = true
            } else {
                linkLog("fast lane: File transfer wasn't tapped; sending over the link instead")
            }
            return finish(fallBack: true)
        }
        // File mode with no storage yet. realme shows it like this for ~4 s after every switch into File transfer
        // (12-13 13:46:15 → 13:46:19); 0.4.197 gave up after 5 s from the start and sent 870 MB at cable-link speed.
        // A phone that is really locked stays so: give up after 15 s of it.
        if case .locked = controller.state {
            if lockedSince == nil { lockedSince = Date(); linkLog("fast lane: file mode is up but shows no storage yet; waiting") }
            if Date().timeIntervalSince(lockedSince!) > 15 {
                lockedSince = nil
                linkLog("fast lane: the phone shows no files over USB for 15 s (locked?); sending over the link instead")
                return finish(fallBack: true)
            }
        } else { lockedSince = nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.waitForFileMode(since: since) }
    }

    private func findDownload() {
        guard let st = controller.storages.first else { return finish(fallBack: true) }
        let root = FolderRef(storage: st.id, handle: MTPSession.root)
        controller.list(root) { [weak self] r in
            guard let self else { return }
            if case .failure(let e) = r { linkLog("fast lane: couldn't list the phone's storage: \(e)") }
            guard case .success(let items) = r,
                  let dl = items.first(where: { $0.isFolder && $0.name.caseInsensitiveCompare("Download") == .orderedSame }) else {
                linkLog("fast lane: no Download folder on the phone; sending over the link instead")
                return self.finish(fallBack: true)
            }
            let folder = FolderRef(storage: st.id, handle: dl.handle)
            self.controller.list(folder) { [weak self] r in
                guard let self else { return }
                guard case .success(let have) = r else {
                    linkLog("fast lane: couldn't read the phone's Download folder (it left file mode?); sending over the link instead")
                    return self.finish(fallBack: true)
                }
                // A name already in Download gets a free one ("name (2).ext"), like the link does: the lane never
                // touches a file that was there before, so a partial it leaves behind is always its own. (12-13: a
                // clash used to send the whole file over the cable link at a third of the speed, silently.)
                var taken = Set(have.map { $0.name.lowercased() })
                self.names = self.queue.map { u in
                    let n = FastLane.freeName(u.lastPathComponent, taken: taken); taken.insert(n.lowercased())
                    if n != u.lastPathComponent { linkLog("fast lane: \(u.lastPathComponent) is already in Download; copying it as \(n)") }
                    return n
                }
                self.copy(into: folder)
            }
        }
    }

    private func copy(into folder: FolderRef) {
        let urls = queue, names = self.names; queue = []; self.names = []
        let t0 = Date()
        let size = urls.reduce(Int64(0)) { $0 + ((try? FileManager.default.attributesOfItem(atPath: $1.path)[.size] as? NSNumber)?.int64Value ?? 0) }
        let items = controller.upload(urls, to: folder, names: names.count == urls.count ? names : nil)
        func poll() {
            // Progress shows through the controller's own transfer bar and island.
            guard items.allSatisfy({ $0.isFinished }) else {
                return DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { poll() }
            }
            let failed = zip(urls, items).filter { if case .done = $0.1.status { return false }; return true }.map { $0.0 }
            let dt = Date().timeIntervalSince(t0)
            // File mode dropped right at the start (the phone fell back to its default mode): ask for it once more
            // rather than sending everything at cable-link speed.
            if !failed.isEmpty, dt < 5, items.allSatisfy({ $0.bytesDone == 0 }), !self.retried {
                self.retried = true
                linkLog("fast lane: file mode dropped as the copy started; asking the phone for it once more")
                for (u, t) in zip(urls, items) where failed.contains(u) { _ = t; self.queue.append(u) }
                self.link.fastLane = true
                self.link.askPhoneForFileMode(size: size)
                return self.waitForFileMode(since: Date())
            }
            linkLog(String(format: "fast lane: %d of %d file(s), %.1f MB in %.1f s (%.1f MB/s)", urls.count - failed.count, urls.count,
                           Double(size) / 1e6, dt, Double(size) / 1e6 / max(dt, 0.001)))
            for (u, t) in zip(urls, items) { if case .done = t.status { linkLog("file sent: \(u.lastPathComponent) over the fast lane") } }
            if failed.isEmpty { Self.failedBefore = false }
            partials = zip(urls, items).filter { f in failed.contains(f.0) }.map { "/Download/" + $0.1.name }
            queue = failed + queue
            finish(fallBack: !queue.isEmpty)
        }
        poll()
    }

    /// Ends the fast lane: the cable goes back to the link; leftovers go over the link.
    private func finish(fallBack: Bool) {
        retried = false
        if link.fastLaneAsk != nil { link.fastLaneAsk = nil }
        link.fastLane = false
        if fallBack || !later.isEmpty { self.fallBack() } else { running = false; queue = [] }
    }

    /// Leftovers go over the link once the cable link is back (it's ~4x Wi-Fi), or after 20 s over whatever is up.
    private func fallBack(since: Date = Date()) {
        if !link.overUsb, Date().timeIntervalSince(since) < 20 {
            return DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.fallBack(since: since) }
        }
        let urls = queue + later; queue = []; later = []; running = false
        let gone = partials; partials = []
        // Remove a failed copy's partial file first, so the resend keeps the file's own name.
        link.deletePhoneFiles(gone) { [weak self] in
            for u in urls { self?.link.sendOverLink(u) }
        }
    }
}
