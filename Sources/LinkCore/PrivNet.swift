import Foundation

// Step 4 of the ecosystem plan, "private network when there is no Wi-Fi": the decisions, with no system calls, so
// ferry-harness can test them. FerryLink's PrivateNet carries out the actions (Wi-Fi, notifications, the link).
// Messages: docs/LINK-PROTOCOL.md, "Private network (step 4)".
//
// One round: the Mac asks the phone for Android's local-only hotspot (privnet_start), the phone answers with the name
// and password Android chose (privnet_ready), the Mac shows one line, remembers its own Wi-Fi, joins the phone's,
// wakes the phone over it, runs the job on the link that comes up there, and goes back to its own Wi-Fi when the job
// ends, on any failure, when the phone is lost, after a cap, or when the person says so.

/// What the person asked for.
public enum PrivNetJob: Equatable, Sendable {
    case file(bytes: Int64)
    case screen
    case test               // the privnet:test hook: one round, even where it isn't needed
}

/// How the Mac reaches the phone when the job is asked for.
public enum PrivNetPath: Equatable, Sendable {
    case none               // no link at all (the request can only go over a side channel, e.g. Bluetooth, step 2)
    case cable              // the cable link or Wired Internet: already a direct link, faster than the phone's hotspot
    case network            // a link over a network both are on: nothing to gain
}

public enum PrivNetRules {
    /// Smaller files are not worth leaving the Mac's Wi-Fi for.
    public static let minFileBytes: Int64 = 5_000_000
    /// The phone answers privnet_start within this (Android brings the hotspot up in 1-5 s).
    public static let askTimeout: TimeInterval = 25
    /// ...or within this once it said it is asking the person for "Nearby devices" (first use only).
    public static let permissionTimeout: TimeInterval = 75
    /// The one line shows this long before the Mac leaves its Wi-Fi.
    public static let noticeLead: TimeInterval = 2
    /// Joining the phone's network (HotspotJoin's own limit).
    public static let joinTimeout: TimeInterval = 40
    /// After joining, the link must come up over the phone's network within this.
    public static let linkTimeout: TimeInterval = 20
    /// The link over the phone's network may drop this long (a blip) before the Mac gives up and goes home.
    public static let lostGrace: TimeInterval = 10
    /// After the last job ends the Mac waits this long for another one, then goes home.
    public static let endGrace: TimeInterval = 2
    /// A job that never shows as running (refused, failed at once) counts as ended after this.
    public static let noStartGrace: TimeInterval = 6
    /// The Mac tells the phone it still needs the hotspot this often; the phone stops it after phoneIdle without word.
    public static let busyEvery: TimeInterval = 30
    public static let phoneIdle: TimeInterval = 120
    /// The Mac says "ferry-wake privnet" to the phone's address on its network this often until the link is up.
    public static let wakeEvery: TimeInterval = 1
    /// Hard cap on one round, whatever happens: the Mac never stays off its own Wi-Fi longer.
    public static func cap(_ job: PrivNetJob) -> TimeInterval {
        if case .screen = job { return 2 * 3600 }
        return 15 * 60
    }

    /// nil: use the phone's private network for this job. Otherwise why not (for the log; the job goes the usual way).
    /// - canAsk: there is a way to ask the phone (a link, or a side channel such as Bluetooth).
    /// - enabled: the person hasn't switched it off.
    public static func refusal(job: PrivNetJob, path: PrivNetPath, canAsk: Bool, enabled: Bool) -> String? {
        if !canAsk { return "no way to ask the phone (no link and no side channel)" }
        if path == .cable { return "the cable link is already direct" }
        if case .test = job { return nil }
        if !enabled { return "switched off" }
        if case .file(let n) = job, n < minFileBytes { return "small file (\(n) bytes)" }
        if path == .network { return "the phone is already reachable over a shared network" }
        return nil
    }

