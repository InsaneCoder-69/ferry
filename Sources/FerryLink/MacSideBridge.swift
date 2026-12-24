import AppKit
import IOKit.ps
import LinkCore

/// The phone's side of two-device features (MacSide.swift in LinkCore has the rules and the tests):
/// - "mac_ring": this Mac plays a sound until Stop, the phone's Stop, or 30 s, with a small window that says why;
/// - "mac_media": the phone presses this Mac's play/pause, next or previous media key;
/// - "mac_battery": this Mac's battery, sent to the phone (Macs without a battery send nothing).
/// Not compiled or run in this change's sandbox: needs a real Mac (REAL-DEVICE-TESTS.md section 13).
final class MacSideBridge: NSObject {
    /// Sends to the phone (LinkController.sendOrBle).
    var send: (([String: Any]) -> Void)?
    /// True while Ferry shows the phone's own player in Now Playing (a media key would go back to the phone).
    var phoneHoldsNowPlaying: () -> Bool = { false }
    var echo = MacSide.EchoGuard()

    private var sound: NSSound?
    private var panel: NSPanel?
    private var ringStop: DispatchWorkItem?
    private var throttle = MacSide.BatteryThrottle()
    private var powerSource: CFRunLoopSource?

    // MARK: ring

    func ring() {
        stopRing(tell: false)
        let s = NSSound(named: NSSound.Name("Sosumi")) ?? NSSound(named: NSSound.Name("Glass"))
        s?.loops = true
        s?.volume = 1
        let played = s?.play() ?? false
        sound = s
        showPanel()
        let w = DispatchWorkItem { [weak self] in self?.stopRing(tell: true) }
        ringStop = w
        DispatchQueue.main.asyncAfter(deadline: .now() + MacSide.ringSeconds, execute: w)
        send?(["t": "mac_ring_state", "on": played, "failed": !played])
    }

    func stopRing(tell: Bool = true) {
        let was = sound != nil || panel != nil
        ringStop?.cancel(); ringStop = nil
        sound?.stop(); sound = nil
        panel?.orderOut(nil); panel = nil
        if was && tell { send?(["t": "mac_ring_state", "on": false]) }
    }

    private func showPanel() {
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 110),
                        styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        p.title = "Ferry"
        p.level = .floating
        p.isFloatingPanel = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let label = NSTextField(labelWithString: "Your phone is ringing this Mac")
        label.font = .systemFont(ofSize: 15, weight: .medium)
        label.frame = NSRect(x: 20, y: 60, width: 280, height: 22)
        let stop = NSButton(title: "Stop", target: self, action: #selector(stopPressed))
        stop.bezelStyle = .rounded
        stop.keyEquivalent = "\r"
        stop.frame = NSRect(x: 200, y: 16, width: 100, height: 32)
        p.contentView?.addSubview(label)
        p.contentView?.addSubview(stop)
        p.center()
        p.orderFrontRegardless()
        panel = p
    }

    @objc private func stopPressed() { stopRing(tell: true) }

    // MARK: media

    /// Presses the media key, unless Ferry holds Now Playing for the phone's own player (the key would go straight
    /// back to the phone) or Accessibility is off (macOS drops keys posted without it).
    func media(_ cmd: String) {
        guard let key = MacSide.mediaKey(cmd) else {
            send?(["t": "mac_media_result", "cmd": cmd, "ok": false, "why": "unknown"]); return
        }
        if phoneHoldsNowPlaying() {
            send?(["t": "mac_media_result", "cmd": cmd, "ok": false, "why": "nothing_else_playing"]); return
        }
        guard AXIsProcessTrusted() else {
            send?(["t": "mac_media_result", "cmd": cmd, "ok": false, "why": "needs_accessibility"]); return
        }
        echo.pressed(at: ProcessInfo.processInfo.systemUptime)
        postMediaKey(key, down: true)
        postMediaKey(key, down: false)
        send?(["t": "mac_media_result", "cmd": cmd, "ok": true])
    }

    /// Used by opt-in `CallMediaPause` when active CoreAudio output is confirmed; reuses `echo` guard.
    @discardableResult
    func sendMediaPlayPause() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        echo.pressed(at: ProcessInfo.processInfo.systemUptime)
        postMediaKey(16, down: true)
        postMediaKey(16, down: false)
        return true
    }

    /// A system-defined event (subtype 8, aux control buttons), as the keyboard's own media keys send.
    private func postMediaKey(_ key: Int32, down: Bool) {
        let flags = NSEvent.ModifierFlags(rawValue: down ? 0xa00 : 0xb00)
        let data1 = Int((key << 16) | ((down ? 0xa : 0xb) << 8))
        let e = NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                                   windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)
        e?.cgEvent?.post(tap: .cghidEventTap)
    }

    // MARK: battery

    /// The link is up: send the battery now, then on every change macOS reports.
    func linked() {
        throttle.reset()
        sendBattery()
        if powerSource == nil {
            let ctx = Unmanaged.passUnretained(self).toOpaque()
            if let src = IOPSNotificationCreateRunLoopSource({ ctx in
                guard let ctx else { return }
                Unmanaged<MacSideBridge>.fromOpaque(ctx).takeUnretainedValue().sendBattery()
            }, ctx)?.takeRetainedValue() {
                CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
                powerSource = src
            }
        }
    }

    func unlinked() {
        // A ring keeps going: the phone may have moved to Bluetooth to find this Mac; it stops by itself after 30 s.
        if let src = powerSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .defaultMode); powerSource = nil }
    }

    func sendBattery() {
        guard let b = readBattery(), throttle.shouldSend(b, at: ProcessInfo.processInfo.systemUptime) else { return }
        send?(b.message)
    }

    private func readBattery() -> MacSide.Battery? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for ps in list {
            guard let d = IOPSGetPowerSourceDescription(info, ps)?.takeUnretainedValue() as? [String: Any] else { continue }
            let isInternalBattery = (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType
            if let b = MacSide.battery(current: d[kIOPSCurrentCapacityKey] as? Int, max: d[kIOPSMaxCapacityKey] as? Int,
                                       charging: (d[kIOPSIsChargingKey] as? Bool ?? false) || (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue,
                                       isInternal: isInternalBattery) { return b }
        }
        return nil
    }
}
