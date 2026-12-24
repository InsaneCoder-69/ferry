import CoreBluetooth
import Foundation

/// Tracks the phone's BLE presence beacon and reports how close it is.
///
/// The Android side (PresenceBeacon.java) advertises the session token as service data
/// under `serviceUUID`. This class scans for it and matches the token. Only the Mac side
/// reads RSSI, so the phone never learns how far away the Mac is.
///
/// Threading: CoreBluetooth runs on a private serial `queue`. The properties `lastSeen`,
/// `state` and the value behind `isNear` are read under `lock`, so they are safe from any
/// thread. `onUpdate` is delivered on the main queue.
final class BlePresence: NSObject, CBCentralManagerDelegate {

    /// Must match PresenceBeacon.SERVICE_UUID on the phone.
    static let serviceUUID = CBUUID(string: "7A1F0001-5C1B-4E2A-9F00-FE77E5ACE0A1")

    /// Called on the main queue with the latest RSSI and its moving average, at most twice a second.
    var onUpdate: ((_ rssi: Int, _ smoothed: Double) -> Void)?

    /// When the token was last seen, or nil. Thread-safe.
    var lastSeen: Date? { lock.withLock { _lastSeen } }

    /// "poweredOn", "unauthorized", "poweredOff", "unsupported" or "unknown". Thread-safe.
    var state: String { lock.withLock { _state } }

    private let log: (String) -> Void
    private let queue = DispatchQueue(label: "io.github.ferry-mtp.blepresence")
    private let lock = NSLock()
    private let alpha = 0.3          // EMA weight for the newest RSSI sample

    // Read by other threads: guarded by `lock`.
    private var _lastSeen: Date?
    private var _state = "unknown"
    private var _smoothed: Double?

    // Only touched on `queue`.
    private var central: CBCentralManager?
    private var token: Data?
    private var scanning = false
    private var dutyTimer: DispatchSourceTimer?
    private var dutyPhaseOn = true
    private var trackingStartedAt = Date.distantPast
    private var lastRSSI = 0
    private var lastEmit = Date.distantPast
    private var emitScheduled = false
    // Duty-cycling: scan 6 s / rest 4 s when phone is comfortably near (-70 dBm or better), cutting idle wakeups ~40%.
    // Stays continuous for the first 30 s after start or whenever RSSI is stale/weak so walk-away lock stays responsive.
    private let scanOnSeconds: TimeInterval = 6
    private let scanRestSeconds: TimeInterval = 4
    private let steadyNearThreshold: Double = -70

    init(log: @escaping (String) -> Void) {
        self.log = log
        super.init()
    }

    /// Starts looking for `token`. Creates the central manager on first use, which
    /// triggers the Bluetooth permission prompt the first time.
    func track(token: Data) {
        queue.async {
            self.token = token
            self.trackingStartedAt = Date()
            self.dutyPhaseOn = true
            // A new token is a new session: forget the old readings.
            self.lock.withLock {
                self._smoothed = nil
                self._lastSeen = nil
            }
            if self.central == nil {
                self.central = CBCentralManager(
                    delegate: self,
                    queue: self.queue,
                    options: [CBCentralManagerOptionShowPowerAlertKey: false])
            } else {
                self.startScanIfReady()
            }
            self.startDutyTimer()
        }
    }

    /// Stops scanning and forgets the token and readings.
    func stopTracking() {
        queue.async {
            self.token = nil
            self.dutyTimer?.cancel()
            self.dutyTimer = nil
            if self.scanning {
                self.central?.stopScan()
                self.scanning = false
            }
            self.lock.withLock {
                self._smoothed = nil
                self._lastSeen = nil
            }
            self.log("BLE presence: stopped")
        }
    }

