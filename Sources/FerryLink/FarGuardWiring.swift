import AppKit
import LinkCore

/// P3.4 / P3.5: Phone Screen and files over 20 MB stay on local links; far apart only over a direct path with the
/// opt-in on; never the relay (the decisions are FarGuard's, in LinkCore). What is held here goes by itself once a
/// link allows it: the Phone Screen window starts its stream, and waiting files are sent.
final class FarHold {
    /// Files to the phone held until a link allows them (sent in this order; each file once).
    /// Held sends keep their resume id (12-12: a 200 MB send cut at 30 MB went whole again after the hold, not resumed).
    var files: [(url: URL, rid: String, moves: Int)] = []
    /// The Phone Screen window is open but its stream is held.
    var mirrorHeld = false
}

extension LinkController {
    var bigOverData: Bool { UserDefaults.standard.bool(forKey: FarGuard.defaultsKey) }

    /// The `relay` message, with the opt-in the phone needs for its own big shares.
    func relayMessage() -> [String: Any] {
        // P3.8: "wake" is where pushes come from (the project's relay); an old phone ignores it.
        ["t": "relay", "url": relayBase?.absoluteString ?? "", "wake": wakeBase?.absoluteString ?? "", "bigOverData": bigOverData]
    }

    func farScreen(_ s: Session) -> FarGuard.Decision { FarGuard.screen(kind: s.transportKind, overData: bigOverData) }

    /// openMirror and attach: true when the stream may start on s. Else the window says why and waits; stopIfLive:
    /// the stream was running (or being asked for) on an earlier link, so the phone is told to stop.
    func farMirrorMayStart(_ m: MirrorWindowController, on s: Session?, stopIfLive: Bool) -> Bool {
        guard let s, case .wait(let w) = farScreen(s) else { far.mirrorHeld = false; return true }
        if !far.mirrorHeld {
            linkLog("mirror: held, the phone is far apart (\(s.transportKind)); it starts when a link allows it")
            if stopIfLive { s.send(["t": "mirror_stop"]) }
        }
        far.mirrorHeld = true
        let n = FarGuard.screenNote(w)
        // The setting the words name, one click away; it also lets the direct path be tried (off until then).
        if bigOverData { m.holdNote(n.title, detail: n.detail) }
        else {
            let run: () -> Void = { [weak self] in self?.toggleBigOverData() }
            m.holdNote(n.title, detail: n.detail, action: (title: "Use Mobile Data for Phone Screen", run: run))
        }
        return false
    }

    /// send(file:): true when the file was held (or, for a copied file, not sent); the caller stops there.
    func farHoldFile(_ url: URL, clip: Bool, size: Int64, rid: String, moves: Int) -> Bool {
        guard let s = session, !s.isClosed else { return false }
        let d = FarGuard.file(kind: s.transportKind, overData: bigOverData, bytes: size, clip: clip)
        let w: FarGuard.Why
        switch d {
        case .allow: return false
        case .wait(let x): w = x; if !far.files.contains(where: { $0.url == url }) { far.files.append((url, rid, moves)) }
        case .refuse(let x): w = x
        }
        let n = FarGuard.fileNote(name: url.lastPathComponent, bytes: size, w, clip: clip)
        linkLog("file send: \(clip ? "copied file not sent" : "held until a link allows it") (\(s.transportKind), \(size) bytes)")
        TransferBoard.shared.notice(n.title)
        post(id: "far-\(url.lastPathComponent)", title: n.title, body: n.body)
        return true
    }

    /// After attach and after the opt-in changes: held files go when the link now allows big files.
    func farSendHeld() {
        guard let s = session, !s.isClosed, !far.files.isEmpty,
              FarGuard.why(kind: s.transportKind, overData: bigOverData) == nil else { return }
        let files = far.files; far.files = []
        linkLog("file send: \(files.count) held file(s) go now (\(s.transportKind))")
        // A cut send (moves > 0) asks the phone what arrived and continues from there.
        for f in files where FileManager.default.fileExists(atPath: f.url.path) { send(file: f.url, clip: false, moves: f.moves, rid: f.rid) }
    }

    /// handle("file"): an older phone app (without its own check) offers a file over 20 MB far apart. Refused at the
    /// offer: its chunks are dropped (no `incoming` entry), and `file_bad` stops the phone's send at its next chunk.
    /// A 0.4.147+ phone then tries it whole once more (refused the same way) and waits up to 2 min for another link,
    /// so there is no loop; older phones ignore `file_bad` and their bytes are dropped here. True when refused.
    func farRefuseIncoming(_ m: [String: Any], name: String) -> Bool {
        guard let s = session, !s.isClosed else { return false }
        let size = (m["size"] as? NSNumber)?.int64Value ?? -1
        guard let w = FarGuard.copyWhy(kind: s.transportKind, overData: bigOverData, bytes: size) else { return false }
        let final = (name as NSString).lastPathComponent
        let rid = m["rid"] as? String
        linkLog("file: refused a \(size)-byte file from the phone far apart (\(s.transportKind))" + (rid != nil ? "; told it to stop" : "; its bytes are dropped"))
        if let rid { s.send(["t": "file_bad", "rid": rid]) }
        if photos?.claim(final) == true {
            photos?.refused(name: final, note: FarGuard.photoNote(name: final, bytes: size, w))
        } else {
            let n = FarGuard.incomingNote(name: final, bytes: size, w)
            post(id: "far-in-\(final)", title: n.title, body: n.body)
        }
        return true
    }

    /// The menu's opt-in.
    @objc func toggleBigOverData() {
        UserDefaults.standard.set(!bigOverData, forKey: FarGuard.defaultsKey)
        linkLog("far apart: Phone Screen and big files over a direct path \(bigOverData ? "allowed" : "not allowed")")
        // On: a direct path must be tried at all for this to mean anything (its switch was off by default).
        let directWasOff = bigOverData && !UserDefaults.standard.bool(forKey: "directPath")
        if directWasOff { UserDefaults.standard.set(true, forKey: "directPath"); linkLog("direct: switch on (with the mobile-data setting)") }
        if bigOverData { direct.lastTry = .distantPast; direct.gap = 15 }       // try as soon as the phone says it welcomes it
        if let s = session, !s.isClosed {
            if directWasOff { s.send(["t": "direct_switch", "on": true]) }
            s.send(relayMessage())
            if let m = mirror {
                if far.mirrorHeld, farScreen(s) == .allow {
                    far.mirrorHeld = false
                    linkLog("mirror: the held stream starts (\(s.transportKind))")
                    s.send(MirrorWindowController.startMessage()); s.matchClocks()
                } else if !far.mirrorHeld { _ = farMirrorMayStart(m, on: s, stopIfLive: true) }
                else { far.mirrorHeld = false; _ = farMirrorMayStart(m, on: s, stopIfLive: false) }     // new words (and no button)
            }
            farSendHeld()
        }
        rebuildMenu()
    }

    /// The menu item and, under it, what it costs.
    func farMenuItems() -> [NSMenuItem] {
        let i = NSMenuItem(title: FarGuard.settingName, action: #selector(toggleBigOverData), keyEquivalent: ""); i.target = self
        i.state = bigOverData ? .on : .off
        i.toolTip = "When the phone is far apart and a direct path to it forms, Phone Screen and files over 20 MB may use it. They never go through the relay. Off: they wait until the phone is on the same Wi-Fi or the cable."
        let cost = NSMenuItem(title: FarGuard.costLine(), action: nil, keyEquivalent: "")
        cost.indentationLevel = 1
        return [i, cost]
    }
}
