import CoreBluetooth
import Foundation
import LinkCore

/// Advertises this Mac over Bluetooth LE so the paired phone can find it (ecosystem plan steps 0–1).
///
/// The phone makes an Android companion association with whatever device carries the current token UUID, and
/// Android then watches for that device nearby and wakes Ferry when it appears. The token is the whole service UUID
/// (macOS advertises only service UUIDs and a local name: no service data), rotates every 15 minutes and is derived
/// from the pairing secret, so only the paired phone can predict it (MacBeaconToken in LinkCore).
///
/// Local name: a generic "Mac". Android's association dialog shows it ("Allow Ferry to access Mac?"); the
/// computer's own name is never broadcast.
///
/// Step 2 (Bluetooth side channel): while advertising, it also publishes a GATT service under the same token UUID
/// (current and previous slot, so a connection survives the 15-minute change) with a write characteristic (phone →
/// Mac) and a notify characteristic (Mac → phone). The phone connects only when its normal link is down; messages are
/// the link's own JSON, sealed per connection (LinkCore/Ble.swift). With a message waiting and no phone connected,
/// the advertised UUID becomes the "want" token, which the phone's low-power filtered scan wakes on.
///
/// Threading: CoreBluetooth runs on the private serial `queue`; every stored property is touched only there.
/// `state` is readable from any thread.
final class MacBeacon: NSObject, CBPeripheralManagerDelegate {

    static let localName = "Mac"

