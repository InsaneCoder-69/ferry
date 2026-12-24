import AppKit
import CoreAudio
import LinkCore
import UserNotifications

/// Reserved real-time Continuity v2 binary chunk IDs (`0x6F00_0000..<0x7000_0000`).
/// File transfers use `1..<0x6F00_0000`; Phone Files (`FsClient`/`FsServer`) use `0x7000_0000+`.
enum V2ChunkID {
    static let rangeStart: UInt32 = 0x6F00_0000
    static let audioPacket: UInt32 = 0x6F00_0001
    static let appVideoSlot0: UInt32 = 0x6F00_0010
    static let appVideoSlot1: UInt32 = 0x6F00_0011
    static let sidecarVideo: UInt32 = 0x6F00_0020
}

/// Strictly lazy container for Continuity v2 runtime state on `LinkController`.
/// Allocates zero windows, engines, caches, or buffers until a user opens or enables each feature.
final class ContinuityV2State {
    var deviceRoles = DeviceRoles.Registry()
    var appRegistry = AppStream.WindowRegistry()
    var appSlotToPkg: [UInt32: String] = [:]
    var appLauncher: AppLauncherWindowController?
    var appWindows: [String: AppMirrorWindowController] = [:]
    var quickSearch: QuickSearchWindowController?
    var audioBridge: AudioBridgeMac?
    var sidecar: SidecarDisplay?
    var folderSync: FolderSyncRunner?
    var callMediaPause = CallMediaPause(enabled: UserDefaults.standard.bool(forKey: "callAutoPause"))
    var notifRules: NotifRules = ContinuityV2State.loadNotifRules()

    private static let notifRulesKey = "notifRulesJSON"

    private static func loadNotifRules() -> NotifRules {
        guard let data = UserDefaults.standard.data(forKey: notifRulesKey),
              let decoded = try? JSONDecoder().decode(NotifRules.self, from: data) else {
            return NotifRules()
        }
        return decoded
    }

    func saveNotifRules() {
        if let data = try? JSONEncoder().encode(notifRules) {
            UserDefaults.standard.set(data, forKey: Self.notifRulesKey)
        }
    }
}

