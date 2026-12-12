import Foundation
import LinkCore

/// P3.5 wiring draft (docs/P3.5-DIRECT.md, "Wiring"): OFF unless UserDefaults "directPath" is true. Off means no
/// socket, no note, no change to any session. On: once a relay session is up and the phone says (in "info") that
/// its own switch is on, the Mac offers candidates over the relay (class 1), both punch for 2 s, and on a win the
/// session moves to the direct path while the relay session is parked as the fallback; on a loss nothing changes.
final class DirectWiring {
    static var on: Bool { UserDefaults.standard.bool(forKey: "directPath") }
    var attempt: DirectAttempt?
    /// The relay session kept while a direct one runs.
    var standby: Session?
    var lastTry = Date.distantPast
    /// The phone said (in "info") that it welcomes offers, for the current session.
    var phoneWelcomes = false
    /// Gap before the next try after a loss: 1 min, doubling to 15 min; back to 1 min after a win or a new session.
    var gap: TimeInterval = 15        // 12-12 owner: a first miss waited 2 min; now 15 s, doubling to 15 min
}

extension LinkController {
    /// From handle("info") when the phone's "direct" is 1. At most one try a minute, only on a relay session.
    func directMaybeStart(_ s: Session) {
        guard DirectWiring.on, s === session, s.transportKind == "relay", let rt = s.transport as? RelayTransport,
              let keys = s.directNoteKeys, direct.attempt == nil,
              Date().timeIntervalSince(direct.lastTry) > direct.gap else { return }
        direct.lastTry = Date()
        let lt = rt.pairSecret                  // the secret both sides opened the room with (the phone's "lt")
        let a = DirectAttempt(role: .mac, pairSecret: lt, noteKeys: keys, sendNote: { rt.sendNote($0) { _ in } })
        direct.attempt = a
        rt.onNote = { [weak a] in a?.noteArrived($0) }
        rt.onNoteRefused = { [weak a] in a?.cancel("the relay is busy") }
        let started = Date()
        a.onTransport = { [weak self, weak a] t in
            guard let self else { return t.cancel() }
            linkLog(String(format: "direct: path up in %.1f s over a %@ address; the session moves off the relay", Date().timeIntervalSince(started), a?.wonKind ?? "?"))
            DispatchQueue.main.async { self.direct.gap = 15 }
            self.server.accept(t)
            DispatchQueue.main.async { self.direct.attempt = nil }
        }
        a.onEnd = { [weak self] why in
            DispatchQueue.main.async {
                guard let self else { return }
                self.direct.attempt = nil
                self.direct.gap = min(self.direct.gap * 2, 900)       // logged as it will be (it said 1 min, then waited 2)
                linkLog("direct: no path (\(why)); staying on the relay, next try in \(Int(self.direct.gap)) s")
            }
        }
        linkLog("direct: trying a direct path")
        a.start()
    }

    /// attach(): a direct session parks the relay one instead of closing it. True when parked.
    func directPark(_ new: Session) -> Bool {
        guard new.transportKind == "direct", let cur = session, cur.transportKind == "relay", !cur.isClosed else { return false }
        direct.standby = cur
        linkLog("direct: the relay session waits as the fallback")
        return true
    }

    /// onClose of the current session: a direct one that ended goes back to the parked relay session if it lives.
    func directFallBack(_ ended: Session?) {
        guard ended?.transportKind == "direct" else { return }
        let r = direct.standby; direct.standby = nil
        guard let r, !r.isClosed else {
            linkLog("direct: path ended; no relay session to go back to (\(r == nil ? "none parked" : "it closed"))")
            return
        }
        linkLog("direct: path ended; back on the relay session")
        attach(r)
    }

    /// Every 20 s (relayTick): on a relay session whose phone welcomes offers, try again once the gap has passed.
    func directRetryTick() {
        guard DirectWiring.on, direct.phoneWelcomes, let s = session, s.transportKind == "relay" else { return }
        directMaybeStart(s)
    }

    /// A nearby session came: the parked relay session and any try end.
    func directDropStandby() {
        direct.standby?.close("nearby link is up"); direct.standby = nil
        direct.attempt?.cancel("nearby link is up"); direct.attempt = nil
    }
}