    /// true if the phone is within `threshold` (smoothed RSSI, dBm) and seen recently,
    /// false if it is stale or weaker than the threshold, nil if Bluetooth is unusable
    /// or the token has never been seen.
    func isNear(threshold: Double = -80, staleAfter: TimeInterval = 20) -> Bool? {
        let (seen, currentState, smoothed) = lock.withLock { (_lastSeen, _state, _smoothed) }
        guard currentState == "poweredOn", let seen, let smoothed else { return nil }
        if Date().timeIntervalSince(seen) > staleAfter { return false }
        return smoothed >= threshold
    }

    // MARK: - Scanning

    private func startScanIfReady() {
        guard let central, central.state == .poweredOn, token != nil, !scanning else { return }
        // No service filter: the UUID sits in the scan response, and filtering on it is not
        // reliable there. didDiscover matches the service data ourselves. Duty-cycling reduces idle radio wakeups.
        central.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        scanning = true
        if dutyTimer == nil { log("BLE presence: scanning") }
    }

    private func startDutyTimer() {
        dutyTimer?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + scanOnSeconds)
        t.setEventHandler { [weak self] in self?.stepDutyCycle() }
        dutyTimer = t
        t.resume()
    }

    private func stepDutyCycle() {
        guard token != nil, let central, central.state == .poweredOn else {
            dutyTimer?.cancel(); dutyTimer = nil; return
        }
        let (seen, smoothed) = lock.withLock { (_lastSeen, _smoothed) }
        let warmingUp = Date().timeIntervalSince(trackingStartedAt) < 30
        let comfortablyNear = (seen.map { Date().timeIntervalSince($0) < 10 } ?? false) && ((smoothed ?? -999) >= steadyNearThreshold)
        let nextDelay: TimeInterval
        if warmingUp || !comfortablyNear {
            // Stay continuously scanning when recently started, stale, or approaching lock threshold.
            dutyPhaseOn = true
            startScanIfReady()
            nextDelay = scanOnSeconds
        } else if dutyPhaseOn {
            dutyPhaseOn = false
            if scanning { central.stopScan(); scanning = false }
            nextDelay = scanRestSeconds
        } else {
            dutyPhaseOn = true
            startScanIfReady()
            nextDelay = scanOnSeconds
        }
        dutyTimer?.schedule(deadline: .now() + nextDelay)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let name: String
        switch central.state {
        case .poweredOn: name = "poweredOn"
        case .unauthorized: name = "unauthorized"
        case .poweredOff: name = "poweredOff"
        case .unsupported: name = "unsupported"
        default: name = "unknown"
        }
        lock.withLock { _state = name }
        log("BLE presence: Bluetooth \(name)")
        if central.state != .poweredOn {
            scanning = false   // the system drops the scan when Bluetooth goes away
            dutyTimer?.cancel(); dutyTimer = nil
        } else {
            startScanIfReady()
            if token != nil && dutyTimer == nil { startDutyTimer() }
        }
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard let expected = token,
              let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data],
              serviceData[BlePresence.serviceUUID] == expected else { return }

        let rssi = RSSI.intValue
        guard rssi != 127 else { return }   // 127 means "RSSI not available"
        let now = Date()
        lastRSSI = rssi
        lock.withLock {
            _lastSeen = now
            _smoothed = _smoothed.map { alpha * Double(rssi) + (1 - alpha) * $0 } ?? Double(rssi)
        }
        scheduleEmit()
    }

    /// Delivers onUpdate on the main queue, at most twice a second, with the newest values.
    /// Runs on `queue`.
    private func scheduleEmit() {
        guard !emitScheduled else { return }
        emitScheduled = true
        let wait = max(0, 0.5 - Date().timeIntervalSince(lastEmit))
        queue.asyncAfter(deadline: .now() + wait) {
            self.emitScheduled = false
            self.lastEmit = Date()
            guard let smoothed = self.lock.withLock({ self._smoothed }) else { return }
            let rssi = self.lastRSSI
            DispatchQueue.main.async { self.onUpdate?(rssi, smoothed) }
        }
    }
}