extension LinkController {
    var callAutoPauseEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: "callAutoPause") }
        set {
            UserDefaults.standard.set(newValue, forKey: "callAutoPause")
            v2.callMediaPause.setEnabled(newValue)
        }
    }

    /// Detects active audio output using public CoreAudio (`kAudioDevicePropertyDeviceIsRunningSomewhere`).
    /// Never uses private MediaRemote APIs.
    func macAudioOutputRunning() -> Bool {
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devId = AudioObjectID(kAudioObjectUnknown)
        var devSize = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &devSize, &devId) == noErr,
              devId != kAudioObjectUnknown else { return false }
        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var runSize = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(devId, &runAddr, 0, nil, &runSize, &running) == noErr else { return false }
        return running != 0
    }

    func applyCallMediaPause(state: String) {
        let mapped: CallMediaPause.CallState
        switch state {
        case "ringing": mapped = .ringing
        case "offhook": mapped = .offhook
        default: mapped = .idle
        }
        let action = v2.callMediaPause.onCallState(mapped, macMediaPlaying: macAudioOutputRunning())
        guard action != .none else { return }
        if macSide.sendMediaPlayPause() {
            linkLog("call media pause: \(action == .pauseMacMedia ? "paused" : "resumed") Mac playback")
        }
    }

    func registerV2Peer(_ s: Session) {
        let id = s.peerId.isEmpty ? s.peerName : s.peerId
        let lower = s.peerName.lowercased()
        let form: DeviceRoles.FormFactor = (lower.contains("tab") || lower.contains("pad")) ? .tablet : .phone
        v2.deviceRoles.connect(.init(id: id, name: s.peerName, formFactor: form,
                                     transportKind: s.transportKind, connectedAt: Date().timeIntervalSince1970))
    }

    func tearDownV2OnDisconnect(peerId: String) {
        if !peerId.isEmpty { v2.deviceRoles.disconnect(id: peerId) }
        v2.audioBridge?.stop()
        v2.audioBridge = nil
        v2.sidecar?.stop()
        v2.callMediaPause.reset()
        let wins = Array(v2.appWindows.values)
        v2.appWindows.removeAll(keepingCapacity: false)
        v2.appSlotToPkg.removeAll(keepingCapacity: false)
        v2.appRegistry.closeAll()
        for w in wins { w.window?.close() }
        v2.appLauncher?.window?.close()
        v2.appLauncher = nil
    }

    /// Routes reserved Continuity v2 binary chunks (`0x6F00_0000..<0x7000_0000`) off the file-transfer path.
    func handleV2Chunk(_ id: UInt32, _ data: Data) {
        if id == V2ChunkID.audioPacket {
            v2.audioBridge?.receivePacket(data)
            return
        }
        if id == V2ChunkID.appVideoSlot0 || id == V2ChunkID.appVideoSlot1 {
            guard data.count > 1 else { return }
            let flags = data[data.startIndex]
            let payload = Data(data[(data.startIndex + 1)...])
            DispatchQueue.main.async { [weak self] in
                guard let self, let pkg = self.v2.appSlotToPkg[id], let win = self.v2.appWindows[pkg] else { return }
                win.video(flags: flags, data: payload)
            }
        }
    }

    /// Handles Continuity v2 JSON messages. Returns `true` if handled.
    @discardableResult
    func handleV2Message(_ m: [String: Any]) -> Bool {
        switch m["t"] as? String {
        case "app_list":
            linkLog("v2: app_list received count=\((m["items"] as? [[String: Any]])?.count ?? 0)")
            v2.appLauncher?.gotList(m)
            return true
        case "app_icon":
            v2.appLauncher?.gotIcon(m)
            return true
        case "app_state":
            guard let pkg = m["pkg"] as? String else { return true }
            let state = m["state"] as? String ?? ""
            let slot = (m["slot"] as? NSNumber)?.intValue ?? -1
            linkLog("v2: app_state state=\(state) slot=\(slot) reason=\(m["reason"] as? String ?? "")")
            if state == "live" {
                let disp = (m["displayId"] as? NSNumber)?.intValue ?? -1
                let w = (m["w"] as? NSNumber)?.intValue ?? 0
                let h = (m["h"] as? NSNumber)?.intValue ?? 0
                v2.appRegistry.markLive(pkg, displayId: disp, width: w, height: h)
                if slot == 0 { v2.appSlotToPkg[V2ChunkID.appVideoSlot0] = pkg }
                else if slot == 1 { v2.appSlotToPkg[V2ChunkID.appVideoSlot1] = pkg }
            } else if state == "fallback" {
                v2.appRegistry.markFallback(pkg, reason: m["reason"] as? String ?? "os_blocked")
            } else if state == "closed" {
                v2.appRegistry.close(pkg)
                v2.appSlotToPkg = v2.appSlotToPkg.filter { $0.value != pkg }
            }
            v2.appWindows[pkg]?.handleState(m)
            return true
        case "audio_state":
            let st = m["state"] as? String ?? ""
            if st == "error" || st == "stopped" {
                v2.audioBridge?.stop()
                v2.audioBridge = nil
                let why = m["reason"] as? String ?? ""
                if st == "error" {
                    let msg: String
                    if why == "mic_permission" {
                        msg = "Allow Microphone access in Ferry on the phone to use Wireless Phone Mic."
                    } else if why == "needs_media_projection" {
                        msg = "Phone audio capture requires an interactive MediaProjection screen-share prompt on the phone. Start Phone Screen or enable Wireless Phone Mic instead."
                    } else {
                        msg = "Phone audio could not start (\(why.isEmpty ? "cancelled" : why))."
                    }
                    let c = UNMutableNotificationContent()
                    c.title = "Audio Bridge"
                    c.body = msg
                    center.add(UNNotificationRequest(identifier: "audio_v2", content: c, trigger: nil))
                }
            }
            return true
        case "sketch_result":
            guard let b64 = m["data"] as? String,
                  let data = Data(base64Encoded: b64),
                  data.count <= 2 * 1024 * 1024,
                  let img = NSImage(data: data) else { return true }
            let pb = NSPasteboard.general
            pb.clearContents()
            pb.writeObjects([img])
            lastChange = pb.changeCount
            let c = UNMutableNotificationContent()
            c.title = "Annotated Sketch Ready"
            c.body = "Copied back from \(phoneName). Press ⌘V to paste it anywhere."
            center.add(UNNotificationRequest(identifier: "sketch_v2", content: c, trigger: nil))
            linkLog("sketch: received annotated image (\(data.count) bytes)")
            return true
        case "sidecar_input":
            v2.sidecar?.handleInput(m)
            return true
        case "sidecar_state":
            if (m["state"] as? String) == "closed" {
                v2.sidecar?.stop()
                v2.sidecar = nil
            }
            return true
        default:
            return false
        }
    }

    /// Writes a bounded notification image preview (≤ 48 KB JPEG) into a pruned temp dir for UNNotificationAttachment.
    func notifImageAttachment(key: String, base64: String) -> UNNotificationAttachment? {
        guard let data = Data(base64Encoded: base64), !data.isEmpty, data.count <= 64 * 1024 else { return nil }
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).appendingPathComponent("ferry-notif-img", isDirectory: true)
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        // Prune oldest temp previews so disk stays bounded (≤ 20 files).
        if let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]), files.count >= 20 {
            let sorted = files.sorted {
                let d0 = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let d1 = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return d0 < d1
            }
            for f in sorted.prefix(files.count - 15) { try? fm.removeItem(at: f) }
        }
        let safe = String(UInt64(bitPattern: Int64(key.hashValue)), radix: 16) + ".jpg"
        let url = dir.appendingPathComponent(safe)
        do {
            try data.write(to: url, options: .atomic)
            return try UNNotificationAttachment(identifier: "img-\(safe)", url: url, options: [UNNotificationAttachmentOptionsTypeHintKey: "public.jpeg"])
        } catch {
            try? fm.removeItem(at: url)
            return nil
        }
    }

    // MARK: - Submenu & Actions

    func continuitySubmenu(on: Bool) -> NSMenuItem {
        let root = NSMenuItem(title: "Continuity", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let apps = NSMenuItem(title: "Android Apps…", action: on ? #selector(openAppLauncher) : nil, keyEquivalent: "")
        apps.target = self; sub.addItem(apps)
        let qs = NSMenuItem(title: "Quick Search…", action: #selector(openQuickSearch), keyEquivalent: "")
        qs.target = self; sub.addItem(qs)
        let sk = NSMenuItem(title: "Annotate Screenshot on Phone…", action: on ? #selector(openSketchOnPhone) : nil, keyEquivalent: "")
        sk.target = self; sub.addItem(sk)
        let qr = NSMenuItem(title: "Guest Wi-Fi QR Code…", action: #selector(showGuestWifiQR), keyEquivalent: "")
        qr.target = self; sub.addItem(qr)
        sub.addItem(.separator())
        let sinkOn = v2.audioBridge?.running == true
        let pa = NSMenuItem(title: sinkOn ? "Stop Phone Audio Bridge" : "Stream Phone Audio to Mac…",
                            action: on ? #selector(togglePhoneAudioSink) : nil, keyEquivalent: "")
        pa.target = self; pa.state = sinkOn ? .on : .off; sub.addItem(pa)
        let mic = NSMenuItem(title: "Stream Phone Mic to Mac…", action: on ? #selector(startPhoneMic) : nil, keyEquivalent: "")
        mic.target = self; sub.addItem(mic)
        let cap = NSMenuItem(title: "Pause Mac Media on Call", action: #selector(toggleCallAutoPause), keyEquivalent: "")
        cap.target = self; cap.state = callAutoPauseEnabled ? .on : .off
        cap.toolTip = "Uses CoreAudio output state + Accessibility play/pause key; only resumes if Ferry paused playback."
        sub.addItem(cap)
        let sc = NSMenuItem(title: (v2.sidecar?.status != nil && v2.sidecar?.status != .off) ? "Stop Tablet Sidecar" : "Start Tablet Sidecar (Opt-in)",
                            action: on ? #selector(toggleSidecar) : nil, keyEquivalent: "")
        sc.target = self
        sc.state = { if case .active = v2.sidecar?.status { return .on }; return .off }()
        sc.toolTip = "Uses private CGVirtualDisplay + ScreenCaptureKit H.264 to extend this Mac to a paired Android tablet."
        sub.addItem(sc)
        let fsc = NSMenuItem(title: "Sync Folder Now…", action: on ? #selector(runFolderSync) : nil, keyEquivalent: "")
        fsc.target = self; sub.addItem(fsc)
        let fpick = NSMenuItem(title: "Choose Sync Folder…", action: #selector(chooseFolderSync), keyEquivalent: "")
        fpick.target = self; sub.addItem(fpick)
        let nr = NSMenuItem(title: "Notification Rules", action: nil, keyEquivalent: "")
        let nrMenu = NSMenu()
        let ao = NSMenuItem(title: "Allowlist Mode Only", action: #selector(toggleNotifAllowlist), keyEquivalent: "")
        ao.target = self; ao.state = v2.notifRules.allowlistOnly ? .on : .off; nrMenu.addItem(ao)
        let clrNr = NSMenuItem(title: "Clear \(v2.notifRules.rules.count) Rules", action: v2.notifRules.rules.isEmpty ? nil : #selector(clearNotifRules), keyEquivalent: "")
        clrNr.target = self; nrMenu.addItem(clrNr)
        nr.submenu = nrMenu; sub.addItem(nr)
        if v2.deviceRoles.count > 0 {
            let dr = NSMenuItem(title: "Active Roles: \(v2.deviceRoles.all.map { "\($0.name) (\($0.formFactor.rawValue))" }.joined(separator: ", "))",
                                action: nil, keyEquivalent: "")
            dr.isEnabled = false; sub.addItem(dr)
        }
        sub.addItem(.separator())
        let mm = NSMenuItem(title: MemSnapshot.current().summary, action: nil, keyEquivalent: "")
        mm.isEnabled = false; sub.addItem(mm)
        root.submenu = sub
        return root
    }

    @objc func openAppLauncher() {
        if let existing = v2.appLauncher { existing.showWindow(nil); NSApp.activate(ignoringOtherApps: true); return }
        let ctrl = AppLauncherWindowController(
            phoneName: phoneName,
            send: { [weak self] msg in self?.session?.send(msg) },
            onLaunch: { [weak self] entry in self?.openAppWindow(entry) },
            onClosed: { [weak self] in self?.v2.appLauncher = nil }
        )
        v2.appLauncher = ctrl
        ctrl.showWindow(nil)
        ctrl.load()
        NSApp.activate(ignoringOtherApps: true)
    }

    func openAppWindow(_ entry: AppStream.Entry) {
        if let existing = v2.appWindows[entry.package] {
            existing.showWindow(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        guard v2.appRegistry.requestOpen(entry.package) else {
            let a = NSAlert()
            a.messageText = "Maximum App Windows Open"
            a.informativeText = "Close one of the \(AppStream.maxConcurrentWindows) open Android app windows before opening another (keeps RAM usage low)."
            a.runModal()
            return
        }
        let win = AppMirrorWindowController(
            entry: entry,
            send: { [weak self] msg in self?.session?.send(msg) },
            onFallbackMirror: { [weak self] in self?.openMirror() },
            onClosed: { [weak self] pkg in
                guard let self else { return }
                self.v2.appWindows.removeValue(forKey: pkg)
                self.v2.appSlotToPkg = self.v2.appSlotToPkg.filter { $0.value != pkg }
                self.v2.appRegistry.close(pkg)
            }
        )
        v2.appWindows[entry.package] = win
        win.showWindow(nil)
        win.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openQuickSearch() {
        if let existing = v2.quickSearch { existing.showWindow(nil); NSApp.activate(ignoringOtherApps: true); return }
        let ctrl = QuickSearchWindowController(
            queryProvider: { [weak self] q in
                guard let self else { return [] }
                let needle = q.lowercased()
                var out: [QuickSearchWindowController.Result] = []
                for e in self.clipHistory.entries where needle.isEmpty || e.text.lowercased().contains(needle) {
                    out.append(.init(kind: "Clipboard", title: e.preview, detail: e.fromPhone ? "From phone" : "From Mac") {
                        let pb = NSPasteboard.general
                        pb.clearContents(); pb.setString(e.text, forType: .string)
                        self.lastChange = pb.changeCount
                    })
                }
                let actions: [(String, String, () -> Void)] = [
                    ("Show Phone Screen", "Mirror phone display", { self.openMirror() }),
                    ("Android Apps…", "Open floating app windows", { self.openAppLauncher() }),
                    ("Messages…", "Read & reply to SMS/MMS", { self.openMessages() }),
                    ("Recent Photos…", "Browse & drag recent photos", { self.openRecentPhotos() }),
                    ("Phone Files…", "Browse files over link/USB", { self.openFiles() }),
                    ("Ring Phone", "Play alarm on phone", { self.ring() }),
                    ("Annotate Screenshot…", "Mark up on phone & paste back", { self.openSketchOnPhone() }),
                ]
                for (t, d, fn) in actions where needle.isEmpty || t.lowercased().contains(needle) || d.lowercased().contains(needle) {
                    out.append(.init(kind: "Action", title: t, detail: d, action: fn))
                }
                return out
            },
            onClosed: { [weak self] in self?.v2.quickSearch = nil }
        )
        v2.quickSearch = ctrl
        ctrl.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openSketchOnPhone() {
        guard let s = session else { return }
        // Use clipboard image if present; otherwise open a blank canvas on the phone.
        var b64 = ""
        if let img = NSImage(pasteboard: .general),
           let tiff = img.tiffRepresentation,
           let rep = NSBitmapImageRep(data: tiff),
           let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]),
           jpeg.count <= 900 * 1024 {
            b64 = jpeg.base64EncodedString()
        }
        s.send(["t": "sketch_open", "mime": "image/jpeg", "data": b64])
        linkLog("sketch: requested on phone (base=\(b64.count) b64 chars)")
    }

    @objc func showGuestWifiQR() {
        let a = NSAlert()
        a.messageText = "Guest Wi-Fi QR Code"
        a.informativeText = "Enter network details to generate a local scannable Wi-Fi QR code (nothing leaves this Mac)."
        let stack = NSStackView()
        stack.orientation = .vertical; stack.spacing = 6
        let ssid = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24)); ssid.placeholderString = "Wi-Fi name (SSID)"
        let pass = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24)); pass.placeholderString = "Password (blank for open)"
        stack.addArrangedSubview(ssid); stack.addArrangedSubview(pass)
        a.accessoryView = stack
        a.addButton(withTitle: "Show QR"); a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let name = ssid.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, let img = WifiShare.qrImage(ssid: name, password: pass.stringValue, size: 240) else { return }
        let qa = NSAlert()
        qa.messageText = name
        qa.informativeText = "Scan with any Android or iPhone Camera to join."
        let iv = NSImageView(frame: NSRect(x: 0, y: 0, width: 220, height: 220))
        iv.image = img; iv.imageScaling = .scaleProportionallyUpOrDown
        qa.accessoryView = iv
        qa.addButton(withTitle: "Done")
        qa.runModal()
    }

    @objc func togglePhoneAudioSink() {
        guard let s = session else { return }
        if v2.audioBridge?.running == true {
            s.send(["t": "audio_stop"])
            v2.audioBridge?.stop()
            v2.audioBridge = nil
            rebuildMenu()
            return
        }
        let ab = v2.audioBridge ?? AudioBridgeMac()
        v2.audioBridge = ab
        ab.start(sampleRate: 16000)
        s.send(["t": "audio_start", "mode": "playback", "sr": 16000])
        rebuildMenu()
    }

    @objc func startPhoneMic() {
        guard let s = session else { return }
        let ab = v2.audioBridge ?? AudioBridgeMac()
        v2.audioBridge = ab
        ab.start(sampleRate: 16000)
        s.send(["t": "audio_start", "mode": "mic", "sr": 16000])
        let loop = AudioBridgeMac.detectLoopbackDevice()
        let c = UNMutableNotificationContent()
        c.title = "Wireless Phone Mic"
        c.body = loop.map { "Audio arriving on Mac (loopback detected: \($0))." }
            ?? "Audio arriving on Mac speakers. Install free BlackHole to route it into Zoom/Meet."
        center.add(UNNotificationRequest(identifier: "audio_v2", content: c, trigger: nil))
        rebuildMenu()
    }

    @objc func toggleCallAutoPause() {
        callAutoPauseEnabled.toggle()
        linkLog("call media pause: \(callAutoPauseEnabled ? "on" : "off")")
        rebuildMenu()
    }

    @objc func toggleSidecar() {
        guard let s = session else { return }
        if case .active = v2.sidecar?.status {
            v2.sidecar?.stop { [weak s] msg in s?.send(msg) }
            v2.sidecar = nil
            rebuildMenu()
            return
        }
        SidecarDisplay.enabledByUser = true
        let sc = v2.sidecar ?? SidecarDisplay()
        v2.sidecar = sc
        let st = sc.start(width: 1280, height: 800,
                          send: { [weak s] msg in s?.send(msg) },
                          sendFrame: { [weak s] flags, data in
                              var pkt = Data(capacity: 1 + data.count)
                              pkt.append(flags); pkt.append(data)
                              s?.sendChunk(V2ChunkID.sidecarVideo, pkt) {}
                          })
        if case .unavailable(let reason) = st {
            v2.sidecar = nil
            let a = NSAlert()
            a.messageText = "Android Tablet Sidecar"
            a.informativeText = reason
            a.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            a.runModal()
        }
        rebuildMenu()
    }

    @objc func chooseFolderSync() {
        let runner = v2.folderSync ?? FolderSyncRunner()
        v2.folderSync = runner
        if let u = runner.chooseFolder() {
            hub.note("Sync folder set: \(u.lastPathComponent)")
        }
    }

    @objc func runFolderSync() {
        guard let s = session else { return }
        let runner = v2.folderSync ?? FolderSyncRunner()
        v2.folderSync = runner
        if FolderSyncRunner.localFolderURL == nil && runner.chooseFolder() == nil { return }
        runner.syncNow(fs: fs, transportKind: s.transportKind) { [weak self] msg in
            self?.hub.note(msg)
            linkLog("foldersync: \(msg)")
        }
    }

    @objc func toggleNotifAllowlist() {
        v2.notifRules.allowlistOnly.toggle()
        v2.saveNotifRules()
        rebuildMenu()
    }

    @objc func clearNotifRules() {
        v2.notifRules = NotifRules()
        v2.saveNotifRules()
        rebuildMenu()
    }

    /// Diagnostic test hooks (active only when `linkTestHook` is enabled, same as all other LinkController hooks).
    func handleV2Hook(_ cmd: String) {
        if cmd == "closemirror" {
            mirror?.close()
            linkLog("v2: closed mirror")
        } else if cmd == "applist" {
            session?.send(["t": "app_list"])
            linkLog("v2: requested app_list")
        } else if cmd.hasPrefix("appopen:") {
            let pkg = String(cmd.dropFirst(8))
            openAppWindow(.init(package: pkg, label: pkg))
            linkLog("v2: opened app window request")
        } else if cmd == "appclose" {
            let wins = Array(v2.appWindows.values)
            for w in wins { w.window?.close() }
            linkLog("v2: closed \(wins.count) app windows")
        } else if cmd == "sketch" {
            session?.send(["t": "sketch_open", "mime": "image/jpeg", "data": ""])
            linkLog("v2: requested blank sketch")
        } else if cmd == "sidecarprobe" {
            linkLog("v2: sidecar CGVirtualDisplay available=\(SidecarDisplay.isPrivateApiAvailable())")
        } else if cmd == "qrtest" {
            let ok = WifiShare.qrImage(ssid: "FerryTestNet", password: "TestPassword123", size: 220) != nil
            linkLog("v2: qrImage ok=\(ok)")
        } else if cmd == "roles" {
            linkLog("v2: roles count=\(v2.deviceRoles.count) list=\(v2.deviceRoles.all.map { "\($0.formFactor.rawValue):\($0.transportKind)" }.joined(separator: ","))")
        } else if cmd == "notifrules" {
            linkLog("v2: notifRules count=\(v2.notifRules.rules.count) allowlistOnly=\(v2.notifRules.allowlistOnly)")
        } else if cmd == "audiostop" {
            session?.send(["t": "audio_stop"])
            v2.audioBridge?.stop(); v2.audioBridge = nil
            linkLog("v2: audio stop sent")
        } else if cmd.hasPrefix("fssha:") {
            let rel = String(cmd.dropFirst(6))
            let fsc = fs
            DispatchQueue.global(qos: .utility).async {
                do {
                    let r = try fsc.call(["t": "fs_sha", "path": rel], timeout: 15)
                    linkLog("v2: fs_sha ok=\(r["ok"] as? Bool ?? false) sha=\(r["sha256"] as? String ?? "nil")")
                } catch {
                    linkLog("v2: fs_sha ok=false err=\(error.localizedDescription)")
                }
            }
        }
    }
}
