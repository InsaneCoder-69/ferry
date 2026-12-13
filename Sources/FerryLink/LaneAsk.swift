import AppKit
import LinkCore

/// Before a copy over the cable, the person chooses: fast lane (the phone's file mode, ~40 MB/s; the rest moves to
/// Wi-Fi or pauses) or the cable link (~15 MB/s; everything stays). Owner, 12-13. One question per drop: files sent
/// within 0.4 s of each other share it. The window is not modal, so the link keeps running while it waits.
final class LaneAsk: NSObject {
    private unowned let link: LinkController
    private var urls: [URL] = []
    private var alert: NSAlert?
    init(link: LinkController) { self.link = link }

    /// Test hook answer ("fast" / "slow"), only with the test hooks on.
    static var testAnswer: String? {
        guard UserDefaults.standard.bool(forKey: "linkTestHook") else { return nil }
        return UserDefaults.standard.string(forKey: "laneTestAnswer")
    }

    func ask(_ url: URL) {
        urls.append(url)
        if urls.count > 1 || alert != nil { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.show() }
    }

    private func size(_ u: URL) -> Int64 { (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? NSNumber)?.int64Value ?? 0 }

    private func show() {
        guard !urls.isEmpty else { return }
        link.phoneOnSameWifi { [weak self] same in
            guard let self, !self.urls.isEmpty else { return }
            if let a = LaneAsk.testAnswer {
                linkLog("lane: asked for \(self.urls.count) file(s); test answer \(a)")
                return self.answer(fast: a == "fast", sameWifi: same)
            }
            let total = self.urls.reduce(Int64(0)) { $0 + self.size($1) }
            let q = CableCopy.laneQuestion(size: total, files: self.urls.count, phone: self.link.phoneName, sameWifi: same)
            let a = NSAlert()
            a.messageText = q.title
            a.informativeText = q.text
            let f = a.addButton(withTitle: CableCopy.fastButton), l = a.addButton(withTitle: CableCopy.linkButton)
            f.target = self; f.action = #selector(self.pickedFast); f.tag = same ? 1 : 0
            l.target = self; l.action = #selector(self.pickedLink); l.tag = same ? 1 : 0
            a.layout()
            a.window.level = .floating
            a.window.center()
            self.alert = a
            linkLog("lane: asking: \(self.urls.count) file(s), \(total) bytes, Wi-Fi in common \(same)")
            NSApp.activate(ignoringOtherApps: true)
            a.window.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func pickedFast(_ b: NSButton) { answer(fast: true, sameWifi: b.tag == 1) }
    @objc private func pickedLink(_ b: NSButton) { answer(fast: false, sameWifi: b.tag == 1) }

    private func answer(fast: Bool, sameWifi: Bool) {
        alert?.window.orderOut(nil); alert = nil
        let list = urls; urls = []
        // The cable may have gone while the question was up: then it all goes the normal way.
        guard link.overUsb else {
            linkLog("lane: the cable link ended while asking; \(list.count) file(s) go over \(link.session?.transportKind ?? "the link")")
            return list.forEach { link.send(file: $0, clip: false, lane: false) }
        }
        if !fast {
            linkLog("lane: the person chose the cable link for \(list.count) file(s)")
            return list.forEach { link.send(file: $0, clip: false, lane: false) }
        }
        linkLog("lane: the person chose the fast lane for \(list.count) file(s)" + (sameWifi ? "; the rest moves to Wi-Fi" : "; no Wi-Fi in common, the rest pauses"))
        if !sameWifi, let run = link.fasterLaneRun { return run(list) }
        for u in list where !(link.canUseFastLane && (link.fastLaneSend?(u) ?? false)) {
            linkLog("lane: the fast lane can't take \(u.lastPathComponent) now; it goes over the cable link")
            link.send(file: u, clip: false, lane: false)
        }
    }
}
