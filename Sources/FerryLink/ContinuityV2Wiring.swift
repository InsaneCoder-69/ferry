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
    var peerIsTablet = false
    /// Session-scoped app catalog (max 250 entries, ~20 KB text only; cleared on disconnect) so reopening
    /// Android Apps or searching apps in Quick Search is instant (0 ms). Icons stay in a 32-item lazy LRU.
    var cachedAppList: [AppStream.Entry] = []
    var appRegistry = AppStream.WindowRegistry()
    var appSlotToPkg: [UInt32: String] = [:]
    var appLauncher: AppLauncherWindowController?
    var appWindows: [String: AppMirrorWindowController] = [:]
    var quickSearch: QuickSearchWindowController?
    var wifiQR: GuestWifiQRWindowController?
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
        let form: DeviceRoles.FormFactor = (v2.peerIsTablet || lower.contains("tab") || lower.contains("pad")) ? .tablet : .phone
        v2.deviceRoles.connect(.init(id: id, name: s.peerName, formFactor: form,
                                     transportKind: s.transportKind, connectedAt: Date().timeIntervalSince1970))
        startFolderSyncWatcherIfEnabled()
    }

    func updateV2PeerInfo(_ m: [String: Any]) {
        if let tab = m["tablet"] as? Bool {
            v2.peerIsTablet = tab
            if let s = session { registerV2Peer(s) }
        }
    }

    func tearDownV2OnDisconnect(peerId: String) {
        if !peerId.isEmpty { v2.deviceRoles.disconnect(id: peerId) }
        v2.peerIsTablet = false
        v2.cachedAppList.removeAll(keepingCapacity: false)
        v2.folderSync?.stopWatcher()
        v2.audioBridge?.stop()
        v2.audioBridge = nil
        v2.sidecar?.stop()
        v2.sidecar = nil
        v2.callMediaPause.reset()
        let wins = Array(v2.appWindows.values)
        v2.appWindows.removeAll(keepingCapacity: false)
        v2.appSlotToPkg.removeAll(keepingCapacity: false)
        v2.appRegistry.closeAll()
        for w in wins { w.window?.close() }
        v2.appLauncher?.window?.close()
        v2.appLauncher = nil
        hub.refresh()
    }

    func startFolderSyncWatcherIfEnabled() {
        guard FolderSyncRunner.localFolderURL != nil, FolderSyncRunner.autoSyncEnabled else {
            v2.folderSync?.stopWatcher()
            return
        }
        let runner = v2.folderSync ?? FolderSyncRunner()
        v2.folderSync = runner
        runner.startWatcher(
            fs: { [weak self] in guard let self, self.session != nil else { return nil }; return self.fs },
            transportKind: { [weak self] in self?.session?.transportKind },
            onStatus: { [weak self] msg in
                self?.hub.note(msg)
                linkLog("foldersync: \(msg)")
            }
        )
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
            let rawItems = m["items"] as? [[String: Any]] ?? []
            let entries: [AppStream.Entry] = rawItems.compactMap { o in
                guard let pkg = o["pkg"] as? String, !pkg.isEmpty else { return nil }
                let label = (o["label"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? pkg
                return AppStream.Entry(package: pkg, label: label, activity: o["act"] as? String ?? "")
            }
            v2.cachedAppList = entries
            linkLog("v2: app_list received count=\(entries.count)")
            v2.appLauncher?.gotList(entries)
            v2.quickSearch?.gotApps(entries)
            return true
        case "app_launch_result":
            let ok = m["ok"] as? Bool ?? false
            let pkg = m["pkg"] as? String ?? ""
            linkLog("v2: app_launch ok=\(ok) pkg=\(pkg) reason=\(m["reason"] as? String ?? "")")
            if !ok {
                hub.note("Couldn't open \(pkg) on phone (\(m["reason"] as? String ?? "blocked"))")
            }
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
                        msg = "Tap Cast on the phone's screen-share prompt to stream audio (or open Phone Screen first for zero extra prompt)."
                    } else {
                        msg = "Phone audio could not start (\(why.isEmpty ? "cancelled" : why))."
                    }
                    let c = UNMutableNotificationContent()
                    c.title = "Audio Bridge"
                    c.body = msg
                    center.add(UNNotificationRequest(identifier: "audio_v2", content: c, trigger: nil))
                    hub.note(msg)
                }
                rebuildMenu()
                hub.refresh()
            } else if st == "running" {
                rebuildMenu()
                hub.refresh()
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
            hub.note("Sketch copied — press ⌘V to paste.")
            linkLog("sketch: received annotated image (\(data.count) bytes)")
            return true
        case "sidecar_request":
            linkLog("sidecar: requested by tablet")
            startSidecar(forceNonTablet: true)
            return true
        case "sidecar_input":
            v2.sidecar?.handleInput(m)
            return true
        case "sidecar_state":
            if (m["state"] as? String) == "closed" {
                v2.sidecar?.stop()
                v2.sidecar = nil
                rebuildMenu()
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
        let qs = NSMenuItem(title: "Quick Search…", action: #selector(openQuickSearch), keyEquivalent: "k")
        qs.keyEquivalentModifierMask = .command
        qs.target = self; sub.addItem(qs)
        let sk = NSMenuItem(title: "Capture & Annotate on Phone…", action: on ? #selector(openSketchOnPhone) : nil, keyEquivalent: "")
        sk.target = self; sub.addItem(sk)
        let skClip = NSMenuItem(title: "Annotate Clipboard Image on Phone", action: on ? #selector(openSketchClipboard) : nil, keyEquivalent: "")
        skClip.target = self; sub.addItem(skClip)
        let skBlank = NSMenuItem(title: "Blank Sketch Canvas on Phone", action: on ? #selector(openSketchBlank) : nil, keyEquivalent: "")
        skBlank.target = self; sub.addItem(skBlank)
        let qr = NSMenuItem(title: "Guest Wi-Fi QR Code…", action: #selector(showGuestWifiQR), keyEquivalent: "")
        qr.target = self; sub.addItem(qr)
        sub.addItem(.separator())
        let sinkOn = v2.audioBridge?.running == true && v2.audioBridge?.activeMode == "playback"
        let pa = NSMenuItem(title: sinkOn ? "Stop Phone Audio" : "Stream Phone Audio to Mac (48 kHz)",
                            action: on ? #selector(togglePhoneAudioSink) : nil, keyEquivalent: "")
        pa.target = self; pa.state = sinkOn ? .on : .off; sub.addItem(pa)
        let micOn = v2.audioBridge?.running == true && v2.audioBridge?.activeMode == "mic"
        let mic = NSMenuItem(title: micOn ? "Stop Phone Mic" : "Stream Phone Mic to Mac (48 kHz)",
                             action: on ? #selector(startPhoneMic) : nil, keyEquivalent: "")
        mic.target = self; mic.state = micOn ? .on : .off; sub.addItem(mic)
        let cap = NSMenuItem(title: "Pause Mac Media on Call", action: #selector(toggleCallAutoPause), keyEquivalent: "")
        cap.target = self; cap.state = callAutoPauseEnabled ? .on : .off
        cap.toolTip = "Uses CoreAudio output state + Accessibility play/pause key; only resumes if Ferry paused playback."
        sub.addItem(cap)
        let sc = NSMenuItem(title: (v2.sidecar?.status != nil && v2.sidecar?.status != .off) ? "Stop Tablet Sidecar" : "Start Tablet Sidecar…",
                            action: on ? #selector(toggleSidecar) : nil, keyEquivalent: "")
        sc.target = self
        sc.state = { if case .active = v2.sidecar?.status { return .on }; return .off }()
        sc.toolTip = "Uses private CGVirtualDisplay + ScreenCaptureKit H.264 to extend this Mac to a paired Android tablet."
        sub.addItem(sc)
        sub.addItem(.separator())
        let fsc = NSMenuItem(title: "Sync Folder Now", action: on ? #selector(runFolderSync) : nil, keyEquivalent: "")
        fsc.target = self; sub.addItem(fsc)
        let fauto = NSMenuItem(title: "Auto-Sync Folder (Every 30 s on Wi-Fi/USB)", action: #selector(toggleFolderAutoSync), keyEquivalent: "")
        fauto.target = self; fauto.state = FolderSyncRunner.autoSyncEnabled ? .on : .off; sub.addItem(fauto)
        let fpick = NSMenuItem(title: "Choose Sync Folder…", action: #selector(chooseFolderSync), keyEquivalent: "")
        fpick.target = self; sub.addItem(fpick)
        let fopen = NSMenuItem(title: "Open Sync Folder", action: FolderSyncRunner.localFolderURL != nil ? #selector(openSyncFolder) : nil, keyEquivalent: "")
        fopen.target = self; sub.addItem(fopen)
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
            initialApps: v2.cachedAppList,
            send: { [weak self] msg in self?.session?.send(msg) },
            onLaunch: { [weak self] entry, experimental in
                guard let self else { return }
                if experimental {
                    self.openAppWindow(entry)
                } else {
                    self.launchAppOnPhoneScreen(entry)
                }
            },
            onClosed: { [weak self] in self?.v2.appLauncher = nil }
        )
        v2.appLauncher = ctrl
        ctrl.showWindow(nil)
        ctrl.load() // Silent background refresh even when cached apps are shown instantly
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Launches the chosen Android app immediately via Ferry's Accessibility background exemption AND shows Phone Screen.
    /// Zero black "Unavailable" VirtualDisplay window, zero extra permissions, zero Shizuku!
    func launchAppOnPhoneScreen(_ entry: AppStream.Entry) {
        guard let s = session else { return }
        s.send(["t": "app_launch", "pkg": entry.package, "act": entry.activity])
        linkLog("v2: app_launch requested pkg=\(entry.package)")
        v2.appLauncher?.window?.close()
        openMirror()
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
            onFallbackMirror: { [weak self] in self?.launchAppOnPhoneScreen(entry) },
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
        if let existing = v2.quickSearch {
            existing.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let handlers = QuickSearchWindowController.Handlers(
            isConnected: { [weak self] in self?.session != nil },
            clipEntries: { [weak self] in self?.clipHistory.entries ?? [] },
            cachedApps: { [weak self] in self?.v2.cachedAppList ?? [] },
            requestSources: { [weak self] in
                guard let self, let s = self.session else { return }
                if self.v2.cachedAppList.isEmpty { s.send(["t": "app_list"]) }
                s.send(["t": "contacts_list"])
                s.send(["t": "sms_threads", "n": 40])
            },
            searchFiles: { [weak self] query, done in
                guard let self, self.session != nil else { done([]); return }
                let fsc = self.fs
                let needle = query.lowercased()
                DispatchQueue.global(qos: .utility).async {
                    let items = (try? fsc.list("Download")) ?? []
                    var hits: [QuickSearchWindowController.FileHit] = []
                    for o in items {
                        if (o["d"] as? Bool ?? o["dir"] as? Bool) == true { continue }
                        guard let name = (o["n"] as? String) ?? (o["name"] as? String),
                              !name.hasPrefix("."),
                              name.lowercased().contains(needle) else { continue }
                        let size = ((o["s"] as? NSNumber) ?? (o["size"] as? NSNumber))?.uint64Value ?? 0
                        hits.append(.init(path: "Download/\(name)", name: name, size: size))
                        if hits.count >= 12 { break }
                    }
                    done(hits)
                }
            },
            copyClip: { [weak self] text in
                guard let self else { return }
                let pb = NSPasteboard.general
                pb.clearContents(); pb.setString(text, forType: .string)
                self.lastChange = pb.changeCount
                if let s = self.session { self.lastSentHash = text.hashValue; s.send(["t": "clip", "text": text]) }
                self.hub.note("Copied from Quick Search")
            },
            launchApp: { [weak self] entry in
                self?.launchAppOnPhoneScreen(entry)
            },
            dialContact: { [weak self] num in
                self?.session?.send(["t": "call_dial", "number": num])
                self?.hub.note("Calling \(num) on phone…")
            },
            openThread: { [weak self] tid in
                guard let self else { return }
                self.openMessages()
                self.messages?.selectThread(id: tid)
            },
            openFile: { [weak self] hit in
                self?.pullFileToDownloads(hit)
            },
            actions: { [weak self] in
                guard let self else { return [] }
                return [
                    ("iphone", "Show Phone Screen", "Mirror phone display", { self.openMirror() }),
                    ("square.grid.2x2.fill", "Android Apps…", "Launch any app inside Phone Screen", { self.openAppLauncher() }),
                    ("pencil.tip.crop.circle", "Capture & Annotate on Phone", "Drag a region to mark up", { self.openSketchOnPhone() }),
                    ("qrcode", "Guest Wi-Fi QR…", "Share current Wi-Fi as a scannable QR", { self.showGuestWifiQR() }),
                    ("waveform", "Phone Audio (48 kHz)", "Stream phone audio to Mac speakers", { self.togglePhoneAudioSink() }),
                    ("arrow.triangle.2.circlepath.circle.fill", "Sync Folder Now", "Sync both ways with Download/FerrySync", { self.runFolderSync() }),
                    ("bell.and.waves.left.and.right.fill", "Ring Phone", "Play alarm to find your phone", { self.ring() }),
                ]
            }
        )
        let ctrl = QuickSearchWindowController(handlers: handlers) { [weak self] in
            self?.v2.quickSearch = nil
        }
        v2.quickSearch = ctrl
        ctrl.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func pullFileToDownloads(_ hit: QuickSearchWindowController.FileHit) {
        let fsc = fs
        hub.note("Downloading \(hit.name)…")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fm = FileManager.default
            let dl = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first
                ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
            var dest = dl.appendingPathComponent(URL(fileURLWithPath: hit.name).lastPathComponent)
            var n = 2
            while fm.fileExists(atPath: dest.path) && n < 1000 {
                let ns = dest.lastPathComponent as NSString
                let base = ns.deletingPathExtension, ext = ns.pathExtension
                dest = dl.appendingPathComponent(ext.isEmpty ? "\(base)-\(n)" : "\(base)-\(n).\(ext)")
                n += 1
            }
            let bid = "qs-\(hit.name.hashValue)"
            TransferBoard.shared.start(bid, name: hit.name, size: Int64(hit.size), toPhone: false)
            do {
                fm.createFile(atPath: dest.path, contents: nil)
                let fh = try FileHandle(forWritingTo: dest)
                defer { try? fh.close() }
                var off: UInt64 = 0
                while off < hit.size {
                    let data = try fsc.read(hit.path, offset: off, length: min(UInt64(FolderSync.streamChunkBytes), hit.size - off))
                    if data.isEmpty { break }
                    try fh.write(contentsOf: data)
                    off += UInt64(data.count)
                    TransferBoard.shared.progress(bid, done: Int64(off))
                }
                TransferBoard.shared.end(bid, ok: true)
                DispatchQueue.main.async {
                    NSWorkspace.shared.activateFileViewerSelecting([dest])
                    self?.hub.note("Saved \(dest.lastPathComponent) to Downloads")
                }
            } catch {
                try? fm.removeItem(at: dest)
                TransferBoard.shared.end(bid, ok: false)
                DispatchQueue.main.async {
                    self?.hub.note("Couldn't download \(hit.name): \(error.localizedDescription)")
                }
            }
        }
    }

    /// Interactive macOS region capture → downscaled JPEG (`≤ 1280 px`, q=0.80) straight to the phone's Markup UI.
    @objc func openSketchOnPhone() {
        guard session != nil else { return }
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("ferry-sketch-\(UUID().uuidString).png")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            proc.arguments = ["-i", "-x", tmp.path]
            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                DispatchQueue.main.async { self?.openSketchBlank() }
                return
            }
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard proc.terminationStatus == 0,
                  FileManager.default.fileExists(atPath: tmp.path),
                  let img = NSImage(contentsOf: tmp) else {
                return // User pressed Esc — quiet cancel
            }
            self?.sendSketchImage(img, source: "capture")
        }
    }

    @objc func openSketchClipboard() {
        guard session != nil else { return }
        guard let img = NSImage(pasteboard: .general) else {
            hub.note("No image on clipboard — try Capture & Annotate instead.")
            return
        }
        sendSketchImage(img, source: "clipboard")
    }

    @objc func openSketchBlank() {
        guard let s = session else { return }
        s.send(["t": "sketch_open", "mime": "image/jpeg", "data": ""])
        linkLog("sketch: requested blank canvas on phone")
    }

    private func sendSketchImage(_ img: NSImage, source: String) {
        let b64 = Self.encodeScaledJPEG(img, maxSide: 1280, quality: 0.80, maxBytes: 900 * 1024) ?? ""
        DispatchQueue.main.async { [weak self] in
            guard let self, let s = self.session else { return }
            s.send(["t": "sketch_open", "mime": "image/jpeg", "data": b64])
            linkLog("sketch: requested on phone (source=\(source), base=\(b64.count) b64 chars)")
            self.hub.note(b64.isEmpty ? "Opened blank sketch on phone." : "Sent \(source) to phone for markup.")
        }
    }

    private static func encodeScaledJPEG(_ img: NSImage, maxSide: CGFloat, quality: CGFloat, maxBytes: Int) -> String? {
        var sz = img.size
        guard sz.width > 0, sz.height > 0 else { return nil }
        let longest = max(sz.width, sz.height)
        if longest > maxSide {
            let scale = maxSide / longest
            sz = NSSize(width: floor(sz.width * scale), height: floor(sz.height * scale))
        }
        let target = NSImage(size: sz)
        target.lockFocus()
        img.draw(in: NSRect(origin: .zero, size: sz), from: .zero, operation: .copy, fraction: 1)
        target.unlockFocus()
        guard let tiff = target.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        var q = quality
        while q >= 0.35 {
            if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: q]), jpeg.count <= maxBytes {
                return jpeg.base64EncodedString()
            }
            q -= 0.15
        }
        return nil
    }

    @objc func showGuestWifiQR() {
        if let existing = v2.wifiQR {
            existing.showWindow(nil)
            existing.loadCurrentWifi()
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let ctrl = GuestWifiQRWindowController(
            isConnected: { [weak self] in self?.session != nil },
            sendToPhone: { [weak self] msg in self?.session?.send(msg) },
            onClosed: { [weak self] in self?.v2.wifiQR = nil }
        )
        v2.wifiQR = ctrl
        ctrl.showWindow(nil)
        ctrl.loadCurrentWifi()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func togglePhoneAudioSink() {
        guard let s = session else { return }
        if v2.audioBridge?.running == true && v2.audioBridge?.activeMode == "playback" {
            stopAudioBridge()
            return
        }
        startAudioBridge(mode: "playback", transportKind: s.transportKind)
    }

    @objc func startPhoneMic() {
        guard let s = session else { return }
        if v2.audioBridge?.running == true && v2.audioBridge?.activeMode == "mic" {
            stopAudioBridge()
            return
        }
        startAudioBridge(mode: "mic", transportKind: s.transportKind)
        let loop = AudioBridgeMac.detectLoopbackDevice()
        let c = UNMutableNotificationContent()
        c.title = "Wireless Phone Mic"
        c.body = loop.map { "48 kHz audio ready on Mac (loopback detected: \($0))." }
            ?? "Audio arriving on Mac speakers. Install free BlackHole from Hub to route into Zoom/Meet."
        center.add(UNNotificationRequest(identifier: "audio_v2", content: c, trigger: nil))
    }

    private func startAudioBridge(mode: String, transportKind: String) {
        guard let s = session else { return }
        let fmt = AudioBridgeProto.preferredFormat(transportKind: transportKind)
        let ab = v2.audioBridge ?? AudioBridgeMac()
        v2.audioBridge = ab
        ab.onLevel = { [weak self] level in
            self?.hub.updateAudioLevel(level)
        }
        ab.start(sampleRate: Double(fmt.sampleRate), mode: mode, codec: fmt.codec)
        s.send(["t": "audio_start", "mode": mode, "sr": fmt.sampleRate, "codec": Int(fmt.codec)])
        rebuildMenu()
        hub.refresh()
    }

    @objc func stopAudioBridge() {
        session?.send(["t": "audio_stop"])
        v2.audioBridge?.stop()
        v2.audioBridge = nil
        rebuildMenu()
        hub.refresh()
    }

    @objc func toggleCallAutoPause() {
        callAutoPauseEnabled.toggle()
        linkLog("call media pause: \(callAutoPauseEnabled ? "on" : "off")")
        rebuildMenu()
    }

    @objc func toggleSidecar() {
        guard session != nil else { return }
        if case .active = v2.sidecar?.status {
            v2.sidecar?.stop { [weak self] msg in self?.session?.send(msg) }
            v2.sidecar = nil
            rebuildMenu()
            return
        }
        startSidecar(forceNonTablet: false)
    }

    private func startSidecar(forceNonTablet: Bool) {
        guard let s = session else { return }
        if !forceNonTablet && !v2.peerIsTablet {
            let a = NSAlert()
            a.messageText = "Connect an Android Tablet for Sidecar"
            a.informativeText = "\(phoneName) reported a phone-sized screen. Sidecar works best on tablets (≥ 600 dp). You can still try it on this device."
            a.addButton(withTitle: "Not Now")
            a.addButton(withTitle: "Start Anyway")
            NSApp.activate(ignoringOtherApps: true)
            guard a.runModal() == .alertSecondButtonReturn else { return }
        }
        SidecarDisplay.enabledByUser = true
        let sc = v2.sidecar ?? SidecarDisplay()
        v2.sidecar = sc
        let st = sc.start(width: 1280, height: 800,
                          send: { [weak s] msg in s?.send(msg) },
                          sendFrame: { [weak s] flags, data, done in
                              guard let s else { done(); return }
                              var pkt = Data(capacity: 1 + data.count)
                              pkt.append(flags); pkt.append(data)
                              s.sendChunk(V2ChunkID.sidecarVideo, pkt, done: done)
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
            startFolderSyncWatcherIfEnabled()
            hub.refresh()
        }
    }

    @objc func openSyncFolder() {
        let runner = v2.folderSync ?? FolderSyncRunner()
        v2.folderSync = runner
        if !runner.openFolder() {
            hub.note("Choose a sync folder first.")
        }
    }

    @objc func toggleFolderAutoSync() {
        FolderSyncRunner.autoSyncEnabled.toggle()
        startFolderSyncWatcherIfEnabled()
        linkLog("foldersync: auto-sync \(FolderSyncRunner.autoSyncEnabled ? "on" : "off")")
        rebuildMenu()
        hub.refresh()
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
        } else if cmd.hasPrefix("applaunch:") {
            let pkg = String(cmd.dropFirst(10))
            launchAppOnPhoneScreen(.init(package: pkg, label: pkg))
        } else if cmd.hasPrefix("appopen:") {
            let pkg = String(cmd.dropFirst(8))
            openAppWindow(.init(package: pkg, label: pkg))
            linkLog("v2: opened app window request")
        } else if cmd == "appclose" {
            let wins = Array(v2.appWindows.values)
            for w in wins { w.window?.close() }
            linkLog("v2: closed \(wins.count) app windows")
        } else if cmd == "qsopen" {
            openQuickSearch()
            linkLog("v2: quick search opened")
        } else if cmd == "qsclose" {
            v2.quickSearch?.closePanel()
            linkLog("v2: quick search closed")
        } else if cmd == "sketch" {
            openSketchBlank()
        } else if cmd == "sidecarprobe" {
            linkLog("v2: sidecar CGVirtualDisplay available=\(SidecarDisplay.isPrivateApiAvailable()) peerIsTablet=\(v2.peerIsTablet)")
        } else if cmd == "qrtest" {
            let ok = WifiShare.qrImage(ssid: "FerryTestNet", password: "TestPassword123", size: 220) != nil
            linkLog("v2: qrImage ok=\(ok)")
        } else if cmd == "roles" {
            linkLog("v2: roles count=\(v2.deviceRoles.count) tablet=\(v2.peerIsTablet) list=\(v2.deviceRoles.all.map { "\($0.formFactor.rawValue):\($0.transportKind)" }.joined(separator: ","))")
        } else if cmd == "notifrules" {
            linkLog("v2: notifRules count=\(v2.notifRules.rules.count) allowlistOnly=\(v2.notifRules.allowlistOnly)")
        } else if cmd == "audiostop" {
            stopAudioBridge()
            linkLog("v2: audio stop sent")
        } else if cmd == "audioprobe" {
            let fmt = AudioBridgeProto.preferredFormat(transportKind: session?.transportKind ?? "wifi")
            linkLog("v2: audio preferred sr=\(fmt.sampleRate) codec=\(fmt.codec) running=\(v2.audioBridge?.running == true)")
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