    /// The one line shown before the Mac leaves its Wi-Fi.
    public static func noticeLine(home: String?, wifiOn: Bool, job: PrivNetJob) -> String {
        if !wifiOn {
            if case .screen = job { return "Your Mac will turn on Wi-Fi while Phone Screen is open, to reach the phone directly." }
            return "Your Mac will turn on Wi-Fi for about a minute to reach the phone directly."
        }
        let net = home.map { $0.isEmpty ? "its Wi-Fi" : $0 } ?? "its Wi-Fi"
        if case .screen = job { return "Your Mac will leave \(net) while Phone Screen is open, to reach the phone directly." }
        return "Your Mac will leave \(net) for about a minute to reach the phone directly."
    }

    /// One plain line for a round that didn't work. why: the machine's failure code, or the phone's privnet_fail.
    public static func failLine(_ why: String) -> String {
        switch why {
        case "permission": return "Allow \"Nearby devices\" for Ferry on the phone, then try again."
        case "unsupported": return "This phone can't make a private Wi-Fi for the Mac."
        case "incompatible": return "The phone's own hotspot is on, so it can't make a private one: join it from Ferry's menu instead."
        case "background": return "Android didn't let Ferry start a private Wi-Fi just now. Open Ferry on the phone and try again."
        case "disallowed": return "Hotspots are turned off on this phone by its owner or work profile."
        case "no_channel": return "The phone found no free Wi-Fi channel for a private network right now."
        case "noanswer": return "The phone didn't answer the request for its private Wi-Fi."
        case "moved": return "Your Mac is on the Wi-Fi you picked, so Ferry stopped using the phone's network."
        case "nolink": return "Your Mac joined the phone's private Wi-Fi but couldn't reach Ferry on it."
        case "phonelost": return "The phone went out of reach on its private Wi-Fi."
        case "phonestopped": return "The phone turned its private Wi-Fi off."
        case "cap": return "The private Wi-Fi ran for its longest allowed time."
        case "quit": return "Ferry quit."
        case "nohome": return "Ferry couldn't put your Mac back on its Wi-Fi. Pick it in the Wi-Fi menu."
        default:
            if why.hasPrefix("join:") { return "Your Mac couldn't join the phone's private Wi-Fi (\(why.dropFirst(5)))." }
            if why.hasPrefix("abort") { return "Stopped." }
            return "The phone's private Wi-Fi didn't work (\(why))."
        }
    }

    /// The line after the Mac is back.
    public static func backLine(home: String?, wifiOn: Bool, ok: Bool) -> String {
        if !ok { return "Ferry couldn't put your Mac back on \(home ?? "its Wi-Fi"). Pick it in the Wi-Fi menu." }
        if !wifiOn { return "Your Mac's Wi-Fi is off again, as before." }
        return "Your Mac is back on \(home ?? "its Wi-Fi")."
    }

    /// How to go back, in order: each step is tried until the Mac is off the phone's network.
    public enum HomeStep: Equatable, Sendable { case powerOff, disassociate, joinHome(String), powerCycle }
    public static func homeSteps(_ m: PrivNetMarker) -> [HomeStep] {
        if !m.wifiWasOn { return [.powerOff] }
        if !m.wasJoined { return [.disassociate] }
        // Joining the remembered network by name needs no password (macOS keeps it); turning Wi-Fi off and on lets
        // macOS pick its usual network by itself when the name is unknown (hidden without Location) or the join fails.
        if let h = m.home, !h.isEmpty { return [.joinHome(h), .powerCycle] }
        return [.powerCycle]
    }

    /// At launch, with a "must return" marker left by a crash or quit: go home now? (false: already home; drop it.)
    public static func mustReturnAtLaunch(_ m: PrivNetMarker, ssid: String?, gateway: String?, hasAddress: Bool, wifiOn: Bool) -> Bool {
        if !m.wifiWasOn { return wifiOn }
        if let s = ssid { return s == m.hotspot }                   // names visible: only on the phone's network
        if let g = gateway, let pg = m.gateway { return g == pg }   // hidden names: the phone's router address
        return m.wasJoined && !hasAddress                            // on no network at all, where it was on one
    }
}

