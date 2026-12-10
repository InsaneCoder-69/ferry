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
            if changed { self.advertisedSlot = nil; self.failedSlot = nil }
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
            if self.manager?.isAdvertising == true { self.manager?.stopAdvertising(); self.log("stopped") }
            self.setState("off")
        }
    }

    // MARK: - On `queue`

    private func refresh() {
        guard let manager, let secret else { return }
        guard manager.state == .poweredOn else { return }
        let slot = MacBeaconToken.slot()
        if slot == advertisedSlot && (manager.isAdvertising || pending) { return }
        if slot == failedSlot { return }
        if advertisedSlot != nil && slot == advertisedSlot { log("advertisement was dropped by the system: restarting") }
        manager.stopAdvertising()
        let uuid = CBUUID(data: MacBeaconToken.bytes(secret: secret, slot: slot))
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [uuid],
                                  CBAdvertisementDataLocalNameKey: Self.localName])
        advertisedSlot = slot; pending = true
        // The UUID is logged only by its fixed prefix and slot: the rest is the token.
        log("advertising slot \(slot)")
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
}
