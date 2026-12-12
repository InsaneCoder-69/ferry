import Foundation
import CoreWLAN
import Network
import LinkCore

/// Ecosystem step 4: the phone's private network (Android's local-only hotspot) for a big job (a file over 5 MB, or
/// Phone Screen) when this Mac and the phone share no Wi-Fi. The decisions live in LinkCore/PrivNet.swift
/// (PrivNetMachine, PrivNetRules: tested by ferry-harness); this file carries them out: it talks to the phone (over the
/// link, or a side channel such as Bluetooth once step 2 sets one), shows the one line, leaves and rejoins the Mac's
/// Wi-Fi, and wakes the phone over its network.
///
/// The Mac is never left off its own Wi-Fi: it goes back when the job ends, on any failure, when the phone is lost, after
/// a cap, on privnet:abort or the menu, and at quit. Before it leaves it saves a marker ("must return to <ssid>"), so a
/// crash or a quit mid-round still goes back at the next launch.
///
/// Test hooks (linkTestHook only, docs/LINK-PROTOCOL.md): privnet:test, privnet:test:<file>, privnet:abort, privnet:state.
final class PrivateNet: NSObject {
    private weak var link: LinkController?
    private var m = PrivNetMachine()
    /// Jobs waiting for the private link; they run there once it's up, or the usual way if the round fails.
    private var pending: [() -> Void] = []
    private var bypass = false               // running jobs the usual way after a failed round: don't start another
    private var timer: Timer?
    private var gateway: String?             // the phone's address on its own network (its router address for the Mac)
    private var snap: (home: String?, wifiOn: Bool, joined: Bool)?
    private var jobEndedAt: Date?
    private var joiner: HotspotJoin?
    /// Step 2 sets this: sends one privnet_* message to the phone when there is no link; true when it went out.
    var sideChannel: (([String: Any]) -> Bool)?
    private var round = 0                   // "rd" on privnet_start/stop: a stop that arrives late can't end a newer round
    /// The person can switch it off: defaults write io.github.ferry-mtp.Ferry privnetOff -bool YES (privnet:test still runs).
    var enabled: Bool { !UserDefaults.standard.bool(forKey: "privnetOff") }

    private static let markerKey = "privnetMarker"
    private var marker: PrivNetMarker? {
        get { PrivNetMarker.decode(UserDefaults.standard.data(forKey: Self.markerKey)) }
        set { if let v = newValue { UserDefaults.standard.set(v.encoded(), forKey: Self.markerKey) } else { UserDefaults.standard.removeObject(forKey: Self.markerKey) } }
    }

    init(link: LinkController) { self.link = link; super.init() }

    var active: Bool { m.active }
    /// The Mac is off its own Wi-Fi for a round right now (the menu offers to go back).
    var awayFromHome: Bool { m.leftHome }
    var homeName: String { marker?.home ?? snap?.home ?? "your Wi-Fi" }
    /// The session's address is the phone on its private network (such a session never becomes the saved phone address).
    func isPrivate(_ host: String?) -> Bool {
        guard m.active, let g = gateway, var h = host else { return false }
        if h.hasPrefix("::ffff:") { h = String(h.dropFirst(7)) }
        return h == g
    }

    private func log(_ s: String) { linkLog("privnet: " + s) }

    // MARK: - Entry points (LinkController)