/// Saved before the Mac leaves its Wi-Fi, removed once it's back: a crash or quit mid-round still returns at launch.
public struct PrivNetMarker: Codable, Equatable, Sendable {
    public var home: String?        // the Mac's Wi-Fi name, when macOS shows it
    public var wifiWasOn: Bool
    public var wasJoined: Bool      // the Mac was on some Wi-Fi network (name or not)
    public var hotspot: String      // the phone's network
    public var gateway: String?     // the phone's address there, once joined
    public var at: Date
    /// The phone's network was already in the Mac's Known Networks before the round (nil: a marker from an older build).
    public var knownBefore: Bool?
    public init(home: String?, wifiWasOn: Bool, wasJoined: Bool, hotspot: String, gateway: String? = nil, at: Date, knownBefore: Bool? = nil) {
        self.home = home; self.wifiWasOn = wifiWasOn; self.wasJoined = wasJoined; self.hotspot = hotspot; self.gateway = gateway; self.at = at
        self.knownBefore = knownBefore
    }
    /// Once home, the phone's one-time network leaves the Mac's Known Networks, unless the person had it there before.
    public var forgetAfter: Bool { knownBefore != true && !hotspot.isEmpty }
    public func encoded() -> Data { (try? JSONEncoder().encode(self)) ?? Data() }
    public static func decode(_ d: Data?) -> PrivNetMarker? { d.flatMap { try? JSONDecoder().decode(PrivNetMarker.self, from: $0) } }
}

/// The Mac's side of one round, driven by events; returns the actions to carry out. Main thread only.
public struct PrivNetMachine {
    public enum State: String, Equatable, Sendable { case idle, asking, notice, joining, linking, running, lost, ending, returning }
    public enum Event: Equatable, Sendable {
        case start(PrivNetJob)
        case phoneAsking                             // privnet_state asking: the phone asks for "Nearby devices"
        case ready(ssid: String, pass: String)       // privnet_ready
        case phoneFailed(String)                     // privnet_fail
        case phoneStopped                            // privnet_stopped: the phone ended its hotspot (idle, system)
        case joined(ok: Bool, why: String)
        case privateSessionUp                        // a link session from the phone's address on its network
        case otherSessionUp                          // a link session some other way (the cable came): the job moves there
        case sessionLost                             // the private session closed
        case wifiMoved                               // the Mac is on some other Wi-Fi now (its owner picked one): stay there
        case abort(String)                           // privnet:abort, the menu, quit
        case returned(ok: Bool)
        case tick(busy: Bool)                        // about every 0.5 s while active; busy: a job is running on the link
    }
    public enum Action: Equatable, Sendable {
        case askPhone                                // send privnet_start
        case notice                                  // show the one line (PrivNetRules.noticeLine)
        case leave(ssid: String, pass: String)       // save the marker, then join the phone's network
        case wake                                    // "ferry-wake privnet" to the phone's address
        case runJobs                                 // the queued jobs go on the private link now
        case keepPhone                               // send privnet_busy
        case stopPhone                               // send privnet_stop
        case goHome                                  // back to the Mac's own Wi-Fi (PrivNetRules.homeSteps), then .returned
        case finish(failure: String?)                // the round is over (home already, or never left)
    }

    public private(set) var state: State = .idle
    public private(set) var job: PrivNetJob = .test
    public private(set) var failure: String?
    /// True from .leave until .returned: the Mac is (or may be) off its own Wi-Fi.
    public private(set) var leftHome = false
    private var entered = Date.distantPast, deadline = Date.distantFuture
    private var asked = false, sawBusy = false, lastWake = Date.distantPast, lastKeep = Date.distantPast
    private var creds: (ssid: String, pass: String)?

    public init() {}
    public var active: Bool { state != .idle }
    /// New jobs wait for the private link in these states; in running/ending they just go on the link.
    public var queues: Bool { [.asking, .notice, .joining, .linking, .lost].contains(state) }

    private mutating func go(_ s: State, _ now: Date) { state = s; entered = now }
    private mutating func home(_ why: String?, _ now: Date, stopPhone: Bool = true) -> [Action] {
        if failure == nil { failure = why }
        go(.returning, now)
        return (stopPhone ? [.stopPhone] : []) + [.goHome]
    }

