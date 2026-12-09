import Foundation
import IOBluetooth
import CoreAudio
import LinkCore

/// The Mac as a Bluetooth hands-free unit for the paired phone, so a call's voice can play on the Mac.
/// Nothing here runs at launch: Bluetooth is touched only when a call feature (or a test hook) asks.
/// Logs states only, never numbers or names from the phone's call list.
final class HandsFree: NSObject, IOBluetoothHandsFreeDeviceDelegate {
    private var hf: IOBluetoothHandsFreeDevice?
    var onState: ((String) -> Void)?

    /// Paired devices that offer the phone (audio gateway) side of hands-free.
    func gateways() -> [IOBluetoothDevice] {
        ((IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []).filter { $0.isHandsFreeAudioGateway }
    }

    func list() {
        let all = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        linkLog("hfp: \(all.count) paired; gateways: " + all.map { "\($0.name ?? "?")=\($0.isHandsFreeAudioGateway ? "yes" : "no")\($0.isConnected() ? " (connected)" : "")" }.joined(separator: ", "))
        linkLog("hfp: audio devices: " + Self.audioDevices().joined(separator: " | "))
    }

    func connect() {
        guard let d = gateways().first else { linkLog("hfp: no paired phone offers hands-free"); return }
        hf?.disconnect()
        let h = IOBluetoothHandsFreeDevice(device: d, delegate: self)
        hf = h
        linkLog("hfp: connecting to \(d.name ?? "phone")")
        h?.connect()
    }

    func sco(_ on: Bool) {
        guard let h = hf else { linkLog("hfp: not connected"); return }
        let before = Set(Self.audioDevices())
        if on { h.transferAudioToComputer() } else { h.transferAudioToPhone() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            let after = Set(Self.audioDevices())
            linkLog("hfp: sco=\(h.isSCOConnected()) new audio: \(after.subtracting(before).sorted()) gone: \(before.subtracting(after).sorted())")
        }
    }

    func dial(_ n: String) { hf?.dialNumber(n); linkLog("hfp: dial sent") }
    func hang() { hf?.endCall(); linkLog("hfp: end call sent") }
    func off() { hf?.disconnect(); hf = nil; linkLog("hfp: disconnected") }
    func status() { linkLog("hfp: connected=\(hf?.isConnected ?? false) sco=\(hf?.isSCOConnected() ?? false)") }

    // MARK: delegate (states only)
    func handsFree(_ device: IOBluetoothHandsFree!, connected status: NSNumber!) { linkLog("hfp: connected status=\(status.intValue)"); onState?("connected") }
    func handsFree(_ device: IOBluetoothHandsFree!, disconnected status: NSNumber!) { linkLog("hfp: disconnected status=\(status.intValue)"); onState?("disconnected") }
    func handsFree(_ device: IOBluetoothHandsFree!, scoConnectionOpened status: NSNumber!) { linkLog("hfp: sco opened status=\(status.intValue)"); onState?("sco") }
    func handsFree(_ device: IOBluetoothHandsFree!, scoConnectionClosed status: NSNumber!) { linkLog("hfp: sco closed status=\(status.intValue)") }
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, isServiceAvailable v: NSNumber!) { linkLog("hfp: service=\(v.intValue)") }
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, isCallActive v: NSNumber!) { linkLog("hfp: callActive=\(v.intValue)") }
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, callSetupMode v: NSNumber!) { linkLog("hfp: callSetup=\(v.intValue)") }
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, incomingCallFrom number: String!) { linkLog("hfp: incoming call") }
    func handsFree(_ device: IOBluetoothHandsFreeDevice!, unhandledResultCode code: String!) { linkLog("hfp: unhandled result") }

    static func audioDevices() -> [String] {
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.map { id in
            var a = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var name: Unmanaged<CFString>?; var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            AudioObjectGetPropertyData(id, &a, 0, nil, &s, &name)
            return (name?.takeRetainedValue() as String?) ?? "#\(id)"
        }
    }
}
