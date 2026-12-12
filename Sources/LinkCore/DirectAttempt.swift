import Foundation

/// P3.5: one try at a direct path, run over an open relay session (docs/P3.5-DIRECT.md, "Wiring").
///
/// The Mac (offerer): open a socket, ask STUN, send the offer note → on the answer: arm a DirectTransport (the phone
/// dials as soon as it wins) and punch for `budget` → the transport is handed over (`onTransport`) when the phone's
/// first data arrives; with no win and no data, the try ends (`onEnd`) and nothing changes.
/// The phone side (answerer) is here too, for the harness; the app's phone uses DirectAttempt.java.
/// Everything runs on an internal queue; callbacks run there too.
public final class DirectAttempt {
    public let role: DirectProbe.Role
    private let pairSecret: Data
    private let sendKey: Data, receiveKey: Data
    private let sendNote: (Data) -> Void
    private let stunHost: (host: String, port: UInt16)?
    private let candidatesOverride: [DirectCandidate]?
    private let budget: TimeInterval
    private let q = DispatchQueue(label: "ferry.direct.attempt")
    private var path: DirectPath?
    private var transport: DirectTransport?
    private var mine: DirectCandidates?
    private var answered = false, offered = false, ended = false, handedOver = false
    /// What kind of address won, for the log (never the address): "IPv4 public", "IPv6 local", "IPv4 other"…
    public private(set) var wonKind: String?

    /// The transport, once the other side's first data arrived (Mac) or this side won (phone). Hand it to the link.
    public var onTransport: ((DirectTransport) -> Void)?
    /// The try ended without a path (reason, for the log; never an address).
    public var onEnd: ((String) -> Void)?
    /// How long the Mac waits for the answer, and for the phone's first data after the punch.
    public var answerWait: TimeInterval = 5, dataGrace: TimeInterval = 3

    /// noteKeys: the relay session's DirectNote keys (`Session.directNoteKeys`). stun: nil = no STUN (tests).
    /// candidates: replaces the gathered list (tests on loopback, where gathering skips 127.0.0.1); the port is
    /// this attempt's socket port.
    public init(role: DirectProbe.Role, pairSecret: Data, noteKeys: (send: Data, receive: Data), sendNote: @escaping (Data) -> Void,
                stun: (host: String, port: UInt16)? = Stun.defaultServer, candidates: [String]? = nil, budget: TimeInterval = 2) {
        self.role = role; self.pairSecret = pairSecret; sendKey = noteKeys.send; receiveKey = noteKeys.receive
        self.sendNote = sendNote; stunHost = stun; self.budget = budget
        candidatesOverride = candidates.map { $0.compactMap { DirectAddress(ip: $0, port: 1).map { DirectCandidate(.host, $0) } } }
    }

    /// The Mac: gather and send the offer.
    public func start() {
        q.async { [self] in
            guard role == .mac, !ended else { return }
            gather { [self] c in
                guard let c, let note = DirectNote.seal(DirectNote.json(c), kind: DirectNote.offer, key: sendKey) else { return end("no socket") }
                mine = c
                sendNote(note)
                q.asyncAfter(deadline: .now() + answerWait) { [self] in if !answered { end("no answer from the phone") } }
            }
        }
    }

    /// A class-1 note from the relay: the answer (Mac) or the offer (phone).
    public func noteArrived(_ note: Data) {
        q.async { [self] in
            guard !ended else { return }
            if role == .mac { answer(note) } else { offer(note) }
        }
    }

    /// The relay shed a note, the session ended, or the switch went off.
    public func cancel(_ why: String) { q.async { self.end(why) } }

    // MARK: -

    private func gather(_ done: @escaping (DirectCandidates?) -> Void) {
        guard let p = try? DirectPath(role: role) else { return done(nil) }
        path = p
        let finish: (DirectAddress?) -> Void = { [weak self] server in
            guard let self else { return }
            p.gather(stunServer: server, timeout: 1) { c in
                self.q.async {
                    if let o = self.candidatesOverride {
                        done(DirectCandidates(nonce: c.nonce, list: o.map { DirectCandidate($0.kind, DirectAddress(ip: $0.address.ip, port: p.localPort)!) }))
                    } else { done(c) }
                }
            }
        }
        if let s = stunHost { DirectPath.resolveStun(host: s.host, port: s.port, timeout: 1, done: finish) } else { finish(nil) }
    }

    private func answer(_ note: Data) {
        guard !answered, let mine, let path, let json = DirectNote.open(note, kind: DirectNote.answer, key: receiveKey),
              let (theirs, re) = DirectNote.parse(json), re == mine.nonce else { return }
        answered = true
        let ps = DirectProbe.punchSecret(pairSecret: pairSecret, macNonce: mine.nonce, phoneNonce: theirs.nonce)
        let t = DirectTransport(path: path, punchSecret: ps, role: .mac, peer: nil)
        transport = t
        t.onFirstData = { [weak self] in self?.q.async { self?.handOver() } }      // the phone dials once it wins
        path.punch(peer: theirs.addresses, punchSecret: ps, budget: budget) { [weak self] win in
            guard let self else { return }
            self.q.async {
                if let w = win {
                    t.setPeer(w.address)
                    let k = theirs.list.first(where: { $0.address == w.address })?.kind
                    self.wonKind = (w.address.ip.contains(":") ? "IPv6 " : "IPv4 ") + (k == .host ? "local" : k == .mapped ? "public" : "other")
                }
                self.q.asyncAfter(deadline: .now() + self.dataGrace) { if !self.handedOver { self.end(win == nil ? "no direct path" : "the phone did not dial") } }
            }
        }
    }

    private func offer(_ note: Data) {
        guard !offered, let json = DirectNote.open(note, kind: DirectNote.offer, key: receiveKey),
              let (theirs, _) = DirectNote.parse(json) else { return }
        offered = true                                    // one offer per attempt; a repeat or replay is ignored
        gather { [self] c in
            guard let c, let path, !ended else { return end("no socket") }
            mine = c
            guard let reply = DirectNote.seal(DirectNote.json(c, re: theirs.nonce), kind: DirectNote.answer, key: sendKey) else { return end("no answer") }
            sendNote(reply)
            let ps = DirectProbe.punchSecret(pairSecret: pairSecret, macNonce: theirs.nonce, phoneNonce: c.nonce)
            path.punch(peer: theirs.addresses, punchSecret: ps, budget: budget) { [weak self] win in
                guard let self else { return }
                self.q.async {
                    guard let w = win, !self.ended else { return self.end("no direct path") }
                    self.transport = DirectTransport(path: path, punchSecret: ps, role: .phone, peer: w.address, rtt: w.rtt)
                    self.handOver()
                }
            }
        }
    }

    private func handOver() {
        guard !ended, !handedOver, let t = transport else { return }
        handedOver = true; ended = true
        onTransport?(t)
    }

    private func end(_ why: String) {
        guard !ended else { return }
        ended = true
        if let t = transport { t.cancel() } else { path?.close() }
        onEnd?(why)
    }
}
