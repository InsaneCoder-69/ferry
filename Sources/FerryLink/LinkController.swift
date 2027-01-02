import AppKit
import QuartzCore
import CoreLocation
import CoreWLAN
import CryptoKit
import UniformTypeIdentifiers
import Carbon.HIToolbox
import UserNotifications
import LinkCore
import CoreBluetooth
import Network
import SystemConfiguration
import ServiceManagement

// MARK: - Pairing store (file, 0600; secrets in the Keychain once moved: SECURITY fix 3, SecretVault)

final class FileStore: LegacyPairStore {
    let url: URL
    /// Saved on the link's network queue (pairing), read and changed on the main thread: every access holds `lock`.
    private let lock = NSLock()
    /// phoneId -> {name, secret(b64)}; once the secret is in the Keychain: {name, inKeychain: "1"} (no secret).
    private var _pairs: [String: [String: String]] = [:]
    /// Set at launch, once the Keychain was read (until then, secrets come only from the file).
    private var vault: SecretVault?
    static let keychainQueue = DispatchQueue(label: "ferry.keychain", qos: .utility)
    /// A copy, safe to read from any thread (no secrets are added to it).
    var pairs: [String: [String: String]] { lock.withLock { _pairs } }
    init(url: URL? = nil) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FerryLink", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.url = url ?? dir.appendingPathComponent("pairs.json")
        if let d = try? Data(contentsOf: self.url), let p = try? JSONDecoder().decode([String: [String: String]].self, from: d) { _pairs = p }
    }
    func secret(for phoneId: String) -> Data? {
        let e = lock.withLock { _pairs[phoneId] }
        if let s = e?["secret"] { return Data(base64Encoded: s) }
        return e?["inKeychain"] == "1" ? vault?.value(SecretVault.pairPrefix + phoneId) : nil
    }
    func name(for phoneId: String) -> String? { lock.withLock { _pairs[phoneId]?["name"] } }
    func save(phoneId: String, name: String, secret: Data) {
        lock.withLock { _pairs[phoneId] = ["name": name, "secret": secret.base64EncodedString()]; write() }   // the file first, as before
        guard let v = vault else { return }
        v.store(SecretVault.pairPrefix + phoneId, secret, queue: Self.keychainQueue) { [weak self] ok in
            guard ok, let self else { return }
            self.lock.withLock {      // only if it is still this secret (a newer pairing may have come meanwhile)
                guard self._pairs[phoneId]?["secret"] == secret.base64EncodedString() else { return }
                self._pairs[phoneId] = ["name": name, "inKeychain": "1"]; self.write()
            }
        }
    }
    /// Forget a phone (test emulators); the phone must pair again.
    func remove(phoneId: String) {
        lock.withLock { _pairs[phoneId] = nil; write() }
        vault?.forget(SecretVault.pairPrefix + phoneId, queue: Self.keychainQueue)
        // 12-13: a removed test phone stayed "the phone to wake": the realme's link dropped, the wake went to the removed
        // phone, the realme didn't come back in 30 s and the Mac locked. A removed phone is never the wake or main phone.
        for k in ["beaconPhoneId", "primaryPhone"] where UserDefaults.standard.string(forKey: k) == phoneId { UserDefaults.standard.removeObject(forKey: k) }
    }

    /// The launch entries for SecretVault.load (file contents only).
    func vaultEntries() -> [String: SecretVault.Entry] {
        lock.withLock {
            var out: [String: SecretVault.Entry] = [:]
            for (id, e) in _pairs {
                out[SecretVault.pairPrefix + id] = .init(file: e["secret"].flatMap { Data(base64Encoded: $0) }, marked: e["inKeychain"] == "1")
            }
            return out
        }
    }
    /// The move back (fix 3 undone): secrets into the file again, markers off; pairings whose secret was lost are removed.
    func restoreSecrets(_ got: [String: Data], forget gone: [String]) {
        lock.withLock {
            for (id, d) in got { if let n = _pairs[id]?["name"] { _pairs[id] = ["name": n, "secret": d.base64EncodedString()] } }
            for id in gone { _pairs[id] = nil }
            write()
        }
    }
    /// After the launch read: secrets now verified in the Keychain leave the file (the marker stays).
    func applyLoad(_ vault: SecretVault, _ outcomes: [String: SecretVault.Outcome]?) {
        lock.withLock {
            self.vault = vault
            guard let outcomes else { return }
            var changed = false
            for (a, o) in outcomes where a.hasPrefix(SecretVault.pairPrefix) {
                let id = String(a.dropFirst(SecretVault.pairPrefix.count))
                guard var e = _pairs[id], case .keychain(let d) = o, let s = e["secret"] else { continue }
                if Data(base64Encoded: s) == d { e["secret"] = nil; e["inKeychain"] = "1"; _pairs[id] = e; changed = true }
            }
            if changed { write() }
        }
    }
    /// Caller holds `lock`, so two saves can't write the file out of order.
    private func write() {
        if let d = try? JSONEncoder().encode(_pairs) {
            try? d.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}

// MARK: - App

/// Ferry's Continuity side: the menu-bar item, the phone link and its services.
/// Owned by Ferry's AppDelegate; runs for as long as Ferry runs.
public final class LinkController: NSObject, UNUserNotificationCenterDelegate, NSWindowDelegate, NSMenuDelegate {
    let openFerryWindow: () -> Void
    public init(openFerryWindow: @escaping () -> Void) { self.openFerryWindow = openFerryWindow }

    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var hotKey: EventHotKeyRef?
    let store = FileStore()
    /// Device keyring (step 3): the devices that trust each other; wraps `store` (DeviceFamily.swift).
    lazy var family = DeviceFamily(link: self)
    /// Lazy Continuity v2 runtime state (ContinuityV2Wiring.swift); zero buffers/windows allocated when idle.
    let v2 = ContinuityV2State()
    var server: LinkServer!
    var session: Session? { didSet { TransferBoard.shared.setRoute(session?.transportKind) } }
    var phoneName = ""
    var battery = ""
    var lastChange = NSPasteboard.general.changeCount
    var clipSync = ClipSync()
    private var incomingClipText = Set<UInt32>()
    var incoming: [UInt32: (FileHandle, URL, Int64)] = [:]
    /// The name an incoming file gets in Downloads once it is complete; until then it is a hidden ".ferry-….part" file.
    private var incomingName: [UInt32: String] = [:]
    // P4.4: resumable files. A send carries a resume id ("rid"); a cut-off half file is kept for 15 min under it, and a
    // re-send asks "file_q" first and continues from what arrived ("file_have"). Old peers never answer: from 0 as before.
    private var incomingRid: [UInt32: String] = [:]
    private var partials: [String: (url: URL, name: String, size: Int64, have: Int64, at: Date)] = [:]
    private var haveWaiters: [String: (Int64) -> Void] = [:]
    /// Sends the phone said it can't continue ("file_bad"): the loop stops and the file goes again whole.
    private let badLock = NSLock()
    private var badRids = Set<String>()
    private func isBad(_ rid: String) -> Bool { badLock.lock(); defer { badLock.unlock() }; return badRids.remove(rid) != nil }
    private var sendsByRid: [String: (url: URL, clip: Bool, tries: Int, moves: Int, done: Bool)] = [:]
    // Cancel (file_cancel, TransferCancel): resume ids of cancelled transfers, never resumed or sent again.
    let cancelledRids = CancelledRids()
    /// Sends to the phone now running (main thread): wire id -> resume id.
    private var outgoing: [UInt32: String] = [:]
    /// Sends cut off and waiting for a link to go again (main thread): their resume ids.
    private var waitingResends = Set<String>()
    var lockTimer: Timer?
    var lockDryRun = false
    /// 12-13: when a paired phone other than the linked one was last turned away nearby (Wi-Fi or cable, not the relay).
    /// Waiting phones retry about once a minute, so one heard in the last 90 s is in the room: walk-away lock holds off.
    var otherPhoneNearAt = Date.distantPast
    func noteOtherPhone(_ s: Session) { if !["relay", "direct"].contains(s.transportKind) { otherPhoneNearAt = Date() } }
    var testFarUntil = Date.distantPast      // test hook blefar:<s>: Bluetooth reads "far" until then
    /// Notification key -> content already shown on the Mac. Kept across launches, or every restart re-banners everything.
    /// The last one-time code bannered, so the SMS path and the notification path show it once.
    private var lastCode: (code: String, at: Date)?
    /// Notifications replied to from this Mac, so the app's own "you replied" update doesn't banner.
    private var repliedAt: [String: Date] = [:]
    /// Notification key -> content already shown on the Mac. Kept across launches in FIFO order so eviction drops the oldest.
    var shownOrder: [String] = UserDefaults.standard.stringArray(forKey: "shownNotifsOrder") ?? []
    var shown: [String: String] = UserDefaults.standard.dictionary(forKey: "shownNotifs") as? [String: String] ?? [:] {
        didSet {
            if shown.count > 400 {
                // Ensure every current key appears in shownOrder, then drop the oldest until 300 remain.
                for k in shown.keys where !shownOrder.contains(k) { shownOrder.append(k) }
                shownOrder.removeAll { shown[$0] == nil }
                while shown.count > 300, !shownOrder.isEmpty { shown.removeValue(forKey: shownOrder.removeFirst()) }
                if shown.count > 300 { shown = Dictionary(uniqueKeysWithValues: shown.prefix(300).map { ($0.key, $0.value) }) }
                UserDefaults.standard.set(shownOrder, forKey: "shownNotifsOrder")
            }
            UserDefaults.standard.set(shown, forKey: "shownNotifs")
        }
    }
    /// Package id -> the app's name as the phone last gave it.
    var appNames: [String: String] = UserDefaults.standard.dictionary(forKey: "phoneAppNames") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(appNames, forKey: "phoneAppNames") }
    }
    var mirror: MirrorWindowController?
    /// The phone's "Ferry: use from Mac" accessibility service is on: touches and keys go over the link.
    var phoneInput = false
    /// D10: the phone switched its control off itself because a payment app came to the front.
    var phonePaused = false
    /// D10: something on the Mac needed phone control while it was off (the only time it is asked for).
    var controlWanted = false { didSet { if controlWanted != oldValue { rebuildMenu() } } }
    var phoneAppOld = false
    var phoneLock: [String: Any]?
    var hotspotJoin: HotspotJoin?
    /// Ecosystem step 4: the phone's private network for big jobs when there is no shared Wi-Fi (PrivateNet.swift).
    lazy var privnet = PrivateNet(link: self)
    lazy var hub = HubWindowController(link: self)
    private var isViewLoadedHub = false
    var isConnected: Bool { session != nil }
    var hasPairedPhone: Bool { family.hasPhone }
    @objc public func showHub() { hub.show() }
    lazy var qsPicker = QuickSharePicker(receiver: quickShare, ownServiceName: quickShare.serviceName,
                                         post: { [weak self] t, b in self?.post(id: "qssend", title: t, body: b) })
    private var activity: NSObjectProtocol?
    private var transferActivity: NSObjectProtocol?
    private var pairPanel: NSPanel?
    lazy var ble = BlePresence(log: { linkLog("ble: " + $0) })
    lazy var macBeacon = MacBeacon(log: { linkLog("mac beacon: " + $0) })
    private var beaconHeldOff = false       // test hook beacon:off (step 0 presence test); never persisted
    /// Walk-away lock: armed while the phone has been near since the last lock. 12-13 owner test: a fixed 5 min gap
    /// after a lock left the Mac unlocked when the owner came back, unlocked and walked off again within 5 min.
    /// Re-arms only after the phone reads near for 10 s in a row (WalkAwayLock), so RSSI flicker can't lock repeatedly.
    private var walkAway = WalkAwayLock()
    private var sleeping = false
    let hid = UsbHid()     // one controller for the whole app: two would fight over the same AOA HID ids
    let quickShare = QuickShareReceiver()
    var quickShareOn: Bool {
        get { !UserDefaults.standard.bool(forKey: "quickShareOff") }
        set { UserDefaults.standard.set(!newValue, forKey: "quickShareOff") }
    }
    var lastQuickShare: String?
    let center = UNUserNotificationCenter.current()
    let updater = Updater()        // owner 12-15: a new release is announced on the Mac (daily GitHub check)
    var lockWhenAway: Bool {
        get { UserDefaults.standard.bool(forKey: "lockWhenAway") }
        set {
            let was = lockWhenAway
            UserDefaults.standard.set(newValue, forKey: "lockWhenAway")
            if newValue && !was { lockTurnedOn() }
        }
    }
    /// P4.6: switched on by any means (menu, test hook, `defaults write`): the phone gets this session's token now,
    /// not only at the next session start.
    func lockTurnedOn() {
        guard lockWhenAway, let s = session, presenceSession !== s else { return }
        startPresence(s)
    }

    /// Called by the app delegate on quit: leaves no HID devices registered on the phone.
    public func stop() {
        privnet.quit()                  // step 4: never leave the Mac on the phone's network
        hid.stopNow()
        dropPartialDownloads()
        // Quitting: the phone stops the mirror at once and retries only slowly until we wake it again.
        if let s = session { s.send(["t": "bye"]); Thread.sleep(forTimeInterval: 0.2) }
        // Give the phone back its normal USB mode (files over MTP) for other apps. Not while the Mac is locked: macOS then
        // disables the port for a device that re-appears, and the phone is lost until someone unplugs it.
        if usbLinkOn && !Self.macLocked { UsbAoa.leaveAccessoryMode() }
    }

    // MARK: Phone Files over the link

    /// Test hook (linkTestHook only): scripted Phone Files checks, run by the app.
    public var filesTestHook: ((String) -> Void)?

    /// Pairing secret for a phone paired either by 6-digit code (`store`) or by keyring join (`family.keyring`).
    private func phoneSecret(for id: String) -> Data? {
        store.secret(for: id) ?? family.keyring.secret(for: id)
    }

    public let fs = FsClient()
    /// 12-13 (P1.6): requests the phone doesn't answer while Android holds Ferry back wait and go once more (HeldBack).
    let heldBack = HeldBackGate()
    /// The person's line while one waits.
    var heldBackLine: String? { didSet { if oldValue != heldBackLine { rebuildMenu() } } }
    private var heldBackWired = false
    private func wireHeldBack() {
        guard !heldBackWired else { return }
        heldBackWired = true
        fs.gate = heldBack
        heldBack.onLine = { [weak self] l in self?.heldBackLine = l }
        heldBack.wake = { [weak self] in
            // A high-priority push lets Android run Ferry's network for a moment even while it's held back.
            guard let self, self.relayBase != nil, self.wakeBase != nil, let id = UserDefaults.standard.string(forKey: "beaconPhoneId"), let lt = self.phoneSecret(for: id) else { return }
            linkLog("held back: asking the relay to wake the phone"); self.relayWake(lt)
        }
        universal.heldBack = heldBack
    }
    /// nil: the phone app is too old to say; false: "All files access" is not allowed yet.
    public private(set) var phoneFiles: Bool?
    /// Called on the main thread when the link phone appears, goes or changes its file permission.
    public var onFilesChanged: (() -> Void)?
    public var filesOverLinkReady: Bool { session?.isClosed == false && phoneFiles != nil }
    /// Opens "All files access" for Ferry on the phone.
    public func askFilesPermission() { session?.send(["t": "fs_allow"]) }
    public var linkPhoneName: String { phoneName.isEmpty ? "Phone" : phoneName }

    // MARK: USB cable (preferred whenever the paired phone is plugged in)

    /// Set by the app: true while the Phone Files window needs the phone's MTP mode (files over the link come later).
    public var filesNeedMtp: () -> Bool = { false }
    /// Fast lane: a big file to the phone goes over the phone's file mode (MTP, ~40 MB/s) instead of the cable link
    /// (~15 MB/s: Android's accessory driver reads 16 KB at a time). Meanwhile everything else runs over Wi-Fi; when
    /// the copy ends the cable link comes back. Returns true when it took the file.
    public var fastLaneSend: ((URL) -> Bool)?
    public static let fastLaneMinBytes: Int64 = 300_000_000
    /// While true the cable stays in the phone's file mode (set by the fast lane).
    /// The person switched the phone to File transfer themselves. P1.14 A (owner, 12-13): Ferry's copies use it, and it
    /// holds until the phone is unplugged or leaves file mode itself; Ferry never switches it back (CablePick).
    /// Kept across launches (12-13: a Mac update relaunched Ferry and it switched the held pick back 6 s later). A pick
    /// saved while the phone was unplugged meanwhile is cleared by the first look (phone gone) or the phone's hello.
    public private(set) var userChoseFiles = UserDefaults.standard.bool(forKey: "usbUserPick") {
        didSet { if oldValue != userChoseFiles { UserDefaults.standard.set(userChoseFiles, forKey: "usbUserPick") } }
    }
    /// When the cable link last ended, and since when the phone has been gone from the Mac's USB (CablePick).
    private var cableEndedAt: Date?
    private var usbAbsentSince: Date?, lastUsbGap: TimeInterval = 0
    /// A pick read from the cable: the phone's hello can lag behind its own USB broadcast and still say "no pick".
    private var pickSeenOnCableAt = Date.distantPast
    /// Set by the app: Ferry's own file-mode copies are running; another app (Photos, Image Capture…) holds the phone.
    public var fileModeCopying: () -> Bool = { false }
    public var fileModeOutside: () -> Bool = { false }
    /// Set by the app: sends a file over the phone's file mode, which is already up. True: it took the file.
    public var fileModeSend: ((URL) -> Bool)?
    private var weLeftCableAt = Date.distantPast
    public var fastLane = false {
        didSet {
            if fastLane != oldValue {
                linkLog("fast lane: \(fastLane ? "on: big copy over the phone's file mode, the rest over Wi-Fi" : "off: back to the cable link")")
                if fastLane {
                    if transferActivity == nil {
                        transferActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated], reason: "Ferry fast-lane file transfer")
                    }
                    usbTickAt(0.05)
                } else if let a = transferActivity {
                    ProcessInfo.processInfo.endActivity(a)
                    transferActivity = nil
                }
            }
        }
    }
    public var canUseFastLane: Bool {
        // A live mirror stays on the cable: moving it mid-stream is the one switch a person would see.
        // Never while another send runs on the cable (leaving the link would cut it) or after the person chose File transfer.
        overUsb && !Self.macLocked && !fastLane && mirror == nil && !TransferBoard.shared.isBusy && !userChoseFiles
    }
    /// person: Ferry doesn't tap; the phone opens its USB choice and tells the person what to tap (FastLane.askPerson).
    /// A session is up (any route): the phone can be asked things.
    public var phoneReachable: Bool { session.map { !$0.isClosed } ?? false }
    public func askPhoneForFileMode(size: Int64, person: Bool = false) { session?.send(["t": "usb_files", "size": size, "person": person]) }
    /// From the last fast-lane check: Ferry on the phone taps File transfer itself (else the person does).
    public private(set) var phoneTapsFileMode = false

    // MARK: 12-13 phone → Mac big files: the person on the phone chose the fast lane, the Mac pulls (PhoneLane)

    /// Set by the app: starts pulling a phone file over its file mode. False: the lane can't take it now.
    public var lanePull: ((PhoneLane.Pull) -> Bool)?
    /// Each pull's state, kept 30 min: the phone asks again (lane_poll) when its link is back, since with no Wi-Fi in
    /// common there is no session to tell it on while the copy runs.
    private var laneStates: [String: (state: PhoneLane.State, why: String, at: Date)] = [:]
    /// The app reports a pull's progress or end; it reaches the phone now if a session is up, else on its next poll.
    public func laneResult(_ id: String, _ state: PhoneLane.State, why: String = "") {
        laneStates = laneStates.filter { Date().timeIntervalSince($0.value.at) < 1800 }
        laneStates[id] = (state, why, Date())
        linkLog("lane pull \(id.prefix(8)): \(state.rawValue)" + (why.isEmpty ? "" : " (\(why))"))
        session?.send(["t": "lane_done", "id": id, "state": state.rawValue, "why": why])
    }
    /// Where a pulled file is saved: Downloads, under a free name, as the link's receives are.
    public func laneDestination(_ name: String) -> URL { uniqueDownload(name) }
    /// A pulled file arrived complete: the same note as a file received over the link.
    public func laneReceived(_ url: URL, bytes: Int64) {
        linkLog("file received: \(url.lastPathComponent) (\(bytes) bytes) over the fast lane")
        if url.lastPathComponent.hasPrefix("ferrytest-") { DispatchQueue.global().async { linkLog("test: \(url.lastPathComponent) sha256 \(Self.sha256(of: url))") } }
        post(id: "file:" + url.path, title: "Received from \(phoneName)", body: url.lastPathComponent)
    }
    private var wifiAnswer: ((Bool) -> Void)?
    /// Asks the phone whether it is on a Wi-Fi network this Mac is on too (so the rest can move there). Main queue.
    public func phoneOnSameWifi(_ done: @escaping (Bool) -> Void) {
        wifiAnswer = done
        session?.send(["t": "wifi_q"])
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, let cb = self.wifiAnswer else { return }
            self.wifiAnswer = nil; linkLog("fast lane: the phone didn't say whether it's on Wi-Fi"); cb(false)
        }
    }
    /// True when one of this Mac's IPv4 interfaces is on the same subnet as `ip`.
    static func macSharesSubnet(with ip: String) -> Bool {
        var a = in_addr(); guard inet_pton(AF_INET, ip, &a) == 1 else { return false }
        var list: UnsafeMutablePointer<ifaddrs>?; guard getifaddrs(&list) == 0, let first = list else { return false }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), let nm = p.pointee.ifa_netmask,
                  !String(cString: p.pointee.ifa_name).hasPrefix("utun") else { continue }
            let mine = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let mask = nm.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if mine & mask == a.s_addr & mask, mine != a.s_addr, mask != 0 { return true }
        }
        return false
    }
    /// Deletes files on the phone (paths from its storage root) through the link's file service; then `done` on main.
    public func deletePhoneFiles(_ paths: [String], done: @escaping () -> Void) {
        guard !paths.isEmpty else { return done() }
        let fsc = fs
        DispatchQueue.global().async {
            for p in paths {
                do { _ = try fsc.call(["t": "fs_delete", "path": p]); linkLog("fast lane: removed the unfinished copy \(p)") }
                catch { linkLog("fast lane: no unfinished copy to remove at \(p) (\(error))") }
            }
            DispatchQueue.main.async { done() }
        }
    }
    /// The plain cable/Wi-Fi link send, never the fast lane (its fallback).
    public func sendOverLink(_ url: URL) { send(file: url, clip: false, lane: false) }
    var usbLinkOn: Bool { UserDefaults.standard.object(forKey: "usbLink") as? Bool ?? true }
    private var usbTimer: Timer?
    private var usbBusy = false
    private var usbPending: (serial: String, since: Date)?
    private var usbHealth = UsbHealth()
    private var usbFails: Int { usbHealth.fails }
    private var usbNextTry = Date.distantPast
    /// The phone said (over Wi-Fi) that it is plugged into a computer: lets the first switch happen before its serial is known.
    private var phoneSaysUsb = false
    private var usbSerial: String? {
        get { UserDefaults.standard.string(forKey: "phoneUsbSerial") }
        set { UserDefaults.standard.set(newValue, forKey: "phoneUsbSerial") }
    }
    public var overUsb: Bool { session?.transportKind == "usb" && session?.isClosed == false }

    func startUsbWatch() {
        usbTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.overUsb { self.usbHealth.checkStable(at: Date()) }
            self.usbTick(); self.checkAccessoryGate()
        }
        // P1.14: a plug, a mode change or the accessory appearing is acted on at once; the 5 s tick stays as the backstop.
        usbNotify = UsbNotify { [weak self] in self?.usbChanged() }
        if !(usbNotify?.start() ?? false) { linkLog("usb: no plug notifications; polling only") }
        usbTick()
    }
    private var usbNotify: UsbNotify?
    /// What the Mac sees on USB, logged only when it changes (at once on a plug notification, else every 5 s).
    func logUsbSeen() {
        DispatchQueue.global(qos: .utility).async {
            let phones = UsbAoa.describeAll().filter { !$0.hasPrefix("05ac:") }.sorted().joined(separator: "; ")
            DispatchQueue.main.async { [weak self] in
                guard let self, phones != self.usbSeen else { return }
                self.usbSeen = phones
                linkLog("usb seen: " + (phones.isEmpty ? "nothing" : phones))
            }
        }
    }
    /// USB changed: log what is there and tick shortly (a burst of interfaces arrives with one device: one tick).
    private func usbChanged() {
        guard !usbChangeQueued else { return }
        usbChangeQueued = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self else { return }
            self.usbChangeQueued = false
            self.logUsbSeen()
            self.usbTick()
            self.wired.lookNow()           // 12-15: the phone's tether is seen on the USB change, not on the next 2 s look
        }
    }
    private var usbChangeQueued = false
    /// A tick at a set moment (the end of a settle wait, a quick retry), instead of the next 2 s tick.
    private func usbTickAt(_ delay: TimeInterval) {
        usbTickTimer?.invalidate()
        usbTickTimer = Timer.scheduledTimer(withTimeInterval: max(0.05, delay), repeats: false) { [weak self] _ in self?.usbTick() }
    }
    private var usbTickTimer: Timer?
    /// P1.14: how long a freshly plugged phone must sit still (UsbSettle); what it learned is kept across launches.
    private var usbSettle = UsbSettle(finalPlugs: UserDefaults.standard.integer(forKey: "usbSettleFinalPlugs")) {
        didSet { if oldValue.finalPlugs != usbSettle.finalPlugs { UserDefaults.standard.set(usbSettle.finalPlugs, forKey: "usbSettleFinalPlugs")
            linkLog("usb: settle wait " + (usbSettle.trusted ? "short (\(UsbSettle.short) s) for a phone already in file mode" : "\(UsbSettle.long) s") + " from now (\(usbSettle.finalPlugs) plugs seen final)") } }
    }
    private var usbOpenRetries = 0

    /// The Mac's screen is locked. macOS (accessory security) then disables the USB port of any device that re-appears:
    /// a phone switched into or out of the cable link, or re-plugged in software, is cut off until it is unplugged.
    /// So Ferry never makes the phone re-appear while the Mac is locked; it keeps a cable link it already has.
    static var macLocked: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool ?? false) || (d["CGSSessionScreenIsLocked"] as? Int ?? 0) != 0
    }
    private var replugWhenUnlocked: String?
    private var lockNoted = false

    /// Test only (`door:<seconds>`, at most 15 min): the Mac acts as if the phone could not reach it over Wi-Fi or the
    /// cable, to test what works with Bluetooth alone. No wake packets, no cable switching, new connections dropped.
    private var doorUntil: Date?
    private var doorClosed: Bool {
        guard let d = doorUntil else { return false }
        if d > Date() { return true }
        doorUntil = nil; linkLog("test: link door open again")
        return false
    }

    private func usbTick() {
        if doorClosed { return }
        guard usbLinkOn, hasPairedPhone, !sleeping, !usbBusy, !adbInstaller.busy, Date() > usbNextTry else { return }   // adb: leave the phone alone
        // Test switch on (a second, Wi-Fi-only test phone): leave the cable and whatever phone is on it completely alone.
        if soloActive { return }
        // The phone is turning USB tethering on (its USB re-enumerates, briefly in other modes): switching the cable
        // now would fight it. And while Wired Internet runs, the cable is the internet's, not the link's.
        if Date() < tetherHoldUntil { return }
        switch wired.state { case .on, .starting: return; default: break }
        let locked = Self.macLocked
        if locked != lockNoted { lockNoted = locked; linkLog("usb: Mac \(locked ? "locked: no cable switching until it is unlocked" : "unlocked")") }
        if !locked, let why = replugWhenUnlocked { replugWhenUnlocked = nil; return replugInSoftware(why) }
        if let p = usbPending {
            if Date().timeIntervalSince(p.since) < 12 { return }
            usbPending = nil; usbFailed(); linkLog("usb: the phone did not answer on the cable"); return
        }
        // How long the phone is gone from the Mac's USB: a mode change makes it vanish for an instant, an unplug longer.
        let absent = UsbAoa.candidates().isEmpty && UsbAoa.findAccessoryInterface().map({ IOObjectRelease($0); return true }) != true
        if absent {
            if usbAbsentSince == nil { usbAbsentSince = Date() }
            else if Date().timeIntervalSince(usbAbsentSince!) >= CablePick.modeChangeGap && usbFails > 0 {
                // Physical unplug resets failure backoff so a newly plugged cable connects immediately.
                usbHealth.physicalUnplug(); usbNextTry = .distantPast
            }
        }
        else if let a = usbAbsentSince { lastUsbGap = Date().timeIntervalSince(a); usbAbsentSince = nil }
        // The person picked File transfer: the cable link ended and the phone came straight back in file mode. Read it
        // here too, since the phone's own message often has no link to travel on (no shared Wi-Fi).
        if !userChoseFiles, !absent, !overUsb, let ended = cableEndedAt {
            let fileMode = UsbAoa.describeAll().contains { d in d.contains("06/01") && (usbSerial.map { d.contains(" \($0) ") } ?? true) }
            // Only when the phone can't say it itself (no link at all): some phones' Charging is file mode with its
            // data locked, which looks the same from here (realme, 12-13). With a link up, the phone's word decides.
            let phoneCanSay = session.map { !$0.isClosed } ?? false
            let ferryCaused = fastLane || Date().timeIntervalSince(weLeftCableAt) < 10 || updateOverUsbAt != nil || phoneCanSay
            if CablePick.inferred(cableEndedAgo: Date().timeIntervalSince(ended), gap: lastUsbGap, fileMode: fileMode, ferryCaused: ferryCaused) {
                cableEndedAt = nil; userChoseFiles = true; pickSeenOnCableAt = Date()
                linkLog(String(format: "usb: File transfer was picked on the phone (seen on the cable: back in file mode %.1f s after the link ended); keeping it until the phone is unplugged or leaves file mode", Date().timeIntervalSince(ended)))
            } else if Date().timeIntervalSince(ended) >= CablePick.pickWindow || fileMode || ferryCaused { cableEndedAt = nil }
        }
        // The person picked File transfer on the phone: leave it so (Ferry's copies use it, the rest stays on Wi-Fi)
        // until it's unplugged or the phone leaves file mode. A mode change's brief gap is not an unplug.
        if userChoseFiles {
            if let a = usbAbsentSince {
                let gone = Date().timeIntervalSince(a)
                if CablePick.unplugged(absentFor: gone) {
                    userChoseFiles = false; linkLog("usb: phone unplugged; the cable link is used again next time")
                } else { usbTickAt(CablePick.modeChangeGap - gone + 0.1) }
            }
            return
        }
        let wantMtp = filesNeedMtp() || fastLane
        if overUsb {
            guard wantMtp else { return }
            linkLog("usb: \(fastLane ? "fast lane" : "Phone Files") needs the phone's file mode: leaving the cable link")
        }
        // A phone that just appeared in its normal mode isn't settled: realme's System UI, for one, puts it back in file
        // mode about 4 s after every plug-in, which would knock a fresh cable link straight off (and each extra
        // re-connection is another chance for macOS to block the port). Switch only once it has sat still for 6 s.
        // P1.14: the wait is UsbSettle's (6 s, or 1 s once this phone's file mode proved final); the tick comes exactly
        // when it ends rather than on the 2 s grid.
        var settledNow = false
        if !locked, !wantMtp, !overUsb, UsbAoa.findAccessoryInterface().map({ IOObjectRelease($0); return true }) != true {
            let sig = UsbAoa.describeAll().filter { !$0.hasPrefix("05ac:") }.sorted().joined(separator: ";")
            if UsbAoa.candidates().isEmpty { usbSettle.gone() }
            else if let ended = cableEndedAt, Date().timeIntervalSince(ended) < CablePick.pickWindow, sig.contains(" []") {
                // The cable link just ended and the phone is back but its USB interfaces aren't up yet: until they
                // are, nobody can tell a File transfer pick from anything else (12-13 07:26:21: switched it back here).
                usbTickAt(0.3); return
            } else {
                // Restarts whenever the phone shows up as a different USB device (a mode change).
                let left = usbSettle.wait(sig: sig, now: Date())
                if left > 0 { usbTickAt(left + 0.05); return }
                settledNow = true
            }
        } else { usbSettle.gone() }
        usbBusy = true
        let known = usbSerial, hint = phoneSaysUsb, leftAt = weLeftCableAt
        // Only a settled phone may be switched. The accessory may vanish between this look and the one below (the
        // link just ended): that is no licence to switch a phone that never sat still (12-13 07:26:21).
        let maySwitch = settledNow
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var opened: UsbAoa?, note = ""
            if locked {
                if !wantMtp, let svc = UsbAoa.findAccessoryInterface() {
                    do { opened = try UsbAoa(svc) } catch { note = "open failed: \(error.localizedDescription)" }
                }
            } else if wantMtp {
                // Once per switch: the phone re-opens the accessory for a moment while it leaves (its handshake
                // retries), and each extra reset looks like a new plug-in to the phone, after which realme puts it
                // back in its default mode, killing the File transfer it was just asked for (own run 12-13 14:29:43:
                // three resets in one second, the copy failed after 0 bytes).
                if Date().timeIntervalSince(leftAt) > 4, UsbAoa.findAccessoryInterface().map({ IOObjectRelease($0); return true }) == true {
                    DispatchQueue.main.async { self?.weLeftCableAt = Date() }
                    self?.hid.stopNow()
                    UsbAoa.leaveAccessoryMode()
                }
            } else if let svc = UsbAoa.findAccessoryInterface() {
                do { opened = try UsbAoa(svc) } catch { note = "open failed: \(error.localizedDescription)" }
            } else {
                let c = UsbAoa.candidates()
                let pick = known.flatMap { c.contains($0) ? $0 : nil } ?? (hint && c.count == 1 ? c.first : nil)
                // The person's pick may have come in while this ran: it wins.
                let picked = DispatchQueue.main.sync { self?.userChoseFiles ?? true }
                if !maySwitch || picked { note = "look again" }
                else if let p = pick { note = UsbAoa.switchPhone(serial: p) ? "switched the phone to the cable link" : "phone did not take the switch" }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.usbBusy = false
                if note == "look again" { note = ""; self.usbTickAt(0.3) }
                if !note.isEmpty { linkLog("usb: \(note)") }
                if note.hasPrefix("switched") {
                    if settledNow { self.usbSettle.switched(now: Date()) }
                    // The accessory's arrival is notified; these ticks are the backstop for a missed notification.
                    for d in [0.6, 1.2, 2.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.usbTick() } }
                }
                // P1.14: "Failed to create IOUSBHostInterface" right after the accessory appears (macOS still setting
                // it up): try again in 0.4 s, up to 3 times, not after the next tick.
                if note.hasPrefix("open failed") {
                    if self.usbOpenRetries < 3 { self.usbOpenRetries += 1; self.usbTickAt(0.4) }
                } else if opened != nil { self.usbOpenRetries = 0 }
                guard let u = opened else { return }
                if known != nil, !u.serial.isEmpty, u.serial != known {      // some other phone in Ferry's accessory mode
                    linkLog("usb: accessory is not the paired phone"); u.close(); self.usbNextTry = Date().addingTimeInterval(30); return
                }
                self.usbPending = (u.serial, Date())
                self.server.accept(UsbTransport(u, skipBlindStaleClear: self.usbHealth.shouldSkipStaleClear))
            }
        }
    }

    /// When the phone was last on this Mac's USB (any mode): a blocked port with a charger only is not our business.
    /// Kept across launches: after a restart with the port still dead, the "re-plug" note must still show.
    private var phoneOnUsbAt = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "phoneOnUsbAt")) {
        didSet {    // saved at most once a minute (compared with the last saved time, not the last tick's)
            if phoneOnUsbAt.timeIntervalSince1970 - UserDefaults.standard.double(forKey: "phoneOnUsbAt") > 60 {
                UserDefaults.standard.set(phoneOnUsbAt.timeIntervalSince1970, forKey: "phoneOnUsbAt")
            }
        }
    }
    /// When the phone last said over Wi-Fi that it left a USB host (unplugged). A later "on a USB host" is then some other
    /// computer or car, not this Mac's dead port. Kept across launches, like phoneOnUsbAt.
    private var phoneUsbDetachAt = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "phoneUsbDetachAt")) {
        didSet { UserDefaults.standard.set(phoneUsbDetachAt.timeIntervalSince1970, forKey: "phoneUsbDetachAt") }
    }
    private var gateNoted = false
    private var smsCheck = false
    private var dataLostSince: Date?
    /// The Mac's port dropped the phone's USB data with the cable still in (see UsbAoa.dataLostWithCableIn).
    /// Nothing in software brings it back; the person re-plugs.
    private func checkAccessoryGate() {
        if !UsbAoa.candidates().isEmpty || UsbAoa.findAccessoryInterface().map({ IOObjectRelease($0); return true }) == true
            || WiredInternet.phoneIsSharing() || overUsb { phoneOnUsbAt = Date() }
        // Second sign, for ports whose USB2 state stays "active" with nothing behind it (seen 12-10 16:04): the phone says
        // over Wi-Fi that it is on a USB host, yet the Mac sees no USB device but its own.
        // Only while the phone has not been unplugged since it was last on this Mac's USB: plugged into another host
        // later, it would otherwise read as this Mac's port losing it (finding 6, 12-10 review).
        let phoneSaysHostButMacSeesNone = phoneSaysUsb && session != nil && !overUsb && phoneUsbDetachAt < phoneOnUsbAt
            && UsbAoa.describeAll().allSatisfy { $0.hasPrefix("05ac:") }
        guard let port = UsbAoa.dataLostWithCableIn() ?? (phoneSaysHostButMacSeesNone ? "USB port" : nil) else {
            if gateNoted { linkLog("usb: the phone's USB data is back"); gateNoted = false; rebuildMenu() }
            dataLostSince = nil; return
        }
        // A port with only a charger in is not our business: only a phone seen on this Mac's USB lately (10 min; 6 h when
        // the phone itself says it sits on a USB host that this Mac can't see) counts.
        guard gateNoted || Date().timeIntervalSince(phoneOnUsbAt) < (phoneSaysHostButMacSeesNone ? 6 * 3600 : 600) else { return }
        if dataLostSince == nil { dataLostSince = Date() }
        guard !gateNoted, Date().timeIntervalSince(dataLostSince!) > 8 else { return }
        gateNoted = true; rebuildMenu()
        linkLog("usb: the Mac's \(port) lost the phone's USB data with the cable still in; needs a re-plug")
        let lastTold = UserDefaults.standard.double(forKey: "usbGateToldAt")
        if Date().timeIntervalSince1970 - lastTold < 15 * 60 { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "usbGateToldAt")
        let c = UNMutableNotificationContent()
        c.title = "The phone's USB connection dropped"
        c.body = "Unplug the cable from the Mac and plug it back in. Ferry keeps working over Wi-Fi meanwhile."
        center.add(UNNotificationRequest(identifier: "usbgate", content: c, trigger: nil))
        if isViewLoadedHub { hub.note(c.title) }
    }

    /// What only the person can do right now, for the hub's "Needs you" box (owner's rule: a manual step must be obvious).
    /// Each: what to do and why, and an optional button that starts it.
    public var fastLaneAsk: String? { didSet { rebuildMenu() } }
    lazy var laneAsk = LaneAsk(link: self)
    /// The status line is the faster lane's "other features pause" (D), kept until the copy ends.
    public var fastLanePausesAll: Bool { fastLaneAsk?.hasPrefix(CableCopy.pausedLine) == true }

    // MARK: P1.14 D: a big copy on the cable link with no Wi-Fi in common, and the faster-lane choice

    /// The files of the current cable-link copy the faster lane may take over.
    private var fasterOffer: [URL] = []
    /// Set by the app: run these over the phone's file mode (FastLane.sendWithoutWifi).
    public var fasterLaneRun: (([URL]) -> Void)?
    public func offerFasterLane(_ urls: [URL]) {
        fasterOffer = urls; fasterOfferSince = Date()
        linkLog("cable: big copy over the cable link (no Wi-Fi in common); offered the faster lane")
        rebuildMenu()
        watchFasterOffer()
    }
    private func watchFasterOffer() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, !self.fasterOffer.isEmpty else { return }
            if !TransferBoard.shared.isBusy && Date().timeIntervalSince(self.fasterOfferSince) > 3 { self.fasterOffer = []; self.rebuildMenu(); return }
            self.watchFasterOffer()
        }
    }
    private var fasterOfferSince = Date()
    /// Files moved from the cable link to the faster lane: their link sends stop without counting as failed.
    private let movedLock = NSLock()
    private var movedRids = Set<String>()
    private func wasMoved(_ rid: String) -> Bool { movedLock.withLock { movedRids.contains(rid) } }
    @objc func useFasterLane() {
        let urls = fasterOffer; fasterOffer = []
        guard !urls.isEmpty, let run = fasterLaneRun else { rebuildMenu(); return }
        let paths = Set(urls.map(\.path))
        let rids = sendsByRid.filter { !$0.value.done && paths.contains($0.value.url.path) }.map(\.key)
        movedLock.withLock { movedRids.formUnion(rids) }
        linkLog("cable: the person chose the faster lane for \(urls.count) file(s); other features pause until it ends")
        rebuildMenu()
        // Let the link sends stop (they check between chunks), then the phone goes to file mode.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { run(urls) }
    }
    var needsYou: [(text: String, button: String?, action: Selector?)] {
        var a: [(String, String?, Selector?)] = []
        if let f = fastLaneAsk { a.append((f, nil, nil)) }
        if let h = heldBackLine { a.append((h, nil, nil)) }
        if !fasterOffer.isEmpty, fastLaneAsk == nil { a.append((CableCopy.slowerLine, CableCopy.fasterButton, #selector(useFasterLane))) }
        if gateNoted { a.append(("The cable's data connection dropped. Unplug the cable from the Mac and plug it back in; Wi-Fi carries on meanwhile.", nil, nil)) }
        // Owner's decision: phone control is the one switch Ferry asks for, so it is shown until on. Other extras
        // (all-files access) are asked only when used.
        if session != nil && phoneNeedsReinstall {
            a.append(("Ferry on the phone can't be updated in place (it was signed with another key). Uninstall it on the phone, then install it again from this Mac, once.", nil, nil))
        }
        if let n = nightCut {
            a.append((n.line(), session != nil ? "Show on Phone" : nil, session != nil ? #selector(askPhoneNight) : nil))
        }
        if let h = presenceHint { a.append((h, nil, nil)) }
        if session != nil && phoneBatteryFlipped {
            a.append(("Android switched Ferry on the phone back to “optimised” battery use (some phones do this after updates), so the Mac can lose the phone while it sleeps. Allow it again.", "Show on Phone", #selector(askPhoneBattery)))
        }
        // D10: phone control powers both Phone Screen control and automatic phone -> Mac clipboard (Android 10+ rule),
        // so surface plainly whenever it is paused or off while connected.
        if session != nil && !phoneInput && phonePaused {
            a.append(("Auto clipboard (phone → Mac) paused for a payment app. Android lets only you turn it back on: tap Resume on your phone's notification, or hold both volume keys if Ferry is the Accessibility shortcut.", "Show on Phone", #selector(askPhoneInput)))
        } else if session != nil && !phoneInput {
            a.append(("Auto clipboard (phone → Mac) is off because “Ferry: use from Mac” is turned off on your phone. Mac → phone still syncs automatically.", "Turn On", #selector(askPhoneInput)))
        }
        return a
    }
    @objc func askPhoneInput() { session?.send(["t": "input_setup"]) }
    /// The Ferry window's "Your Devices": the same list as the menu's Your Ferry Devices (click one to remove it).
    @objc func showDevices() {
        guard let m = family.menuItem().submenu else { return }
        m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    // MARK: P5.1 the Mac's setup in one list (MacSetup in LinkCore; the hub shows it above Needs you)

    /// Mac notifications for Ferry, read when the hub refreshes (macOS answers asynchronously).
    private(set) var macNotifications: MacSetup.Ask = .notAsked
    func readMacNotifications() {
        center.getNotificationSettings { [weak self] st in
            let a: MacSetup.Ask = st.authorizationStatus == .notDetermined ? .notAsked
                : [.authorized, .provisional].contains(st.authorizationStatus) ? .allowed : .denied
            DispatchQueue.main.async {
                guard let self, self.macNotifications != a else { return }
                self.macNotifications = a
                if self.isViewLoadedHub { self.hub.refresh() }
            }
        }
    }
    var macSetup: MacSetup.State {
        let bt: MacSetup.Ask = CBManager.authorization == .allowedAlways ? .allowed
            : CBManager.authorization == .notDetermined ? .notAsked : .denied
        return MacSetup.State(paired: hasPairedPhone, notifications: macNotifications, openAtLogin: loginItemOn,
                              bluetooth: bt, accessibility: AXIsProcessTrusted())
    }
    /// The button of a setup step.
    @objc func setupStep(_ sender: NSButton) {
        guard let id = MacSetup.Id(rawValue: sender.identifier?.rawValue ?? "") else { return }
        linkLog("setup: \(id.rawValue) button")
        func open(_ u: String) { if let url = URL(string: u) { NSWorkspace.shared.open(url) } }
        switch id {
        case .pair: pair()
        case .notifications:
            if macNotifications == .notAsked {
                center.requestAuthorization(options: [.alert, .sound]) { [weak self] ok, _ in
                    linkLog("notification auth (setup): \(ok)"); DispatchQueue.main.async { self?.readMacNotifications() }
                }
            } else {
                open("x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(Bundle.main.bundleIdentifier ?? "")")
            }
        case .login: if !loginItemOn { toggleLoginItem() }
        case .bluetooth:
            if CBManager.authorization == .notDetermined { refreshMacBeacon(allowPrompt: true) }
            else { open("x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") }
        case .accessibility:
            if !AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) {
                open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
            }
        }
        // Allowing happens in macOS's own box or page: look again when the person comes back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.readMacNotifications(); self?.rebuildMenu() }
    }
    /// P0.2: set when the phone refused an update for a key mismatch; no more update tries until the next launch.
    var phoneNeedsReinstall = false { didSet { if oldValue != phoneNeedsReinstall { rebuildMenu() } } }
    /// P1.1: the phone's latest night cut, kept across launches until a night without one or the person acts on it.
    var nightCut: NightCutNote? = {
        UserDefaults.standard.data(forKey: "nightCut").flatMap { try? JSONDecoder().decode(NightCutNote.self, from: $0) }
    }() {
        didSet {
            if let n = nightCut, let d = try? JSONEncoder().encode(n) { UserDefaults.standard.set(d, forKey: "nightCut") }
            else { UserDefaults.standard.removeObject(forKey: "nightCut") }
            if oldValue != nightCut { rebuildMenu() }
        }
    }
    /// Opens the setting on the phone; the line counts as dealt with (it comes back after another cut).
    @objc func askPhoneNight() { session?.send(["t": "night_setup"]); nightCut = nil }
    @objc func askPhoneBattery() { session?.send(["t": "battery_setup"]) }
    /// P1.6: the phone was allowed to run in the background once and is "optimised" now.
    var phoneBatteryFlipped = false { didSet { if oldValue != phoneBatteryFlipped { rebuildMenu() } } }

    /// The cable session ended without opening (phone app not answering or unstable cable/port): exponential backoff
    /// (5 s → 10 → 20 → 40 → 80 → 160 → 300 s) stops minute-by-minute retry storms; physical unplug resets it.
    private func usbFailed() {
        let res = usbHealth.handshakeFailed(at: Date())
        usbNextTry = res.nextTry
        if res.backoff > 5 { linkLog(String(format: "usb: retry backoff %.0f s (fail %d)", res.backoff, res.fails)) }
        // The phone isn't taking the cable (e.g. its app was reinstalled and lost the USB permission, or crashed):
        // re-plug it in software. Skip when macOS already dropped USB data on this port.
        if !gateNoted && res.shouldReplug { replugInSoftware("the phone isn't taking the cable") }
    }

    /// Android hands a re-plugged accessory to Ferry afresh (permission included); a stale one never opens again.
    private func replugInSoftware(_ why: String) {
        if Self.macLocked {
            linkLog("usb: re-plug (\(why)) waits for the Mac to be unlocked")
            replugWhenUnlocked = why; return
        }
        linkLog("usb: re-plugging the phone in software (\(why))")
        hid.stopNow()
        usbBusy = true
        // The phone comes back in its default USB mode, which may be File transfer: that is Ferry's doing, not a tap.
        weLeftCableAt = Date()
        DispatchQueue.global().async { [weak self] in
            UsbAoa.leaveAccessoryMode()
            DispatchQueue.main.async {
                guard let self else { return }
                self.weLeftCableAt = Date(); self.usbBusy = false
                self.usbNextTry = max(self.usbNextTry, Date().addingTimeInterval(2))
            }
        }
    }
    /// When an update went to the phone over the cable (CableAfterUpdate: its new copy reopens the cable).
    private var updateOverUsbAt: Date?
    /// The fallback: re-plug only if the cable isn't back (an older phone app that can't reopen the old accessory).
    private func cableAfterUpdateCheck(after: TimeInterval, waitedOnce: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
            guard let self else { return }
            switch CableAfterUpdate.check(cableUp: self.overUsb, opening: self.usbPending != nil || self.usbBusy, waitedOnce: waitedOnce) {
            case .done: linkLog("usb: the cable is back after the update without a re-plug")
            case .waitMore(let t): self.cableAfterUpdateCheck(after: t, waitedOnce: true)
            case .replug: self.replugInSoftware("the phone app restarted after its update and the cable didn't come back")
            }
        }
    }

    /// A one-packet nudge to the phone's last address so it reconnects now (app start, Mac wake, and every 20 s while
    /// the phone is away), instead of when its own retry timer comes round.
    private var wakeTimer: Timer?
    /// Universal Control: the Mac's pointer and keyboard carry on onto the phone past the right edge of the screen.
    lazy var universal: UniversalControl = { let u = UniversalControl(send: { [weak self] m in self?.session?.send(m) },
                                          canStart: { [weak self] in
                                              guard let self, self.session != nil else { return false }
                                              if !self.phoneInput { linkLog("universal control: the phone's control service is off"); self.controlWanted = true; return false }
                                              if self.phoneInCall { linkLog("universal control: not during a phone call"); return false }
                                              return self.mirror == nil
                                          }); u.hid = hid; u.cablePhone = { [weak self] in !(self?.usbSeen ?? "").isEmpty }
                                          u.nameNow = { [weak self] in self?.phoneName ?? "" }; return u }()
    private var usbWatch: Timer?
    private var usbSeen: String?
    func wakePhone() {
        guard session == nil, !doorClosed, let host = UserDefaults.standard.string(forKey: "phoneHost") else { return }
        wake(host: host)
        if case .on = wired.state, !wired.phoneAddress.isEmpty, wired.phoneAddress != host { wake(host: wired.phoneAddress) }
    }
    func wake(host: String) {
        guard session == nil else { return }
        let c = NWConnection(host: NWEndpoint.Host(host), port: 47131, using: .udp)
        c.start(queue: .global())
        c.send(content: wakeMessage().data(using: .utf8), completion: .contentProcessed { _ in c.cancel() })
    }
    /// SECURITY.md fix 7: the wake carries a tag made with the last phone's pairing secret (plain "ferry-wake" if none).
    func wakeMessage(privnet: Bool = false) -> String {
        let id = session?.peerId ?? UserDefaults.standard.string(forKey: "phoneHostId")
            ?? UserDefaults.standard.string(forKey: "beaconPhoneId") ?? ""
        guard let lt = phoneSecret(for: id) else {
            if Date().timeIntervalSince(unsignedWakeLogged) > 600 {
                unsignedWakeLogged = Date(); linkLog("wake: no pairing secret for the phone \(id.prefix(8)); sending it unsigned")
            }
            return privnet ? "ferry-wake privnet" : "ferry-wake"
        }
        return WakeTag.message(secret: lt, privnet: privnet)
    }

    // MARK: SECURITY fix 3: secrets in the Keychain

    /// SECURITY fix 3 UNDONE 12-13: macOS ties a Keychain item to the exact build of an app that has no paid Apple team
    /// id, so every Ferry update asked for the Mac password before any phone could link (night 1: the Mac stayed
    /// unlinked behind a prompt on a locked screen). Secrets live in their 0600 files again. A Mac that moved them
    /// reads them back once (one prompt, answered whenever the person is there), writes them to the files, deletes the
    /// Keychain items and restarts; nothing goes into the Keychain any more.
    let vault = SecretVault(keychain: nil)
    /// The keyring key read from the Keychain at launch (unused now: kept for DeviceFamily).
    var vaultIdentity: Data?
    /// The keyring file says its key is in the Keychain and it hasn't come back yet: the keyring runs in memory and
    /// leaves the file alone until the move back.
    var keyringFileUnsafe = false

    public func start() {
        TransferBoard.shared.cancelAllHandler = { [weak self] in self?.cancelAllTransfers() }
        let kURL = DeviceFamily.keyringURL
        let fileId = Keyring.fileIdentity(kURL)
        let pairsMarked = store.vaultEntries().filter { $0.value.marked }.map { String($0.key.dropFirst(SecretVault.pairPrefix.count)) }
        let keyMarked = fileId.inKeychain && fileId.key == nil
        keyringFileUnsafe = keyMarked
        store.applyLoad(vault, nil)
        startLink()                     // never waits on the Keychain
        guard keyMarked || !pairsMarked.isEmpty else { return }
        linkLog("keychain: moving \(pairsMarked.count + (keyMarked ? 1 : 0)) secrets back to Ferry's files (macOS may ask once)")
        moveBackFromKeychain(pairs: pairsMarked, key: keyMarked, keyringURL: kURL, attempt: 1)
    }

    /// Blocking reads on the Keychain queue (a prompt may wait for hours); retried every 5 min after a refusal.
    private func moveBackFromKeychain(pairs: [String], key: Bool, keyringURL: URL, attempt: Int) {
        let kc = KeychainStore(), store = self.store
        FileStore.keychainQueue.async { [weak self] in
            var got: [String: Data] = [:], gone: [String] = [], failed: String?
            for id in pairs {
                switch kc.read(SecretVault.pairPrefix + id) {
                case .ok(let d): got[id] = d
                case .missing: gone.append(id)
                case .failed(let why): failed = why
                }
                if failed != nil { break }
            }
            var keyRaw: Data?, keyGone = false
            if failed == nil, key {
                switch kc.read(SecretVault.identityAccount) {
                case .ok(let d): keyRaw = d
                case .missing: keyGone = true
                case .failed(let why): failed = why
                }
            }
            if let failed {
                linkLog("keychain: couldn't read the secrets back (\(failed)); trying again in 5 min (try \(attempt))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 300) {
                    self?.moveBackFromKeychain(pairs: pairs, key: key, keyringURL: keyringURL, attempt: attempt + 1)
                }
                return
            }
            store.restoreSecrets(got, forget: gone)
            if key {
                let list = (try? Data(contentsOf: keyringURL)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: String] }?["list"]
                var o: [String: String] = [:]
                if let list { o["list"] = list }
                if let keyRaw { o["identity"] = keyRaw.base64EncodedString() }      // missing: a new key next launch, as before
                if let d = try? JSONSerialization.data(withJSONObject: o) {
                    try? d.write(to: keyringURL, options: .atomic)
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: keyringURL.path)
                }
            }
            for id in got.keys { kc.delete(SecretVault.pairPrefix + id) }
            if keyRaw != nil { kc.delete(SecretVault.identityAccount) }
            linkLog("keychain: \(got.count + (keyRaw != nil ? 1 : 0)) secrets back in Ferry's files"
                    + (gone.isEmpty && !keyGone ? "" : "; \(gone.count + (keyGone ? 1 : 0)) were not in the Keychain (pair again)")
                    + "; restarting Ferry to use them")
            DispatchQueue.main.async { Self.relaunch() }
        }
    }

    static func relaunch() {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 2; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    /// The `keychain` test hook: where secrets live and the last error, never the values.
    func keychainHook() {
        let sum = vault.summary
        linkLog("keychain: secrets in \(sum.place); \(sum.keychainItems) Keychain items; usable \(vault.usable); keyring key "
                + (keyringFileUnsafe ? "unread this run" : "ok") + "; last error: \(vault.lastError ?? "none")")
    }

    private func startLink() {
        family.keyring.onNewIdentity = { [weak self] raw in
            guard let self else { return }
            self.vault.store(SecretVault.identityAccount, raw, queue: FileStore.keychainQueue) { [weak self] ok in
                if ok { self?.family.keyring.markIdentityInKeychain(raw) }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in self?.stop() }
        removeLeftoverParts()
        privnet.resumeAfterLaunch()     // step 4: the last run left the Mac on the phone's network: go back
        _ = universal                                        // starts watching the screen edge
        let d = UserDefaults.standard
        if d.string(forKey: "macId") == nil { d.set(UUID().uuidString, forKey: "macId") }
        server = LinkServer(macId: d.string(forKey: "macId")!, macName: Host.current().localizedName ?? "Mac", store: family.keyring)
        family.start(server)
        server.holdNewSessions = true      // read only once attach() has set the handlers: the phone's first message says what it allows
        server.onSession = { [weak self] s in DispatchQueue.main.async { self?.attach(s); s.startReading() } }
        server.onPaired = { [weak self] name in DispatchQueue.main.async {
            self?.pairPanel?.close()
            self?.pairPanel = nil
            self?.post(id: "paired", title: "Paired with \(name)", body: "Your phone will reconnect by itself from now on.")
        } }
        do { try server.start() } catch { linkLog("listen failed: \(error)") }
        macBeacon.onState = { [weak self] st in self?.session?.send(["t": "mac_beacon_state", "state": st]) }
        macBeacon.onMessage = { [weak self] m in self?.bleMessage(m) }
        // Step 4 over step 2: with no link, the private-network request and its answers go over Bluetooth, but only
        // while the beacon can carry them (advertising with a paired phone's token).
        privnet.sideChannel = { [weak self] m in
            guard let self, self.macBeacon.state == "advertising" else { return false }
            self.macBeacon.bleSend(m, force: true); return true
        }
        refreshMacBeacon(allowPrompt: false)
        // Ferry just started (login, update, reboot): if the phone is near but not linked, ask it to try the link now.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.bleWake("Ferry started") }
        wired.onChange = { [weak self] in self?.wiredSpeedTicker(); self?.rebuildMenu(); self?.refreshWiredLine()
            for d in [1.0, 3.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self?.refreshWiredLine() } } }
        wired.onUp = { [weak self] phoneIp in
            // The cable now carries IP, not the accessory link: wake the phone on its cable address so the Ferry link
            // comes back over the same wire (the phone connects to whoever woke it).
            guard let self else { return }
            for d in [0.2, 1.0, 3.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { self.wake(host: phoneIp) } }
            self.askLinkOntoTether()       // C: a Wi-Fi session moves onto the cable too
        }
        wired.start()
        refreshLoginCache()
        startUsbWatch()
        wakePhone()
        // The phone ignores a wake while it still holds the old session (a quick quit-and-reopen): say it again shortly.
        for d in [0.6, 1.5, 4.0, 8.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.wakePhone() } }
        wakeTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.wakePhone(); self?.relayTick() }
        // What the Mac sees on USB, logged only when it changes: the record to explain a cable that "drops".
        usbWatch = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.logUsbSeen(); self?.refreshWiredLine() }
        quickShare.onAsk = { [weak self] id, from, summary, pin in self?.askQuickShare(id, from, summary, pin) }
        quickShare.onDone = { [weak self] id, files, text, error in self?.quickShareDone(id, files, text, error) }
        if quickShareOn { quickShare.start() }
        isViewLoadedHub = true
        // The one-screen hub greets a launch the person made. Not at login (Mac apps start quietly in the menu bar
        // then), and not for test runs (FERRY_QUIET: tests must never put a window on the owner's screen).
        let ev = NSAppleEventManager.shared().currentAppleEvent
        setUpLoginItem()
        watchBrowsers()
        // A login item started by macOS (SMAppService) may arrive without the old login-item Apple event;
        // tighten uptime check to 3 min so manually reopening Ferry 5–14 min after boot still shows the Hub window.
        let atLogin = (ev?.eventID == kAEOpenApplication && ev?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem)
            || (SMAppService.mainApp.status == .enabled && ProcessInfo.processInfo.systemUptime < 180)
        if atLogin { linkLog("launch: at login (no window)") }
        if !atLogin && ProcessInfo.processInfo.environment["FERRY_QUIET"] == nil {
            DispatchQueue.main.async { [weak self] in self?.showHub() }
        }

        center.delegate = self
        let reply = UNTextInputNotificationAction(identifier: "REPLY", title: "Reply", options: [], textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        replyActionShared = reply
        baseNotifCategories = [
            UNNotificationCategory(identifier: "PHONE_REPLY", actions: [reply], intentIdentifiers: [], options: [.customDismissAction]),
            UNNotificationCategory(identifier: "PHONE", actions: [], intentIdentifiers: [], options: [.customDismissAction]),
            UNNotificationCategory(identifier: "QS", actions: [UNNotificationAction(identifier: "ACCEPT", title: "Accept", options: []),
                                                             UNNotificationAction(identifier: "DECLINE", title: "Decline", options: [.destructive])],
                                   intentIdentifiers: [], options: [.customDismissAction]),
            UNNotificationCategory(identifier: "CALL", actions: [UNNotificationAction(identifier: "ANSWER", title: "Answer on Phone", options: []),
                                                               UNNotificationAction(identifier: "DECLINE", title: "Decline", options: [.destructive])],
                                   intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "JOIN", actions: [UNNotificationAction(identifier: "ADD", title: "Add", options: []),
                                                               UNNotificationAction(identifier: "DONT", title: "Don't Add", options: [.destructive])],
                                   intentIdentifiers: [], options: [.customDismissAction]),
            UNNotificationCategory(identifier: "OTP", actions: [UNNotificationAction(identifier: "COPY", title: "Copy Code", options: [])], intentIdentifiers: [], options: []),
        ]
        center.setNotificationCategories(baseNotifCategories)
        center.requestAuthorization(options: [.alert, .sound]) { ok, e in linkLog("notification auth: \(ok) \(e.map { "\($0)" } ?? "")") }

        let clipTimer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.pollClipboard() }
        RunLoop.main.add(clipTimer, forMode: .common)
        // Finder/Services menu: "Send to Phone with Ferry" and "Send with Quick Share".
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
        // Files dropped on the menu-bar icon go to the phone.
        if let w = item.button?.window { w.registerForDraggedTypes([.fileURL]); w.delegate = self }
        // Mac sleep: tell the phone first so it reconnects quickly after wake instead of waiting out a dead socket.
        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.sleeping = true
            self.session?.send(["t": "mac_sleep"])
            linkLog("mac going to sleep")
        }
        ws.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.sleeping = false
            linkLog("mac woke")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.wakePhone(); self?.bleWake("Mac woke") }
        }
        startNetMonitor()
        syncFocusTimer()
        // Opening Ferry again while it runs: the second copy asks this one to show its window, then exits.
        DistributedNotificationCenter.default().addObserver(forName: .init("io.github.ferry-mtp.show"), object: nil, queue: .main) { [weak self] _ in
            NSApp.activate(ignoringOtherApps: true); self?.showHub()
        }
        // Test hook only: any local process could otherwise ring the phone or send it files.
        // Enable with: defaults write io.github.ferry-mtp.Ferry linkTestHook -bool YES
        if UserDefaults.standard.bool(forKey: "linkTestHook") {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(command(_:)), name: .init("dev.ferrylink.cmd"), object: nil)
        }
        item.autosaveName = "FerryLink"     // keeps the spot the user ⌘-drags it to (next to the clock is hidden last)
        registerHotKey()
        updater.onResult = { [weak self] r, manual in self?.updateResult(r, manual: manual) }
        updater.start()
        rebuildMenu()
        linkLog("Ferry link started; paired phones: \(store.pairs.count)")
        StallWatch.start()
    }

    // MARK: session

    /// Test only (`solo:<phone id>`): while set, other phones are told the Mac quit, so a second test phone keeps the link.
    /// Kept across relaunches (a redeploy mid-test must not let the real phone back in and update it); `solo:off` clears it.
    /// Fail-safe: honoured only in a test launch (FERRY_QUIET) and for 2 hours after it was set, so a forgotten switch
    /// can never keep the owner's own phone off the link.
    var soloPhone: String? = {
        let d = UserDefaults.standard
        guard ProcessInfo.processInfo.environment["FERRY_QUIET"] != nil, let id = d.string(forKey: "testSolo"),
              Date().timeIntervalSince1970 - d.double(forKey: "testSoloAt") < 2 * 3600 else { d.removeObject(forKey: "testSolo"); return nil }
        return id
    }() {
        didSet {
            UserDefaults.standard.set(soloPhone, forKey: "testSolo"); UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "testSoloAt")
            soloSetAt = soloPhone == nil ? nil : Date()
        }
    }
    private var soloSetAt: Date? = UserDefaults.standard.string(forKey: "testSolo") == nil ? nil
        : Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: "testSoloAt"))
    private var soloActive: Bool {
        guard soloPhone != nil, let at = soloSetAt, Date().timeIntervalSince(at) < 2 * 3600 else {
            if soloPhone != nil { linkLog("solo: expired after 2 hours; every phone may connect again"); soloPhone = nil }
            return false
        }
        return true
    }

    private var busyLogged: [String: Date] = [:]

    /** A phone turned away still says what it logged while it had no link (its held lines): keep those, nothing else. */
    private func keepWaitingPhoneLogs(_ s: Session) {
        let name = s.peerName
        s.onMessage = { m in
            guard m["t"] as? String == "log", let t = m["m"] as? String else { return }
            linkLog("phone (waiting) \(name): \(t)")
        }
    }

    // ---------------------------------------------------------------- P3.4: the relay rung of the ladder
    /// The relay's address (Settings: "Far-Apart Relay…", hook `relay:<url>`); nil = far apart is off.
    var relayBase: URL? {
        guard let v = UserDefaults.standard.string(forKey: "relayURL"), let u = URL(string: v), RelayTransport.allowed(u) else { return nil }
        return u
    }
    /// P3.8 (12-13): where wake pushes and the phone's push target go: the first relay ever set ("wakeURL"), kept when
    /// the person points the rooms at their own relay later (only the project's Worker has the push key). A Mac from
    /// before 12-13 has none kept yet: the room relay, as before, until a relay is next set.
    var wakeBase: URL? {
        guard let v = RelayWake.address(stored: UserDefaults.standard.string(forKey: RelayWake.defaultsKey),
                                        relay: UserDefaults.standard.string(forKey: "relayURL")),
              let u = URL(string: v), RelayTransport.allowed(u) else { return nil }
        return u
    }
    /// The Mac's open room, waiting for the phone (only while there is no link at all).
    private var relayWait: RelayTransport?
    /// The phone id relayWait's room is for.
    private var relayWaitFor: String?
    /// P3.5: the direct-path draft's state (DirectWiring.swift); does nothing unless "directPath" is on.
    var direct = DirectWiring()
    /// P3.4: Phone Screen and big files held while far apart (FarGuardWiring.swift).
    var far = FarHold()
    /// Every 20 s (with the wake timer): no link and a relay set → keep one room open for the last phone. The phone
    /// tries the relay only after its nearby tries fail, and a nearby link replaces a relay session at once.
    func relayTick() {
        directRetryTick()                   // P3.5
        // 12-13: also while another phone holds the Mac, a room stays open for the main phone (the last one plugged in).
        // Before, the CMF at home on Wi-Fi held the Mac and the owner's realme on mobile data had no way back at all.
        // A main phone without a code-pairing secret must not leave the beacon phone without a room (RelayRoomFor).
        let wantId = RelayRoomFor.id(sessionPeer: session?.peerId, primary: UserDefaults.standard.string(forKey: "primaryPhone"),
                                     beacon: UserDefaults.standard.string(forKey: "beaconPhoneId"), hasSecret: { self.phoneSecret(for: $0) != nil })
        guard let base = relayBase, let id = wantId, !sleeping, !soloActive, let lt = phoneSecret(for: id) else {
            if let w = relayWait { w.cancel(); relayWait = nil }
            return
        }
        if let w = relayWait, !w.isDead, relayWaitFor != id { w.cancel(); relayWait = nil }
        if let w = relayWait, !w.isDead { return }
        // 12-12 live: a room whose handshake had started was replaced by the next tick's room (8 s lost): let it finish.
        if let h = relayShaking, !h.isDead, Date().timeIntervalSince(relayShakingAt) < 15 { return }
        relayShaking = nil
        // A room that died with no phone (relay down, network gone): wait longer each time, 20 s up to 10 min (review #6).
        if relayWait != nil { relayWait = nil; relayOpenGap = min(relayOpenGap * 2, 600); relayNextOpen = Date().addingTimeInterval(relayOpenGap) }
        if Date() < relayNextOpen { return }
        // P3.3: also ask the relay to wake the phone (a push), at most every 10 min while the phone stays away.
        if Date().timeIntervalSince(relayWokeAt) > 600 { relayWokeAt = Date(); relayWake(lt) }
        let t = RelayTransport(base: base, secret: lt)
        relayWait = t; relayWaitFor = id
        linkLog(session == nil ? "relay: room open, waiting for the phone" : "relay: room open for the main phone while \(session?.peerName ?? "another phone") holds the Mac")
        t.open(onFirstData: { [weak self] in
            guard let self else { return }
            self.server.accept(t)
            DispatchQueue.main.async { if self.relayWait === t { self.relayWait = nil; self.relayOpenGap = 20; self.relayShaking = t; self.relayShakingAt = Date() } }
        })
        // 12-12 live: the Mac has no session here, so any relay session the phone still holds is over. Tell it now
        // (it waited ~19 s for the phone to say something first); a phone in a fresh handshake skips this frame.
        // Only when a relay session may still be open on the phone: an app older than 0.4.180 fails on the frame.
        if RelayTransport.staleAtRoomOpen(lastEndedKind: lastEnded?.kind, endedAt: lastEnded?.at, now: Date()) { t.endStalePeer() }
    }
    /// The session that ended last, if no other came after it (for the room-open stale frame).
    private var lastEnded: (kind: String, at: Date)?
    private weak var relayShaking: RelayTransport?
    private var relayShakingAt = Date.distantPast
    private var relayWokeAt = Date.distantPast
    private var relayOpenGap: TimeInterval = 20
    private var relayNextOpen = Date.distantPast
    /// The relay's HTTP address for a path (wss → https, ws → http for tests).
    /// Wakes and push registration only (P3.8): the rooms use relayBase in RelayTransport.
    private func relayHTTP(_ path: String) -> URL? {
        guard let b = wakeBase, let v = RelayWake.http(base: b.absoluteString, path: path) else { return nil }
        return URL(string: v)
    }
    private func relayPost(_ path: String, lt: Data, body: [String: Any]?, done: @escaping (Int) -> Void) {
        guard let u = relayHTTP(path) else { return done(-2) }
        var r = URLRequest(url: u); r.httpMethod = "POST"; r.timeoutInterval = 15
        r.setValue("Bearer " + RelayToken.authHeader(secret: lt), forHTTPHeaderField: "Authorization")
        r.setValue("mac", forHTTPHeaderField: "Ferry-Side")
        if let body { r.setValue("application/json", forHTTPHeaderField: "Content-Type"); r.httpBody = try? JSONSerialization.data(withJSONObject: body) }
        URLSession.shared.dataTask(with: r) { _, resp, err in
            let code = (resp as? HTTPURLResponse)?.statusCode ?? (err == nil ? -1 : 0)
            DispatchQueue.main.async { done(code) }
        }.resume()
    }
    /// P3.3: the phone's push target (FCM token or UnifiedPush endpoint) goes to the relay, which keeps it for wakes.
    private func relayRegisterPush(_ m: [String: Any], phoneId: String) {
        guard let wake = wakeBase, let lt = phoneSecret(for: phoneId) else { return }
        let fcm = m["fcm"] as? String ?? "", up = m["up"] as? String ?? ""
        let key = fcm.isEmpty ? up : fcm
        if key.isEmpty && UserDefaults.standard.string(forKey: "relayPushSent") == nil { return }
        // 12-13: per wake relay too, so a new wake address gets the target even when the token didn't change.
        let sent = (wake.absoluteString + "|" + key).sha256Hex
        if UserDefaults.standard.string(forKey: "relayPushSent") == sent { return }      // unchanged
        relayPost("v1/push/\(RelayToken.roomId(secret: lt))", lt: lt, body: ["fcm": fcm, "up": up]) { code in
            linkLog("relay: phone's push target \(key.isEmpty ? "cleared" : fcm.isEmpty ? "(UnifiedPush) registered" : "(FCM) registered"): \(code)")
            if code == 204 { UserDefaults.standard.set(sent, forKey: "relayPushSent") }
        }
    }
    private func relayWake(_ lt: Data) {
        relayPost("v1/wake/\(RelayToken.roomId(secret: lt))", lt: lt, body: nil) { code in
            let why = [202: "sent", 404: "no push target yet", 429: "far apart is busy today", 425: "too soon", 501: "push not set up on the relay",
                       502: "the push service refused"][code] ?? "answer \(code)"
            linkLog("relay: wake the phone: \(why)" + (self.wakeBase?.host != self.relayBase?.host ? " (through the wake relay \(self.wakeBase?.host ?? "none"))" : ""))
        }
    }
    func setRelay(_ v: String?) {
        let d = UserDefaults.standard
        let was = d.string(forKey: "relayURL")
        if let v, let u = URL(string: v), RelayTransport.allowed(u) { d.set(u.absoluteString, forKey: "relayURL") } else { d.removeObject(forKey: "relayURL") }
        // P3.8: the first relay ever set stays the wake relay; later ones change only where the rooms are.
        let kept = d.string(forKey: RelayWake.defaultsKey)
        if let w = RelayWake.keptAfterSet(stored: kept, newRelay: d.string(forKey: "relayURL")), w != kept {
            d.set(w, forKey: RelayWake.defaultsKey); linkLog("relay: wake pushes go through this relay from now on")
        }
        relayWait?.cancel(); relayWait = nil
        linkLog("relay: " + (relayBase == nil ? "off" : "set (\(relayBase!.scheme ?? "?"))"))
        session?.send(relayMessage())
        // 12-13 live: the relay session parked behind a direct path stayed on the OLD relay; the next cut fell back to it
        // and, once it closed, the phone sat on it "connected" while the Mac waited on the new relay. Drop it now.
        if was != d.string(forKey: "relayURL"), let sb = direct.standby {
            direct.standby = nil; linkLog("relay: changed; ending the relay session parked on the old one"); sb.close("the relay changed")
        }
        relayTick(); rebuildMenu()
    }
    @objc func askRelay() {
        let a = NSAlert()
        a.messageText = "Far-apart relay"
        a.informativeText = "When the phone is away from this Mac's Wi-Fi and cable, Ferry can still pass copies, notifications and texts through a relay: paste its address (wss://…). See relay/README in the project to run your own for free. Leave empty to turn far apart off."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        f.stringValue = relayBase?.absoluteString ?? ""; f.placeholderString = "wss://ferry-relay.example.workers.dev"
        a.accessoryView = f
        a.addButton(withTitle: "Save"); a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let v = f.stringValue.trimmingCharacters(in: .whitespaces)
        if !v.isEmpty, URL(string: v).map(RelayTransport.allowed) != true {
            let e = NSAlert(); e.messageText = "That address can't be used"; e.informativeText = "Use the wss:// address the relay's deploy printed."; e.runModal(); return
        }
        setRelay(v.isEmpty ? nil : v)
    }

    func attach(_ s: Session) {
        // P3.4: a relay session never replaces the same phone's nearby one (it may still be finishing a relay try).
        // Only the same phone: on 12-13 the CMF at home took the Mac first after a restart and this turned the owner's
        // main phone away on the relay, so the update and Phone Screen went to the CMF. Another phone goes to the slot rules below.
        if ["relay", "direct"].contains(s.transportKind), let cur = session, !["relay", "direct"].contains(cur.transportKind),
           cur.peerId == s.peerId || cur.peerId.isEmpty || s.peerId.isEmpty {
            linkLog("relay: turned away a relay session; the phone is linked nearby (\(cur.transportKind))")
            s.close("nearby link is up"); return
        }
        if soloActive, let only = soloPhone, s.peerId != only {
            linkLog("solo: turned away \(s.peerName) (\(s.transportKind)) while testing another phone")
            noteOtherPhone(s)
            keepWaitingPhoneLogs(s)
            s.send(["t": "bye"]); DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { s.close("solo test") }
            return
        }
        // One phone at a time (several phones per Mac is a later step). A second phone used to replace the first, which
        // then reconnected and replaced it back, every second, forever. Now the phone already here keeps the Mac and the
        // other waits its turn (its "bye" makes it retry once a minute), unless it came on the cable: plugging in is a choice.
        // 12-13: the person's main phone (the last one plugged in) takes the Mac back from a phone that only got it
        // while the main one was away (night 1: a drawer phone on Wi-Fi took it at 01:01 and would have kept the owner's
        // phone waiting all morning). The other then waits its turn, so there is no back and forth.
        let primary = UserDefaults.standard.string(forKey: "primaryPhone")
        let mainBack = primary != nil && s.peerId == primary && session.map { $0.peerId != primary } ?? false
        if mainBack, let cur = session { linkLog("phones: \(s.peerName) is the main phone; \(cur.peerName) waits its turn now") ; cur.send(["t": "bye", "why": "busy", "with": s.peerName]) }
        if !mainBack, let cur = session, !cur.peerId.isEmpty, !s.peerId.isEmpty, cur.peerId != s.peerId,
           !(s.transportKind == "usb" && cur.transportKind != "usb") {
            if busyLogged[s.peerId].map({ Date().timeIntervalSince($0) > 600 }) ?? true {
                busyLogged[s.peerId] = Date()
                linkLog("phones: \(s.peerName) waits its turn; the Mac is serving \(cur.peerName) (\(s.transportKind))")
            }
            keepWaitingPhoneLogs(s); noteOtherPhone(s)
            s.send(["t": "bye", "why": "busy", "with": cur.peerName]); DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { s.close("busy with another phone") }
            return
        }
        // The phone only dials Wi-Fi when its cable link is gone, so a Wi-Fi session always wins over a stale cable one.
        if s.transportKind == "usb" {
            if !s.peerId.isEmpty, UserDefaults.standard.string(forKey: "primaryPhone") != s.peerId {
                UserDefaults.standard.set(s.peerId, forKey: "primaryPhone"); linkLog("phones: \(s.peerName) is the main phone (plugged in)")
            }
            updateOverUsbAt = nil       // the cable came back by itself after an update: no re-plug needed later
            if let p = usbPending, !p.serial.isEmpty, usbSerial != p.serial { usbSerial = p.serial; linkLog("usb: remembered the phone's cable") }
            usbPending = nil
            usbHealth.opened(at: Date())   // do not clear prior failures until the session stays up for 60 s
        }
        if !["relay", "direct"].contains(s.transportKind) { directDropStandby() }          // P3.5
        if !directPark(s) { session?.close("replaced by \(s.transportKind)") }            // P3.5: a direct session parks the relay one
        dropPartialDownloads()
        session = s
        if s.transportKind != "direct" { direct.phoneWelcomes = false; direct.gap = 15 }    // P3.5: its info says again
        if let w = relayWait, RelayRoomFor.closeOnSessionOpen(roomFor: relayWaitFor, sessionPeer: s.peerId, transport: s.transportKind) { w.cancel(); relayWait = nil }
        s.send(relayMessage())
        macBeacon.setLinkUp(true)
        phoneName = s.peerName
        family.sessionStarted(s)
        registerV2Peer(s)
        if !s.peerId.isEmpty { UserDefaults.standard.set(s.peerId, forKey: "beaconPhoneId") }
        refreshMacBeacon(allowPrompt: false)
        if let h = s.peerHost, !privnet.isPrivate(h) {
            UserDefaults.standard.set(h, forKey: "phoneHost")
            UserDefaults.standard.set(s.peerId, forKey: "phoneHostId")     // the wake to that address is tagged for this phone
        }   // not the phone's private address
        refreshHotspotState()
        lockTimer?.invalidate()
        if activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "Phone link")
        }
        fs.session = s
        macSide.linked()
        wireHeldBack()
        lastEnded = nil                         // a session came after the last one that ended
        if !s.peerId.isEmpty { universal.phoneKey = s.peerId }      // the pointer speed-up learned for this phone
        let fsc = fs
        let held = heldBack
        s.onMessage = { [weak self] m in
            if m["t"] as? String != "battery_mode" { held.phoneSpoke() }     // it got through: held requests may go again
            if m["t"] as? String == "fs_r" { fsc.answer(m); return }      // straight to the waiting file browser
            DispatchQueue.main.async { self?.handle(m) }
        }
        s.onChunk = { [weak self] id, data in
            if id >= 0x7000_0000 { fsc.chunk(id, data); return }
            if id >= V2ChunkID.rangeStart { self?.handleV2Chunk(id, data); return }
            DispatchQueue.main.async { self?.chunk(id, data) }
        }
        s.onVideo = { [weak self] flags, data, age in
            let arrived = CACurrentMediaTime()
            DispatchQueue.main.async {
                if flags & 4 == 0, self?.far.mirrorHeld != true { self?.mirror?.video(flags: flags, data: data, age: age, arrived: arrived) }     // P3.4: held: a late frame keeps the note
            }
        }
        privnet.attached(s)
        if let m = mirror {                         // the window stayed open across a reconnect
            // Only for the phone it was opened for: a different phone's screen is never shared without its own ask
            // (P1.10: a test phone's window carried over and asked the owner's phone to share).
            if let p = mirrorPhone, !p.isEmpty, !s.peerId.isEmpty, p != s.peerId {
                linkLog("mirror: the window was for another phone; closed instead of asking \(s.peerName) to share")
                m.close()
            } else if farMirrorMayStart(m, on: s, stopIfLive: true) { s.send(MirrorWindowController.startMessage()) }     // P3.4: not far apart
        }
        if lockWhenAway { startPresence(s) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.askLinkOntoTether() }   // C (P1.14)
        farSendHeld()                               // P3.4: big files held while far apart go once the link allows them
        let clipAction = clipSync.linkOpened(currentText: NSPasteboard.general.string(forType: .string), now: Date())
        if let f = clipAction.file {
            send(file: f.url, clip: true, clipText: f.isText)
            linkLog("clip to phone (copied while away): \(f.isText ? "text file " : "file ")\(f.name)")
        } else if let out = clipAction.text {
            s.send(["t": "clip", "text": out.text, "seq": out.seq])
            linkLog("clip to phone (copied while away): \(out.text.utf8.count) bytes")
        }
        s.onClose = { [weak self, weak s] why in let closedAt = Date(); DispatchQueue.main.async {
            // A session that is no longer current (the parked relay) read the updated app's fresh hello: the phone's
            // old process is gone, so the current direct/relay session is dead too. Close it now rather than after
            // 20 s of unacknowledged data (12-13 11:33: back only after 32 s); the relay room reopens in 1 s.
            if let self, let s, self.session !== s, let cur = self.session, !cur.isClosed,
               PhoneAppRestart.dropCurrent(closedWhy: why, closedKind: s.transportKind, currentKind: cur.transportKind,
                                            currentOpenedAt: cur.openedAt, currentLastHeard: cur.lastHeard,
                                            updateAt: PhoneAppRestart.updateAt, now: closedAt) {
                if self.direct.standby === s { self.direct.standby = nil }
                cur.close(why == PhoneAppRestart.replacedReason ? why : "the phone app restarted (a fresh hello on the \(s.transportKind) link)")
                return
            }
            guard let self, s != nil, self.session === s else { return }    // review 12-12: nil === nil passed
            // Held for this whole block: `self.session = nil` below drops the last strong hold, and the weak `s` was
            // nil by the time the P3.5 fallback ran (12-12, realme: the Mac never went back to the parked relay).
            let ended = s
            // 12-12 live: the next relay room waited for the 20 s timer (19 s after a cut): look again in 1 s.
            if self.relayBase != nil { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.relayTick() } }
            self.privnet.closed(s)
            self.universal.stop()
            // A copy sent before the link died (including silent relay/Wi-Fi timeouts > 60 s): retry on the next link.
            if let t = self.clipSync.linkClosed(now: Date()) {
                self.macBeacon.bleSend(["t": "clip", "text": t])          // and over Bluetooth if that is up first
                linkLog("clip to phone: not confirmed before the link closed; sending it again on the next link")
            }
            var cableAfterUpdate = false
            if ended?.transportKind == "usb", case .reopen(let wait) = CableAfterUpdate.onCableClosed(updateAt: self.updateOverUsbAt, now: Date()) {
                // The new app copy already opened the accessory and sent its hello (the old session read it: "nonce out
                // of order"). Reopen the cable now (the phone sends its hello again on the Mac's zero frame) instead
                // of re-plugging, which tore that handshake down (12-12: ~12 s on Wi-Fi after every update).
                cableAfterUpdate = true
                self.updateOverUsbAt = nil
                linkLog("usb: the phone app restarted after its update; reopening the cable (re-plug in \(Int(wait)) s if it isn't back)")
                self.usbNextTry = Date()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.usbTick() }
                self.cableAfterUpdateCheck(after: wait, waitedOnce: false)
            }
            if let k = ended?.transportKind { self.lastEnded = (k, Date()) }
            if ended?.transportKind == "usb" {
                self.cableEndedAt = Date()
                let ferryLeft = self.userChoseFiles || Date().timeIntervalSince(self.weLeftCableAt) < 10 || cableAfterUpdate
                if ferryLeft {
                    self.usbHealth.clearOpen()
                } else {
                    if let res = self.usbHealth.closed(at: closedAt, reason: why) {
                        self.usbNextTry = max(self.usbNextTry, res.nextTry)
                        linkLog(String(format: "usb: session ended early (%@); retry in %.0f s (fail %d)%@",
                                       why, res.backoff, res.fails,
                                       res.shouldReplug ? " — scheduling software re-plug" : ""))
                        if !self.gateNoted && res.shouldReplug { self.replugInSoftware("repeated USB write timeouts") }
                    }
                    // On a USB write timeout the phone is often cgroup-frozen (UDP wakes queue unread); an FCM push
                    // wakes it in ≤1–2 s. Throttle to 60 s instead of relayTick's 600 s.
                    if why.hasPrefix("send: usb write:"), !self.soloActive, self.wakeBase != nil,
                       closedAt.timeIntervalSince(self.relayWokeAt) > 60,
                       let lt = self.phoneSecret(for: ended?.peerId ?? "") {
                        self.relayWokeAt = closedAt
                        linkLog("usb: write timeout; asking the relay to wake the phone now")
                        self.relayWake(lt)
                    }
                }
            }
            self.session = nil; self.battery = ""; self.phoneRinging = false; self.phoneInCall = false
            self.phoneMedia.clear()
            self.live.removeAll(); self.liveOrder.removeAll(); self.liveTick?.invalidate(); self.liveTick = nil; self.updateLiveTitle()
            self.macSide.unlinked()
            self.tearDownV2OnDisconnect(peerId: ended?.peerId ?? "")
            self.macBeacon.setLinkUp(false)
            // The phone may not notice a dropped cable for 35 s: tell it over Wi-Fi that there is no session.
            if ended?.transportKind == "usb" {
                self.wakePhone()      // UDP over the phone's Wi-Fi can be lost (power save): several tries
                for i in 1...13 { let d = Double(i) * 1.5; DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.wakePhone() } }
            }
            self.fs.dropAll(); self.onFilesChanged?()
            if let a = self.activity { ProcessInfo.processInfo.endActivity(a); self.activity = nil }
            self.mirror?.phoneGone()
            self.dropPartialDownloads()
            TransferBoard.shared.endAll(prefix: "in:", ok: false)
            self.rebuildMenu()
            self.armLock(lost: ended?.transportKind)
            self.directFallBack(ended)              // P3.5: a direct path that ended goes back to the parked relay session
        } }
        rebuildMenu()
    }

    func handle(_ m: [String: Any], fromBle: Bool = false) {
        switch m["t"] as? String {
        case "tether_state":
            let on = m["on"] as? Bool ?? false, why = m["why"] as? String ?? ""
            linkLog("wired: phone says USB tethering \(on ? "on" : "off")\(why.isEmpty ? "" : " (\(why))")")
            if why == "pending" { tetherHoldUntil = Date().addingTimeInterval(30) }
            else if on { tetherHoldUntil = Date().addingTimeInterval(15); if !wired.enabled { wired.enabled = true; rebuildMenu() } }
            else {
                tetherHoldUntil = .distantPast; rebuildMenu()          // "switching…" ends with the phone's answer
                if why == "not plugged in" { post(id: "wired", title: "Plug your phone into this Mac", body: "Wired Internet needs the phone connected with a USB cable that carries data.") }
            }
        case "usb":
            let was = phoneSaysUsb
            phoneSaysUsb = m["connected"] as? Bool ?? false
            if was && !phoneSaysUsb { phoneUsbDetachAt = Date() }
            if phoneSaysUsb { usbTick() }
        case "keyring", "keyring_log": family.message(m)
        case "info":
            linkLog("phone: \(m["model"] ?? "") Android \(m["android"] ?? "")")
            direct.phoneWelcomes = m["direct"] as? Int == 1                     // P3.5: the phone welcomes offers
            if direct.phoneWelcomes, let s = session { directMaybeStart(s) }
            phoneInput = m["input"] as? Bool ?? false
            phonePaused = !phoneInput && m["inputPaused"] as? Bool == true      // a pause survives a reconnect (review #3)
            if phoneInput { center.removeDeliveredNotifications(withIdentifiers: ["clip-paused"]) }
            phoneFiles = m["files"] as? Bool
            onFilesChanged?()
            phoneAppOld = m["input"] == nil
            if phoneAppOld { linkLog("phone: Ferry on the phone is older than 0.3.0 (no Wi-Fi control)") }
            updatePhoneIfOld(version: (m["ver"] as? NSNumber)?.intValue ?? 0)
            fs.phoneHasParts = ((m["ver"] as? NSNumber)?.intValue ?? 0) >= 121
            if !phoneInput, m["inputSwitched"] as? Bool == true { restartStuckControl() }
            // Newer phones say whether a person's File transfer pick still holds; a pick it no longer holds ends here.
            if m["userFiles"] as? Bool == false, userChoseFiles, Date().timeIntervalSince(pickSeenOnCableAt) > 10 {
                userChoseFiles = false; linkLog("usb: the phone no longer holds a File transfer pick; the cable link is used again")
                usbSettle.leftFileMode(now: Date()); usbTickAt(0.1)
            }
            mirror?.airControl = phoneInput
            mirror?.phoneAppOld = phoneAppOld
            updateV2PeerInfo(m)
            if let c = m["companion"] as? String {
                linkLog("phone: companion association \(c)")
                if c == "on" { refreshMacBeacon(allowPrompt: true) }   // Bluetooth was allowed when it was made
            }
            rebuildMenu()
        case "mac_beacon":
            // The phone is about to ask Android to associate with this Mac: advertise now, asking for Bluetooth
            // on the Mac if it was never allowed. The answer (and every later change) goes back as mac_beacon_state.
            linkLog("phone: wants the Mac's Bluetooth beacon (companion association)")
            refreshMacBeacon(allowPrompt: true)
            session?.send(["t": "mac_beacon_state", "state": macBeacon.state])
        case "lock_state":
            phoneLock = m
            mirror?.lockState(m)
        case "unlock_result":
            linkLog("phone unlock: \(m["ok"] as? Bool == true ? "ok" : "failed (\(m["why"] ?? ""))")")
            mirror?.unlockResult(m)
        case "uc_state": universal.phoneState(m)
        case "touch_done": mirror?.probeDone(m)
        case "uc_edge": universal.phoneEdge(m)
        case "uc_scrolled": universal.phoneScrolled()
        case "photo": photos?.add(m)
        case "photos_done": photos?.done(m)
        case "photo_refused":                       // P3.4: a picked photo or video over 20 MB while far apart
            let name = m["name"] as? String ?? "photo", size = (m["size"] as? NSNumber)?.int64Value ?? -1
            let w = FarGuard.why(wire: m["why"] as? String ?? "") ?? .relay(settingOn: bigOverData)
            linkLog("photos: the phone kept a \(size)-byte pick (far apart, \(m["why"] as? String ?? "?"))")
            photos?.refused(name: name, note: FarGuard.photoNote(name: name, bytes: size, w))
        case "input_state":
            let wasPaused = phonePaused
            phoneInput = m["on"] as? Bool ?? false
            phonePaused = !phoneInput && m["paused"] as? Bool == true
            if phoneInput {
                controlWanted = false
                center.removeDeliveredNotifications(withIdentifiers: ["clip-paused"])
            } else if phonePaused && !wasPaused {
                post(id: "clip-paused", title: "Auto clipboard paused to pay on \(phoneName)",
                     body: "Tap Resume on your phone when done paying to restore phone → Mac clipboard.")
            }
            linkLog("phone control service: \(phoneInput ? "on" : phonePaused ? "paused for a payment" : "off")")
            if !phoneInput, m["switched"] as? Bool == true { restartStuckControl() }
            mirror?.airControl = phoneInput
            rebuildMenu()
        case "usb_user_files_off":
            if userChoseFiles {
                userChoseFiles = false; linkLog("usb: file mode ended on the phone; back to the cable link")
                usbSettle.leftFileMode(now: Date()); usbTickAt(0.1)        // P1.14: no 6 s settle here (no plug-in)
            }
        case "usb_user_files":
            // Ferry's own switches (fast lane, Phone Files) don't count; a person's tap does.
            if !fastLane, Date().timeIntervalSince(weLeftCableAt) > 10 {
                if !userChoseFiles { linkLog("usb: File transfer was picked on the phone; keeping it (Ferry's copies use it, the rest runs over Wi-Fi) until the phone is unplugged or leaves file mode") }
                userChoseFiles = true; cableEndedAt = nil
            } else if !fastLane {
                // Ferry's own re-plug left the phone in its default mode: tell the phone, or it repeats this as a pick
                // to every later session.
                session?.send(["t": "usb_files_not_user"])
                linkLog("usb: the phone's File transfer mode came from Ferry's own re-plug; not a pick")
            }
        case "wifi_a":
            let ip = (m["ip"] as? String ?? "").split(separator: "/").first.map(String.init) ?? ""
            let same = !ip.isEmpty && Self.macSharesSubnet(with: ip)
            // Older phone apps don't say; they can't switch themselves.
            let can = m["can"] as? Bool ?? false, why = m["why"] as? String ?? "phone app too old"
            phoneTapsFileMode = m["auto"] as? Bool ?? false
            linkLog("fast lane: phone Wi-Fi \(ip.isEmpty ? "off" : "on") \(same ? "(same network as this Mac)" : "(not on this Mac's network)")"
                    + (can ? (phoneTapsFileMode ? ", phone switches to file mode itself" : ", phone shows the USB choice for a tap") : ", phone can't switch to file mode (\(why))"))
            let cb = wifiAnswer; wifiAnswer = nil; cb?(same && can)
        case "lane_q":                              // 12-13: the phone asks before a big send over the cable
            let a = PhoneLane.answer(free: canUseFastLane, pulls: lanePull != nil, phoneIp: m["ip"] as? String ?? "",
                                     sharesSubnet: { Self.macSharesSubnet(with: $0) })
            if let auto = m["auto"] as? Bool { phoneTapsFileMode = auto }
            linkLog("lane: the phone asks about a big send; fast lane \(a.ok ? "free" : "not free now"), Wi-Fi in common \(a.same)")
            session?.send(["t": "lane_a", "ok": a.ok, "same": a.same])
        case "lane_pull":
            guard let p = PhoneLane.Pull(m) else {
                linkLog("lane: a pull request without a usable path or size")
                if let id = m["id"] as? String { laneResult(id, .failed, why: "bad request") }
                return
            }
            linkLog("lane: the person chose the fast lane on the phone: pulling \(p.name) (\(p.size) bytes) from \(p.path)")
            if lanePull?(p) == true { laneResult(p.id, .running) }
            else { laneResult(p.id, .failed, why: "the fast lane is busy") }
        case "lane_poll":
            guard let id = m["id"] as? String else { return }
            let st = laneStates[id]
            session?.send(["t": "lane_done", "id": id, "state": (st?.state ?? .unknown).rawValue, "why": st?.why ?? ""])
        case "log":
            let line = m["m"] as? String ?? ""
            linkLog("phone: \(line)")
            if line.hasPrefix("update: failed") { retryPhoneUpdate() }
        case "mac_open":                    // a tile on the phone: open that feature's window here
            NSApp.activate(ignoringOtherApps: true)
            switch m["what"] as? String {
            case "messages": openMessages()
            case "photos": openRecentPhotos()
            case "files": openFiles()
            case "contacts": openContacts()
            case "screen": openMirror()
            case "hub": showHub()
            default: break
            }
        case "handoff":
            // The page open in the phone's browser. Neither the address nor the site is logged: the log is kept on disk
            // and shared for bug reports, and a list of sites is browsing history (seen 12-12).
            if let u = (m["url"] as? String).flatMap(URL.init(string:)), ["http", "https"].contains(u.scheme?.lowercased() ?? "") {
                let changed = phonePage.map { $0.url.host != u.host } ?? true
                phonePage = (u, Date())
                if changed { linkLog("handoff: the phone's browser is on a new site") }
                rebuildMenu()
            }
        case "open_url_result":             // P4.2: the phone opened the page, or showed a notification to open it
            linkLog("open on phone: " + (m["opened"] as? Bool == true ? "opened on the phone" : "the phone shows a notification to open it"))
        case "echo_reply":
            if let ts = m["ts"] as? Int { linkLog(String(format: "link round trip: %.1f ms", (Date().timeIntervalSince1970 * 1_000_000 - Double(ts)) / 1000)) }
        case "update_result":
            // P0.2: the phone's copy is signed with a different key than the one this Mac carries: no update can
            // ever install over it. Say what to do once, and stop sending the same update.
            if m["key"] as? Bool == true {
                linkLog("phone app: update refused, signed with a different key; asking for one reinstall")
                phoneNeedsReinstall = true
                post(id: "reinstall", title: "Reinstall Ferry on \(phoneName) once",
                     body: "This Mac carries Ferry signed with the project's release key; the phone's copy has the old one, so Android can't update it. Uninstall Ferry on the phone, then install it again from this Mac. Pair once more after.")
            } else if m["warning"] as? Bool == true {
                // The phone showed Play Protect or its maker's security scan. Ferry doesn't press past those; the person does.
                linkLog("phone app: update waits on a security warning on the phone; left to the person")
                post(id: "update-warning", title: "Finish Ferry's update on \(phoneName)",
                     body: "\(phoneName) is showing a security warning about Ferry's update. Ferry doesn't answer it for you: read it on the phone and choose there.")
            } else {
                linkLog("phone app: update failed on the phone (status \(m["status"] as? Int ?? -1))")
            }
        case "push_token": relayRegisterPush(m, phoneId: session?.peerId ?? "")
        case "file_q":                              // P4.4: the phone resumes a send to this Mac
            if let rid = m["rid"] as? String {
                if cancelledRids.contains(rid) {      // cancelled: nothing to continue, and the phone's send stops
                    session?.send(["t": "file_have", "rid": rid, "have": 0])
                    session?.send(TransferCancel.one(dir: .toMac, id: nil, rid: rid).message)
                    return
                }
                // The link was handed over (cable <-> Wi-Fi) without ending: that stream is still open here.
                for (id, r) in incomingRid where r == rid { retireIncoming(id) }
                prunePartials(); session?.send(["t": "file_have", "rid": rid, "have": partials[rid]?.have ?? 0])
            }
        case "file_bad":                            // the phone couldn't continue a resumed send: send it whole
            if let rid = m["rid"] as? String, let x = sendsByRid.removeValue(forKey: rid) {
                badLock.lock(); if !x.done { badRids.insert(rid) }; badLock.unlock()
                linkLog("file send: the phone couldn't keep \(x.url.lastPathComponent); sending it whole again")
                resend(x.url, clip: x.clip, tries: x.tries + 1, moves: x.moves, rid: UUID().uuidString.lowercased())
            }
        case "file_have":
            if let rid = m["rid"] as? String { haveWaiters.removeValue(forKey: rid)?((m["have"] as? NSNumber)?.int64Value ?? 0) }
        case "file_cancel":
            if let c = TransferCancel(message: m) { peerCancelled(c) }
        case "presence_state": presenceState(m)
        case "night_cut":
            if let n = NightCutNote(message: m) {
                linkLog("night cut: the phone's network was off at night for \(n.minutes) min" + (n.doze ? " (Doze)" : "") + "; shown under Needs you")
                nightCut = n
                hub.note("The phone needs you: night standby")
            }
        case "night_ok":
            if nightCut != nil { linkLog("night cut: last night had none; the line is cleared"); nightCut = nil }
        case "battery_mode":
            let flipped = m["flipped"] as? Bool ?? false
            heldBack.battery(allowed: m["allowed"] as? Bool ?? false, flipped: flipped)
            if flipped != phoneBatteryFlipped {
                linkLog("battery: phone's background run " + (flipped ? "is optimised again (was allowed): shown under Needs you" : (m["allowed"] as? Bool ?? false) ? "allowed" : "optimised (never allowed)"))
                if flipped { hub.note("The phone needs you: battery use") }
            }
            phoneBatteryFlipped = flipped
        case "battery":
            let lvl = m["level"] as? Int ?? 0
            battery = "\(lvl)%" + ((m["charging"] as? Bool ?? false) ? " charging" : "")
            // Precise reading for the battery hour (P0.3): charge counter in µAh and current in µA, when the phone has them.
            if let uah = m["uah"] as? Int {
                let ua = (m["ua"] as? Int).map { String(format: ", current %.0f mA", Double($0) / 1000) } ?? ""
                linkLog("battery: \(battery), charge " + String(format: "%.1f mAh", Double(uah) / 1000) + ua)   // "%" of the level stays out of the format
            } else {
                linkLog("battery: \(battery) (whole percent only)")
            }
            rebuildMenu()
        case "clip":
            guard let text = m["text"] as? String else { return }
            let pb = NSPasteboard.general
            pb.clearContents(); pb.setString(text, forType: .string)
            lastChange = pb.changeCount
            clipSync.receivedRemoteText(text)
            if m["sensitive"] as? Bool != true { clipHistory.record(text, fromPhone: true) }
            if !fromBle {
                var ack: [String: Any] = ["t": "clip_ok", "ok": true, "n": (text as NSString).length]
                if let seq = (m["seq"] as? NSNumber)?.intValue, seq > 0 { ack["seq"] = seq }
                session?.send(ack)
            }
            linkLog("clip from phone: \(text.utf8.count) bytes")
            hub.note("Clipboard from \(phoneName)")        // like Universal Clipboard: no banner for every copy
        case "notif":
            guard let key = m["key"] as? String else { return }
            let c = UNMutableNotificationContent()
            c.title = m["title"] as? String ?? ""
            // The phone sends the package id when it can't read the app's name (briefly, right after Ferry updates): keep the last real name.
            let pkg = m["app"] as? String ?? "", label = m["appName"] as? String ?? pkg
            if !pkg.isEmpty && !v2.notifRules.shouldDeliver(package: pkg, phoneDndActive: false) { return }
            if label != pkg, !pkg.isEmpty { appNames[pkg] = label }
            c.subtitle = label == pkg ? (appNames[pkg] ?? label) : label
            c.body = m["text"] as? String ?? ""
            c.threadIdentifier = m["app"] as? String ?? "phone"
            let canReply = m["reply"] as? Bool ?? false
            c.categoryIdentifier = notifCategory(canReply: canReply, actions: NotifActions.parse(m["actions"]))
            c.userInfo = ["key": key]
            // A one-time code: lead with it, and a click (or Copy Code) puts it on the Mac's clipboard.
            if let code = m["code"] as? String, !code.isEmpty {
                if lastCode?.code == code, Date().timeIntervalSince(lastCode!.at) < 120 { return }   // already bannered via SMS
                lastCode = (code, Date())
                let copied = maybeAutoCopyOtp(code)
                c.title = "Code \(code)" + (copied ? " (copied)" : "") + (c.title.isEmpty ? "" : " · " + c.title)
                c.categoryIdentifier = "OTP"
                c.userInfo = ["otp": code]
            }
            // The phone resends everything on each reconnect: don't re-banner what is already showing unchanged.
            let sig = [c.title, c.body].joined(separator: "\u{1F}")
            if shown[key] == sig { return }
            shownOrder.removeAll { $0 == key }
            shownOrder.append(key)
            shown[key] = sig
            // The conversation updating with the reply just sent from this Mac: not news.
            if let at = repliedAt[key], Date().timeIntervalSince(at) < 15 { repliedAt[key] = nil; linkLog("notification update after a reply: no banner"); return }
            // On reconnect the phone resends its whole shade: only what arrived in the last few minutes is news.
            if m["resend"] as? Bool == true, let when = (m["when"] as? NSNumber)?.doubleValue,
               Date().timeIntervalSince1970 * 1000 - when > 5 * 60 * 1000 { return }
            if phoneFocus { c.interruptionLevel = .passive }       // the phone is on Do Not Disturb: into Notification Centre, no banner
            if let imgB64 = m["img"] as? String, let att = notifImageAttachment(key: key, base64: imgB64) {
                c.attachments = [att]
            }
            let post = { [center] in
                linkLog("notification from \(c.subtitle) (reply: \(canReply))")   // never the text: it's private
                center.add(UNNotificationRequest(identifier: "n:" + key, content: c, trigger: nil))
            }
            guard m["resend"] as? Bool == true else { return post() }
            // A resend after Ferry restarted: what Notification Centre already shows unchanged is not news.
            center.getDeliveredNotifications { have in
                let same = have.contains { $0.request.identifier == "n:" + key && $0.request.content.title == c.title && $0.request.content.body == c.body }
                if !same { DispatchQueue.main.async(execute: post) }
            }
        case "mac_ring": macSide.ring()            // the phone rings this Mac (find my Mac)
        case "mac_ring_stop": macSide.stopRing()
        case "mac_media": macSide.media(m["cmd"] as? String ?? "")
        case "now_playing":                  // media controls: the phone's player, into macOS Now Playing and the menu
            phoneMedia.update(m)
            rebuildMenu()
        case "focus":
            let on = m["on"] as? Bool ?? false
            if on != phoneFocus { linkLog("phone Do Not Disturb: \(on ? "on" : "off")") }
            phoneFocus = on
            rebuildMenu()
        case "live":
            guard let key = m["key"] as? String else { break }
            let it = LiveItem(app: m["appName"] as? String ?? "", title: m["title"] as? String ?? "", text: m["text"] as? String ?? "",
                              max: m["max"] as? Int ?? 0, cur: m["cur"] as? Int ?? 0, clock: m["clock"] as? Bool ?? false,
                              down: m["down"] as? Bool ?? false, when: Double(m["when"] as? Int ?? 0) / 1000)
            if live[key] == nil { linkLog("live: \(it.app) started"); liveOrder.append(key) }
            live[key] = it
            liveChanged()
        case "live_rm":
            if let key = m["key"] as? String, let it = live.removeValue(forKey: key) {
                linkLog("live: \(it.app) ended"); liveOrder.removeAll { $0 == key }; liveChanged()
            }
        case "live_reset":
            live.removeAll(); liveOrder.removeAll(); liveChanged()
        case "notif_rm":
            if let key = m["key"] as? String {
                linkLog("notification removed on phone: \(key)")
                shown[key] = nil
                center.removeDeliveredNotifications(withIdentifiers: ["n:" + key])
            }
        case "file":
            guard let id = (m["id"] as? NSNumber)?.uint32Value, let name = m["name"] as? String else { return }
            if farRefuseIncoming(m, name: name) { return }      // P3.4: an older phone app's big file far apart
            if let rid = m["rid"] as? String, cancelledRids.contains(rid) {
                // A re-send of a cancelled file (a phone app from before file_cancel): nothing is kept; its chunks are dropped.
                linkLog("file: \((name as NSString).lastPathComponent) was cancelled; not receiving it again")
                session?.send(TransferCancel.one(dir: .toMac, id: id, rid: rid).message)
                return
            }
            let clip = m["clip"] as? Bool == true
            if clip, let old = try? FileManager.default.contentsOfDirectory(at: clipDir(out: false), includingPropertiesForKeys: nil) {
                old.forEach { try? FileManager.default.removeItem(at: $0) }
            }
            let final = (name as NSString).lastPathComponent
            let rid = m["rid"] as? String, from = (m["from"] as? NSNumber)?.int64Value ?? 0
            let size = (m["size"] as? NSNumber)?.int64Value ?? -1
            // P4.4: the rest of a half file kept from a cut-off send.
            if !clip, let rid, from > 0 {
                guard let p = partials.removeValue(forKey: rid), p.have >= from, p.size == size,
                      let h = try? FileHandle(forWritingTo: p.url) else {
                    // The rest of a file this Mac no longer has the start of: ask for it whole (never a silent loss).
                    linkLog("file: no half of \(final) to continue; asking the phone to send it whole")
                    session?.send(["t": "file_bad", "rid": rid])
                    return
                }
                try? h.truncate(atOffset: UInt64(from)); _ = try? h.seekToEnd()
                incoming[id] = (h, p.url, size); incomingName[id] = final; incomingRid[id] = rid
                TransferBoard.shared.start("in:\(id)", name: final, size: size, toPhone: false, initialDone: from)
                linkLog("file: resuming \(final) at \(from) of \(size) bytes")
                return
            }
            if !clip, let rid, let old = partials.removeValue(forKey: rid) { try? FileManager.default.removeItem(at: old.url) }
            if !clip { linkLog("file: receiving \(final) (\(size) bytes) over \(session?.transportKind ?? "?")") }   // the start, not only the end
            let url = clip ? clipDir(out: false).appendingPathComponent(final) : Self.partURL(id: id, name: final)
            if !clip { incomingName[id] = final; if let rid { incomingRid[id] = rid } }
            if clip {
                incomingClip.insert(id)
                if m["clipText"] as? Bool == true { incomingClipText.insert(id) }
            }
            else if photos?.claim((name as NSString).lastPathComponent) == true { incomingPhoto.insert(id) }
            FileManager.default.createFile(atPath: url.path, contents: nil)
            if let h = try? FileHandle(forWritingTo: url) {
                incoming[id] = (h, url, (m["size"] as? NSNumber)?.int64Value ?? -1)
                TransferBoard.shared.start("in:\(id)", name: final, size: (m["size"] as? NSNumber)?.int64Value ?? 0, toPhone: false)
            }
        case "file_end":
            guard let id = (m["id"] as? NSNumber)?.uint32Value, let f0 = incoming.removeValue(forKey: id) else { return }
            var f = f0
            let final = incomingName.removeValue(forKey: id)
            let doneRid = incomingRid.removeValue(forKey: id)
            let got = (try? f.0.offset()).map { Int64($0) } ?? -1
            try? f.0.close()
            TransferBoard.shared.end("in:\(id)", ok: !(f.2 >= 0 && got != f.2))
            if f.2 >= 0 && got != f.2 {      // short or long: never leave a corrupt file looking complete
                try? FileManager.default.removeItem(at: f.1)
                linkLog("file DISCARDED: \(final ?? f.1.lastPathComponent) got \(got) of \(f.2) bytes" + (doneRid != nil ? "; asked the phone to send it again" : ""))
                if let doneRid { session?.send(["t": "file_bad", "rid": doneRid]) }
                return
            }
            if incomingClip.remove(id) != nil { return putClipFile(f.1, isText: incomingClipText.remove(id) != nil) }
            if let final {          // complete: only now does it take its real name in Downloads
                let dest = uniqueDownload(final)
                do { try FileManager.default.moveItem(at: f.1, to: dest); f.1 = dest }
                catch { linkLog("file: could not name \(final) in Downloads: \(error)"); try? FileManager.default.removeItem(at: f.1); return }
                QuarantineMark.mark(f.1)     // checked by macOS like a browser download (plan step 5)
            }
            linkLog("file received: \(f.1.lastPathComponent) (\(got) bytes)")
            if got > 8 << 20 { DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { Self.giveBackMemory() } }
            if f.1.lastPathComponent.hasPrefix("ferrytest-") { let u = f.1; DispatchQueue.global().async { linkLog("test: \(u.lastPathComponent) sha256 \(Self.sha256(of: u))") } }
            if incomingPhoto.remove(id) != nil { photos?.received(f.1); return }
            post(id: "file:" + f.1.path, title: "Received from \(phoneName)", body: f.1.lastPathComponent)
        case "mirror_state": mirror?.phoneState(m)
        case "mirror_cover": mirror?.coverState(m["on"] as? Bool ?? false)
        case "hotspot_creds":
            if let ssid = m["ssid"] as? String, let pw = m["pass"] as? String, !ssid.isEmpty { phoneHotspotCreds(ssid: ssid, password: pw) }
        case "privnet_state", "privnet_ready", "privnet_fail", "privnet_stopped": privnet.handle(m)     // step 4
        case "hotspot_wait":                        // locked: on after the unlock; tap: control is off, the person taps the switch
            if hotspotWaitingCreds {
                hotspotPhoneLocked = true
                if m["why"] as? String == "tap" {
                    hotspotWaitTap = true
                    linkLog("hotspot: the phone's control switch is off; waiting for a tap on its Hotspot page \(hotspotSinceTap)")
                    post(id: "hotspot", title: "Turn on Hotspot on your phone", body: "Ferry's control switch is off, so tap Hotspot on the page that opened on your phone. This Mac then joins by itself.")
                } else {
                    linkLog("hotspot: the phone is locked; waiting for the unlock \(hotspotSinceTap)")
                    post(id: "hotspot", title: "Unlock your phone", body: "Its hotspot turns on after you unlock it; this Mac then joins by itself.")
                }
            }
        case "hotspot_state":
            let on = m["on"] as? Bool ?? false
            linkLog("hotspot: phone reports it is \(on ? "on" : "off") \(hotspotSinceTap)")
            if !on, hotspotJoin == nil { post(id: "hotspot", title: "Phone hotspot is off", body: "This Mac stays on its usual Wi-Fi.") }
        case "call": callState(m)
        case "wifi_add_result":
            let ok = m["ok"] as? Bool == true
            linkLog("wifi share: phone says \(m["why"] as? String ?? "?")")
            post(id: "wifi", title: ok ? "Wi-Fi saved on \(phoneName)" : "Wi-Fi not saved on \(phoneName)",
                 body: ok ? "Your phone joins it by itself when it's in range." : "Nothing was changed on the phone (\(m["why"] as? String ?? "cancelled")).")
        case "clip_ok":
            let ok = m["ok"] as? Bool ?? false
            let clipFile = m["clipFile"] as? Bool == true
            let seq = (m["seq"] as? NSNumber)?.intValue
            let n = (m["n"] as? NSNumber)?.intValue
            let matched = clipSync.confirm(seq: seq, utf16Length: n, clipFile: clipFile, fromBle: fromBle)
            if clipFile {
                linkLog("clip to phone: file \(ok ? "on the phone's clipboard" : "the phone refused it") (\(n ?? 0) bytes)")
            } else if matched || ok {
                linkLog("clip to phone: \(ok ? "on the phone's clipboard" : "the phone refused it") (\(n ?? 0) chars)")
            }
            if ok && !clipFile && matched { if isViewLoadedHub { hub.note("Clipboard sent to \(phoneName)") } }
            else if !ok && (matched || clipFile) { post(id: "clip", title: "\(phoneName) didn't take the clipboard", body: "Try again; if it keeps failing, open Ferry on the phone once.") }
        case "ring_state":
            let on = m["on"] as? Bool ?? false, failed = m["failed"] as? Bool ?? false
            linkLog("ring: phone says \(on ? "ringing" : failed ? "could not play a sound" : "stopped")")
            if failed { post(id: "ring", title: "\(phoneName) couldn't ring", body: "The phone has no alarm sound it can play. Check its alarm volume and alarm tone.") }
            if on != phoneRinging { phoneRinging = on
                if isViewLoadedHub { hub.note(on ? "Ringing \(phoneName) for 20 seconds. Click Ring again to stop." : "\(phoneName) stopped ringing") } }
        case "call_result": if m["ok"] as? Bool == false { post(id: "call", title: "The phone couldn't do that", body: "Allow calls in Ferry on the phone (Phone and Call log permissions).") }
        case "otp":
            guard let code = m["code"] as? String else { return }
            if lastCode?.code == code, Date().timeIntervalSince(lastCode!.at) < 120 { return }      // already bannered from the notification
            lastCode = (code, Date())
            let copied = maybeAutoCopyOtp(code)
            let c = UNMutableNotificationContent()
            c.title = "Code \(code)" + (copied ? " (copied)" : "")
            c.body = "From \(m["from"] as? String ?? phoneName)." + (copied ? " Ready to paste." : " Click to copy it.")
            c.categoryIdentifier = "OTP"
            c.userInfo = ["otp": code]
            linkLog("one-time code received (\(code.count) digits, autoCopied: \(copied))")
            center.add(UNNotificationRequest(identifier: "otp", content: c, trigger: nil))
        case "sms_result":
            let ok = m["ok"] as? Bool ?? false
            linkLog("sms result: \(ok) \(m["error"] ?? "")")
            if let w = messages { w.sent(id: (m["id"] as? NSNumber)?.intValue, ok: ok, error: m["error"] as? String) }
            else { post(id: "sms", title: ok ? "Text message sent" : "Text message not sent", body: ok ? "" : (m["error"] as? String ?? "Send it again from the phone's Messages app.")) }
        case "sms_threads":
            if smsCheck {      // test hook: counts only, never names or text
                let items = m["items"] as? [[String: Any]] ?? []
                linkLog("sms check: \(m["need"] as? Bool == true ? "no access" : "\(items.count) conversations, \(items.filter { $0["group"] as? Bool == true }.count) group, \(items.filter { ($0["unread"] as? Int ?? 0) > 0 }.count) with unread, from \(items.contains { $0["out"] != nil } ? "texts only (fallback)" : "the conversation list")")")
                if let first = items.first?["thread"] { session?.send(["t": "sms_messages", "thread": first, "n": 80]) } else { smsCheck = false }
            }
            messages?.gotThreads(m)
            v2.quickSearch?.gotThreads(m)
        case "contacts":
            contacts?.got(m)
            v2.quickSearch?.gotContacts(m)
        case "contact_avatar": contacts?.gotAvatar(m)
        case "mms_part": messages?.gotMmsPart(m)
        case "sms_messages":
            if smsCheck {
                smsCheck = false
                let items = m["items"] as? [[String: Any]] ?? []
                let dates = items.compactMap { ($0["date"] as? NSNumber)?.doubleValue }
                linkLog("sms check: newest conversation \(items.count) messages, \(items.filter { $0["mms"] != nil }.count) picture/group, oldest first: \(dates == dates.sorted())")
            }
            messages?.gotMessages(m)
        case "sms_changed": messages?.changed()
        case "perms_changed":                       // something was allowed on the phone: windows waiting for it fill in
            linkLog("phone: a permission was allowed; reloading open windows")
            messages?.changed(); contacts?.reloadIfWaiting(); photos?.reloadIfWaiting()
        default: _ = handleV2Message(m)
        }
    }

    func chunk(_ id: UInt32, _ d: Data) {
        guard let f = incoming[id] else { return }
        do {
            try f.0.write(contentsOf: d)
            TransferBoard.shared.add("in:\(id)", bytes: Int64(d.count))
        } catch {
            let name = incomingName[id] ?? "file"
            linkLog("file write failed (\(name)): \(error.localizedDescription)")
            retireIncoming(id)
            post(id: "filewrite:\(id)", title: "Couldn't save \(name)", body: "Check free disk space on your Mac and send it again.")
        }
    }

    /// A transfer cut off by a disconnect leaves no half-written file behind.
    func dropPartialDownloads() {
        for id in Array(incoming.keys) { retireIncoming(id) }
        incoming.removeAll(); incomingName.removeAll(); incomingRid.removeAll()
        prunePartials()
    }
    /// One transfer that won't continue on its session: kept for a resume when it can be, else removed.
    private func retireIncoming(_ id: UInt32) {
        guard let f = incoming.removeValue(forKey: id) else { return }
        defer { incomingName[id] = nil; incomingRid[id] = nil }
        let have = (try? f.0.offset()).map { Int64($0) } ?? 0
        try? f.0.close()
        TransferBoard.shared.end("in:\(id)", ok: false)
        if let rid = incomingRid[id], let name = incomingName[id], have > 0 {     // P4.4: kept for a resume
            partials[rid] = (f.1, name, f.2, have, Date())
            linkLog("partial file kept for a resume: \(name) (\(have) of \(f.2) bytes)")
            return
        }
        incomingClip.remove(id); incomingClipText.remove(id); incomingPhoto.remove(id)
        try? FileManager.default.removeItem(at: f.1)
        linkLog("partial file removed: \(incomingName[id] ?? f.1.lastPathComponent)")
    }
    /** Half files nobody resumed within 15 min are removed (never left looking like real files: they stay .part). */
    private func prunePartials() {
        for (rid, p) in partials where Date().timeIntervalSince(p.at) > 900 {
            try? FileManager.default.removeItem(at: p.url); partials[rid] = nil
            linkLog("partial file removed (not resumed in 15 min): \(p.name)")
        }
    }
    // MARK: cancel (file_cancel)

    /// The island's Stop and the hub's Cancel: every link transfer stops on this Mac, and the phone is told to stop its
    /// own (including files it has queued). Half files are removed and never resumed.
    @objc public func cancelAllTransfers() {
        let ins = Array(incoming.keys), outs = outgoing, waits = waitingResends
        linkLog("cancel: stopping every link transfer (\(outs.count) to the phone, \(ins.count) from it, \(waits.count) waiting to go again)")
        for id in ins { dropIncoming(id, why: "on this Mac") }
        for (id, rid) in outs { cancelOutgoing(id: id, rid: rid) }
        for rid in waits { cancelledRids.add(rid); sendsByRid[rid] = nil; haveWaiters[rid] = nil }
        waitingResends.removeAll()
        for (rid, p) in partials { cancelledRids.add(rid); try? FileManager.default.removeItem(at: p.url) }
        partials.removeAll()
        session?.send(TransferCancel.all.message)
        quickShare.cancelAll()
    }

    /// The phone cancelled: the same here, without answering (a cancel is never echoed). No match: ignored.
    private func peerCancelled(_ c: TransferCancel) {
        var hit = 0
        for id in Array(incoming.keys) where c.matches(dir: .toMac, id: id, rid: incomingRid[id]) { dropIncoming(id, why: "on the phone"); hit += 1 }
        for (id, rid) in outgoing where c.matches(dir: .toPhone, id: id, rid: rid) { cancelOutgoing(id: id, rid: rid); hit += 1 }
        for rid in waitingResends where c.matches(dir: .toPhone, id: 0, rid: rid) {
            cancelledRids.add(rid); sendsByRid[rid] = nil; haveWaiters[rid] = nil; waitingResends.remove(rid); hit += 1
        }
        // Half files of the phone's cut-off sends, kept for a resume that must not come now.
        for (rid, p) in partials where c.matches(dir: .toMac, id: 0, rid: rid) {
            cancelledRids.add(rid); try? FileManager.default.removeItem(at: p.url); partials[rid] = nil; hit += 1
        }
        linkLog(hit > 0 ? "cancel from the phone: \(hit) transfer\(hit == 1 ? "" : "s") stopped" : "cancel from the phone matched nothing (already finished); ignored")
    }

    /// One file from the phone that stops for good: its hidden half file goes, no resume is kept, the board says Cancelled.
    private func dropIncoming(_ id: UInt32, why: String) {
        guard let f = incoming.removeValue(forKey: id) else { return }
        try? f.0.close()
        try? FileManager.default.removeItem(at: f.1)
        let name = incomingName.removeValue(forKey: id) ?? f.1.lastPathComponent
        let rid = incomingRid.removeValue(forKey: id)
        incomingClip.remove(id); incomingClipText.remove(id)
        if incomingPhoto.remove(id) != nil { photos?.refused(name: name, note: "\(name) was cancelled") }
        if let rid {
            cancelledRids.add(rid)
            if let p = partials.removeValue(forKey: rid), p.url != f.1 { try? FileManager.default.removeItem(at: p.url) }
        }
        TransferBoard.shared.end("in:\(id)", .cancelled)
        linkLog("file cancelled \(why): \(name); its half file removed")
    }

    /// One send to the phone that stops for good: its loop ends at the next chunk and sends no file_end; no re-send.
    private func cancelOutgoing(id: UInt32, rid: String) {
        cancelledRids.add(rid)
        outgoing[id] = nil; sendsByRid[rid] = nil; haveWaiters[rid] = nil; waitingResends.remove(rid)
        TransferBoard.shared.end("out:\(id)", .cancelled)
    }

    /** P4.4: how much of `rid` the phone already has (0 after 5 s without an answer: an older phone app). */
    private func askHave(_ s: Session, _ rid: String, _ done: @escaping (Int64) -> Void) {
        haveWaiters[rid] = done
        s.send(["t": "file_q", "rid": rid])
        let wait: Double = s.transportKind == "relay" ? 20 : 10
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.haveWaiters.removeValue(forKey: rid)?(0) }
    }

    /// Where a file from the phone is written while it arrives: hidden, in Downloads (same disk, so the final rename is
    /// instant). A crash or a forced quit can leave one behind; the next launch removes it. Never a real-looking half file.
    static func partURL(id: UInt32, name: String) -> URL {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(".ferry-\(id)-\(String(name.prefix(120))).part")
    }

    private func removeLeftoverParts() {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        guard let all = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for n in all where n.hasPrefix(".ferry-") && n.hasSuffix(".part") {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(n))
            linkLog("removed a half-received file left from before: \(n)")
        }
    }

    func uniqueDownload(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let safe = name.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).isEmpty ? "file" : name
        var url = dir.appendingPathComponent(safe)
        var i = 2
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(i)" : "\(base) \(i).\(ext)"); i += 1
        }
        return url
    }

    // MARK: phone app version

    private var updateSentFor: Int?
    /// The Mac carries the phone app it was built with: a phone running an older one gets it over the link, once
    /// per launch, and installs it silently (Ferry is its own installer after the first time).
    func updatePhoneIfOld(version: Int) {
        guard let res = Bundle.main.resourceURL else { return }
        let apk = res.appendingPathComponent("Ferry.apk")
        guard let txt = try? String(contentsOf: res.appendingPathComponent("phone-version.txt"), encoding: .utf8),
              let bundled = Int(txt.trimmingCharacters(in: .whitespacesAndNewlines)),
              FileManager.default.fileExists(atPath: apk.path) else { return }
        linkLog("phone app: version \(version), this Mac carries \(bundled)")
        phoneVersionNow = version; bundledPhoneVersion = bundled
        // 12-12: the phone asked for "install apps" first; once allowed (Android restarts Ferry), the next session must
        // send again: one send per version per 2 minutes, not per launch.
        guard version < bundled, updateSentFor != version || Date().timeIntervalSince(updateSentAt) > 120, !phoneNeedsReinstall else { return }
        updateSentFor = version; updateSentAt = Date()
        sendUpdateWhenSettled(apk, tries: 0)
    }

    /// The phone's control service is switched on in its Settings but not running (seen 12-09, cause unknown): Android
    /// only starts it again when the app is reinstalled (or the person toggles the switch). Reinstall the same version
    /// once per launch, after a 20 s second look (Android binds it a moment after the app starts).
    private var stuckReinstallSent = false
    private func restartStuckControl() {
        guard !stuckReinstallSent, let apk = Bundle.main.resourceURL?.appendingPathComponent("Ferry.apk"),
              FileManager.default.fileExists(atPath: apk.path) else { return }
        guard phoneVersionNow >= bundledPhoneVersion else { return }       // the normal update already restarts it
        stuckReinstallSent = true
        // Look again in 20 s: the service may still be on its way (Android binds it a moment after the app starts).
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self else { return }
            guard !self.phoneInput else { self.stuckReinstallSent = false; return }
            linkLog("phone control service: switched on but not running; reinstalling the phone app to restart it")
            self.sendUpdateWhenSettled(apk, tries: 0)
        }
    }

    /// Reinstalling restarts the phone app, so never in the middle of a Wi-Fi ↔ cable switch: wait until the link
    /// has stayed the same for 10 s.
    private var updateWaitNoted = false
    private var updateRetries = 0
    private var updateSentAt = Date.distantPast
    private var phoneVersionNow = 0, bundledPhoneVersion = 0
    /// The phone's installer refused the update (realme's verifier does this now and then, e.g. right after a big file
    /// arrived): try again in a minute, up to 3 times per launch.
    private func retryPhoneUpdate() {
        guard updateRetries < 3, let apk = Bundle.main.resourceURL?.appendingPathComponent("Ferry.apk") else { return }
        updateRetries += 1
        linkLog("phone app: the phone refused the update; trying again in 60 s (\(updateRetries) of 3)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 50) { [weak self] in
            guard let self, self.phoneVersionNow < self.bundledPhoneVersion else { return }   // updated meanwhile
            self.sendUpdateWhenSettled(apk, tries: 0)
        }
    }
    private func sendUpdateWhenSettled(_ apk: URL, tries: Int, for phone: String? = nil) {
        let s = session
        let target = phone ?? s?.peerId
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, tries < 30 else { return }
            guard PhoneAppRestart.updateStillFor(target: target, current: self.session?.peerId) else {
                linkLog("phone app: \(self.session?.peerName ?? "another phone") holds the Mac now; the update waits for its own phone's next link")
                self.updateSentFor = nil
                return
            }
            // A cable answer still pending blocks the restart, but only while fresh: the cable loop drops it after 12 s,
            // except while it is paused (a test's solo, a tether), when a stale mark used to hold every update forever
            // (12-12: the CMF and a test phone never got theirs while the realme sat on the cable).
            let cableWaiting = self.usbPending.map { Date().timeIntervalSince($0.since) < 12 } ?? false
            guard let now = self.session, now === s, !cableWaiting, !self.usbBusy else {
                return self.sendUpdateWhenSettled(apk, tries: tries + 1, for: target)
            }
            // The phone app restarts to update: never in the middle of a transfer or a mirror session.
            // Wait for them however long they take (these waits don't count as tries).
            if TransferBoard.shared.isBusy || self.fastLane || self.mirror != nil || self.phoneInCall {
                if tries == 0 || !self.updateWaitNoted { linkLog("phone app: update waits until transfers, the mirror and any call are done"); self.updateWaitNoted = true }
                return self.sendUpdateWhenSettled(apk, tries: tries, for: target)
            }
            self.updateWaitNoted = false
            linkLog("phone app: sending the update over \(now.transportKind)")
            if now.transportKind == "usb" { self.updateOverUsbAt = Date() }
            PhoneAppRestart.updateAt = Date()      // any link: the next fresh hello on an old session means "updated"
            self.hub.note("Updating Ferry on \(self.phoneName)")
            // Always over the link: the phone installs what arrives there. File transfer or the fast lane would only
            // drop Ferry.apk into Download (12-13 14:02: a held File transfer pick took the update and it never came).
            self.send(file: apk, clip: false, lane: false)
        }
    }

    // MARK: clipboard (Mac -> phone, automatic)

    private var incomingClip = Set<UInt32>()

    /// The phone copied text (via clipText file), a picture, or a file: large text goes onto the pasteboard as `.string`,
    /// a picture as itself (pastes into any app), and anything else as a file URL (pastes in Finder).
    func putClipFile(_ url: URL, isText: Bool = false) {
        let pb = NSPasteboard.general
        pb.clearContents()
        if isText, let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) {
            pb.setString(text, forType: .string)
            lastChange = pb.changeCount
            clipSync.receivedRemoteText(text)
            if text.utf8.count <= clipHistory.maxBytes { clipHistory.record(text, fromPhone: true) }
            try? FileManager.default.removeItem(at: url)
            linkLog("clip from phone: large text \(data.count) bytes")
            hub.note("Clipboard from \(phoneName)")
            return
        }
        var d: Data?
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
           let data = try? Data(contentsOf: url), let img = NSImage(data: data) {
            pb.writeObjects([img])
            pb.setData(data, forType: NSPasteboard.PasteboardType(type.identifier))
            if type != .png, let t = img.tiffRepresentation, let png = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) {
                pb.setData(png, forType: .png)
            }
            d = ClipSync.digest(pb.data(forType: .png) ?? data)
        } else {
            pb.writeObjects([url as NSURL])
            let key = url.path + "|" + ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.description ?? "")
            d = ClipSync.digest(key)
        }
        lastChange = pb.changeCount
        clipSync.receivedRemoteFile(digest: d)
        linkLog("clip from phone: file \(url.lastPathComponent)")
        hub.note("Clipboard from \(phoneName)")
    }

    func pollClipboard() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount
        let skip = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType"]
        if let types = pb.types?.map(\.rawValue), types.contains(where: skip.contains) { return }
        // A copied file (Finder also puts its name as text: the file wins), then text, then a picture.
        if let url = Self.clipFile(pb) { return sendClipFile(url, name: url.lastPathComponent) }
        if pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false, let png = Self.clipImage(pb) {
            let url = clipDir(out: true).appendingPathComponent("Image.png")
            guard (try? png.write(to: url, options: .atomic)) != nil else { return }
            return sendClipFile(url, name: "Image.png", digest: ClipSync.digest(png))
        }
        guard let text = pb.string(forType: .string), !text.isEmpty else { return }
        clipHistory.record(text, fromPhone: false)
        dispatchLocalText(text, force: false)
    }

    func dispatchLocalText(_ text: String, force: Bool) {
        let bytes = text.utf8.count
        if !ClipSync.shouldInlineText(text) {
            guard bytes <= ClipSync.maxTextFileBytes else {
                linkLog("clip to phone: text too big for clipboard sync (\(bytes) bytes, max \(ClipSync.maxTextFileBytes))")
                return
            }
            let data = Data(text.utf8)
            let url = clipDir(out: true).appendingPathComponent("clipboard.txt")
            guard (try? data.write(to: url, options: .atomic)) != nil else { return }
            return sendClipFile(url, name: "clipboard.txt", isText: true, digest: ClipSync.digest(data), force: force)
        }
        let connected = session != nil && session?.isClosed == false
        guard let out = clipSync.localText(text, connected: connected, now: Date(), force: force) else {
            if !connected {
                macBeacon.bleSend(["t": "clip", "text": text])             // and now over Bluetooth when it is near (≤ 4 KB)
            }
            return
        }
        session?.send(["t": "clip", "text": out.text, "seq": out.seq])
        linkLog("clip to phone: \(bytes) bytes")
    }

    /// One regular file of at most 20 MB copied in Finder (bigger ones belong to Send File: every ⌘C must stay cheap).
    static func clipFile(_ pb: NSPasteboard) -> URL? {
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], urls.count == 1,
              let v = try? urls[0].resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true,
              (v.fileSize ?? 0) <= 20 << 20 else { return nil }
        return urls[0]
    }

    /// A copied picture (screenshot, Preview, a browser's Copy Image) as PNG, at most 32 MB.
    static func clipImage(_ pb: NSPasteboard) -> Data? {
        if let d = pb.data(forType: .png), d.count <= 32 << 20 { return d }
        guard let t = pb.data(forType: .tiff), let rep = NSBitmapImageRep(data: t),
              let d = rep.representation(using: .png, properties: [:]), d.count <= 32 << 20 else { return nil }
        return d
    }

    /// Where clipboard files wait: outgoing copies, or what the phone copied (kept until the next one).
    func clipDir(out: Bool) -> URL {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ferry/Clipboard/" + (out ? "out" : "in"), isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    private func sendClipFile(_ url: URL, name: String, isText: Bool = false, digest: Data? = nil, force: Bool = false) {
        let d: Data
        if let digest { d = digest }
        else {
            let key = url.path + "|" + ((try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.description ?? "")
            d = ClipSync.digest(key)
        }
        let pf = ClipSync.PendingFile(url: url, name: name, isText: isText, digest: d)
        let connected = session != nil && session?.isClosed == false
        guard clipSync.localFile(pf, connected: connected, force: force) else { return }
        send(file: url, clip: true, clipText: isText)
        linkLog("clip to phone: \(isText ? "text file " : "file ")\(name)")
    }

    // MARK: actions

    /// Ring: rings the phone for 20 s at full alarm volume; a second click stops it. The hub says which.
    var phoneRinging = false
    @objc func ring() {
        if phoneRinging { phoneRinging = false; sendOrBle(["t": "ring_stop"]); hub.note("\(phoneName) stopped ringing"); return }
        sendOrBle(["t": "ring"])
    }

    /// First install of the phone app over the cable (AdbInstaller.swift).
    let adbInstaller = AdbInstaller()
    @objc func installOverCable() { adbInstaller.start(apk: Bundle.main.resourceURL?.appendingPathComponent("Ferry.apk")) }

    /// Media controls (PhoneMedia.swift): what plays on the phone, and the menu's buttons for it.
    lazy var phoneMedia: PhoneMedia = {
        let p = PhoneMedia()
        p.send = { [weak self] m in self?.sendOrBle(m) }
        p.isEcho = { [weak self] in self?.macSide.echo.isEcho(at: ProcessInfo.processInfo.systemUptime) ?? false }
        return p
    }()
    /// The phone rings this Mac, presses its media keys and reads its battery (MacSideBridge.swift).
    lazy var macSide: MacSideBridge = {
        let b = MacSideBridge()
        b.send = { [weak self] m in self?.sendOrBle(m) }
        b.phoneHoldsNowPlaying = { [weak self] in self?.phoneMedia.now != nil }
        return b
    }()
    @objc func mediaToggle() { phoneMedia.command("toggle") }
    @objc func mediaNext() { phoneMedia.command("next") }
    @objc func mediaPrev() { phoneMedia.command("prev") }

    @objc func onClipTileClick() {
        if session != nil && !phoneInput {
            askPhoneInput()
        } else {
            hub.note("Clipboard syncs automatically both ways")
        }
    }

    /// Kept for the internal dev/test hook (`dev.ferrylink.cmd` "clip"); manual UI buttons are retired.
    @objc func sendClipboard() {
        let pb = NSPasteboard.general
        if let url = Self.clipFile(pb) { return sendClipFile(url, name: url.lastPathComponent, force: true) }
        if pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false, let png = Self.clipImage(pb) {
            let url = clipDir(out: true).appendingPathComponent("Image.png")
            if (try? png.write(to: url)) != nil { sendClipFile(url, name: "Image.png", digest: ClipSync.digest(png), force: true) }
            return
        }
        if let t = pb.string(forType: .string), !t.isEmpty { dispatchLocalText(t, force: true); return }
        post(id: "clip", title: "Nothing copied on the Mac", body: "Copy some text, a picture or a file first.")
    }

    @objc func sendFiles() {
        let p = NSOpenPanel()
        p.allowsMultipleSelection = true; p.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        if p.runModal() == .OK { p.urls.forEach(send(file:)) }
    }

    func send(file url: URL) { send(file: url, clip: false) }
    static func sha256(of u: URL) -> String {
        guard let h = try? FileHandle(forReadingFrom: u) else { return "unreadable" }
        defer { try? h.close() }
        var d = SHA256()
        while let b = autoreleasepool(invoking: { try? h.read(upToCount: 1 << 20) }), !b.isEmpty { d.update(data: b) }
        defer { giveBackMemory() }
        return d.finalize().map { String(format: "%02x", $0) }.joined()
    }
    /// After a big transfer: macOS keeps freed large blocks for reuse and Activity Monitor counts them as Ferry's
    /// (12-13: 200 MB of empty 8 MB blocks after a 200 MB file). Hand them back.
    static func giveBackMemory() { malloc_zone_pressure_relief(nil, 0) }
    /// clip: the phone puts the file on its clipboard instead of in Downloads.
    /// A send cut off by a connection change goes again (from the start) once a session is back, cable or Wi-Fi;
    /// the phone already removed the half-file. At most 3 times after the link dropped, and within 2 minutes of the cut.
    /// The Mac's own move to a better link (Wi-Fi replaced by the cable) doesn't count against those 3, else a single
    /// cable drop and the move back would use up two of them; such moves stop after 6, so a flapping link still ends.
    private func resend(_ url: URL, clip: Bool, clipText: Bool = false, tries: Int, moves: Int, since: Date = Date(), rid: String? = nil) {
        if let rid, cancelledRids.contains(rid) { waitingResends.remove(rid); return linkLog("file send: \(url.lastPathComponent) was cancelled; not sent again") }
        if let rid { waitingResends.insert(rid) }
        let gaveUp = { [weak self] (why: String) in if let rid { self?.waitingResends.remove(rid) }; linkLog(why) }
        guard tries <= 3 else { return gaveUp("file send gave up after 3 tries: \(url.lastPathComponent)") }
        guard moves <= 6 else { return gaveUp("file send gave up: the link changed 6 times: \(url.lastPathComponent)") }
        // The person picked File transfer while this file went over the cable link (that pick is what cut it): it goes
        // on over File transfer, not over Wi-Fi (12-13 13:46:39: resumed over Wi-Fi at 5.5 MB/s). It starts over
        // there (file mode can't resume), so the phone drops its half file first.
        if !clip, userChoseFiles, !overUsb, url != Bundle.main.resourceURL?.appendingPathComponent("Ferry.apk"), let fm = fileModeSend {
            if let rid { session?.send(TransferCancel.one(dir: .toPhone, id: nil, rid: rid).message); waitingResends.remove(rid) }
            if fm(url) { return linkLog("file send: File transfer is up; \(url.lastPathComponent) goes on over it (from the start)") }
        }
        guard let s = session, !s.isClosed else {
            if Date().timeIntervalSince(since) > 120 { return gaveUp("file send gave up (phone not back in 2 min): \(url.lastPathComponent)") }
            return DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.resend(url, clip: clip, clipText: clipText, tries: tries, moves: moves, since: since, rid: rid) }
        }
        send(file: url, clip: clip, clipText: clipText, lane: false, tries: tries, moves: moves, rid: rid)
    }

    func send(file url: URL, clip: Bool, clipText: Bool = false, lane useLane: Bool = true, tries: Int = 0, moves: Int = 0, rid ridIn: String? = nil) {
        let rid = ridIn ?? UUID().uuidString.lowercased()
        // P3.4: far apart, files over 20 MB wait for a link that allows them (re-sends too: a cut big send must not
        // continue over the relay).
        if let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
           farHoldFile(url, clip: clip, size: sz, rid: rid, moves: moves + (tries > 0 ? 1 : 0)) { return }
        // Step 4: no shared Wi-Fi and a big file: over the phone's private network (the re-sends and the fast lane's
        // fallback pass lane: false and never start a round).
        if !clip, useLane, let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
           privnet.take(.file(bytes: sz), run: { [weak self] in self?.send(file: url, clip: false, lane: false) }) { return }
        // P1.14 A: File transfer is up by the person's pick: any file goes over it, not over Wi-Fi.
        if !clip, useLane, userChoseFiles, !overUsb, let fm = fileModeSend, fm(url) { return }
        // Owner 12-13: over the cable, the person chooses fast lane or cable link (LaneAsk), from 50 MB.
        if !clip, useLane, overUsb, !userChoseFiles, fastLaneSend != nil,
           let sz = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value,
           sz >= CableCopy.askMinBytes, url != Bundle.main.resourceURL?.appendingPathComponent("Ferry.apk") {
            return laneAsk.ask(url)
        }
        guard let s = session, let h = try? FileHandle(forReadingFrom: url) else { return }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? -1
        // P4.4: a re-send first asks how much already arrived.
        if !clip, tries > 0 || moves > 0 {
            return askHave(s, rid) { [weak self] have in
                guard self?.cancelledRids.contains(rid) == false else { self?.waitingResends.remove(rid); return }
                let from = (have > 0 && have <= size) ? have : 0
                if from > 0 { linkLog("file send: resuming \(url.lastPathComponent) at \(from) of \(size) bytes") }
                self?.sendBody(s, h, url: url, size: size, clip: clip, clipText: clipText, tries: tries, moves: moves, rid: rid, from: from)
            }
        }
        sendBody(s, h, url: url, size: size, clip: clip, clipText: clipText, tries: tries, moves: moves, rid: rid, from: 0)
    }

    private func sendBody(_ s: Session, _ h: FileHandle, url: URL, size: Int64, clip: Bool, clipText: Bool = false, tries: Int, moves: Int, rid: String, from: Int64) {
        if cancelledRids.contains(rid) { try? h.close(); waitingResends.remove(rid); return }
        guard !s.isClosed else { try? h.close(); return resend(url, clip: clip, clipText: clipText, tries: tries + 1, moves: moves, rid: rid) }
        if from > 0 { try? h.seek(toOffset: UInt64(from)) }
        let id = UInt32.random(in: 1..<V2ChunkID.rangeStart)      // 0x6F00_0000+ Continuity v2, 0x7000_0000+ Phone Files
        outgoing[id] = rid; waitingResends.remove(rid)
        if !clip { sendsByRid[rid] = (url, clip, tries, moves, false) }
        var offer: [String: Any] = ["t": "file", "id": id, "name": url.lastPathComponent, "size": size, "clip": clip, "rid": rid, "from": from]
        if clipText { offer["clipText"] = true }
        s.send(offer)
        let tid = "out:\(id)"
        TransferBoard.shared.start(tid, name: url.lastPathComponent, size: size, toPhone: true,
                                   quiet: url.path.hasPrefix(Bundle.main.bundlePath), initialDone: from)      // the phone app update
        DispatchQueue.global(qos: .userInitiated).async {
            let sem = DispatchSemaphore(value: 4)        // at most 4 chunks (1 MiB) in flight
            let t0 = Date()
            var bad = false, stopped = false
            while !s.isClosed, let d = try? h.read(upToCount: 256 * 1024), !d.isEmpty {
                if self.cancelledRids.contains(rid) { stopped = true; break }
                if self.isBad(rid) { bad = true; break }
                if self.wasMoved(rid) { break }
                sem.wait()
                let n = Int64(d.count)
                s.sendChunk(id, d) { TransferBoard.shared.add(tid, bytes: n); sem.signal() }
            }
            for _ in 0..<4 { sem.wait() }        // all chunks handed to the network
            for _ in 0..<4 { sem.signal() }      // libdispatch traps if a semaphore dies below its start value
            DispatchQueue.main.async { self.outgoing[id] = nil }
            if stopped || self.cancelledRids.contains(rid) {       // file_cancel: no file_end, no re-send
                try? h.close()
                TransferBoard.shared.end(tid, .cancelled)
                DispatchQueue.main.async { self.sendsByRid[rid] = nil }
                linkLog("file send cancelled: \(url.lastPathComponent)")
                return
            }
            if self.wasMoved(rid) {              // P1.14 D: the faster lane copies it now
                TransferBoard.shared.drop(tid)
                DispatchQueue.main.async { self.sendsByRid[rid] = nil; self.movedLock.withLock { _ = self.movedRids.remove(rid) } }
                linkLog("file send: \(url.lastPathComponent) moved to the faster lane")
                return
            }
            if bad || self.isBad(rid) {          // file_bad: the re-send (new id) is already on its way
                TransferBoard.shared.end(tid, ok: false)
                return
            }
            if s.isClosed {
                DispatchQueue.main.async { self.sendsByRid[rid] = nil }
                TransferBoard.shared.end(tid, ok: false)
                linkLog("file send cut off (connection changed): \(url.lastPathComponent); sending it again once the phone is back")
                return DispatchQueue.main.async {
                    // attach() closes the old session and sets the new one in the same main-queue turn, so a live
                    // different session here means the Mac moved the link itself rather than lost it.
                    let moved = self.session.map { $0 !== s && !$0.isClosed } ?? false
                    if moved { linkLog("file send: the link moved to \(self.session?.transportKind ?? "?"); this re-send is not counted as a try") }
                    // A cut on the cable is often the person picking File transfer; that word comes a moment later on
                    // the new link. Wait for it, so the rest goes over File transfer instead of Wi-Fi.
                    let wait: Double = s.transportKind == "usb" && !clip ? 2.5 : 0
                    DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
                        self.resend(url, clip: clip, clipText: clipText, tries: tries + (moved ? 0 : 1), moves: moves + (moved ? 1 : 0), rid: rid)
                    }
                }
            }
            s.send(["t": "file_end", "id": id])
            TransferBoard.shared.end(tid, ok: true)
            DispatchQueue.main.async {          // a late file_bad (the phone discarded it) still gets a whole re-send for 10 min
                if self.sendsByRid[rid] != nil { self.sendsByRid[rid]?.done = true }
                DispatchQueue.main.asyncAfter(deadline: .now() + 600) { self.sendsByRid[rid] = nil }
            }
            let secs = Date().timeIntervalSince(t0)
            linkLog(String(format: "file sent: %@ %.1f MB in %.2f s (%.1f MB/s)", url.lastPathComponent,
                           Double(size) / 1e6, secs, Double(size) / 1e6 / max(secs, 0.001)))
            if size > 8 << 20 { Self.giveBackMemory() }
        }
    }

    @objc func pair() {
        pairPanel?.close()
        pairPanel = nil
        let code = server.newPairingCode()
        linkLog("pairing: new code issued (expires in 120 s)")
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 380, height: 220),
                        styleMask: [.titled, .closable], backing: .buffered, defer: false)
        p.title = "Pair a phone"
        p.isFloatingPanel = true
        p.isReleasedWhenClosed = false
        p.center()
        let v = NSStackView()
        v.orientation = .vertical
        v.alignment = .centerX
        v.spacing = 12
        v.edgeInsets = NSEdgeInsets(top: 20, left: 24, bottom: 20, right: 24)
        let info = NSTextField(wrappingLabelWithString: "On your phone, open Ferry, choose \(server.serviceName) (this Mac's name stays hidden until you pair) and enter:")
        info.alignment = .center
        info.preferredMaxLayoutWidth = 332
        let codeLabel = NSTextField(labelWithString: "\(code.prefix(3)) \(code.suffix(3))")
        codeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 32, weight: .semibold)
        codeLabel.isSelectable = true
        let hint = NSTextField(wrappingLabelWithString: "Works once and expires in 2 minutes. Spaces are optional on the phone.")
        hint.alignment = .center
        hint.font = NSFont.systemFont(ofSize: 12)
        hint.textColor = .secondaryLabelColor
        hint.preferredMaxLayoutWidth = 332
        let closeBtn = NSButton(title: "Close", target: p, action: #selector(NSWindow.performClose(_:)))
        closeBtn.keyEquivalent = "\u{1b}"
        v.addArrangedSubview(info)
        v.addArrangedSubview(codeLabel)
        v.addArrangedSubview(hint)
        v.addArrangedSubview(closeBtn)
        p.contentView = v
        pairPanel = p
        NSApp.activate(ignoringOtherApps: true)
        p.makeKeyAndOrderFront(nil)
    }

    @objc func openFiles() { openFerryWindow() }

    /// The phone the Phone Screen window was opened for (its id).
    private var mirrorPhone: String?

    @objc func openMirror() {
        if let m = mirror { m.show(); return }
        let m = MirrorWindowController(phoneName: phoneName.isEmpty ? "Phone" : phoneName, hid: hid,
                                       send: { [weak self] msg in
                                           if self?.far.mirrorHeld == true, msg["t"] as? String == "mirror_start" { return }    // P3.4
                                           self?.session?.send(msg) },
                                       onClosed: { [weak self] in self?.mirror = nil; self?.far.mirrorHeld = false })
        mirror = m
        mirrorPhone = session?.peerId
        // Not while held far apart (12-12: "usb control: on" for a held window, then the relay session dropped 6 s later).
        m.usbHidAllowed = { [weak self] in guard let self else { return false }; return self.usbLinkOn && !self.phoneInput && !self.far.mirrorHeld }
        m.viaCable = { [weak self] in self?.overUsb ?? false }
        m.viaKind = { [weak self] in self?.session?.transportKind ?? "" }
        m.directSummary = { [weak self] in (self?.session?.transport as? DirectTransport)?.summary }
        m.airControl = phoneInput
        m.phoneAppOld = phoneAppOld
        if let l = phoneLock { m.lockState(l) }
        m.show()
        // Step 4: no shared Wi-Fi: the window waits while the Mac reaches the phone over its private network; the
        // session that comes up there gets mirror_start like any reconnect, and closing the window ends the round.
        if privnet.take(.screen, run: {}) {
            m.startNote("Reaching your phone directly…", detail: "There is no Wi-Fi you both share, so your Mac joins the phone's own network for Phone Screen. Its usual Wi-Fi comes back when you close this.")
            return linkLog("mirror: waiting for the phone's private network")
        }
        if !farMirrorMayStart(m, on: session, stopIfLive: false) { return }        // P3.4: far apart, the window says why
        let route = ["usb": "the cable", "wifi": "Wi-Fi", "direct": "a direct path (mobile data)", "relay": "the relay"][session?.transportKind ?? ""] ?? (session?.transportKind ?? "no link")
        linkLog("mirror: over \(route) (phone control \(phoneInput ? "on" : "off"))")
        session?.send(MirrorWindowController.startMessage())
        session?.matchClocks()
        // A 0.4.5+ phone brings up its control switch itself before asking to share; older ones need the nudge.
        if !phoneInput && !hid.available && phoneAppOld { session?.send(["t": "input_setup"]) }
    }

    var contacts: ContactsWindowController?
    lazy var handsFree = HandsFree()
    /// The phone's contacts, live: search, Call (the phone dials) or Text (Messages opens to that number).
    @objc func openContacts() {
        guard session != nil else { return }
        if contacts == nil {
            contacts = ContactsWindowController(phoneName: linkPhoneName,
                send: { [weak self] m in self?.session?.send(m) },
                onCall: { [weak self] n in self?.session?.send(["t": "call_dial", "number": n]) },
                onText: { [weak self] n in self?.openMessages(); self?.messages?.compose(to: n) },
                onClosed: { [weak self] in self?.contacts = nil })
            contacts?.load()
        }
        NSApp.activate(ignoringOtherApps: true)
        contacts?.showWindow(nil)
    }

    var messages: MessagesWindowController?
    /// The phone's text conversations: read, reply, start a new one.
    @objc func openMessages() {
        guard session != nil else { return linkLog("messages: not opened, no phone connected") }
        if messages == nil {
            messages = MessagesWindowController(phoneName: linkPhoneName,
                send: { [weak self] m in self?.session?.send(m) },
                onClosed: { [weak self] in self?.messages = nil })
            messages?.load()
        }
        NSApp.activate(ignoringOtherApps: true)
        messages?.showWindow(nil)
        linkLog("messages: window \(messages?.window?.isVisible == true ? "shown" : "NOT shown")")
    }

    @objc func sendText() {
        let a = NSAlert()
        a.messageText = "Send a text message from \(phoneName)"
        a.informativeText = "Sent as an SMS by your phone, from its default SIM."
        let to = NSTextField(frame: NSRect(x: 0, y: 64, width: 280, height: 24)); to.placeholderString = "Phone number"
        let text = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 56)); text.placeholderString = "Message"
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 280, height: 88)); box.addSubview(to); box.addSubview(text)
        a.accessoryView = box
        a.addButton(withTitle: "Send"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = to
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return }
        session?.send(["t": "sms_send", "to": to.stringValue, "text": text.stringValue, "id": Int.random(in: 1...1_000_000)])
    }

    // MARK: open at login (D9, P1.17)

    /// Ferry opens at login by default (D9, 2026-12-11), registered once, from /Applications only (never a test build).
    /// After that the person decides: the menu switch, or System Settings → General → Login Items; Ferry never re-adds
    /// itself once it was turned off.
    func setUpLoginItem() {
        let svc = SMAppService.mainApp, d = UserDefaults.standard
        linkLog("login item: \(loginItemText(svc.status))")
        // Once only: "loginItemAdded" is set on the first successful registration, so a later "off" (menu or System
        // Settings) is never undone. macOS reports a never-registered main app as .notFound (seen 12-11 on 27.2),
        // so that counts as "not yet added" too.
        guard !d.bool(forKey: "loginItemAdded"), Bundle.main.bundlePath.hasPrefix("/Applications/"),
              svc.status == .notRegistered || svc.status == .notFound else { return }
        do { try svc.register(); d.set(true, forKey: "loginItemAdded"); linkLog("login item: added (Ferry now opens at login); now \(loginItemText(svc.status))") }
        catch { linkLog("login item: could not add (\(error.localizedDescription))") }
    }

    func loginItemText(_ s: SMAppService.Status) -> String {
        switch s {
        case .enabled: return "on"
        case .notRegistered: return "off"
        case .requiresApproval: return "off in System Settings (Login Items)"
        case .notFound: return "not added yet"
        @unknown default: return "unknown"
        }
    }

    @objc func toggleLoginItem() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() } else { try svc.register() }
            UserDefaults.standard.set(true, forKey: "loginItemAdded")      // the person decided: never re-added by itself
            linkLog("login item: \(loginItemText(svc.status)) (menu)")
            if svc.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        } catch {
            linkLog("login item: menu change failed (\(error.localizedDescription))")
            post(id: "login", title: "Ferry couldn't change Open at Login", body: "Turn it on or off in System Settings → General → Login Items.")
            SMAppService.openSystemSettingsLoginItems()
        }
        refreshLoginCache()
        rebuildMenu()
    }

    @objc func toggleLock() {
        lockWhenAway.toggle(); rebuildMenu()
        if !lockWhenAway { ble.stopTracking(); session?.send(["t": "presence_stop"]); presenceSession = nil; updatePresenceHint() }
        if lockWhenAway { DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in self?.checkBluetoothReady() } }
    }
    /// Lock When Phone Leaves needs Bluetooth: say plainly what to do when it isn't usable.
    func checkBluetoothReady() {
        guard lockWhenAway else { return }
        let st = ble.state
        if st == "poweredOn" { return }
        linkLog("ble: not usable for Lock When Phone Leaves (state \(st))")
        let body = st == "poweredOff" ? "Turn Bluetooth on (Control Center) so Ferry can tell when your phone walks away."
            : "Allow Bluetooth for Ferry: answer macOS's question, or System Settings → Privacy & Security → Bluetooth → Ferry on."
        post(id: "ble", title: "Lock When Phone Leaves needs Bluetooth", body: body)
    }

    // MARK: calls (control only: the call's audio stays on the phone)

    /// Ringing or on a call: the pointer never moves over to the phone then.
    var phoneInCall = false
    // Android reports a ring twice: first with no number, a moment later with it. One banner, one sound, one Recent line.
    private var ringAt: Date?, ringNoted = false, ringWait: DispatchWorkItem?
    func callState(_ m: [String: Any]) {
        let state = m["state"] as? String ?? "", number = m["number"] as? String ?? ""
        let who = (m["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (number.isEmpty ? "Unknown caller" : number)
        linkLog("call: \(state)")
        phoneInCall = state == "ringing" || state == "offhook"
        applyCallMediaPause(state: state)
        if state != "ringing" { ringAt = nil; ringNoted = false; ringWait?.cancel(); ringWait = nil }
        switch state {
        case "ringing":
            let again = ringAt.map { Date().timeIntervalSince($0) < 30 } ?? false
            if !again { ringAt = Date(); ringNoted = false }
            if number.isEmpty && (m["name"] as? String ?? "").isEmpty {
                if again { return }                      // the number is already showing
                let w = DispatchWorkItem { [weak self] in self?.showRing(who: who, number: "", quiet: false) }
                ringWait = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: w)
                return
            }
            let wasShown = ringWait == nil && again
            ringWait?.cancel(); ringWait = nil
            showRing(who: who, number: number, quiet: wasShown)
        default:
            center.removeDeliveredNotifications(withIdentifiers: ["call"])
        }
    }

    private func showRing(who: String, number: String, quiet: Bool) {
            ringWait = nil
            if isViewLoadedHub && !ringNoted { hub.note("Incoming call: \(who)") }
            ringNoted = true
            let c = UNMutableNotificationContent()
            c.title = "Incoming call: \(who)"
            c.body = (who == number || number.isEmpty) ? "On \(phoneName)" : "\(number) · on \(phoneName)"
            c.categoryIdentifier = "CALL"; c.userInfo = ["call": true]; c.sound = quiet ? nil : .default
            c.interruptionLevel = .timeSensitive
            center.add(UNNotificationRequest(identifier: "call", content: c, trigger: nil))
    }

    @objc func dialNumber() {
        let a = NSAlert()
        a.messageText = "Call from \(phoneName)"
        a.informativeText = "The phone places the call; talk on the phone or its speaker."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24)); f.placeholderString = "Phone number"
        if let s = NSPasteboard.general.string(forType: .string), s.count < 20, s.range(of: "^[+0-9 ()-]{3,}$", options: .regularExpression) != nil { f.stringValue = s }
        a.accessoryView = f
        a.addButton(withTitle: "Call"); a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = f
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn,
              f.stringValue.filter(\.isNumber).count >= 3 else { return }
        session?.send(["t": "call_dial", "number": f.stringValue])
    }

    // MARK: sending: Quick Share, Services menu, drop on the menu-bar icon

    @objc func quickShareSend() {
        let p = NSOpenPanel(); p.allowsMultipleSelection = true; p.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, !p.urls.isEmpty else { return }
        qsPicker.run(files: p.urls, text: nil)
    }

    @objc func sendToPhoneService(_ pb: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard session != nil else { error.pointee = "Your phone isn't connected to Ferry."; return }
        urls.forEach(send(file:))
    }

    @objc func quickShareService(_ pb: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        let urls = (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        let text = urls.isEmpty ? pb.string(forType: .string) : nil
        guard !urls.isEmpty || text != nil else { return }
        // Not DispatchQueue.main: a modal dialog run from inside a main-queue block stops every other main-queue task (the link included) until it closes.
        RunLoop.main.perform(inModes: [.common]) { self.qsPicker.run(files: urls, text: text) }; CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    public func draggingEntered(_ s: NSDraggingInfo) -> NSDragOperation { session != nil ? .copy : [] }
    public func performDragOperation(_ s: NSDraggingInfo) -> Bool {
        let urls = (s.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
        guard session != nil, !urls.isEmpty else { return false }
        urls.forEach(send(file:))
        return true
    }

    // MARK: phone hotspot

    // MARK: Wired Internet (the phone's USB tethering, translated by Ferry)

    public let wired = WiredInternet()
    /// E: where the Mac's internet comes from while Wired Internet runs (checked every 5 s and on every change).
    private(set) var wiredLine: (text: String?, badge: Bool) = (nil, false)
    /// C (P1.14): with Wired Internet on, a Wi-Fi session is asked to move onto the tether (the phone dials this address).
    private var tetherAskedAt = Date.distantPast
    func askLinkOntoTether() {
        guard !leavingTether, case .on(let mine) = wired.state, let s = session,
              TetherMove.ask(kind: s.transportKind, peerHost: s.peerHost, phoneTether: wired.phoneAddress) else { return }
        // At most once a minute: a phone that can't reach this address comes back on Wi-Fi, and must not bounce.
        guard Date().timeIntervalSince(tetherAskedAt) > 60 else { return }
        tetherAskedAt = Date()
        linkLog("wired internet: the link is on Wi-Fi; asking the phone to move it onto the cable (\(mine))")
        s.send(["t": "cable_ip", "ip": mine])
    }
    func refreshWiredLine() {
        let on: Bool = { if case .on = wired.state { return true }; return false }()
        let primary = on ? Self.primaryInterface() : nil, tun = WiredInternet.tunName
        let now = (WiredStatus.line(wiredOn: on, tunName: tun, primaryInterface: primary),
                   WiredStatus.badge(wiredOn: on, tunName: tun, primaryInterface: primary))
        guard now.0 != wiredLine.text || now.1 != wiredLine.badge else { return }
        wiredLine = now
        linkLog("wired internet: " + (now.0 ?? "status line cleared"))
        rebuildMenu()
    }
    /// The Mac's primary IPv4 interface (State:/Network/Global/IPv4 PrimaryInterface).
    static func primaryInterface() -> String? {
        guard let st = SCDynamicStoreCreate(nil, "Ferry" as CFString, nil, nil),
              let v = SCDynamicStoreCopyValue(st, "State:/Network/Global/IPv4" as CFString) as? [String: Any] else { return nil }
        return v["PrimaryInterface"] as? String
    }
    @objc func toggleWired() {
        if case .needsHelper = wired.state { wired.retry(); wired.installHelper(); return }
        if case .failed = wired.state { wired.retry(); return }
        // The checkmark means "running", so a click on anything but a running connection turns it on (and asks the
        // phone again); only a click on a running one turns it off.
        switch wired.state {
        case .starting: return                              // already connecting: a click must not cancel it
        case .on: return turnWiredOffSmoothly()
        default: wired.enabled = true
        }
        // 12-15: the answer to the click comes first ("switching to the cable…" at once), then the phone is asked.
        if wired.enabled { tetherHoldUntil = Date().addingTimeInterval(30); wired.lookNow() }
        linkLog("wired: \(wired.enabled ? "turn-on" : "turn-off") asked on the Mac")
        rebuildMenu()
        // Asking the phone to turn its USB tethering on (or off) is the phone app's one tap; over the link we can ask it.
        session?.send(["t": "tether", "on": wired.enabled])
    }
    /// 12-15 review: turning Wired Internet off while the link ran on the tether cost the link 58 s (12-14 13:44:10 →
    /// 13:45:08: unreachable, relay, Bluetooth, then Wi-Fi). Make before break: the phone first moves the link to this
    /// Mac's Wi-Fi address (the same "cable_ip" move, any private address), and only then is the tether taken down.
    /// Wi-Fi stays joined on standby the whole time (owner 12-15), so the Mac's own internet falls back at once.
    private var leavingTether = false
    private func turnWiredOffSmoothly() {
        if leavingTether { return }                    // already turning off: a second click must not cut it short
        let onTether = session.map { $0.transportKind == "wifi" && !wired.phoneAddress.isEmpty && $0.peerHost == wired.phoneAddress } ?? false
        func finish(_ how: String) {
            leavingTether = false
            wired.enabled = false; wired.stop("turned off from the menu")
            linkLog("wired: turned off (\(how))")
            rebuildMenu()
            session?.send(["t": "tether", "on": false])
        }
        guard onTether, let ip = Self.wifiIPv4() else { return finish(onTether ? "no Wi-Fi address to move the link to" : "link not on the tether") }
        leavingTether = true; rebuildMenu()
        let start = Date()
        phoneOnSameWifi { [weak self] same in
            guard let self, self.leavingTether else { return }
            // The phone closes its link before dialing the new address: only worth it when it can reach this Mac's Wi-Fi.
            guard same else { return finish("the phone isn't on this Mac's Wi-Fi") }
            linkLog("wired: moving the link to Wi-Fi first (\(ip)), then the cable stops")
            self.session?.send(["t": "cable_ip", "ip": ip])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { check() }
        }
        func check() {
            guard leavingTether else { return }
            let moved = session.map { $0.peerHost != wired.phoneAddress } ?? false
            if moved { return finish(String(format: "link moved to Wi-Fi in %.1f s", Date().timeIntervalSince(start))) }
            if Date().timeIntervalSince(start) > 5 { return finish("the link did not move in 5 s") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { check() }
        }
    }
    /// This Mac's IPv4 address on its Wi-Fi, if joined.
    static func wifiIPv4() -> String? {
        guard let name = CWWiFiClient.shared().interface()?.interfaceName else { return nil }
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard String(cString: p.pointee.ifa_name) == name, let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else { continue }
            var a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &a, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            return String(cString: buf)
        }
        return nil
    }

    /// Until then the cable is left alone: the phone is switching USB tethering on.
    var tetherHoldUntil = Date.distantPast { didSet { if tetherHoldUntil > Date() { scheduleSwitchingCheck() } } }
    /// "Switching…" must end on its own when the hold runs out, even if nothing else changes.
    private func scheduleSwitchingCheck() {
        let at = tetherHoldUntil.timeIntervalSinceNow + 0.1
        DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in self?.rebuildMenu() }
    }

    /// 12-15: what Wired Internet is doing, for the menu line, the Ferry window's tile and the menu bar title.
    var wiredPhase: WiredStatus.Phase {
        let engine: String, why: String?
        switch wired.state {
        case .on: engine = "on"; why = nil
        case .starting: engine = "starting"; why = nil
        case .needsHelper: engine = "needsHelper"; why = nil
        case .failed(let w): engine = "failed"; why = w
        case .off: engine = "off"; why = nil
        }
        // "Switching…" only while there is a phone to answer: with no link the ask went nowhere.
        return WiredStatus.phase(engine: engine, enabled: wired.enabled, asked: Date() < tetherHoldUntil && session != nil,
                                 primary: wiredLine.badge, cableDropped: gateNoted, failure: why, leaving: leavingTether)
    }
    /// Live speed through the phone (bytes per second, down and up), while Wired Internet is on.
    private(set) var wiredRate: (down: Double, up: Double)?
    private var wiredMeters = (down: RateMeter(), up: RateMeter())
    private var wiredTimer: Timer?
    /// Runs a 1 s speed reading while Wired Internet is on; stops when it ends.
    func wiredSpeedTicker() {
        let on: Bool = { if case .on = wired.state { return true }; return false }()
        if on, wiredTimer == nil {
            wiredMeters = (RateMeter(), RateMeter()); wiredRate = nil
            let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.wiredSpeedTick() }
            RunLoop.main.add(t, forMode: .common)      // keeps ticking while the menu is open (event-tracking mode)
            wiredTimer = t
            wiredSpeedTick()
        } else if !on, let t = wiredTimer {
            t.invalidate(); wiredTimer = nil; wiredRate = nil; updateLiveTitle()
        }
    }
    private func wiredSpeedTick() {
        let now = ProcessInfo.processInfo.systemUptime
        wiredMeters.down.add(now: now, moved: Int64(clamping: wired.bytesIn))
        wiredMeters.up.add(now: now, moved: Int64(clamping: wired.bytesOut))
        if let d = wiredMeters.down.rate, let u = wiredMeters.up.rate { wiredRate = (d, u) }
        refreshWiredLine()
        updateLiveTitle()
        if menuOpen { refreshOpenMenu() }
        if isViewLoadedHub { hub.refreshWired() }
    }

    /// Android won't let an app switch the hotspot on, so the phone is asked to (a notification, or its settings screen
    /// opened directly), and the Mac joins the network as soon as it appears. Hold ⌥ to re-enter the network details.
    private let wifiShare = WifiShare()
    /// Wi-Fi password sharing (1.21): the Mac's current network → saved on the phone.
    @objc func shareWifi() {
        guard session != nil else { return post(id: "wifi", title: "Phone not connected", body: "Connect your phone to share Wi-Fi with it.") }
        wifiShare.current { [weak self] ssid, sec in
            RunLoop.main.perform(inModes: [.common]) {           // modals from the run loop, never a main-queue block
                guard let self else { return }
                NSApp.activate(ignoringOtherApps: true)
                var net: (String, String)?
                if let ssid, let pw = WifiShare.password(for: ssid) { net = (ssid, pw) }
                else if let ssid, sec == "open" { net = (ssid, "") }
                else { net = WifiShare.ask(ssid: ssid, phone: self.phoneName.isEmpty ? "your phone" : self.phoneName) }
                guard let (n, pw) = net else { return linkLog("wifi share: cancelled") }
                self.sendWifi(ssid: n, password: pw, security: pw.isEmpty ? "open" : (sec == "open" ? "wpa2" : sec))
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
    func sendWifi(ssid: String, password: String, security: String) {
        guard let s = session else { return }
        s.send(["t": "wifi_add", "ssid": ssid, "pass": password, "sec": security])
        linkLog("wifi share: sent a \(security) network (\(ssid.count) chars) to the phone")      // never the name or password
        post(id: "wifi", title: "Wi-Fi sent to \(phoneName)", body: "Your phone saves “\(ssid)” and joins it when it's in range.")
    }

    @objc func joinHotspot() {
        if onPhoneHotspot { return leaveHotspot() }      // the same tile/menu item leaves it again
        let ask = NSEvent.modifierFlags.contains(.option)
        // macOS may ask for the Mac's password before Ferry can read the saved hotspot password: read it off the
        // main thread so Ferry never freezes behind that prompt.
        hotspotTapAt = Date()
        // A new Ferry build may not read the saved password without the Mac's password (the Keychain ties it to the
        // build): with the phone connected, ask the phone first and touch the Keychain only if it doesn't answer in 2 s.
        if !ask, let s = session, !s.isClosed {
            joinHotspotWith(saved: nil, ask: false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.hotspotWaitingCreds, self.hotspotJoin == nil else { return }
                DispatchQueue.global(qos: .userInitiated).async {
                    let saved = HotspotJoin.saved()
                    DispatchQueue.main.async {
                        guard self.hotspotWaitingCreds, self.hotspotJoin == nil, let (ssid, pw) = saved else { return }
                        linkLog("hotspot: no answer from the phone in 2 s; joining the saved pair \(self.hotspotSinceTap)")
                        self.startHotspotJoin(ssid: ssid, password: pw, prompted: true)
                    }
                }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let t0 = Date()
            let saved = HotspotJoin.saved()
            let ms = Int(Date().timeIntervalSince(t0) * 1000)
            DispatchQueue.main.async {
                linkLog("hotspot: tap; saved pair \(saved == nil ? "none" : "found") (keychain read \(ms) ms)")
                self.joinHotspotWith(saved: saved, ask: ask)
            }
        }
    }
    func joinHotspotWith(saved: (ssid: String, password: String)?, ask: Bool) {
        if ask {                                  // Option-click: type them by hand
            NSApp.activate(ignoringOtherApps: true)
            guard let (ssid, pw) = HotspotJoin.askCredentials(defaultSSID: saved?.ssid), !ssid.isEmpty else { return }
            HotspotJoin.save(ssid: ssid, password: pw)
            return startHotspotJoin(ssid: ssid, password: pw)
        }
        // macOS shows new Wi-Fi names only to apps allowed Location: ask once (a single click), explained.
        let st = hotspotLocation.authorizationStatus
        if st == .notDetermined {
            post(id: "hotspotloc", title: "Allow Location for Ferry, once", body: "macOS shows Wi-Fi network names only to apps with Location. Ferry needs it to find your phone's hotspot; it never reads where you are.")
            NSApp.activate(ignoringOtherApps: true)          // macOS asks only for the app in front
            hotspotLocation.requestWhenInUseAuthorization()
        } else if st == .denied || st == .restricted {
            post(id: "hotspotloc", title: "Ferry needs Location to find the hotspot", body: "System Settings → Privacy & Security → Location Services → Ferry on. macOS shows Wi-Fi names only to apps with it.")
        }
        // Like Instant Hotspot: the phone turns its hotspot on and reads its name and password off its own Settings
        // page, then sends them over the encrypted link. Nothing to type. A saved pair is used meanwhile.
        session?.send(["t": "hotspot_prompt"])
        linkLog("hotspot: asked the phone \(hotspotSinceTap)")
        post(id: "hotspot", title: "Turning on your phone's hotspot", body: "This Mac joins it by itself in a few seconds.")
        hotspotWaitingCreds = true; hotspotPhoneLocked = false; hotspotWaitTap = false
        // P1.4: the phone's own name and password usually arrive first; joining the saved pair at once as well made two
        // associations per tap. The saved pair is the fallback after 2 s without the phone's answer.
        if let (ssid, pw) = saved {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.hotspotWaitingCreds, self.hotspotJoin == nil else { return }
                linkLog("hotspot: no answer from the phone in 2 s; joining the saved pair \(self.hotspotSinceTap)")
                self.startHotspotJoin(ssid: ssid, password: pw, prompted: true)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 25) { [weak self] in self?.hotspotNoAnswer(tap: self?.hotspotTapAt) }
    }
    private var unsignedWakeLogged = Date.distantPast
    var hotspotWaitingCreds = false
    var hotspotPhoneLocked = false
    var hotspotWaitTap = false              // the phone can't switch its hotspot itself: waiting for the person's tap
    /// P1.4 timing: every hotspot hop is logged with the time since the tap.
    var hotspotTapAt: Date?
    var hotspotSinceTap: String { hotspotTapAt.map { String(format: "(%.1f s after the tap)", Date().timeIntervalSince($0)) } ?? "" }
    let hotspotLocation = CLLocationManager()
    /// The phone read its hotspot's name and password (never logged).
    func phoneHotspotCreds(ssid: String, password: String) {
        let wasWaiting = hotspotWaitingCreds; hotspotWaitingCreds = false
        linkLog("hotspot: the phone sent its hotspot name and password \(hotspotSinceTap)")
        // Compared by a hash kept in defaults, never by reading the Keychain (that read can prompt after an update).
        let h = (ssid + "\u{0}" + password).sha256Hex, same = UserDefaults.standard.string(forKey: "hotspotPairHash") == h
        DispatchQueue.global(qos: .utility).async {
            if !same, HotspotJoin.save(ssid: ssid, password: password) { UserDefaults.standard.set(h, forKey: "hotspotPairHash") }
            DispatchQueue.main.async {
                guard wasWaiting || self.hotspotJoin != nil else { return }
                if self.hotspotJoin != nil, same { return }   // already joining these
                self.hotspotJoin?.cancelled = true
                self.startHotspotJoin(ssid: ssid, password: password, prompted: true)
            }
        }
    }
    func startHotspotJoin(ssid: String, password pw: String, prompted: Bool = false) {
        if !prompted { session?.send(["t": "hotspot_prompt"]) }
        let j = HotspotJoin()
        hotspotJoin = j
        j.join(ssid: ssid, password: pw, timeout: 120, log: { linkLog("hotspot: " + $0) }) { [weak self] ok, msg in
            guard let self, !j.cancelled else { return }
            self.hotspotJoin = nil
            if ok { self.hotspotGateway = HotspotJoin.defaultGateway() }
            self.refreshHotspotState()
            if !ok, msg == HotspotJoin.notFound {
                if self.hotspotWaitingCreds { return }        // the phone's own name and password are on their way
                if !HotspotJoin.canSeeNames { return self.showLocationNeeded() }
                return self.askHotspotAgain(wrong: ssid)
            }
            self.post(id: "hotspot", title: ok ? "Connected to \(ssid)" : "Couldn't join \(ssid)", body: msg)
        }
    }

    /// Without Location macOS hides new Wi-Fi names, so the hotspot can't be found: say so and open the right page.
    func showLocationNeeded() {
        linkLog("hotspot: can't see Wi-Fi names without Location; opened its settings")
        session?.send(["t": "hotspot_stop"])
        post(id: "hotspotloc", title: "Turn on Location for Ferry", body: "macOS shows Wi-Fi network names only to apps with Location. Turn Ferry on in the list that just opened, then click Join Phone Hotspot again.")
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") { NSWorkspace.shared.open(u) }
    }
    @objc func hotspotLocationCheck() { linkLog("hotspot: location \(hotspotLocation.authorizationStatus.rawValue) canSeeNames=\(HotspotJoin.canSeeNames)") }

    /// The saved hotspot name isn't on the air: ask for the right name and password once, then join.
    /// 25 s after the tap without the phone's name and password. A locked phone gets 2 min for the unlock, then a quiet
    /// notification; the typed-password window is only for a phone that answered and still couldn't read them.
    func hotspotNoAnswer(tap: Date?) {
        guard hotspotWaitingCreds, hotspotJoin == nil, tap == hotspotTapAt else { return }
        if hotspotPhoneLocked {
            if let t = tap, Date().timeIntervalSince(t) < 140 {
                return DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.hotspotNoAnswer(tap: tap) }
            }
            hotspotWaitingCreds = false
            linkLog("hotspot: \(hotspotWaitTap ? "no tap on the phone's Hotspot switch" : "the phone stayed locked"); gave up \(hotspotSinceTap)")
            return post(id: "hotspot", title: "Phone hotspot not turned on", body: hotspotWaitTap
                        ? "Hotspot wasn't turned on on your phone. Turn it on there, or turn Ferry's control switch back on so Ferry can do it."
                        : "Your phone stayed locked. Unlock it and choose Hotspot again.")
        }
        hotspotWaitingCreds = false
        askHotspotAgain(wrong: nil)
    }
    func askHotspotAgain(wrong: String?) {
        linkLog("hotspot: no network named as saved; asking for the hotspot's name and password")
        RunLoop.main.perform(inModes: [.common]) { [weak self] in      // modals from the run loop, never a main-queue block
            guard let self else { return }
            NSApp.activate(ignoringOtherApps: true)
            let note = wrong.map { "Your phone's hotspot is on, but this Mac can't see a network called “\($0)”. Type the name and password exactly as your phone shows them (phone: Settings → Hotspot)." }
                ?? "Your phone couldn't read its hotspot's name and password by itself. Type them as your phone shows them (phone: Settings → Hotspot)."
            guard let (ssid, pw) = HotspotJoin.askCredentials(defaultSSID: nil, note: note) else {
                self.session?.send(["t": "hotspot_stop"]); return linkLog("hotspot: cancelled; asked the phone to turn it off")
            }
            HotspotJoin.save(ssid: ssid, password: pw)
            self.startHotspotJoin(ssid: ssid, password: pw)
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    /// The Mac is on the phone's hotspot right now.
    var onPhoneHotspot: Bool {
        guard let want = UserDefaults.standard.string(forKey: "hotspotSSID"), !want.isEmpty, let i = HotspotJoin.wifiInterface() else { return false }
        if HotspotJoin.currentSSID(interface: i) == want { return true }
        // Recent macOS hides Wi-Fi names, so also: this Mac's router is the phone (or the router it had right after joining).
        guard let gw = HotspotJoin.defaultGateway() else { return false }
        return gw == session?.peerHost || gw == hotspotGateway
    }
    var hotspotGateway: String?
    var hotspotOn = false          // for the menu title; refreshed off the main thread
    func refreshHotspotState() {
        let want = UserDefaults.standard.string(forKey: HotspotJoin.defaultsKey) ?? "", peer = session?.peerHost, hg = hotspotGateway
        DispatchQueue.global(qos: .utility).async {
            var on = false
            if !want.isEmpty, let i = HotspotJoin.wifiInterface() {
                if HotspotJoin.currentSSID(interface: i) == want { on = true }
                else if let gw = HotspotJoin.defaultGateway() { on = gw == peer || gw == hg }
            }
            DispatchQueue.main.async {
                if !on { self.hotspotGateway = nil }
                if on != self.hotspotOn { self.hotspotOn = on; self.rebuildMenu() }
            }
        }
    }
    /// Done with the hotspot: the phone turns it off (saves its battery and data) and the Mac goes back to its usual Wi-Fi.
    @objc func leaveHotspot() {
        hotspotJoin = nil; hotspotGateway = nil; hotspotOn = false; rebuildMenu()
        session?.send(["t": "hotspot_stop"])
        linkLog("hotspot: asked the phone to turn its hotspot off")
        post(id: "hotspot", title: "Leaving the phone's hotspot", body: "The phone turns it off; this Mac goes back to its usual Wi-Fi.")
    }

    @objc func toggleQuickShare() {
        quickShareOn.toggle()
        if quickShareOn { quickShare.start() } else { quickShare.stop() }
        rebuildMenu()
    }

    // MARK: Quick Share

    func askQuickShare(_ id: String, _ from: String, _ summary: String, _ pin: String) {
        lastQuickShare = id
        let c = UNMutableNotificationContent()
        c.title = "\(from) wants to send you \(summary.contains(",") ? "files" : summary)"
        c.body = (summary.contains(",") ? summary + "\n" : "") + "PIN \(pin): check it matches the other device. Click to review."
        c.categoryIdentifier = "QS"
        c.userInfo = ["qs": id]
        c.sound = .default
        center.add(UNNotificationRequest(identifier: "qs:" + id, content: c, trigger: nil))
    }

    /// The banner was clicked: ask in a box. Accept takes the files into Downloads; anything else declines.
    func confirmQuickShare(_ id: String, title: String, body: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body.replacingOccurrences(of: " Click to review.", with: "") + "\n\nAccept only if you know who is sending."
        a.addButton(withTitle: "Accept")
        a.addButton(withTitle: "Decline")
        quickShare.respond(id, accept: a.runModal() == .alertFirstButtonReturn)
    }

    func quickShareDone(_ id: String, _ files: [URL], _ text: String?, _ error: String?) {
        center.removeDeliveredNotifications(withIdentifiers: ["qs:" + id])
        if let error, files.isEmpty, text == nil {
            linkLog("quick share: failed (\(error))")
            if error != "cancelled by the sender" { post(id: "qsdone", title: "Quick Share didn't finish", body: "Send it again from the other device, with this Mac awake and nearby.") }
            return
        }
        if let text {
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
            let c = UNMutableNotificationContent()
            let isURL = URL(string: text)?.scheme?.hasPrefix("http") == true
            c.title = isURL ? "Link received: copied" : "Text received: copied"
            c.body = String(text.prefix(120)) + (isURL ? "\nClick to open it." : "")
            if isURL { c.userInfo = ["openURL": text] }
            center.add(UNNotificationRequest(identifier: "qstext", content: c, trigger: nil))
        }
        files.forEach(QuarantineMark.mark)      // from any nearby device: checked by macOS like a browser download
        if !files.isEmpty {
            post(id: "file:" + files[0].path, title: files.count == 1 ? "Received with Quick Share" : "Received \(files.count) files with Quick Share",
                 body: files.map(\.lastPathComponent).joined(separator: ", "))
        }
    }

    // MARK: Bluetooth side channel (ecosystem step 2)

    /// Over the link when there is a session, else over Bluetooth (MacBeacon: now if the phone is connected, else when
    /// it comes). Only for the side channel's uses: wake, clip, ring.
    func sendOrBle(_ m: [String: Any]) {
        if let s = session { s.send(m) } else { macBeacon.bleSend(m) }
    }

    /// Asks the phone over Bluetooth to try the normal link now (the Mac woke, Ferry started).
    func bleWake(_ why: String) {
        guard session == nil, hasPairedPhone else { return }
        linkLog("Bluetooth channel: wake (\(why))")
        macBeacon.bleSend(["t": "wake"])
    }

    /// A message from the phone over Bluetooth (MacBeacon allows only clip, clip_ok, notif, ring_state and privnet answers).
    /// The phone writes over Bluetooth only once its own link has been down for a while, so a Wi-Fi session still open
    /// here is a dead one waiting for its timeout (12-11: the phone's Wi-Fi went off, its privnet_ready came over
    /// Bluetooth in the same second and was dropped here; the round failed 22 s later). End it and take the message.
    /// A cable session is trusted: the cable says for itself whether it is there.
    func bleMessage(_ m: [String: Any]) {
        if let s = session {
            if s.transportKind == "usb" { return }
            linkLog("the phone wrote over Bluetooth (\(m["t"] as? String ?? "?")), so its link is gone: ending the Mac's stale session")
            s.close("the phone is on Bluetooth; its link is gone")
        }
        switch m["t"] as? String {
        case "clip":
            handle(m, fromBle: true)
            // A receipt, so the phone sends a copy again that Bluetooth lost (12-11: 1 of 3 lost next to a ring).
            if let text = m["text"] as? String {
                var ack: [String: Any] = ["t": "clip_ok", "ok": true, "n": (text as NSString).length]
                if let seq = (m["seq"] as? NSNumber)?.intValue, seq > 0 { ack["seq"] = seq }
                macBeacon.bleSend(ack)
            }
        case "clip_ok":
            handle(m, fromBle: true)
        case "notif":
            // App name and title only: never a body or a code over Bluetooth, even if a phone sent one.
            var n = m; n["text"] = ""; n["code"] = nil; n["reply"] = false
            handle(n)
        case "ring_state", "mac_ring", "mac_ring_stop":
            handle(m)
        case "privnet_state", "privnet_ready", "privnet_fail", "privnet_stopped":
            privnet.handle(m)                     // step 4's answers when the request went over Bluetooth
        default: break
        }
    }

    /// The Mac's Bluetooth beacon for the phone's Android companion association (ecosystem plan steps 0–1).
    /// One token fits in an advertisement, so it is the one of the phone that connected last. Without a prompt-free
    /// Bluetooth permission it starts only when the phone asks (`allowPrompt`), never as a surprise at launch.
    func refreshMacBeacon(allowPrompt: Bool) {
        if beaconHeldOff { return }
        let last = UserDefaults.standard.string(forKey: "beaconPhoneId")
        let ids = family.phoneIds
        let id = last.flatMap { ids.contains($0) ? $0 : nil } ?? ids.first
        guard let id, let secret = family.keyring.secret(for: id), secret.count >= 16 else { macBeacon.stop(); return }
        macBeacon.start(secret: secret, allowPrompt: allowPrompt)
    }

    /// Bluetooth presence: a fresh random token per session, advertised by the phone, so the Mac can tell distance (RSSI)
    /// even while the Wi-Fi link stays up, and can ignore a Wi-Fi blip while the phone is still next to it.
    func startPresence(_ s: Session) {
        presenceSession = s; presenceSince = Date(); phoneBeaconWhy = nil
        if lockObserver == nil {      // a `defaults write … lockWhenAway` reaches here too
            lockObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
                self?.lockTurnedOn()
            }
        }
        let token = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        s.send(["t": "presence_token", "token": token.base64EncodedString()])
        ble.track(token: token)
        walkAway.reset()
        if presenceTimer == nil {
            presenceTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.checkPresence() }
        }
    }
    private var presenceTimer: Timer?
    /// P4.6: the session this session's token went to, when, and the phone's own word that its beacon is off.
    private weak var presenceSession: Session?
    private var presenceSince: Date?
    private var phoneBeaconWhy: String?
    private var lockObserver: NSObjectProtocol?
    /// The Needs-you line when the walk-away lock can't see the phone (PresenceHint).
    var presenceHint: String? { didSet { if oldValue != presenceHint {
        linkLog("ble: walk-away hint " + (presenceHint == nil ? "cleared (beacon seen or lock off)" : "shown: \(presenceHint!)")); rebuildMenu() } } }
    func updatePresenceHint() {
        presenceHint = PresenceHint.line(lockOn: lockWhenAway, linked: session != nil && presenceSession === session, phoneWhy: phoneBeaconWhy,
                                         trackingSince: presenceSince, lastSeen: ble.lastSeen, now: Date())
    }
    func presenceState(_ m: [String: Any]) {
        let on = m["on"] as? Bool ?? false
        phoneBeaconWhy = on ? nil : (m["why"] as? String ?? "off")
        linkLog("ble: phone's beacon " + (on ? "on" : "off (\(phoneBeaconWhy!))"))
        if on { presenceSince = Date() }       // restarted (e.g. Bluetooth back on): the 30 s count starts again
        updatePresenceHint()
    }

    private func checkPresence() {
        updatePresenceHint()
        guard lockWhenAway, session != nil, !sleeping else { walkAway.reset(); return }
        switch walkAway.tick(near: Date() < testFarUntil ? false : ble.isNear(), now: Date()) {
        case .watching: linkLog("ble: phone seems far, watching")
        case .lock:
            // 12-13 21:40: the realme was plugged in and the Mac still locked. A phone on the cable is next to the Mac.
            if UsbAoa.phoneOnCable() { linkLog("ble: phone seems far for 30 s, but a phone is plugged into this Mac: not locking"); break }
            linkLog("ble: phone far for 30 s: locking")
            if !lockDryRun { LinkController.lockScreen() }
        case .rearmed: linkLog("ble: phone near again for 10 s: walk-away lock armed")
        case .none: break
        }
    }

    func armLock(lost: String? = nil) {
        guard lockWhenAway, !sleeping else { return }
        lockTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { [weak self] _ in
            guard self?.session == nil else { return }
            if self?.ble.isNear() == true { linkLog("link lost but the phone is near over Bluetooth: not locking"); return }
            // 12-13: a solo test turned the owner's realme away, the test phone left, and the Mac locked with the realme on
            // the desk. Same with two phones in real use: the one holding the link leaves, the other one is still here.
            if let self, let why = WalkAwayHold.reason(otherPhoneNearAgo: Date().timeIntervalSince(self.otherPhoneNearAt), soloTest: self.soloActive, phoneOnCable: UsbAoa.phoneOnCable(), lostLink: lost) {
                linkLog("link lost but \(why): not locking"); return
            }
            linkLog("phone gone 30 s: locking")
            if self?.lockDryRun == true { return }
            LinkController.lockScreen()
        }
    }

    /// Locks now, as ⌃⌘Q does. Sleeping the display alone does not lock when "Require password" has a delay.
    /// SACLockScreenImmediate lives in the private login framework; if it is ever gone, fall back to display sleep.
    static func lockScreen() {
        typealias Lock = @convention(c) () -> Int32
        if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
           let f = dlsym(h, "SACLockScreenImmediate") {
            _ = unsafeBitCast(f, to: Lock.self)()
            return
        }
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["displaysleepnow"]
        try? p.run()
    }

    /// Test hook: `dev.ferrylink.cmd` with object "ring", "clip", "pair" or "sendfile:/path".
    @objc func command(_ n: Notification) {
        guard let c = n.object as? String else { return }
        defer { CFRunLoopWakeUp(CFRunLoopGetMain()) }
        RunLoop.main.perform(inModes: [.common]) { [self] in     // see quickShareService: never a modal inside a main-queue block
            if c.hasPrefix("files:") { filesTestHook?(String(c.dropFirst(6))) }
            else if c == "ring" { ring() }
            else if c.hasPrefix("privnet:") { privnet.testHook(String(c.dropFirst(8))) }     // step 4: test, test:<file>, abort, state
            else if c == "phonemain" { session?.send(["t": "open_main"]) }
            else if c.hasPrefix("press:") { let t = String(c.dropFirst(6)); linkLog("test: pressed hub tile \(t): \(hub.press(t))") }
            else if c == "wifishare" { shareWifi() }
            else if c.hasPrefix("wifiadd:") {        // test: wifiadd:<ssid>##<password> (a made-up network)
                let kv = String(c.dropFirst(8)).components(separatedBy: "##")
                if kv.count == 2 { sendWifi(ssid: kv[0], password: kv[1], security: kv[1].isEmpty ? "open" : "wpa2") }
            }
            else if c == "clip" { sendClipboard() }
            else if c == "pair" { linkLog("pairing code: \(server.newPairingCode())") }
            else if c == "keychain" { keychainHook() }
            else if c.hasPrefix("keyring") { family.hook(c) }
            else if c.hasPrefix("unpair:") {
                let id = String(c.dropFirst(7)); let name = store.pairs[id]?["name"] ?? "?"
                store.remove(phoneId: id); linkLog("unpair: forgot \(name) (\(id)); \(store.pairs.count) paired")
                server.refreshServiceName()
                if session?.peerId == id { session?.close("unpaired") }
                refreshMacBeacon(allowPrompt: false)      // never keep advertising a forgotten phone's token
            }
            else if c.hasPrefix("door:") {
                let v = String(c.dropFirst(5)), secs = min(Double(v) ?? 0, 900)
                doorUntil = secs > 0 ? Date().addingTimeInterval(secs) : nil
                let until = doorUntil
                server.queue.async { self.server.refuseUntil = until }
                linkLog(secs > 0 ? "test: link door closed for \(Int(secs)) s (Wi-Fi and cable refused; Bluetooth only)" : "test: link door open")
                if secs > 0, let s = session { s.close("test: link door closed") }
            }
            else if c == "direct:on" || c == "direct:off" {      // P3.5 test: both switches, the phone's over the link
                let on = c == "direct:on"
                UserDefaults.standard.set(on, forKey: "directPath")
                session?.send(["t": "direct_switch", "on": on])
                linkLog("test: direct path switch \(on ? "on" : "off") (Mac\(session == nil ? "; no phone linked" : " and phone"))")
            }
            else if c.hasPrefix("solo:") {
                let id = String(c.dropFirst(5)); soloPhone = id == "off" ? nil : id
                linkLog("solo: \(soloPhone ?? "off"); paired: " + store.pairs.map { "\($0.key)=\($0.value["name"] ?? "")" }.joined(separator: ", "))
                if let only = soloPhone, let s = session, s.peerId != only { s.send(["t": "bye"]); s.close("solo test") }
            }
            else if c == "relaywake" {           // P3.3 test: ask the relay for a push wake now (no 10 min wait)
                if let id = UserDefaults.standard.string(forKey: "beaconPhoneId"), let lt = phoneSecret(for: id) { linkLog("test: asking the relay to wake the phone"); relayWake(lt) }
                else { linkLog("test: no paired phone for a relay wake") }
            }
            else if c.hasPrefix("relay:") { let v = String(c.dropFirst(6)); setRelay(v == "off" ? nil : v) }
            else if c.hasPrefix("wake:") {          // test / repair (P3.8): set the wake relay itself ("off" forgets it)
                let v = String(c.dropFirst(5))
                if v == "off" { UserDefaults.standard.removeObject(forKey: RelayWake.defaultsKey) }
                else if let u = URL(string: v), RelayTransport.allowed(u) { UserDefaults.standard.set(u.absoluteString, forKey: RelayWake.defaultsKey) }
                linkLog("relay: wake relay " + (wakeBase?.host ?? "none")); session?.send(relayMessage())
            }
            else if c == "battsetup" { linkLog("test: asking the phone for background run"); askPhoneBattery() }
            else if c.hasPrefix("laneanswer:") {     // test: answer the lane question (fast | slow); "ask" shows it again
                let a = String(c.dropFirst(11))
                if a == "ask" { UserDefaults.standard.removeObject(forKey: "laneTestAnswer") } else { UserDefaults.standard.set(a, forKey: "laneTestAnswer") }
                linkLog("lane: test answer \(a)")
            }
            else if c == "fastlane:person" { UserDefaults.standard.set(Date(), forKey: "fastLaneFailed"); linkLog("fast lane: test: the person taps next time") }
            else if c == "fastlane:reset" { UserDefaults.standard.removeObject(forKey: "fastLaneFailed"); linkLog("fast lane: test reset") }
            else if c.hasPrefix("sendfile:") { send(file: URL(fileURLWithPath: String(c.dropFirst(9)))) }
            else if c.hasPrefix("reply:") {           // reply:<key>##<text>, as the notification's Reply button does
                let kv = String(c.dropFirst(6)).components(separatedBy: "##")
                if kv.count == 2 { repliedAt[kv[0]] = Date(); session?.send(["t": "reply", "key": kv[0], "text": kv[1]]) }
            }
            else if c.hasPrefix("dismiss:") { session?.send(["t": "dismiss", "key": String(c.dropFirst(8))]) }
            else if c == "state" {
                linkLog("state: connected=\(session != nil) phone=\(phoneName) battery=\(battery) lockWhenAway=\(lockWhenAway) lockArmed=\(lockTimer?.isValid ?? false) phoneLock=\(phoneLock.map { "locked \($0["locked"] ?? "?") screen \($0["screen"] ?? "?")" } ?? "unknown")")
            }
            else if c == "delivered" {
                center.getDeliveredNotifications { ns in
                    linkLog("delivered on Mac (\(ns.count)): " + ns.map { "\($0.request.identifier) [\($0.request.content.categoryIdentifier)]" }.joined(separator: " | "))
                }
            }
            else if c == "statusitem" {
                let w = item.button?.window
                linkLog("status item: frame=\(w?.frame ?? .zero) visible=\(w?.occlusionState.contains(.visible) ?? false) front=\(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?") screen=\(NSScreen.main?.frame ?? .zero) safeTop=\(NSScreen.main?.safeAreaInsets.top ?? 0)")
            }
            else if c == "menu" { showMenu() }
            else if c == "lockdry" { lockDryRun = true; linkLog("lock dry run on") }
            else if c == "lockon" { lockDryRun = true; if !lockWhenAway { toggleLock() }; linkLog("lock when away on (dry run)") }
            else if c == "lockoff" { if lockWhenAway { toggleLock() }; linkLog("lock when away off") }
            else if c.hasPrefix("blefar:"), let t = Double(c.dropFirst(7)) { testFarUntil = Date() + t; linkLog("test: Bluetooth reads far for \(Int(t)) s") }
            else if c == "mirror" { openMirror() }
            else if c == "uitime" {
                // P5.5: how long the Mac's own UI work takes (bar: menus and the window ≤ 100 ms). Main thread, 5 runs each.
                func ms(_ f: () -> Void) -> [Double] { (0..<5).map { _ in let t = CFAbsoluteTimeGetCurrent(); f(); return (CFAbsoluteTimeGetCurrent() - t) * 1000 } }
                let menu = ms { rebuildMenu() }
                let win = isViewLoadedHub ? ms { hub.refresh() } : []
                let f = { (a: [Double]) in a.isEmpty ? "window not open" : String(format: "median %.1f ms, max %.1f ms", a.sorted()[a.count / 2], a.max() ?? 0) }
                linkLog("uitime: menu rebuild \(f(menu)); Ferry window refresh \(f(win))")
            }
            else if c.hasPrefix("hubsnap:"), let v = (hub.window?.contentView?.subviews.compactMap { $0 as? NSScrollView }.first)?.documentView ?? hub.window?.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                hub.refresh()
                v.cacheDisplay(in: v.bounds, to: rep)
                // Paint the window background under it (a snapshot of a hidden window has none: white text vanished).
                let img = NSImage(size: v.bounds.size)
                img.lockFocus()
                v.effectiveAppearance.performAsCurrentDrawingAppearance { NSColor.windowBackgroundColor.setFill() }
                v.bounds.fill(); rep.draw(in: v.bounds); img.unlockFocus()
                if let t = img.tiffRepresentation, let b = NSBitmapImageRep(data: t) {
                    try? b.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: String(c.dropFirst(8))))
                }
            }
            else if c == "hubgeom", let w = hub.window, let sc = w.contentView?.subviews.compactMap({ $0 as? NSScrollView }).first {        // test: window vs content
                linkLog("hub: window \(Int(w.frame.height)) content \(Int(sc.contentView.bounds.height)) doc \(Int(sc.documentView?.fittingSize.height ?? 0)) visibleTop \(Int(sc.documentVisibleRect.minY)) inset \(Int(sc.contentInsets.top))")
            }
            else if c.hasPrefix("needsdemo:") { let t = String(c.dropFirst(10)); fastLaneAsk = t.isEmpty ? nil : t }      // test: the hub's "Needs you" box
            else if c == "blestats" { linkLog("ble stats: state=\(ble.state) near=\(ble.isNear().map { "\($0)" } ?? "nil") lastSeen=\(ble.lastSeen.map { "\(Int(-$0.timeIntervalSinceNow))s ago" } ?? "never")") }
            else if c.hasPrefix("qssend:") { qsPicker.run(files: [URL(fileURLWithPath: String(c.dropFirst(7)))], text: nil, autoPick: true) }
            else if c.hasPrefix("qstext:") { qsPicker.run(files: [], text: String(c.dropFirst(7)), autoPick: true) }
            else if c.hasPrefix("hfp:") {                                   // test: Bluetooth hands-free probe
                let a = String(c.dropFirst(4))
                switch a {
                case "list": handsFree.list()
                case "connect": handsFree.connect()
                case "sco": handsFree.sco(true)
                case "unsco": handsFree.sco(false)
                case "hang": handsFree.hang()
                case "off": handsFree.off()
                case "status": handsFree.status()
                default: if a.hasPrefix("dial:") { handsFree.dial(String(a.dropFirst(5))) }
                }
            }
            else if c.hasPrefix("dial:") { session?.send(["t": "call_dial", "number": String(c.dropFirst(5))]) }
            else if c == "callanswer" || c == "calldecline" { session?.send(["t": c == "callanswer" ? "call_answer" : "call_decline"]) }
            else if c == "sleepsim" { sleeping = true; session?.send(["t": "mac_sleep"]); DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.sleeping = false } }
            else if c == "showhub" { showHub() }
            else if c.hasPrefix("fsls:") || c.hasPrefix("fsrm:") {     // test files on the phone: list a folder / delete one path
                let path = String(c.dropFirst(5)), fsc = fs, ls = c.hasPrefix("fsls:")
                DispatchQueue.global().async {
                    do {
                        if ls { linkLog("fs list \(path): " + (try fsc.call(["t": "fs_list", "path": path, "hidden": true])["items"] as? [[String: Any]] ?? []).compactMap { $0["n"] as? String }.joined(separator: ", ")) }
                        else { _ = try fsc.call(["t": "fs_delete", "path": path]); linkLog("fs deleted \(path)") }
                    } catch { linkLog("fs \(path): \(error)") }
                }
            }
            else if c.hasPrefix("keepscreen:"), let n = Int(c.dropFirst(11)) { session?.send(["t": "test_keep_screen", "min": n]) }
            else if c.hasPrefix("share:") { session?.send(["t": "test_share", "name": String(c.dropFirst(6))]) }   // test: the phone's share path
            else if c.hasPrefix("rmdl:") {           // test: delete one of Ferry's own ferrytest- files from Downloads, exact name
                let n = String(c.dropFirst(5)), dl = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
                guard n.hasPrefix("ferrytest-"), !n.contains("/") else { return linkLog("test: rmdl only takes ferrytest- names") }
                let u = dl.appendingPathComponent(n)
                linkLog("test: Downloads/\(n): " + ((try? FileManager.default.removeItem(at: u)) != nil ? "deleted" : FileManager.default.fileExists(atPath: u.path) ? "could not delete" : "not there"))
            }
            else if c.hasPrefix("fsget:") {     // test: read a phone file over the link (8 MiB requests), log speed and SHA-256
                let path = String(c.dropFirst(6)), fsc = fs
                DispatchQueue.global().async {
                    let t0 = Date(); var off: UInt64 = 0; var h = SHA256()
                    do {
                        while true {
                            let d = try fsc.read(path, offset: off, length: 4 << 20)
                            h.update(data: d); off += UInt64(d.count)
                            if d.count < 4 << 20 { break }
                        }
                        let dt = Date().timeIntervalSince(t0)
                        linkLog(String(format: "fs get %@: %.1f MB in %.2f s (%.1f MB/s) sha256 %@", path, Double(off) / 1e6, dt,
                                       Double(off) / 1e6 / dt, h.finalize().map { String(format: "%02x", $0) }.joined()))
                    } catch { linkLog("fs get \(path): \(error)") }
                }
            }
            else if c == "abortmodal" { if NSApp.modalWindow != nil { linkLog("test: closing dialog \(NSApp.modalWindow?.title ?? "")"); NSApp.abortModal() } }
            else if c == "ucstart" { if universal.canStartNow { universal.start() } }
            else if c.hasPrefix("ucstart:"), let y = Double(c.dropFirst(8)) { if universal.canStartNow { universal.start(y: CGFloat(y)) } }
            else if c == "ucstop" { universal.stop() }
            else if c.hasPrefix("url:") { if let u = URL(string: String(c.dropFirst(4))) { open(url: u) } }
            else if c == "focusstate" { linkLog("test: phone focus \(phoneFocus)") }
            else if c == "focusitems" { linkLog("test: control center items: " + MacFocus.items().joined(separator: " | ") + " → focus \(MacFocus.isOn.map { $0 ? "on" : "off" } ?? "unknown")") }
            else if c == "phoneapp" { session?.send(["t": "show_app"]) }
            else if c.hasPrefix("phonesettings:") { session?.send(["t": "open_settings", "action": String(c.dropFirst(14))]) }
            else if c.hasPrefix("akey:") { session?.send(["t": "in_key", "k": String(c.dropFirst(5))]) }
            else if c.hasPrefix("atap:") {           // test: atap:x,y (0-1 of the phone screen), a tap over the control service
                let v = c.dropFirst(5).split(separator: ",").compactMap { Double($0) }
                if v.count == 2 { session?.send(["t": "in_touch", "a": 0, "x": v[0], "y": v[1]])
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { self.session?.send(["t": "in_touch", "a": 2, "x": v[0], "y": v[1]]) } }
            }
            else if c.hasPrefix("aswipe:") {         // test: aswipe:x,y0,y1 a vertical finger drag over the control service
                let v = c.dropFirst(7).split(separator: ",").compactMap { Double($0) }
                if v.count == 3 { session?.send(["t": "in_touch", "a": 0, "x": v[0], "y": v[1]])
                    for i in 1...12 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.02 * Double(i)) { self.session?.send(["t": "in_touch", "a": 1, "x": v[0], "y": v[1] + (v[2] - v[1]) * Double(i) / 12]) } }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.session?.send(["t": "in_touch", "a": 2, "x": v[0], "y": v[2]]) } }
            }
            else if c == "airdrag" {                 // test: a finger drag up the middle of the phone over the control service
                session?.send(["t": "in_touch", "a": 0, "x": 0.5, "y": 0.75])
                for i in 1...10 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.016 * Double(i)) { self.session?.send(["t": "in_touch", "a": 1, "x": 0.5, "y": 0.75 - 0.04 * Double(i)]) } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.session?.send(["t": "in_touch", "a": 2, "x": 0.5, "y": 0.35]) }
            }
            else if c.hasPrefix("uckey:") {          // test: key presses as the tap would see them ("uckey:fer" or "uckey:#51" for a key code)
                let a = String(c.dropFirst(6))
                let evs: [NSEvent?] = a.hasPrefix("#") ? [NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(a.dropFirst()) ?? 0)]
                    : a.map { ch in NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, characters: String(ch), charactersIgnoringModifiers: String(ch), isARepeat: false, keyCode: 0) }
                for e in evs.compactMap({ $0 }) { universal.key(e) }
            }
            else if c.hasPrefix("ucmove:") { let v = c.dropFirst(7).split(separator: ",").compactMap { Double($0) }; if v.count == 2 { universal.move(v[0], v[1]) } }
            else if c == "ucclick" { universal.mouseDown(); DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { self.universal.mouseUp() } }
            else if c.hasPrefix("ucwheel:") { if let n = Int(c.dropFirst(8)) { universal.testWheel(n) } }
            else if c == "ucstate" { linkLog("test: universal control \(universal.active ? "on" : "off") pointer \(String(format: "%.3f,%.3f", universal.pointer.x, universal.pointer.y)) \(universal.debug)") }
            else if c == "livestate" { linkLog("test: live \(liveOrder.count) items; bar=\(item.button?.title ?? "")") }
            else if c == "handoffstate" { linkLog("test: handoff \(phonePage.map { "\($0.url.host ?? "?") \(Int(Date().timeIntervalSince($0.at)))s ago" } ?? "none")") }
            else if c == "windows" { linkLog("windows: " + NSApp.windows.map { "\($0.title.isEmpty ? String(describing: type(of: $0)) : $0.title) visible=\($0.isVisible)" }.joined(separator: " | ")) }
            else if c == "closefiles" { NSApp.windows.filter { $0.title.contains("Ferry") && $0.isVisible && $0.styleMask.contains(.titled) }.forEach { linkLog("closing window: \($0.title)"); $0.performClose(nil) } }
            else if c == "memstats" { linkLog(MemSnapshot.current().summary) }
            else if c.hasPrefix("v2:") { handleV2Hook(String(c.dropFirst(3))) }
            else if c == "usbstate" { let next = usbNextTry == .distantPast ? "none" : "\(Int(usbNextTry.timeIntervalSinceNow))s"; linkLog("usb: session=\(session?.transportKind ?? "none") serial=\(usbSerial ?? "-") hint=\(phoneSaysUsb) pending=\(usbPending != nil) fails=\(usbFails) busy=\(usbBusy) nextTry=\(next) candidates=\(UsbAoa.candidates()) all=\(UsbAoa.describeAll()) accessory=\(UsbAoa.findAccessoryInterface().map { IOObjectRelease($0); return true } ?? false)") }
            else if c == "wiredstate" { linkLog("wired: state=\(wired.state) enabled=\(wired.enabled) in=\(wired.bytesIn) out=\(wired.bytesOut) sharing=\(WiredInternet.phoneIsSharing()) helper=\(NetHelper.installed)") }
            else if c == "wiredoff" { wired.stop("test") }
            else if c == "tetheron" { wired.enabled = true; tetherHoldUntil = Date().addingTimeInterval(30); session?.send(["t": "tether", "on": true]) }
            else if c == "ringsim" {      // test: Android's double ring (no number, then the number), then hang-up
                callState(["state": "ringing"])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.callState(["state": "ringing", "number": "+10000000000", "name": "Ferry Test"]) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { self.callState(["state": "idle"]) }
            }
            else if c == "probe" { session?.send(["t": "probe"]) }
            else if c == "blescan" { session?.send(["t": "blescan"]) }      // step 0: phone scans for this Mac's beacon, logs its address
            else if c == "beacon:off" { beaconHeldOff = true; macBeacon.stop(); linkLog("mac beacon: held off (test)") }
            else if c == "beacon:on" { beaconHeldOff = false; refreshMacBeacon(allowPrompt: false); linkLog("mac beacon: released (test)") }
            else if c == "battread" { session?.send(["t": "battery_req"]) }     // one precise battery reading (P0.3)
            else if c == "openurl" { sendPageToPhone(URL(string: "https://example.com/")!, from: "the test hook") }   // P4.2 test
            else if c == "logsave" {        // P6.7 test: the bug-report export, written to a temporary file (never sent anywhere)
                let path = NSTemporaryDirectory() + "ferry-log-test.txt", text = redactedLog()
                do { try text.write(toFile: path, atomically: true, encoding: .utf8); linkLog("log export: \(text.split(separator: "\n").count) lines to \(path)") }
                catch { linkLog("log export: could not write the test file (\(error.localizedDescription))") }
            }
            else if c == "smscheck" { smsCheck = true; session?.send(["t": "sms_threads", "n": 40]) }
            else if c == "usbgate" {
                let others = UsbAoa.describeAll().filter { !$0.hasPrefix("05ac:") }
                linkLog("usb: data lost with cable in: \(UsbAoa.dataLostWithCableIn() ?? "no"); phone says on a USB host: \(phoneSaysUsb); other USB devices: \(others.isEmpty ? "none" : others.joined(separator: ", ")); phone last on this Mac's USB \(Int(Date().timeIntervalSince(phoneOnUsbAt) / 60)) min ago; noted: \(gateNoted)")
            }
            else if c == "hotspotjoin" { joinHotspot() }
            else if c == "locstate" { hotspotLocationCheck() }
            else if c == "contacts" { openContacts() }
            else if c == "contactsstate" { linkLog("test: " + (contacts?.debugState() ?? "contacts closed")) }
            else if c == "contactsclose" { contacts?.close() }
            else if c == "hsscan" {                  // test: how the hotspot's name compares with what the Mac sees
                DispatchQueue.global().async {
                    let want = HotspotJoin.saved()?.ssid ?? ""
                    let key = { (x: String) in x.lowercased().filter { $0.isLetter || $0.isNumber } }
                    let nets = (try? CWWiFiClient.shared().interface()?.scanForNetworks(withName: nil)) ?? []
                    let named = nets.filter { $0.ssid != nil }.count
                    linkLog("hsscan: \(nets.count) networks, \(named) with names; exact match \(nets.contains { $0.ssid == want })")
                    let esc = { (x: String) in x.unicodeScalars.map { $0.isASCII && $0.value >= 32 ? String($0) : String(format: "<U+%04X>", $0.value) }.joined() }
                    linkLog("hsscan: saved name as code: " + esc(want))
                    for n in nets where n.ssid.map({ key($0) == key(want) }) == true { linkLog("hsscan: near match: " + esc(n.ssid!) + " ch \(n.wlanChannel?.channelNumber ?? 0)") }
                    for n in nets where n.ssid == nil { linkLog("hsscan: unnamed network ch \(n.wlanChannel?.channelNumber ?? 0) rssi \(n.rssiValue)") }
                }
            }
            else if c == "hotspoton" { linkLog("hotspot test: on=\(onPhoneHotspot) gw=\(HotspotJoin.defaultGateway() ?? "nil") peer=\(session?.peerHost ?? "nil")") }
            else if c == "hotspotleave" { leaveHotspot() }
            else if c == "hotspotprompt" { session?.send(["t": "hotspot_prompt"]) }
            else if c == "hotspotssid" { let i = HotspotJoin.wifiInterface(); linkLog("hotspot test: if=\(i ?? "nil") ssid=\(i.flatMap { HotspotJoin.currentSSID(interface: $0) } ?? "nil")") }
            else if c == "qsaccept" || c == "qsdecline", let id = lastQuickShare { quickShare.respond(id, accept: c == "qsaccept") }
            else if c.hasPrefix("vtap:"), let m = mirror {        // vtap:x,y in picture coordinates, through the rotation mapping
                let v = c.dropFirst(5).split(separator: ",").compactMap { Double($0) }
                if v.count == 2 { let p = m.naturalPoint(v[0], v[1]); hid.touch(true, p.x, p.y)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { self.hid.touch(false, p.x, p.y) }
                    linkLog("vtap \(v) -> natural \(p)") }
            }
            else if c.hasPrefix("hidtap:") || c.hasPrefix("hidswipe:") || c.hasPrefix("hidkey:") || c.hasPrefix("hidbtn:") {
                // hidtap:x,y  hidswipe:x1,y1,x2,y2  (0...1, phone's natural orientation)  hidkey:mods,usage  hidbtn:usage(hex)
                let h = hid
                h.ensure()
                let parts = c.split(separator: ":", maxSplits: 1)
                let v = parts[1].split(separator: ",").compactMap { Double($0) }
                DispatchQueue.main.asyncAfter(deadline: .now() + (h.available ? 0 : 1.0)) {
                    if c.hasPrefix("hidtap:"), v.count == 2 {
                        h.touch(true, v[0], v[1]); DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { h.touch(false, v[0], v[1]) }
                    } else if c.hasPrefix("hidswipe:"), v.count == 4 {
                        h.touch(true, v[0], v[1])
                        for i in 1...10 { let t = Double(i) / 10
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02 * Double(i)) { h.touch(true, v[0] + (v[2] - v[0]) * t, v[1] + (v[3] - v[1]) * t, move: true) } }
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { h.touch(false, v[2], v[3]) }
                    } else if c.hasPrefix("hidkey:"), v.count == 2 {
                        h.keyboard(UInt8(v[0]), [UInt8(v[1])]); DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { h.keyboard(0, []) }
                    } else if c.hasPrefix("hidbtn:"), let u = UInt16(parts[1], radix: 16) { h.button(u) }
                    linkLog("hid test: \(c) available=\(h.available)")
                }
            }
            else if c == "mirrorclose" { mirror?.close() }
            else if c == "mirrorinput" { mirror?.testInput() }
            else if c.hasPrefix("pushapk:") { send(file: URL(fileURLWithPath: String(c.dropFirst(8)))) }
            else if c == "swipeL" { mirror?.swipeTest(from: 0.85, to: 0.15, y: 0.45) }
            else if c == "swipeR" { mirror?.swipeTest(from: 0.15, to: 0.85, y: 0.45) }
            else if c.hasPrefix("mirrorlat:") {
                let v = c.dropFirst(10).split(separator: ",").compactMap { Double($0) }
                if v.count == 2 { mirror?.latencyTest(v[0], v[1]) }
            }
            else if c.hasPrefix("mirrorsnap:") { mirror?.snapshotPath = String(c.dropFirst(11)); session?.send(["t": "mirror_key"]) }
            else if c == "usbreset" { if Self.macLocked { linkLog("usb: test reset refused: Mac is locked") } else { hid.stopNow(); DispatchQueue.global().async { UsbAoa.leaveAccessoryMode() } } }
            else if c == "lockstate" { linkLog("test: mac locked \(Self.macLocked)") }
            else if c.hasPrefix("wakesend") {         // fix 7 on a device: wakesend (signed) | wakesend:bad | wakesend:bare
                guard let host = UserDefaults.standard.string(forKey: "phoneHost") else { return linkLog("test: no phone address") }
                var msg = wakeMessage()
                if c == "wakesend:bad" { msg = String(msg.dropLast(4)) + "0000" }
                if c == "wakesend:bare" { msg = "ferry-wake" }
                linkLog("test: sending a \(c == "wakesend" ? "signed" : String(c.dropFirst(9))) wake to the phone")
                let u = NWConnection(host: NWEndpoint.Host(host), port: 47131, using: .udp)
                u.start(queue: .global()); u.send(content: msg.data(using: .utf8), completion: .contentProcessed { _ in u.cancel() })
            }
            else if c == "linkclose" { linkLog("test: closing the \(session?.transportKind ?? "no") session"); session?.close("test") }
            else if c == "usbclose" { linkLog("usb: test: closing the cable session"); if overUsb { session?.close("test") } }
            else if c == "usbdrop" {     // like the port dropping the phone: close, and don't reopen the cable for 20 s
                linkLog("usb: test: dropping the cable session (no reopen for 20 s)"); usbNextTry = Date().addingTimeInterval(20)
                if overUsb { session?.close("test drop") }
            }
            else if c == "rtt" { for i in 0..<10 { DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 0.2) { [weak self] in
                self?.session?.send(["t": "echo", "ts": Int(Date().timeIntervalSince1970 * 1_000_000)]) } } }
            else if c == "unlockprobe" { session?.send(["t": "unlock_probe"]) }
            else if c == "lockphone" { session?.send(["t": "in_key", "k": "lock"]) }
            else if c == "mirrorstats" {
                linkLog("mirror stats: open=\(mirror != nil) shown=\(mirror?.framesShown ?? 0) dropped=\(mirror?.framesDropped ?? 0) size=\(mirror?.feed.size ?? .zero) layer=\(mirror?.view.display.status.rawValue ?? -1) usb=\(mirror?.hid.available ?? false) subtitle=\(mirror?.window?.subtitle ?? "") lockbox=\(mirror?.lockBoxShown ?? false)")
            }
            else if c == "photosdemo" { photosDemo() }
            else if c == "msgdemo" { messagesDemo() }
            else if c.hasPrefix("msgselect:"), let r = Int(c.dropFirst(10)) { messages?.debugSelect(r) }
            else if c.hasPrefix("sms:") {             // sms:<number>##<text>
                let kv = String(c.dropFirst(4)).components(separatedBy: "##")
                if kv.count == 2 { session?.send(["t": "sms_send", "to": kv[0], "text": kv[1], "id": 1]) }
            }
        }
    }

    /// Test hook: the Recent Photos window with made-up previews; nothing goes to the phone.
    func photosDemo() {
        let w = RecentPhotosWindowController(phoneName: "Demo", send: { m in linkLog("photosdemo would send \(m["t"] ?? "")") }, onClosed: {})
        w.showWindow(nil)
        for i in 0..<10 {
            let img = NSImage(size: NSSize(width: 64, height: 48), flipped: false) { r in
                NSColor(hue: CGFloat(i) / 10, saturation: 0.7, brightness: 0.9, alpha: 1).setFill(); r.fill(); return true }
            guard let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                  let jpg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]) else { continue }
            w.add(["id": NSNumber(value: 1000 + i), "name": "demo\(i).jpg", "date": NSNumber(value: Date().timeIntervalSince1970 - Double(i) * 3600),
                   "jpg": jpg.base64EncodedString()])
        }
        w.done([:])
        linkLog("photosdemo: \(w.debugState())")
        let picked = w.debugPickFirst() ?? "none"
        linkLog("photosdemo: picked \(picked), claimed on arrival: \(w.claim(picked)), again: \(w.claim(picked))")
        w.done(["need": true])
        linkLog("photosdemo need: \(w.debugState())")
        w.close()
    }

    /// Test hook: the Messages window with made-up conversations; nothing goes to the phone.
    func messagesDemo() {
        let w = MessagesWindowController(phoneName: "Demo", send: { m in linkLog("msgdemo would send \(m["t"] ?? "") \(m["thread"] ?? "")") }, onClosed: {})
        w.showWindow(nil)
        let now = Date().timeIntervalSince1970
        w.gotThreads(["items": [["thread": 7, "addr": "+15550001", "name": "Demo One", "text": "See you at six", "date": now - 60, "unread": 2],
                                ["thread": 9, "addr": "+15550002", "name": "", "text": "Line one\nline two", "date": now - 90_000, "unread": 0]]])
        linkLog("msgdemo threads: \(w.debugState())")
        w.debugSelect(0)
        w.gotMessages(["thread": 7, "items": [["text": "Hi", "date": now - 7200, "out": false],
                                              ["text": "Hello! A longer reply that should wrap onto more than one line in the bubble to check wrapping works", "date": now - 7100, "out": true],
                                              ["text": "Failed one", "date": now - 100, "out": true, "failed": true],
                                              ["text": "See you at six", "date": now - 60, "out": false]]])
        linkLog("msgdemo conversation: \(w.debugState())")
        w.gotMessages(["thread": 9, "items": [["text": "wrong thread", "date": now, "out": false]]])
        linkLog("msgdemo stale answer ignored: \(w.debugState())")
        w.debugType("ok")
        linkLog("msgdemo sending: \(w.debugState())")
        w.sent(id: nil, ok: false, error: "No SIM")
        linkLog("msgdemo failed: \(w.debugState())")
        w.gotThreads(["need": true])
        linkLog("msgdemo need: \(w.debugState())")
        w.close()
    }

    // MARK: menu

    /// ⌃⌥F opens Ferry's menu from anywhere, including when macOS has hidden the icon for lack of room.
    func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, ctx in
            let me = Unmanaged<LinkController>.fromOpaque(ctx!).takeUnretainedValue()
            // From the run loop, not a main-queue block: a menu item may open a dialog, which would freeze every main-queue task.
            RunLoop.main.perform(inModes: [.common]) { me.showMenu() }; CFRunLoopWakeUp(CFRunLoopGetMain())
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        let st = RegisterEventHotKey(UInt32(kVK_ANSI_F), UInt32(controlKey | optionKey),
                                     EventHotKeyID(signature: OSType(0x4652_4C4B), id: 1), GetApplicationEventTarget(), 0, &hotKey)
        if st != noErr { linkLog("hotkey ⌃⌥F unavailable (\(st))") }
    }

    /// Opens the menu under the icon if it is on screen, else at the pointer.
    @objc func toggleUniversal() { UniversalControl.enabled.toggle(); rebuildMenu() }

    @objc public func showMenu() {
        if universal.active { universal.stop(); return }      // ⌃⌥F is also the way back from the phone
        rebuildMenu()
        let visible = item.button?.window?.occlusionState.contains(.visible) == true
        linkLog("showMenu: icon visible=\(visible)")
        if visible, let b = item.button { b.performClick(nil); return }
        // Icon not on screen (a full-screen app hides the whole menu bar; the notch can hide icons too):
        // pop the same menu up under the pointer. No app activation: that would pull the user out of a
        // full-screen Space onto the desktop.
        guard let m = item.menu else { return }
        let shown = m.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        linkLog("showMenu: popped up at pointer, chose item=\(shown)")
    }

    // MARK: live status (timers, rides, deliveries on the phone)

    struct LiveItem {
        var app, title, text: String
        var max, cur: Int
        var clock, down: Bool
        var when: TimeInterval
        /// "4:32" for a running clock (left, or elapsed), "45%" for progress, else nil.
        var short: String? {
            if clock && when > 0 {
                let t = Int(down ? when - Date().timeIntervalSince1970 : Date().timeIntervalSince1970 - when)
                let a = Swift.max(0, t)
                return a >= 3600 ? String(format: "%d:%02d:%02d", a / 3600, a / 60 % 60, a % 60) : String(format: "%d:%02d", a / 60, a % 60)
            }
            if self.max > 0 { return "\(cur * 100 / self.max)%" }
            return nil
        }
        var line: String {
            var l = app + ": " + [title, text].filter { !$0.isEmpty }.joined(separator: " — ")
            if l.count > 70 { l = String(l.prefix(69)) + "…" }
            if let s = short { l += "  (" + s + (clock && down ? " left" : "") + ")" }
            return l
        }
    }
    var live: [String: LiveItem] = [:]
    var liveOrder: [String] = []
    private var liveTick: Timer?

    /// The newest live item with a clock or progress is shown next to the menu-bar icon, ticking every second.
    func liveChanged() {
        let hasClock = live.values.contains { $0.clock }
        if hasClock && liveTick == nil {
            liveTick = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.updateLiveTitle() }
        } else if !hasClock { liveTick?.invalidate(); liveTick = nil }
        updateLiveTitle()
        rebuildMenu()
    }
    func updateLiveTitle() {
        let s = session == nil ? nil : liveOrder.reversed().compactMap { live[$0]?.short }.first
        // 12-15 owner: show that the cable carries the internet, at its real speed. A phone live activity (a timer,
        // progress) still comes first while it lasts.
        let p = wiredPhase
        let t = MenuBarTitle.text(live: s, wiredOn: p == .on, wiredDown: wiredRate?.down, switching: p == .switching)
        guard t != shownTitle, let b = item.button else { return }
        shownTitle = t
        // Digits all one width, padding in figure spaces: the button keeps its size while the number changes, so it
        // never moves under the pointer (a click on a moving button can miss: suspected in the 12-15 review).
        let f = NSFont.monospacedDigitSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize, weight: .regular)
        b.attributedTitle = NSAttributedString(string: t, attributes: [.font: f])
        b.imagePosition = t.isEmpty ? .imageOnly : .imageLeading
        // Letters and the decimal point still differ in width ("KB" vs "MB"): while a title shows, the item only grows,
        // never shrinks, so it can't slide under the pointer; with no title it goes back to the icon's own size.
        if t.isEmpty { titleWidth = 0; item.length = NSStatusItem.variableLength }
        else { titleWidth = max(titleWidth, ceil(b.intrinsicContentSize.width)); item.length = titleWidth }
    }
    private var titleWidth: CGFloat = 0
    private var shownTitle = "" 

    // MARK: Focus

    /// The phone is on Do Not Disturb (or another mode that silences it).
    var phoneFocus = false
    /// In-memory-only clipboard history across Mac and phone copies (never caches concealed/OTP items).
    let clipHistory = ClipHistory()
    var autoCopyOtp: Bool {
        get { UserDefaults.standard.bool(forKey: "autoCopyOtp") }
        set { UserDefaults.standard.set(newValue, forKey: "autoCopyOtp") }
    }
    var autoSyncFocus: Bool {
        get { UserDefaults.standard.bool(forKey: "autoSyncFocus") }
        set { UserDefaults.standard.set(newValue, forKey: "autoSyncFocus") }
    }
    private var focusSyncTimer: Timer?
    private var lastMacFocus: Bool?

    private func maybeAutoCopyOtp(_ code: String) -> Bool {
        guard autoCopyOtp else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(code, forType: .string)
        // Mark transient + concealed so clipboard managers and Ferry's own poll ignore OTP codes.
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        lastChange = pb.changeCount
        clipSync.markSeenText(code)
        return true
    }

    private func syncFocusTimer() {
        focusSyncTimer?.invalidate(); focusSyncTimer = nil; lastMacFocus = nil
        guard autoSyncFocus else { return }
        focusSyncTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            guard let self, self.session != nil, let on = MacFocus.isOn else { return }
            if self.lastMacFocus != on {
                self.lastMacFocus = on
                self.setPhoneFocus(on)
            }
        }
    }

    @objc func toggleAutoCopyOtp() {
        autoCopyOtp.toggle()
        linkLog("otp auto-copy: \(autoCopyOtp ? "on" : "off")")
        rebuildMenu()
    }
    @objc func toggleAutoSyncFocus() {
        autoSyncFocus.toggle()
        syncFocusTimer()
        linkLog("focus auto-sync: \(autoSyncFocus ? "on" : "off")")
        rebuildMenu()
    }
    @objc func copyHistoryItem(_ sender: NSMenuItem) {
        guard let text = sender.representedObject as? String else { return }
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString(text, forType: .string)
        lastChange = pb.changeCount
        clipHistory.record(text, fromPhone: false)
        dispatchLocalText(text, force: true)
        hub.note("Copied from Recent Clips")
    }
    @objc func clearClipHistory() {
        clipHistory.clear()
        rebuildMenu()
    }
    /// Turns the phone's Do Not Disturb on or off (menu, or ferry://focus/on|off from a macOS Focus automation in Shortcuts).
    func setPhoneFocus(_ on: Bool) {
        guard let s = session else { return linkLog("focus: phone not connected") }
        // Record lastMacFocus here too so syncFocusTimer doesn't resend the same state 5 s later.
        lastMacFocus = on
        s.send(["t": "focus_set", "on": on])
        linkLog("focus: asked the phone to turn Do Not Disturb \(on ? "on" : "off")")
    }
    @objc func togglePhoneFocus() { setPhoneFocus(!phoneFocus) }

    // MARK: Recent Photos

    var photos: RecentPhotosWindowController?
    /// Transfers that are photos picked in the Recent Photos window: opened when they finish.
    var incomingPhoto: Set<UInt32> = []
    /// P6.7: the log a person saves for a bug report, personal fields removed (`LogRedact`). Ferry never sends it.
    /// The phone's own lines are in it too (the phone forwards them while linked); the phone has its own share button.
    func redactedLog() -> String {
        var names = [Host.current().localizedName, NSFullUserName(), NSUserName(), phoneName].compactMap { $0 }
        names += NSFullUserName().split(separator: " ").map(String.init)      // first and last name on their own too
        names += store.pairs.values.compactMap { $0["name"] }
        names += family.keyring.list.live.map(\.name)
        // Read only the SSID from UserDefaults — never call HotspotJoin.saved(), which decrypts the password from
        // Keychain on the main thread and stalls / prompts after an update (caught by stall-1798111992.txt).
        if let h = UserDefaults.standard.string(forKey: HotspotJoin.defaultsKey), !h.isEmpty { names.append(h) }
        if privnet.homeName != "your Wi-Fi" { names.append(privnet.homeName) }
        if let w = CWWiFiClient.shared().interface()?.ssid() { names.append(w) }
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        return "Ferry Mac log, version \(v), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)\n"
            + "Names, addresses, numbers and anything in quotes are removed. Read it before you share it.\n\n"
            + LogRedact.clean(LogRing.snapshot(), names: names)
    }

    @objc func saveLogForBugReport() {
        let text = redactedLog()
        let p = NSSavePanel()
        p.nameFieldStringValue = "Ferry log.txt"
        p.allowedContentTypes = [.plainText]
        p.message = "Names, addresses, numbers and anything in quotes are removed. Read it before you share it."
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let u = p.url else { return }
        do { try text.write(to: u, atomically: true, encoding: .utf8); linkLog("log export: saved by the user") }
        catch { post(id: "logsave", title: "The log wasn't saved", body: "Choose another folder and try again (\(error.localizedDescription)).") }
    }

    @objc func openRecentPhotos() {
        guard session != nil else { return }
        if photos == nil {
            photos = RecentPhotosWindowController(phoneName: linkPhoneName,
                send: { [weak self] m in self?.session?.send(m) },
                onClosed: { [weak self] in self?.photos = nil })
        }
        NSApp.activate(ignoringOtherApps: true)
        photos?.showWindow(nil)
        photos?.load()
    }

    /// ferry://focus/on, ferry://focus/off
    public func open(url: URL) {
        guard url.scheme == "ferry" else { return }
        let parts = ([url.host ?? ""] + url.pathComponents.filter { $0 != "/" }).filter { !$0.isEmpty }
        if parts.first == "focus", parts.count > 1 { setPhoneFocus(parts[1] == "on") }
    }

    // MARK: Handoff Mac → phone (P4.2)

    /// Browsers whose front page address Ferry can read (AppleScript, only when the person picks the menu item; macOS
    /// asks once per browser). Firefox has no scripting for it.
    static let browsers: [String: (name: String, script: String)] = {
        func chromeLike(_ id: String) -> String { "tell application id \"\(id)\" to return URL of active tab of front window" }
        return ["com.apple.Safari": ("Safari", "tell application id \"com.apple.Safari\" to return URL of front document"),
                "com.google.Chrome": ("Chrome", chromeLike("com.google.Chrome")),
                "com.brave.Browser": ("Brave", chromeLike("com.brave.Browser")),
                "com.microsoft.edgemac": ("Edge", chromeLike("com.microsoft.edgemac")),
                "com.vivaldi.Vivaldi": ("Vivaldi", chromeLike("com.vivaldi.Vivaldi")),
                "company.thebrowser.Browser": ("Arc", chromeLike("company.thebrowser.Browser"))]
    }()
    /// The browser the person used last (the menu bar menu does not take focus, but a window of Ferry's might).
    var lastBrowserId: String?
    func watchBrowsers() {
        if let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.browsers[id] != nil { lastBrowserId = id }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] n in
            guard let id = (n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier,
                  Self.browsers[id] != nil, self?.lastBrowserId != id else { return }
            self?.lastBrowserId = id; self?.rebuildMenu()
        }
    }

    /// P5.3: how the phone is linked, in words, with what is limited on that link (Ferry window status line).
    var linkDescription: String {
        guard let s = session else { return "Not connected" }
        let tether = s.transportKind == "wifi" && !wired.phoneAddress.isEmpty && s.peerHost == wired.phoneAddress
        return LinkStatus.linked(kind: s.transportKind, privateNet: privnet.isPrivate(s.peerHost), overData: bigOverData, onTether: tether)
    }
    var loginItemOn: Bool { SMAppService.mainApp.status == .enabled }
    /// The browser "Open … Page on Phone" would read, if any (Ferry window button).
    var lastBrowserName: String? { lastBrowserId.flatMap { Self.browsers[$0]?.name } }

    @objc func openPageOnPhone() {
        guard let id = lastBrowserId, let b = Self.browsers[id] else { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: id).first != nil else {
            post(id: "handoff", title: "\(b.name) isn't open", body: "Open the page in \(b.name), then choose Open on Phone again."); return
        }
        var err: NSDictionary?
        let got = NSAppleScript(source: b.script)?.executeAndReturnError(&err).stringValue
        guard let s = got, let u = URL(string: s), ["http", "https"].contains(u.scheme?.lowercased() ?? "") else {
            let denied = (err?[NSAppleScript.errorNumber] as? Int) == -1743
            linkLog("open on phone: no page from \(b.name)" + (denied ? " (not allowed)" : err.map { " (\($0[NSAppleScript.errorNumber] ?? "?"))" } ?? ""))
            post(id: "handoff", title: denied ? "Ferry can't see \(b.name)'s page" : "No web page in \(b.name)",
                 body: denied ? "Allow Ferry in System Settings → Privacy & Security → Automation → \(b.name), then try again."
                              : "Open a web page in \(b.name)'s front window, then choose Open on Phone again.")
            if denied, let a = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") { NSWorkspace.shared.open(a) }
            return
        }
        sendPageToPhone(u, from: b.name)
    }

    func sendPageToPhone(_ u: URL, from: String) {
        guard let s = session else {
            post(id: "handoff", title: "Phone not connected", body: "Ferry sends the page when your phone is linked again: open Ferry on the phone."); return
        }
        s.send(["t": "open_url", "url": u.absoluteString])
        linkLog("open on phone: sent a page from \(from)")      // never the address
    }

    /// Handoff: the last page the phone's browser showed, and when.
    var phonePage: (url: URL, at: Date)?
    @objc func openPhonePage() {
        guard let p = phonePage else {
            post(id: "handoff", title: "Nothing open on the phone", body: "Open a page in the phone's browser; it appears here to continue on the Mac.")
            return
        }
        NSWorkspace.shared.open(p.url)
    }

    /// The icon, the bar title and the hub. The menu itself is ONE persistent NSMenu, filled when it opens
    /// (menuNeedsUpdate) and updated in place while it is open: a state change never replaces an open menu.
    func rebuildMenu() {
        if isViewLoadedHub { hub.refresh() }
        item.button?.image = MenuIcon.image(state: .pick(paired: hasPairedPhone, linked: session != nil, wiredPrimary: wiredLine.badge))
        item.button?.image?.accessibilityDescription = session == nil ? "Ferry: phone not connected" : wiredLine.badge ? "Ferry: internet from your phone over the cable" : "Ferry"
        updateLiveTitle()
        if item.menu !== mainMenu { mainMenu.delegate = self; mainMenu.autoenablesItems = false; item.menu = mainMenu }
        if menuOpen { refreshOpenMenu() }
    }
    let mainMenu = NSMenu()
    private var menuOpen = false

    var menuState: MenuModel.State {
        let k = session?.transportKind
        let tether = k == "wifi" && !wired.phoneAddress.isEmpty && session?.peerHost == wired.phoneAddress
        return MenuModel.State(paired: hasPairedPhone, linked: session != nil, phoneName: phoneName, battery: battery, kind: k, onTether: tether,
                               needs: needsYou.map(\.text), browserName: lastBrowserId.flatMap { Self.browsers[$0]?.name },
                               loginOn: loginOnCached, lockOn: lockWhenAway, dndOn: phoneFocus,
                               edgeOn: UniversalControl.enabled, bigOverDataOn: bigOverData, relaySet: relayBase != nil,
                               nowPlaying: phoneMedia.now?.line, mediaPlaying: phoneMedia.now?.playing ?? false, mediaCan: phoneMedia.now?.can ?? [],
                               wiredTitle: hasPairedPhone || WiredStatus.isOn(wiredPhase) ? WiredStatus.menuTitle(wiredPhase, down: wiredRate?.down, up: wiredRate?.up) : nil,
                               wiredOn: WiredStatus.isOn(wiredPhase), cableDataOff: gateNoted)
    }
    /// The cable is in but the Mac's port turned its USB data off (for the window's header).
    public var cableDataOff: Bool { gateNoted }
    /// SMAppService's status is a call to another process: read off the main thread, so opening the menu never waits on it.
    private var loginOnCached = false
    func refreshLoginCache() {
        DispatchQueue.global(qos: .userInitiated).async {
            let on = SMAppService.mainApp.status == .enabled
            DispatchQueue.main.async { [weak self] in self?.loginOnCached = on }
        }
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === moreSub {
            let src = moreMenu(), items = src.items
            src.removeAllItems(); menu.removeAllItems(); items.forEach(menu.addItem)
            return
        }
        guard menu === mainMenu else { return }
        let t0 = ProcessInfo.processInfo.systemUptime
        menu.removeAllItems()
        for e in MenuModel.entries(menuState) { menu.addItem(menuItem(e)) }
        menuBuildMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
    }
    // 12-15 review: the owner's clicks on the menu bar button sometimes do nothing with IINA or Claude in front, and the
    // log could not tell "the click never reached Ferry" from "the menu opened and shut". Now every open and close is
    // logged with the app in front, how long after the click it opened and how long building it took.
    private var menuBuildMs = 0.0, menuOpenedAt = 0.0
    private var netMonitor: NWPathMonitor?
    private var lastNetPath = ""
    private func startNetMonitor() {
        let mon = NWPathMonitor()
        mon.pathUpdateHandler = { path in
            let ifaces = Array(Set(path.availableInterfaces.map { "\($0.type)" })).sorted().joined(separator: ",")
            let desc = "\(path.status) [\(ifaces.isEmpty ? "none" : ifaces)]"
            DispatchQueue.main.async { [weak self] in
                guard let self, desc != self.lastNetPath else { return }
                self.lastNetPath = desc
                linkLog("mac network: \(desc)")
            }
        }
        mon.start(queue: DispatchQueue(label: "ferry-netmon", qos: .utility))
        netMonitor = mon
    }

    public func menuWillOpen(_ menu: NSMenu) {
        guard menu === mainMenu else { return }
        menuOpen = true
        let now = ProcessInfo.processInfo.systemUptime
        menuOpenedAt = now
        let click: String
        if let ev = NSApp.currentEvent {
            let isClick = ev.type == .leftMouseDown || ev.type == .rightMouseDown || ev.type == .otherMouseDown
                || ev.type == .leftMouseUp || ev.type == .rightMouseUp
            let dt = (now - ev.timestamp) * 1000
            if isClick && dt >= 0 && dt < 30_000 { click = String(format: "%.0f ms after the click", dt) }
            else { click = "event \(ev.type.rawValue)" }
        } else {
            click = "no click event"
        }
        linkLog(String(format: "menu: opened, %@, built in %.1f ms, in front: %@", click, menuBuildMs,
                       NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))
    }
    public func menuDidClose(_ menu: NSMenu) {
        guard menu === mainMenu else { return }
        menuOpen = false
        linkLog(String(format: "menu: closed after %.1f s", ProcessInfo.processInfo.systemUptime - menuOpenedAt))
        refreshLoginCache()
    }
    /// The "More" submenu, filled only when it opens (it is the slow part: devices, hotspot, settings).
    private let moreSub = NSMenu()

    /// While open: same entries → titles and states change in place; a different list waits for the next open.
    private func refreshOpenMenu() {
        let es = MenuModel.entries(menuState)
        guard es.map(\.id) == mainMenu.items.map({ $0.identifier?.rawValue ?? "" }) else { return }
        for (e, i) in zip(es, mainMenu.items) where e.kind != .separator && e.kind != .more {
            if i.title != e.title { i.title = e.title }
            i.isEnabled = e.enabled
            if case .toggle(let on) = e.kind { i.state = on ? .on : .off }
        }
    }

    private func menuItem(_ e: MenuModel.Entry) -> NSMenuItem {
        if e.kind == .separator { let s = NSMenuItem.separator(); s.identifier = .init(e.id); return s }
        let actions: [String: (Selector, String)] = [
            "pair": (#selector(pair), ""), "screen": (#selector(openMirror), "p"), "send": (#selector(sendFiles), "o"),
            "files": (#selector(openFiles), ""), "photos": (#selector(openRecentPhotos), ""), "messages": (#selector(openMessages), ""),
            "ring": (#selector(ring), "r"), "page": (#selector(openPageOnPhone), ""), "login": (#selector(toggleLoginItem), ""),
            "lock": (#selector(toggleLock), ""), "dnd": (#selector(togglePhoneFocus), ""), "edge": (#selector(toggleUniversal), ""),
            "bigdata": (#selector(toggleBigOverData), ""), "open": (#selector(showHub), "0"), "log": (#selector(saveLogForBugReport), ""),
            "quit": (#selector(NSApplication.terminate(_:)), "q"),
            "npToggle": (#selector(mediaToggle), ""), "wired": (#selector(toggleWired), ""), "npNext": (#selector(mediaNext), ""), "npPrev": (#selector(mediaPrev), "")]
        let a = actions[e.id]
        let i = NSMenuItem(title: e.title, action: a?.0, keyEquivalent: a?.1 ?? "")
        i.identifier = .init(e.id)
        i.target = e.id == "quit" ? nil : self
        i.isEnabled = e.enabled
        switch e.kind {
        case .toggle(let on): i.state = on ? .on : .off
        case .needs: i.action = #selector(showHub)        // the hub's Needs you box has the button for it
        case .more: moreSub.delegate = self; moreSub.autoenablesItems = true; i.submenu = moreSub
        default: break
        }
        if e.id == "bigdata" { i.toolTip = FarGuard.costLine() }
        return i
    }

    /// Everything else the old menu had, one level down.
    private func moreMenu() -> NSMenu {
        let on = session != nil
        let m = NSMenu()
        let status = MenuModel.status(menuState)
        m.addItem(NSMenuItem(title: status, action: nil, keyEquivalent: ""))
        if let w = wiredLine.text { m.addItem(NSMenuItem(title: w, action: nil, keyEquivalent: "")) }
        let open = NSMenuItem(title: "Open Ferry", action: #selector(showHub), keyEquivalent: "0"); open.target = self; m.addItem(open)
        if let a = updater.available {
            let up = NSMenuItem(title: "Update to Ferry \(a.version)…", action: #selector(confirmUpdate), keyEquivalent: ""); up.target = self
            up.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: nil)
            m.addItem(up)
        }
        if on {
            for k in liveOrder { if let l = live[k] {
                let i = NSMenuItem(title: l.line, action: nil, keyEquivalent: "")
                i.image = NSImage(systemSymbolName: l.clock ? "timer" : (l.max > 0 ? "chart.bar.fill" : "dot.radiowaves.left.and.right"), accessibilityDescription: nil)
                m.addItem(i)
            } }
        }
        if on, let id = lastBrowserId, let b = Self.browsers[id] {
            let o = NSMenuItem(title: "Open \(b.name) Page on Phone", action: #selector(openPageOnPhone), keyEquivalent: "")
            o.target = self; o.toolTip = "Sends the page in \(b.name)'s front window to your phone and opens it there. Ferry reads only the address, only when you choose this."
            o.image = NSImage(systemSymbolName: "iphone.and.arrow.forward", accessibilityDescription: nil)
            m.addItem(o)
        }
        if on, let p = phonePage, Date().timeIntervalSince(p.at) < 30 * 60 {
            let host = (p.url.host ?? p.url.absoluteString).replacingOccurrences(of: "www.", with: "")
            let h = NSMenuItem(title: "Open Phone's Page: \(host)", action: #selector(openPhonePage), keyEquivalent: "")
            h.target = self; h.toolTip = p.url.absoluteString
            h.image = NSImage(systemSymbolName: "safari", accessibilityDescription: nil)
            m.addItem(h)
        }
        m.addItem(.separator())
        for (t, s, k) in [("Show Phone Screen", #selector(openMirror), "p"), ("Ring Phone", #selector(ring), "r"), ("Send File to Phone…", #selector(sendFiles), "o"),
                          ("Messages…", #selector(openMessages), ""), ("Call a Number…", #selector(dialNumber), "")] {
            let i = NSMenuItem(title: t, action: on ? s : nil, keyEquivalent: k); i.target = self; m.addItem(i)
        }
        let clips = NSMenuItem(title: "Recent Clips", action: nil, keyEquivalent: "")
        let clipMenu = NSMenu()
        let hist = clipHistory.entries
        if hist.isEmpty {
            let none = NSMenuItem(title: "No clips yet this session", action: nil, keyEquivalent: ""); none.isEnabled = false
            clipMenu.addItem(none)
        } else {
            for entry in hist {
                let it = NSMenuItem(title: entry.preview, action: #selector(copyHistoryItem(_:)), keyEquivalent: "")
                it.target = self; it.representedObject = entry.text; it.toolTip = String(entry.text.prefix(200))
                clipMenu.addItem(it)
            }
            clipMenu.addItem(.separator())
            let clr = NSMenuItem(title: "Clear History", action: #selector(clearClipHistory), keyEquivalent: ""); clr.target = self
            clipMenu.addItem(clr)
        }
        clips.submenu = clipMenu
        m.addItem(clips)
        m.addItem(continuitySubmenu(on: on))
        let qss = NSMenuItem(title: "Send with Quick Share…", action: #selector(quickShareSend), keyEquivalent: ""); qss.target = self
        qss.toolTip = "Send files to any Android phone nearby that has Quick Share open on Receive, on this Wi-Fi."
        m.addItem(qss)
        let ws = NSMenuItem(title: "Share This Mac's Wi-Fi with Phone", action: session != nil ? #selector(shareWifi) : nil, keyEquivalent: ""); ws.target = self
        ws.toolTip = "Saves the Wi-Fi network this Mac is on (name and password) on your phone, so it joins by itself."
        m.addItem(ws)
        if privnet.awayFromHome {      // step 4: the Mac is on the phone's private network for a job
            let pn = NSMenuItem(title: "Back to \(privnet.homeName) Now", action: #selector(PrivateNet.abort), keyEquivalent: ""); pn.target = privnet
            pn.toolTip = "Your Mac is on the phone's private Wi-Fi for a transfer or Phone Screen. It goes back by itself when that ends."
            m.addItem(pn)
        } else {
            let hs = NSMenuItem(title: hotspotOn ? "Leave Phone Hotspot" : "Join Phone Hotspot", action: #selector(joinHotspot), keyEquivalent: ""); hs.target = self
            hs.toolTip = "Asks the phone to turn on its hotspot and joins it. Hold ⌥ to change the network name or password."
            m.addItem(hs)
        }
        m.addItem(.separator())
        let f = NSMenuItem(title: "Browse Phone Files (USB)…", action: #selector(openFiles), keyEquivalent: ""); f.target = self; m.addItem(f)
        let rp = NSMenuItem(title: "Recent Photos from Phone…", action: on ? #selector(openRecentPhotos) : nil, keyEquivalent: ""); rp.target = self
        rp.toolTip = "Shows the phone's newest photos. Click one to bring it to this Mac."
        m.addItem(rp)
        let p = NSMenuItem(title: "Pair New Phone…", action: #selector(pair), keyEquivalent: ""); p.target = self; m.addItem(p)
        let ai = NSMenuItem(title: "Install Phone App over Cable…", action: #selector(installOverCable), keyEquivalent: ""); ai.target = self
        ai.toolTip = "Puts Ferry on an Android phone plugged into this Mac, with USB debugging on, using adb (Google's free platform tools)."
        m.addItem(ai)
        m.addItem(family.menuItem())
        // 12-13 UX pass: actions above, on/off settings below under a heading, so neither hides in the other.
        m.addItem(.separator())
        let sh = NSMenuItem(title: "Settings", action: nil, keyEquivalent: ""); sh.isEnabled = false; m.addItem(sh)
        let li = NSMenuItem(title: "Open Ferry at Login", action: #selector(toggleLoginItem), keyEquivalent: ""); li.target = self
        li.state = loginOnCached ? .on : .off
        li.toolTip = "Ferry starts quietly in the menu bar when you log in, so your phone stays linked after a restart."
        m.addItem(li)
        let l = NSMenuItem(title: "Lock Mac When Phone Leaves", action: #selector(toggleLock), keyEquivalent: ""); l.target = self
        l.state = lockWhenAway ? .on : .off; m.addItem(l)
        let q = NSMenuItem(title: "Receive with Quick Share", action: #selector(toggleQuickShare), keyEquivalent: ""); q.target = self
        q.state = quickShareOn ? .on : .off; q.toolTip = "Android phones on this Wi-Fi can send files to this Mac from their Quick Share sheet. You accept each one."
        m.addItem(q)
        let dnd = NSMenuItem(title: "Phone Do Not Disturb", action: on ? #selector(togglePhoneFocus) : nil, keyEquivalent: ""); dnd.target = self
        dnd.state = phoneFocus ? .on : .off
        dnd.toolTip = "Turns Do Not Disturb on the phone on or off. To follow this Mac's Focus, add a Focus automation in Shortcuts that opens ferry://focus/on (and ferry://focus/off)."
        m.addItem(dnd)
        let fs = NSMenuItem(title: "Sync Mac Focus to Phone", action: #selector(toggleAutoSyncFocus), keyEquivalent: ""); fs.target = self
        fs.state = autoSyncFocus ? .on : .off
        fs.toolTip = "Polls Control Center's Focus indicator via Accessibility every 15 seconds and updates Phone Do Not Disturb when it changes."
        m.addItem(fs)
        let oc = NSMenuItem(title: "Auto-copy OTP Codes", action: #selector(toggleAutoCopyOtp), keyEquivalent: ""); oc.target = self
        oc.state = autoCopyOtp ? .on : .off
        oc.toolTip = "Automatically copies incoming one-time codes to this Mac's clipboard (works in every browser and app). Marked transient so clipboard history skips them."
        m.addItem(oc)
        let u = NSMenuItem(title: "Use Phone Past the Right Edge", action: #selector(toggleUniversal), keyEquivalent: ""); u.target = self
        u.state = UniversalControl.enabled ? .on : .off
        u.toolTip = "Universal Control: push the pointer past the right edge of the screen to use the phone with this mouse and keyboard. Move back past the phone's left edge to return."
        m.addItem(u)
        let ri = NSMenuItem(title: "Far-Apart Relay…", action: #selector(askRelay), keyEquivalent: ""); ri.target = self
        ri.state = relayBase == nil ? .off : .on
        ri.toolTip = "Copies, notifications and texts when the phone is away from this Mac's Wi-Fi (through a relay you choose)."
        m.addItem(ri)
        if relayBase != nil { farMenuItems().forEach(m.addItem) }         // P3.4 / P3.5 opt-in, with its data cost
        m.addItem(.separator())
        let ua = NSMenuItem(title: "Check for Updates Automatically", action: #selector(toggleUpdateCheck), keyEquivalent: ""); ua.target = self
        ua.state = updater.on ? .on : .off
        ua.toolTip = "Once a day Ferry asks GitHub whether a newer Ferry is out, and tells you. Nothing about you or your phone is sent."
        m.addItem(ua)
        m.addItem(.separator())
        let uc = NSMenuItem(title: "Check for Updates…", action: #selector(checkUpdatesNow), keyEquivalent: ""); uc.target = self
        m.addItem(uc)
        let lg = NSMenuItem(title: "Save Log for a Bug Report…", action: #selector(saveLogForBugReport), keyEquivalent: ""); lg.target = self
        lg.toolTip = "Saves what Ferry did recently, with names, addresses, numbers and anything in quotes removed. Nothing is sent: you choose where it goes."
        m.addItem(lg)
        let hint = NSMenuItem(title: "Open This Menu From Anywhere", action: nil, keyEquivalent: "f")
        hint.keyEquivalentModifierMask = [.control, .option]; m.addItem(hint)
        m.addItem(NSMenuItem(title: "Quit Ferry", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        return m
    }

    // MARK: updates (owner 12-15)

    @objc func toggleUpdateCheck() { updater.on.toggle(); linkLog("update check: \(updater.on ? "on" : "off")"); rebuildMenu() }
    @objc func checkUpdatesNow() { updater.check(manual: true) }

    func updateResult(_ r: UpdateCheck.Release?, manual: Bool) {
        rebuildMenu()
        if let r {
            if manual { return confirmUpdate() }
            let c = UNMutableNotificationContent()
            c.title = "Ferry \(r.version) is out"
            c.body = "Click to update. Ferry quits, installs it and opens again; your phone's app follows by itself."
            c.userInfo = ["update": r.version]
            center.add(UNNotificationRequest(identifier: "update-\(r.version)", content: c, trigger: nil))
            return
        }
        guard manual else { return }
        let a = NSAlert()
        if updater.available == nil, UserDefaults.standard.object(forKey: "updateCheckedAt") != nil {
            a.messageText = "Ferry is up to date"; a.informativeText = "You have Ferry \(updater.current), the newest version."
        } else {
            a.messageText = "Couldn't check for updates"; a.informativeText = "GitHub didn't answer. Check your internet connection and try again."
        }
        NSApp.activate(ignoringOtherApps: true); a.runModal()
    }

    @objc func confirmUpdate() {
        guard let r = updater.available else { return }
        let a = NSAlert()
        a.messageText = "Update to Ferry \(r.version)?"
        a.informativeText = "Ferry quits, downloads the new version from GitHub, checks its signature and opens again. It takes about a minute. Your phone's app updates from the Mac after that."
        a.addButton(withTitle: "Update"); a.addButton(withTitle: "Later"); a.addButton(withTitle: "What's New")
        NSApp.activate(ignoringOtherApps: true)
        switch a.runModal() {
        case .alertFirstButtonReturn: updater.install()
        case .alertThirdButtonReturn: if let u = URL(string: r.page) { NSWorkspace.shared.open(u) }
        default: break
        }
    }

    // MARK: notifications

    func post(id: String, title: String, body: String) {
        if isViewLoadedHub { hub.note(title) }
        let c = UNMutableNotificationContent(); c.title = title; c.body = body
        center.add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }

    private var baseNotifCategories: Set<UNNotificationCategory> = []
    private var dynamicNotifCategories: [String: UNNotificationCategory] = [:]
    private var dynamicNotifOrder: [String] = []
    private var replyActionShared: UNTextInputNotificationAction?

    private func notifCategory(canReply: Bool, actions: [NotifActions.Action]) -> String {
        let catId = NotifActions.categoryId(canReply: canReply, actions: actions)
        guard !actions.isEmpty else { return catId }
        if dynamicNotifCategories[catId] != nil {
            dynamicNotifOrder.removeAll { $0 == catId }
            dynamicNotifOrder.append(catId)
            return catId
        }
        var items: [UNNotificationAction] = []
        if canReply, let r = replyActionShared { items.append(r) }
        for a in actions { items.append(UNNotificationAction(identifier: NotifActions.actionId(a.idx), title: a.title, options: [])) }
        dynamicNotifCategories[catId] = UNNotificationCategory(identifier: catId, actions: items, intentIdentifiers: [], options: [.customDismissAction])
        dynamicNotifOrder.append(catId)
        while dynamicNotifOrder.count > 16 {
            let old = dynamicNotifOrder.removeFirst()
            dynamicNotifCategories.removeValue(forKey: old)
        }
        center.setNotificationCategories(baseNotifCategories.union(dynamicNotifCategories.values))
        return catId
    }

    public func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                                withCompletionHandler h: @escaping (UNNotificationPresentationOptions) -> Void) { h([.banner, .list]) }

    public func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                                withCompletionHandler h: @escaping () -> Void) {
        let id = r.notification.request.identifier
        if let key = r.notification.request.content.userInfo["key"] as? String {
            if let t = r as? UNTextInputNotificationResponse, r.actionIdentifier == "REPLY" {
                repliedAt[key] = Date()
                session?.send(["t": "reply", "key": key, "text": t.userText])
            } else if let idx = NotifActions.actionIndex(r.actionIdentifier) {
                session?.send(["t": "notif_action", "key": key, "idx": idx])
            } else if r.actionIdentifier == UNNotificationDismissActionIdentifier {
                session?.send(["t": "dismiss", "key": key])
            }
        } else if r.notification.request.content.userInfo["call"] != nil {
            if r.actionIdentifier == "ANSWER" { session?.send(["t": "call_answer"]) }
            else if r.actionIdentifier == "DECLINE" { session?.send(["t": "call_decline"]) }
        } else if let qs = r.notification.request.content.userInfo["qs"] as? String {
            // Only the Accept button accepts. Clicking the banner opens a box with the sender, what they send and the
            // PIN, so a click meant to read the banner never takes files from a stranger nearby.
            if r.actionIdentifier == UNNotificationDefaultActionIdentifier {
                let c = r.notification.request.content
                DispatchQueue.main.async { self.confirmQuickShare(qs, title: c.title, body: c.body) }
            } else {
                quickShare.respond(qs, accept: r.actionIdentifier == "ACCEPT")
            }
        } else if r.notification.request.content.userInfo["update"] != nil {
            DispatchQueue.main.async { self.confirmUpdate() }
        } else if let j = r.notification.request.content.userInfo["join"] as? String {
            family.answer(j, action: r.actionIdentifier)
        } else if let url = r.notification.request.content.userInfo["openURL"] as? String, let u = URL(string: url) {
            NSWorkspace.shared.open(u)
        } else if let code = r.notification.request.content.userInfo["otp"] as? String,
                  r.actionIdentifier == "COPY" || r.actionIdentifier == UNNotificationDefaultActionIdentifier {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(code, forType: .string)
            center.removeDeliveredNotifications(withIdentifiers: [id])
        } else if id.hasPrefix("file:") {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: String(id.dropFirst(5)))])
        }
        h()
    }
}


private extension String {
    /// Remembers which push target was sent without keeping the token itself in the Mac's settings.
    var sha256Hex: String { SHA256.hash(data: Data(utf8)).map { String(format: "%02x", $0) }.joined() }
}