    /// A big job was asked for. True: the private network took it and runs it on the link over the phone's network
    /// (or the usual way if the round fails). False: it goes the usual way now.
    func take(_ job: PrivNetJob, run: @escaping () -> Void) -> Bool {
        if bypass { return false }
        if m.queues { pending.append(run); log("job queued until the phone's network is up"); return true }
        if m.active { return false }          // running/ending: the link already goes over the phone; returning: the usual way
        let canAsk = (link?.session.map { !$0.isClosed } ?? false) || sideChannel != nil
        if let why = PrivNetRules.refusal(job: job, path: path(), canAsk: canAsk, enabled: enabled) {
            if job == .test || path() == .none { log("not used: " + why) }
            return false
        }
        pending = [run]
        snap = nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in       // the Mac's Wi-Fi now, for the line and the marker
            let s = Self.wifiNow()
            DispatchQueue.main.async { self?.snap = (s.ssid, s.on, s.joined) }
        }
        log("round started for \(Self.name(job)) (link: \(path()))")
        apply(m.on(.start(job), now: Date()))
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.tick() }
        return true
    }

    /// privnet_* messages from the phone, over the link or the side channel.
    /// When the phone said its network is up (P1.5: the Mac's first live scan waits until the network beacons).
    private var readyAt: Date?
    /// macOS gives an app one live scan per 10 s; spent the instant the phone says "up", it often misses a network
    /// that starts beaconing a moment later, and the next look is 10 s away (R22: 21.3 s join). Start the first look
    /// this long after "up" (defaults key privnetFirstLook, seconds, for A/B rounds).
    static var firstLookAfterUp: TimeInterval {
        let v = UserDefaults.standard.object(forKey: "privnetFirstLook") as? Double
        return v ?? 2           // P1.5 12-12 A/B on the realme: 3 s never missed but median 8.05 s; 1 s and 2 s median 7.3 s,
    }                           // one miss in 6 each (worst 14.0 / 13.7 s, bar 15 s)
    func handle(_ msg: [String: Any]) {
        switch msg["t"] as? String {
        case "privnet_state":
            if msg["state"] as? String == "asking" {
                link?.post(id: "privnet", title: "Allow \"Nearby devices\" for Ferry on the phone", body: "Asked once, so the Mac can reach the phone without Wi-Fi.")
                apply(m.on(.phoneAsking, now: Date()))
            }
        case "privnet_ready":
            guard let ssid = msg["ssid"] as? String, let pass = msg["pass"] as? String, !ssid.isEmpty else { return }
            log("the phone's network is up (\(msg["sec"] as? String ?? "?"), band \(msg["band"] as? String ?? "?") GHz, channel \(msg["ch"] as? String ?? "?"))")   // the password is never logged
            readyAt = Date()
            apply(m.on(.ready(ssid: ssid, pass: pass), now: Date()))
        case "privnet_fail":
            let why = msg["why"] as? String ?? "generic"
            log("the phone couldn't start its network: \(why)")
            apply(m.on(.phoneFailed(why), now: Date()))
        case "privnet_stopped":
            log("the phone turned its network off (\(msg["why"] as? String ?? "?"))")
            apply(m.on(.phoneStopped, now: Date()))
        default: break
        }
    }

    func attached(_ s: Session) {
        guard m.active else { return }
        if isPrivate(s.peerHost) { log("the link is up over the phone's network"); apply(m.on(.privateSessionUp, now: Date())) }
        else if s.transportKind == "usb" { log("the cable link came; the job goes on there"); apply(m.on(.otherSessionUp, now: Date())) }
    }

    func closed(_ s: Session?) {
        guard m.active, let s, isPrivate(s.peerHost) else { return }
        log("the link over the phone's network dropped")
        apply(m.on(.sessionLost, now: Date()))
    }

    /// Back to the Mac's own Wi-Fi now (the menu item, privnet:abort).
    @objc func abort() { log("going back now (asked)"); apply(m.on(.abort("abort"), now: Date())) }

    /// Ferry is quitting: tell the phone, and give the Mac its Wi-Fi back before the process ends. Kept short (about
    /// 1.5 s): Wi-Fi off and on lets macOS rejoin its usual network by itself. The marker stays until the next launch
    /// has checked that the Mac really is home.
    func quit() {
        guard m.active else { return }
        _ = send(["t": "privnet_stop", "rd": round])
        guard m.leftHome, let mk = marker else { return }
        Thread.sleep(forTimeInterval: 0.2)
        guard let i = HotspotJoin.wifiInterface() else { return }
        if !mk.wifiWasOn { Self.networksetup(["-setairportpower", i, "off"]) }
        else if !mk.wasJoined { CWWiFiClient.shared().interface(withName: i)?.disassociate() }
        else { Self.networksetup(["-setairportpower", i, "off"]); Thread.sleep(forTimeInterval: 0.8); Self.networksetup(["-setairportpower", i, "on"]) }
        linkLog("privnet: Ferry quit during a round; gave the Mac its Wi-Fi back")
        if mk.forgetAfter { linkLog("privnet: \(mk.hotspot): " + HotspotJoin.forget(mk.hotspot, iface: i)) }
    }

    /// At launch: a marker means the last run left the Mac on the phone's network (crash, force quit, power loss).
    func resumeAfterLaunch() {
        guard let mk = marker else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let now = Self.wifiNow()
            let router = now.iface.flatMap { Self.router($0) }
            let back = PrivNetRules.mustReturnAtLaunch(mk, ssid: now.ssid, gateway: router, hasAddress: now.joined, wifiOn: now.on)
            linkLog("privnet: a round was left open by the last run (\(Int(-mk.at.timeIntervalSinceNow)) s ago); \(back ? "going back to \(mk.home ?? "the usual Wi-Fi")" : "the Mac is already home")")
            let ok = back ? Self.goHome(mk) : true
            DispatchQueue.main.async {
                guard let self else { return }
                if ok { self.marker = nil }
                if back { self.link?.post(id: "privnet", title: PrivNetRules.backLine(home: mk.home, wifiOn: mk.wifiWasOn, ok: ok),
                                          body: "Ferry stopped while the Mac was on the phone's private Wi-Fi.") }
            }
        }
    }

    /// Test hook design (linkTestHook only; documented in docs/LINK-PROTOCOL.md):
    ///   privnet:test          one round now, even where it isn't needed (a shared Wi-Fi). The private link is held
    ///                         while something runs on it (send a file, open Phone Screen), else about 30 s, then home.
    ///   privnet:test:<path>   one round that sends that file over the phone's network, then goes home.
    ///   privnet:abort         back to the Mac's own Wi-Fi at once.
    ///   privnet:state         log the round's state.
    func testHook(_ c: String) {
        if c == "abort" { return abort() }
        if c == "state" { return log("state \(m.state.rawValue), away from home \(m.leftHome), phone at \(gateway ?? "-"), marker \(marker != nil)") }
        guard c == "test" || c.hasPrefix("test:") else { return log("unknown test hook \(c)") }
        let path = c.hasPrefix("test:") ? String(c.dropFirst(5)) : ""
        let took = take(.test) { [weak self] in
            guard !path.isEmpty else { return }
            self?.link?.send(file: URL(fileURLWithPath: path), clip: false, lane: false)
        }
        if !took { log("test round not started (state \(m.state.rawValue))") }
    }

    // MARK: - Running the machine

    private func path() -> PrivNetPath {
        guard let l = link, let s = l.session, !s.isClosed else { return .none }
        if s.transportKind == "usb" { return .cable }
        if case .on = l.wired.state, s.peerHost == l.wired.phoneAddress { return .cable }
        return .network
    }

    private func busy() -> Bool { TransferBoard.shared.isBusy || link?.mirror != nil }

    private func tick() {
        guard m.active else { timer?.invalidate(); timer = nil; return }
        let now = Date(), before = m.state
        var b = busy()
        // A test round with nothing on it yet waits longer for the tester (noStartGrace is for a job that failed at once).
        if m.state == .running, m.job == .test, !b, testHold > now { b = true }
        apply(m.on(.tick(busy: b), now: now))
        if m.state == .running { jobEndedAt = nil } else if before == .running, m.state == .ending { jobEndedAt = now }
        radioCheck(now)
    }
    private var testHold = Date.distantPast
    private var askSeq = 0

    /// While the Mac sits on the phone's network: every 5 s, note a change of network or a weak signal, so a stalled
    /// link (12-11: Phone Screen's session timed out after ~2 min with nothing logged) shows whether the Mac's Wi-Fi
    /// moved or faded. Names are not logged: "the phone's" or "another".
    private func radioCheck(_ now: Date) {
        guard joinedAt != nil, marker != nil, [.linking, .running, .lost, .ending].contains(m.state), now >= radioNext,
              let i = HotspotJoin.wifiInterface(), let cw = CWWiFiClient.shared().interface(withName: i) else { return }
        radioNext = now.addingTimeInterval(5)
        let ssid = cw.ssid(), rssi = cw.rssiValue()
        let net = ssid == nil ? (cw.powerOn() ? "no network" : "Wi-Fi off") : ssid == marker?.hotspot ? "the phone's" : "another network"
        let weak = ssid != nil && rssi < -80
        if net != radioNet || weak != radioWeak {
            log("the Mac's Wi-Fi: \(net)\(ssid == nil ? "" : ", rssi \(rssi), \(Int(cw.transmitRate())) Mbit/s")")
            radioNet = net; radioWeak = weak
        }
        // Someone picked another Wi-Fi (12-11: twice, the usual one from the menu bar): keep their choice, stop the phone's
        // network and end the private session now, so the link comes back over the new network in seconds, not after
        // the ~20 s it takes the dead session to time out. Wi-Fi off or no network is left to the usual grace.
        if net == "another network" {
            log("the Mac was moved to another Wi-Fi; ending the round, the link goes that way")
            apply(m.on(.wifiMoved, now: now))
        }
    }
    private var radioNext = Date.distantPast, radioNet = "", radioWeak = false

    @discardableResult private func send(_ msg: [String: Any]) -> Bool {
        if let s = link?.session, !s.isClosed { s.send(msg); return true }
        return sideChannel?(msg) ?? false
    }

    private static func name(_ j: PrivNetJob) -> String {
        switch j { case .file(let n): return String(format: "a %.0f MB file", Double(n) / 1e6); case .screen: return "Phone Screen"; case .test: return "a test" }
    }

    private func apply(_ actions: [PrivNetMachine.Action]) {
        for a in actions {
            switch a {
            case .askPhone:
                let why: String = { switch m.job { case .file: return "file"; case .screen: return "screen"; case .test: return "test" } }()
                let viaLink = link?.session.map { !$0.isClosed } ?? false
                round = Int(Date().timeIntervalSince1970 * 1000) % 1_000_000_000      // ties a late stop to its own round
                let rd = round
                if !send(["t": "privnet_start", "why": why, "rd": rd]) { log("couldn't reach the phone to ask") }
                // A link that is dying (12-11: the phone's Wi-Fi switched off seconds before) swallows the ask and
                // the round waited 25 s for nothing: with no answer in 3 s, ask once more over Bluetooth.
                askSeq += 1
                if viaLink, sideChannel != nil {
                    let seq = askSeq
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                        guard let self, self.askSeq == seq, self.m.state == .asking else { return }
                        if self.sideChannel?(["t": "privnet_start", "why": why, "rd": rd]) == true { self.log("no answer in 3 s over the link; asked again over Bluetooth") }
                    }
                }
            case .notice:
                let s = snap
                let line = PrivNetRules.noticeLine(home: s?.home, wifiOn: s?.wifiOn ?? true, job: m.job)
                log("notice: " + line)
                link?.post(id: "privnet", title: line, body: "It comes back by itself when \(m.job == .screen ? "Phone Screen closes" : "the transfer ends").")
            case .leave(let ssid, let pass):
                leave(ssid: ssid, pass: pass)
            case .wake:
                wake()
            case .runJobs:
                if m.job == .test { testHold = Date().addingTimeInterval(30) }
                let jobs = pending; pending = []
                jobs.forEach { $0() }
            case .keepPhone:
                send(["t": "privnet_busy"])
            case .stopPhone:
                // P1.5 12-12: after the owner picked another Wi-Fi the session over the phone's network still looked open,
                // so the stop went nowhere and the phone kept its network up into the next round. Bluetooth as well.
                let msg: [String: Any] = ["t": "privnet_stop", "rd": round]
                if send(msg) { _ = sideChannel?(msg) }
            case .goHome:
                goHomeNow()
            case .finish(let failure):
                finish(failure)
            }
        }
        if !actions.isEmpty { link?.rebuildMenu() }
        link?.mirror?.onPhoneNet = m.leftHome && [.linking, .running, .lost, .ending].contains(m.state)
    }

    private func leave(ssid: String, pass: String) {
        joinedAt = nil; leftThisRound = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let now = Self.wifiNow()
            guard let i = now.iface else {
                return DispatchQueue.main.async { self?.apply(self?.m.on(.joined(ok: false, why: "no Wi-Fi on this Mac"), now: Date()) ?? []) }
            }
            // Saved before anything changes, so a crash from here on still comes back.
            let mk = PrivNetMarker(home: now.ssid, wifiWasOn: now.on, wasJoined: now.joined, hotspot: ssid, at: Date(),
                                   knownBefore: HotspotJoin.knownNetworks(i).contains(ssid))
            var still = false
            DispatchQueue.main.sync {
                guard let self, self.m.state == .joining else { return }      // stopped meanwhile: leave nothing behind
                still = true; self.marker = mk; self.snap = (now.ssid, now.on, now.joined)
            }
            guard still else { return }
            linkLog("privnet: leaving \(now.on ? (now.ssid ?? (now.joined ? "the Mac's Wi-Fi (name hidden)" : "no network")) : "Wi-Fi off") for the phone's network")
            if !now.on { Self.networksetup(["-setairportpower", i, "on"]); Thread.sleep(forTimeInterval: 2) }
            DispatchQueue.main.async {
                guard let self, self.m.state == .joining else { return }
                let j = HotspotJoin(); self.joiner = j
                let t0 = Date()
                let wait = max(0, Self.firstLookAfterUp - Date().timeIntervalSince(self.readyAt ?? .distantPast))
                if wait > 0 { linkLog(String(format: "privnet: first look in %.1f s (%.0f s after the phone's \"up\")", wait, Self.firstLookAfterUp)) }
                j.join(ssid: ssid, password: pass, timeout: PrivNetRules.joinTimeout, remember: false, firstLookAfter: wait, log: { linkLog("privnet: " + $0) }) { [weak self] ok, msg in
                    guard let self, self.joiner === j else { return }
                    self.joiner = nil
                    guard ok else { return self.apply(self.m.on(.joined(ok: false, why: msg == HotspotJoin.notFound ? "not found" : msg), now: Date())) }
                    DispatchQueue.global(qos: .userInitiated).async {
                        // The address comes from the phone's DHCP a moment after the join: wait up to 10 s for it.
                        var gw: String?
                        for _ in 0..<25 { gw = Self.router(i); if gw != nil { break }; Thread.sleep(forTimeInterval: 0.4) }
                        DispatchQueue.main.async {
                            self.gateway = gw
                            if var mk = self.marker { mk.gateway = gw; self.marker = mk }
                            self.joinedAt = Date()
                            self.log(String(format: "joined the phone's network in %.1f s; the phone is at %@", Date().timeIntervalSince(t0), gw ?? "an unknown address"))
                            self.apply(self.m.on(.joined(ok: gw != nil, why: gw == nil ? "no address from the phone" : ""), now: Date()))
                        }
                    }
                }
            }
        }
    }
    private var joinedAt: Date?
    private var leftThisRound = false

    /// "ferry-wake privnet" to the phone on its network: the phone connects back to whoever sent it.
    private func wake() {
        guard let g = gateway else { return }
        let c = NWConnection(host: NWEndpoint.Host(g), port: 47131, using: .udp)
        c.start(queue: .global())
        let msg = link?.wakeMessage(privnet: true) ?? "ferry-wake privnet"
        c.send(content: msg.data(using: .utf8), completion: .contentProcessed { _ in c.cancel() })
    }

    private func goHomeNow() {
        joiner?.cancelled = true; joiner = nil
        let ended = jobEndedAt ?? Date()
        guard let mk = marker else { return apply(m.on(.returned(ok: true), now: Date())) }   // never left
        // A session still open over the phone's network would hold the link there: end it, so the usual one comes back.
        if let s = link?.session, isPrivate(s.peerHost) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { s.close("left the phone's private network") }   // privnet_stop goes first
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.4) { [weak self] in
            let ok = Self.goHome(mk)
            DispatchQueue.main.async {
                guard let self else { return }
                self.log(String(format: "%@ %.1f s after the job ended", ok ? "back on the Mac's own network" : "COULD NOT get back to the Mac's own network", Date().timeIntervalSince(ended)))
                if ok { self.marker = nil }
                self.gateway = nil; self.jobEndedAt = nil
                self.apply(self.m.on(.returned(ok: ok), now: Date()))
                // On a shared Wi-Fi (a test round) the usual link comes straight back.
                for d in [0.5, 2.0, 5.0] { DispatchQueue.main.asyncAfter(deadline: .now() + d) { [weak self] in self?.link?.wakePhone() } }
            }
        }
    }

    private func finish(_ failure: String?) {
        timer?.invalidate(); timer = nil
        radioNet = ""; radioWeak = false; radioNext = .distantPast
        let s = snap, left = leftThisRound
        leftThisRound = false
        let jobs = pending; pending = []
        let back = PrivNetRules.backLine(home: s?.home, wifiOn: s?.wifiOn ?? true, ok: marker == nil)
        if let f = failure {
            log("round ended: " + f)
            let after = jobs.isEmpty ? "" : (link?.session.map { !$0.isClosed } ?? false) ? "It goes the usual way instead." : "Nothing was sent."
            let title = f == "abort" ? "Stopped." : f == "nohome" ? back : PrivNetRules.failLine(f)
            link?.post(id: "privnet", title: title, body: [left && f != "nohome" ? back : "", after].filter { !$0.isEmpty }.joined(separator: " "))
        } else {
            log("round ended")
            link?.post(id: "privnet", title: back, body: "")
        }
        bypass = true; jobs.forEach { $0() }; bypass = false
        snap = nil
    }

    // MARK: - The Mac's Wi-Fi (background threads)

    /// The Wi-Fi interface, whether it's on, the network's name (nil when macOS hides it: no Location for Ferry) and
    /// whether it's on any network.
    static func wifiNow() -> (iface: String?, on: Bool, ssid: String?, joined: Bool) {
        guard let i = HotspotJoin.wifiInterface() else { return (nil, false, nil, false) }
        let cw = CWWiFiClient.shared().interface(withName: i)
        let on = cw?.powerOn() ?? true
        let ssid = cw?.ssid() ?? HotspotJoin.currentSSID(interface: i)
        return (i, on, ssid, on && (ssid != nil || HotspotJoin.hasAddress(i)))
    }

    /// Back to where the marker says the Mac was. Each step is followed by a check that the Mac is off the phone's
    /// network (and on one of its own when it was before). True when that holds.
    static func goHome(_ mk: PrivNetMarker) -> Bool {
        let ok = goHomeSteps(mk)
        // The phone's one-time network must not pile up in Known Networks (the join normally doesn't remember it;
        // this catches an older macOS without that call, and a marker left by an older build).
        if ok, mk.forgetAfter, let i = HotspotJoin.wifiInterface() { linkLog("privnet: \(mk.hotspot): " + HotspotJoin.forget(mk.hotspot, iface: i)) }
        return ok
    }

    private static func goHomeSteps(_ mk: PrivNetMarker) -> Bool {
        guard let i = HotspotJoin.wifiInterface() else { return true }
        func onPhone() -> Bool {
            if let s = CWWiFiClient.shared().interface(withName: i)?.ssid() ?? HotspotJoin.currentSSID(interface: i) { return s == mk.hotspot }
            if let g = mk.gateway { return router(i) == g }
            return false
        }
        func home() -> Bool {
            let on = CWWiFiClient.shared().interface(withName: i)?.powerOn() ?? true
            if !mk.wifiWasOn { return !on }
            if onPhone() { return false }
            return !mk.wasJoined || HotspotJoin.hasAddress(i)
        }
        func waitHome(_ s: Double) -> Bool {
            let end = Date().addingTimeInterval(s)
            while Date() < end { if home() { return true }; Thread.sleep(forTimeInterval: 0.4) }
            return home()
        }
        if home() { return true }            // HotspotJoin's own failure path may already have brought it back
        for step in PrivNetRules.homeSteps(mk) {
            switch step {
            case .powerOff: networksetup(["-setairportpower", i, "off"]); if waitHome(3) { return true }
            case .disassociate: CWWiFiClient.shared().interface(withName: i)?.disassociate(); if waitHome(3) { return true }
            case .joinHome(let h):
                linkLog("privnet: rejoining \(h)")
                networksetup(["-setairportnetwork", i, h])          // a remembered network: macOS has its password
                if waitHome(7) { return true }
            case .powerCycle:
                linkLog("privnet: Wi-Fi off and on, so macOS rejoins its usual network")
                networksetup(["-setairportpower", i, "off"]); Thread.sleep(forTimeInterval: 1)
                networksetup(["-setairportpower", i, "on"])
                if waitHome(12) { return true }
            }
        }
        return false
    }

    /// The router (DHCP option) of the interface: on the phone's network, the phone itself.
    static func router(_ iface: String) -> String? {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/ipconfig"); p.arguments = ["getoption", iface, "router"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        p.waitUntilExit()
        return out.isEmpty ? nil : out
    }

    @discardableResult
    static func networksetup(_ args: [String]) -> Int32 {
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup"); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