    public mutating func on(_ e: Event, now: Date) -> [Action] {
        switch (state, e) {
        case (.idle, .start(let j)):
            job = j; failure = nil; asked = false; leftHome = false; creds = nil; sawBusy = false
            deadline = now.addingTimeInterval(PrivNetRules.cap(j))
            go(.asking, now); return [.askPhone]
        case (.idle, _), (_, .start):
            return []                                                   // a second start while active: the caller queues the job

        case (_, .abort(let why)):
            if state == .returning { return [] }
            if !leftHome { failure = why; go(.idle, now); return [.stopPhone, .finish(failure: why)] }
            return home(why, now)

        case (.asking, .phoneAsking): asked = true; return []
        case (.asking, .ready(let s, let p)):
            creds = (s, p); go(.notice, now); return [.notice]
        case (.asking, .phoneFailed(let why)), (.notice, .phoneFailed(let why)):
            failure = why; go(.idle, now); return [.finish(failure: why)]
        case (.notice, .phoneStopped):
            failure = "phonestopped"; go(.idle, now); return [.finish(failure: failure)]
        case (.asking, .tick):
            if now >= deadline { return on(.abort("cap"), now: now) }
            if now.timeIntervalSince(entered) >= (asked ? PrivNetRules.permissionTimeout : PrivNetRules.askTimeout) {
                failure = "noanswer"; go(.idle, now); return [.stopPhone, .finish(failure: failure)]
            }
            return []
        case (.notice, .tick):
            guard now.timeIntervalSince(entered) >= PrivNetRules.noticeLead, let c = creds else { return [] }
            leftHome = true; lastKeep = now; go(.joining, now); return [.leave(ssid: c.ssid, pass: c.pass)]

        case (.joining, .joined(let ok, let why)):
            if !ok { return home("join:" + why, now) }
            go(.linking, now); lastWake = now; lastKeep = now; return [.wake]
        case (.linking, .privateSessionUp), (.lost, .privateSessionUp):
            if state == .linking { sawBusy = false }
            go(.running, now); return [.runJobs]
        case (.running, .sessionLost), (.ending, .sessionLost):
            go(.lost, now); return []
        case (.linking, .otherSessionUp), (.running, .otherSessionUp), (.lost, .otherSessionUp), (.ending, .otherSessionUp):
            return home(nil, now)                                       // the job carries on over the cable
        // 12-11: both "drops" of Phone Screen over the phone's network were the owner picking the usual Wi-Fi from the
        // menu bar while the Mac was away. Their choice wins: no going back to the phone, and the link moves at once.
        case (.linking, .wifiMoved), (.running, .wifiMoved), (.lost, .wifiMoved), (.ending, .wifiMoved):
            return home("moved", now)
        case (.joining, .phoneStopped), (.linking, .phoneStopped), (.running, .phoneStopped), (.lost, .phoneStopped), (.ending, .phoneStopped):
            return home("phonestopped", now, stopPhone: false)

        case (.returning, .returned(let ok)):
            leftHome = false; go(.idle, now)
            if !ok && failure == nil { failure = "nohome" }
            return [.finish(failure: failure)]

        case (.joining, .tick), (.linking, .tick), (.running, .tick), (.lost, .tick), (.ending, .tick):
            guard case .tick(let busy) = e else { return [] }
            if now >= deadline { return home("cap", now) }
            var out: [Action] = []
            if now.timeIntervalSince(lastKeep) >= PrivNetRules.busyEvery { lastKeep = now; out.append(.keepPhone) }
            switch state {
            case .linking:
                if now.timeIntervalSince(entered) >= PrivNetRules.linkTimeout { return home("nolink", now) }
                if now.timeIntervalSince(lastWake) >= PrivNetRules.wakeEvery { lastWake = now; out.append(.wake) }
            case .lost:
                if now.timeIntervalSince(entered) >= PrivNetRules.lostGrace { return home("phonelost", now) }
                if now.timeIntervalSince(lastWake) >= PrivNetRules.wakeEvery { lastWake = now; out.append(.wake) }
            case .running:
                if busy { sawBusy = true }
                else if sawBusy || now.timeIntervalSince(entered) >= PrivNetRules.noStartGrace { go(.ending, now) }
            case .ending:
                if busy { sawBusy = true; go(.running, now) }
                else if now.timeIntervalSince(entered) >= PrivNetRules.endGrace { return home(nil, now) }
            default: break
            }
            return out
        default:
            return []
        }
    }
}