    /// "advertising", "off" (not started), "poweredOff", "unauthorized", "unsupported", "failed" or "starting".
    var state: String { lock.withLock { _state } }
    /// Called on the main queue whenever `state` changes.
    var onState: ((String) -> Void)?

    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "io.github.ferry-mtp.macbeacon")
    private let lock = NSLock()
    private var _state = "off"

    private var manager: CBPeripheralManager?
    private var secret: Data?
    private var advertisedSlot: Int64?
    private var pending = false             // startAdvertising called, its callback not yet in
    private var failedSlot: Int64?          // a slot whose advertisement failed: tried again at the next slot only
    private var timer: DispatchSourceTimer?
    private var advertisedWant = false

    // Side channel (step 2), all on `queue`.
    /// Called on the main queue with each JSON message the phone sent over Bluetooth.
    var onMessage: (([String: Any]) -> Void)?
    private struct Slot { let service: CBMutableService; let write: CBMutableCharacteristic; let notify: CBMutableCharacteristic }
    private var slots: [Int64: Slot] = [:]
    private final class Peer {
        let central: CBCentral, notify: CBMutableCharacteristic, slot: Int64
        var session: BleSession?
        var rx = BleReassembler()
        var out: [Data] = []
        init(central: CBCentral, notify: CBMutableCharacteristic, slot: Int64) { self.central = central; self.notify = notify; self.slot = slot }
    }
    private var peer: Peer?
    /// Messages for the phone while it is not connected: the newest of each type, dropped after 2 minutes.
    private var waiting: [(type: String, json: Data)] = []
    private var waitingSince: Date?
    private var linkUp = false

    init(log: @escaping (String) -> Void) {
        self.log = log
        super.init()
    }

    /// True when Bluetooth is already allowed for Ferry, so starting causes no permission prompt.
    static var allowedWithoutPrompt: Bool { CBManager.authorization == .allowedAlways }

    /// Advertises the token for `secret`, or switches to it. With `allowPrompt` false it does nothing unless
    /// Bluetooth is already allowed (no surprise prompt on the Mac); the phone's request passes true.
    func start(secret: Data, allowPrompt: Bool) {
        if !allowPrompt && !Self.allowedWithoutPrompt { return }
        queue.async {
            let changed = self.secret != secret
            self.secret = secret
            if changed { self.advertisedSlot = nil; self.failedSlot = nil; self.dropChannel() }
            if self.manager == nil {
                self.setState("starting")
                // No power alert: an off Bluetooth is the person's choice and the link works without it.
                self.manager = CBPeripheralManager(delegate: self, queue: self.queue,
                                                   options: [CBPeripheralManagerOptionShowPowerAlertKey: false])
            } else {
                self.refresh()
            }
            if self.timer == nil {
                // Every 30 s: a new slot re-advertises; an advertisement the system dropped (sleep, Bluetooth
                // restart) comes back. Cheap: nothing happens while the slot and the advertisement are unchanged.
                let t = DispatchSource.makeTimerSource(queue: self.queue)
                t.schedule(deadline: .now() + 30, repeating: 30, leeway: .seconds(5))
                t.setEventHandler { [weak self] in self?.refresh() }
                t.resume()
                self.timer = t
            }
        }
    }

    /// Stops advertising and forgets the secret.
    func stop() {
        queue.async {
            self.timer?.cancel(); self.timer = nil
            self.secret = nil; self.advertisedSlot = nil
            self.dropChannel(); self.waiting = []
            if self.manager?.isAdvertising == true { self.manager?.stopAdvertising(); self.log("stopped") }
            self.setState("off")
        }
    }

    // MARK: - On `queue`

    private func refresh() {
        guard let manager, let secret else { return }
        guard manager.state == .poweredOn else { return }
        let slot = MacBeaconToken.slot()
        publish(slot: slot)
        expireWaiting()
        let want = !waiting.isEmpty && peer?.session == nil && !linkUp
        if slot == advertisedSlot && want == advertisedWant && (manager.isAdvertising || pending) { return }
        if slot == failedSlot { return }
        if advertisedSlot != nil && slot == advertisedSlot && want == advertisedWant { log("advertisement was dropped by the system: restarting") }
        manager.stopAdvertising()
        let uuid = CBUUID(data: want ? BleWire.wantToken(secret: secret, slot: slot) : MacBeaconToken.bytes(secret: secret, slot: slot))
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [uuid],
                                  CBAdvertisementDataLocalNameKey: Self.localName])
        advertisedSlot = slot; pending = true; advertisedWant = want
        // The UUID is logged only by its fixed prefix and slot: the rest is the token.
        log("advertising slot \(slot)" + (want ? " (asking the phone to connect)" : ""))
    }

    private func setState(_ s: String) {
        let changed: Bool = lock.withLock { let c = _state != s; _state = s; return c }
        guard changed else { return }
        let cb = onState
        DispatchQueue.main.async { cb?(s) }
    }

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        let name: String
        switch peripheral.state {
        case .poweredOn: name = "poweredOn"
        case .unauthorized: name = "unauthorized"
        case .poweredOff: name = "poweredOff"
        case .unsupported: name = "unsupported"
        default: name = "unknown"
        }
        log("Bluetooth \(name)")
        pending = false
        slots = [:]                      // the system drops published services with the radio
        if peer != nil { peer = nil; log("Bluetooth channel: closed (Bluetooth \(name))") }
        if peripheral.state == .poweredOn {
            advertisedSlot = nil; failedSlot = nil
            refresh()
        } else {
            advertisedSlot = nil
            setState(name == "unknown" ? "starting" : name)
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        pending = false
        if let error {
            log("advertising failed: \(error.localizedDescription)")
            failedSlot = advertisedSlot; advertisedSlot = nil      // tried again at the next slot
            setState("failed")
        } else {
            setState("advertising")
        }
    }
    // MARK: - Bluetooth side channel (step 2)

    /// Sends one link message to the phone over Bluetooth: now if it is connected, else as soon as it comes (the
    /// advertisement asks it to). Only for the uses in LINK-PROTOCOL.md ("Bluetooth side channel"); a message over
    /// 4 KB is refused and logged. Call from any thread.
    /// force: send even while the normal link counts as up. The privnet re-ask needs it: 12-11 the phone's Wi-Fi had just
    /// gone off, the Mac's session was dead but not yet timed out, and the "asked again over Bluetooth" was dropped here
    /// in silence while the phone sat connected over Bluetooth waiting.
    func bleSend(_ m: [String: Any], force: Bool = false) {
        let type = m["t"] as? String ?? "?"
        guard let json = try? JSONSerialization.data(withJSONObject: m) else { return }
        queue.async {
            guard self.secret != nil else { return }
            if self.linkUp && !force { if type.hasPrefix("privnet") { self.log("Bluetooth channel: \(type) not sent (the link counts as up)") }; return }
            if json.count > BleWire.maxMessage { self.log("Bluetooth channel: refused \(type), \(json.count) bytes (max \(BleWire.maxMessage))"); return }
            if let p = self.peer, p.session != nil { self.transmit(json, type: type, to: p); return }
            self.waiting.removeAll { $0.type == type }
            self.waiting.append((type, json))
            if self.waitingSince == nil { self.waitingSince = Date() }
            self.log("Bluetooth channel: \(type) waits for the phone")
            self.refresh()
        }
    }

    /// The normal link is up (the phone closes Bluetooth itself) or down again.
    func setLinkUp(_ up: Bool) {
        queue.async {
            guard up != self.linkUp else { return }
            self.linkUp = up
            if up { if !self.waiting.isEmpty { self.log("Bluetooth channel: link is back; \(self.waiting.count) waiting message(s) dropped") }
                    self.waiting = []; self.waitingSince = nil; self.refresh() }
        }
    }

    private func expireWaiting() {
        guard let since = waitingSince, Date().timeIntervalSince(since) > 120 else { return }
        if !waiting.isEmpty { log("Bluetooth channel: the phone did not come in 2 min; dropped " + waiting.map(\.type).joined(separator: ", ")) }
        waiting = []; waitingSince = nil
    }

    /// Publishes this slot's service and keeps the previous one (a phone connected through it stays up); older go.
    private func publish(slot: Int64) {
        guard let manager, let secret else { return }
        for s in slots.keys where s < slot - 1 || s > slot + 1 {
            if peer?.slot == s { continue }
            manager.remove(slots[s]!.service); slots[s] = nil
        }
        guard slots[slot] == nil else { return }
        let u = BleWire.uuids(secret: secret, slot: slot)
        let w = CBMutableCharacteristic(type: CBUUID(data: u.write), properties: [.write], value: nil, permissions: [.writeable])
        let n = CBMutableCharacteristic(type: CBUUID(data: u.notify), properties: [.notify], value: nil, permissions: [.readable])
        let s = CBMutableService(type: CBUUID(data: u.service), primary: true)
        s.characteristics = [w, n]
        manager.add(s)
        slots[slot] = Slot(service: s, write: w, notify: n)
    }

    private func dropChannel() {
        if let manager { for s in slots.values { manager.remove(s.service) } }
        slots = [:]
        if peer != nil { peer = nil; log("Bluetooth channel: closed") }
    }

    private func slotOf(_ c: CBCharacteristic) -> (Int64, Slot)? {
        slots.first { $0.value.write === c || $0.value.notify === c }.map { ($0.key, $0.value) }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error { log("Bluetooth channel: service not published: \(error.localizedDescription)") }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard let (slot, s) = slotOf(characteristic) else { return }
        if peer?.central.identifier != central.identifier { peer = Peer(central: central, notify: s.notify, slot: slot) }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        guard peer?.central.identifier == central.identifier else { return }
        peer = nil
        log("Bluetooth channel: phone disconnected")
        refresh()
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        guard let first = requests.first else { return }
        guard requests.allSatisfy({ slotOf($0.characteristic) != nil }) else { peripheral.respond(to: first, withResult: .requestNotSupported); return }
        peripheral.respond(to: first, withResult: .success)
        for r in requests { if let v = r.value { packet(v, from: r.central, on: r.characteristic) } }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) { if let p = peer { pump(p) } }

    private func packet(_ v: Data, from central: CBCentral, on c: CBCharacteristic) {
        guard let secret, let (slot, s) = slotOf(c) else { return }
        if let phoneSalt = BleWire.parseHello(v) {
            let p = peer?.central.identifier == central.identifier ? peer! : Peer(central: central, notify: s.notify, slot: slot)
            peer = p
            var macSalt = Data(count: BleWire.saltBytes)
            _ = macSalt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, BleWire.saltBytes, $0.baseAddress!) }
            p.session = BleSession(lt: secret, phoneSalt: phoneSalt, macSalt: macSalt, isMac: true)
            p.rx = BleReassembler(); p.out = [BleWire.hello(salt: macSalt)]
            log("Bluetooth channel: phone connected (slot \(slot == MacBeaconToken.slot() ? "now" : "before"), \(central.maximumUpdateValueLength)-byte packets)")
            pump(p)
            let w = waiting; waiting = []; waitingSince = nil
            for m in w { transmit(m.json, type: m.type, to: p) }
            refresh()                                   // back to the plain token
            return
        }
        guard let p = peer, p.central.identifier == central.identifier, p.session != nil else { return }
        switch p.rx.feed(v) {
        case .none: return
        case .refused(let why): log("Bluetooth channel: refused a message from the phone: \(why)")
        case .message(let sealed):
            guard let json = try? p.session!.open(sealed),
                  let m = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else {
                // A replay, a gap or the wrong key: this connection is no longer trusted. The phone says hello again.
                p.session = nil
                log("Bluetooth channel: a frame failed to open (replay, gap or wrong key); channel closed")
                return
            }
            let type = m["t"] as? String ?? "?"
            guard ["clip", "clip_ok", "notif", "ring_state", "privnet_state", "privnet_ready", "privnet_fail", "privnet_stopped"].contains(type) else { log("Bluetooth channel: ignored \(type) from the phone"); return }
            log("Bluetooth channel: in \(type)")
            let cb = onMessage
            DispatchQueue.main.async { cb?(m) }
        }
    }

    private func transmit(_ json: Data, type: String, to p: Peer) {
        guard p.session != nil, let sealed = p.session!.seal(json) else { return }
        p.out += BleWire.packets(sealed, size: p.central.maximumUpdateValueLength)
        log("Bluetooth channel: out \(type)")
        pump(p)
    }

    private func pump(_ p: Peer) {
        guard let manager else { return }
        while let d = p.out.first {
            guard manager.updateValue(d, for: p.notify, onSubscribedCentrals: [p.central]) else { return }   // resumes on isReady
            p.out.removeFirst()
        }
    }
}
