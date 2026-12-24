import Foundation
import AVFoundation
import CoreAudio
import LinkCore

/// Lazy, bounded-memory Audio Bridge output on Mac (phone audio sink -> Mac speakers, plus loopback detection for
/// routing Wireless Phone Mic into Zoom/Meet/Teams via BlackHole or a virtual audio driver at $0).
/// Allocates zero AVAudioEngine buffers until started; explicitly stops and releases on disconnect/close.
public final class AudioBridgeMac {
    public private(set) var running = false
    public var volume: Float = 1.0 { didSet { player?.volume = max(0, min(1, volume)) } }
    public var muted: Bool = false { didSet { player?.volume = muted ? 0 : max(0, min(1, volume)) } }

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var decoderState = AudioBridgeProto.State()
    private var jitter = AudioBridgeProto.JitterBuffer(sampleRate: 16000, maxMs: 60)
    private let lock = NSLock()

    public init() {}

    /// Detects whether a $0 virtual loopback audio driver (e.g. BlackHole, Loopback, VB-Cable) is installed.
    /// Routing the phone mic system-wide into Zoom/Meet without a paid Apple AudioServerPlugIn uses one of these.
    public static func detectLoopbackDevice() -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr,
              size > 0 else { return nil }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else { return nil }
        let needles = ["blackhole", "loopback", "vb-cable", "soundflower"]
        for id in ids {
            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfName: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            let ok = withUnsafeMutablePointer(to: &cfName) {
                AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, $0)
            }
            if ok == noErr {
                let s = cfName as String
                let lower = s.lowercased()
                if needles.contains(where: { lower.contains($0) }) { return s }
            }
        }
        return nil
    }

    public func start(sampleRate: Double = 16000) {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        let sr = (sampleRate == 16000 || sampleRate == 24000 || sampleRate == 48000) ? sampleRate : 16000
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false)
        guard let fmt else { return }
        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        do {
            try eng.start()
            node.volume = muted ? 0 : max(0, min(1, volume))
            node.play()
            engine = eng
            player = node
            format = fmt
            jitter = AudioBridgeProto.JitterBuffer(sampleRate: Int(sr), maxMs: 60)
            decoderState = AudioBridgeProto.State()
            running = true
            linkLog("audio: Mac speaker sink started at \(Int(sr)) Hz")
        } catch {
            linkLog("audio: Mac speaker sink failed (\(error.localizedDescription))")
        }
    }

    public func receivePacket(_ packetBytes: Data) {
        guard let pkt = AudioBridgeProto.Packet.decode(packetBytes) else { return }
        lock.lock()
        guard running, let player, let fmt = format else { lock.unlock(); return }
        var st = AudioBridgeProto.State(predictor: Int32(pkt.predictor), index: Int(pkt.stepIndex))
        let samples = AudioBridgeProto.decodeAdpcm(pkt.payload, sampleCount: pkt.payload.count * 2, state: &st)
        jitter.push(samples)
        let out = jitter.pop(count: samples.count)
        lock.unlock()
        guard !out.isEmpty, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(out.count)),
              let ch = buf.floatChannelData?[0] else { return }
        buf.frameLength = AVAudioFrameCount(out.count)
        for i in 0..<out.count { ch[i] = Float(out[i]) / 32768.0 }
        player.scheduleBuffer(buf, completionHandler: nil)
    }

    public func stop() {
        lock.lock()
        let eng = engine, node = player
        engine = nil; player = nil; format = nil
        running = false
        jitter.clear()
        lock.unlock()
        node?.stop()
        eng?.stop()
        linkLog("audio: Mac speaker sink stopped")
    }
}
