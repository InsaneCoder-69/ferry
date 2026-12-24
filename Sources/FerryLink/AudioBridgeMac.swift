import Foundation
import AVFoundation
import CoreAudio
import LinkCore

/// Lazy, bounded-memory Audio Bridge output on Mac (phone audio sink -> Mac speakers, plus loopback detection for
/// routing Wireless Phone Mic into Zoom/Meet/Teams via BlackHole or a virtual audio driver at $0).
/// Supports both crystal-clear 48 kHz PCM16 (`codec=2`, USB/Wi-Fi) and 16 kHz IMA-ADPCM (`codec=1`, relay/direct).
/// Allocates zero AVAudioEngine buffers until started; explicitly stops and releases on disconnect/close.
public final class AudioBridgeMac {
    public private(set) var running = false
    public private(set) var activeSampleRate: Double = 48000
    public private(set) var activeMode: String = "playback"
    public private(set) var activeCodec: UInt8 = AudioBridgeProto.codecPcm16Mono
    public private(set) var level: Float = 0
    public var onLevel: ((Float) -> Void)?
    private var lastLevelPush: CFAbsoluteTime = 0

    public var volume: Float = 1.0 {
        didSet {
            lock.lock(); let p = player; let m = muted; let v = max(0, min(1, volume)); lock.unlock()
            p?.volume = m ? 0 : v
        }
    }
    public var muted: Bool = false {
        didSet {
            lock.lock(); let p = player; let m = muted; let v = max(0, min(1, volume)); lock.unlock()
            p?.volume = m ? 0 : v
        }
    }

    /// Strict cap on in-flight AVAudioPCMBuffer instances (~80 ms at 20 ms/packet) so clock drift or paused output
    /// can never cause unbounded RAM growth (at 48 kHz float32, 4 × 960 samples ≈ 15 KB).
    public static let maxPendingBuffers = 4
    public static let blackHoleURL = URL(string: "https://github.com/ExistentialAudio/BlackHole")!

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var pendingBuffers = 0
    public private(set) var droppedBuffers = 0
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

    public func start(sampleRate: Double = 48000, mode: String = "playback", codec: UInt8 = AudioBridgeProto.codecPcm16Mono) {
        lock.lock()
        let sr = (sampleRate == 16000 || sampleRate == 24000 || sampleRate == 48000) ? sampleRate : 48000
        if running && activeSampleRate == sr {
            activeMode = mode
            activeCodec = codec
            lock.unlock()
            return
        }
        let oldEng = engine, oldNode = player
        engine = nil; player = nil; format = nil; pendingBuffers = 0; running = false
        lock.unlock()
        oldNode?.stop(); oldEng?.stop()

        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false) else { return }
        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: fmt)
        do {
            try eng.start()
            node.volume = muted ? 0 : max(0, min(1, volume))
            node.play()
            lock.lock()
            engine = eng
            player = node
            format = fmt
            activeSampleRate = sr
            activeMode = mode
            activeCodec = codec
            pendingBuffers = 0
            droppedBuffers = 0
            level = 0
            running = true
            lock.unlock()
            linkLog("audio: Mac speaker sink started at \(Int(sr)) Hz (codec=\(codec), mode=\(mode))")
        } catch {
            linkLog("audio: Mac speaker sink failed (\(error.localizedDescription))")
        }
    }

    public func receivePacket(_ packetBytes: Data) {
        guard let pkt = AudioBridgeProto.Packet.decode(packetBytes) else { return }
        let pktSr = Double(pkt.sampleRate)
        if running && (pktSr == 16000 || pktSr == 24000 || pktSr == 48000) && pktSr != activeSampleRate {
            start(sampleRate: pktSr, mode: activeMode, codec: pkt.codec)
        }
        lock.lock()
        guard running, let player, let fmt = format else { lock.unlock(); return }
        if pendingBuffers >= Self.maxPendingBuffers {
            droppedBuffers += 1
            lock.unlock()
            return
        }
        pendingBuffers += 1
        let levelCb = onLevel
        let prevLevel = level
        let now = CFAbsoluteTimeGetCurrent()
        let shouldPushLevel = (now - lastLevelPush) >= 0.065
        if shouldPushLevel { lastLevelPush = now }
        lock.unlock()

        let out: [Int16]
        if pkt.codec == AudioBridgeProto.codecPcm16Mono {
            out = AudioBridgeProto.decodePcm16(pkt.payload)
        } else {
            var st = AudioBridgeProto.State(predictor: Int32(pkt.predictor), index: Int(pkt.stepIndex))
            out = AudioBridgeProto.decodeAdpcm(pkt.payload, sampleCount: pkt.payload.count * 2, state: &st)
        }
        guard !out.isEmpty, let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(out.count)),
              let ch = buf.floatChannelData?[0] else {
            lock.lock(); pendingBuffers = max(0, pendingBuffers - 1); lock.unlock()
            return
        }
        buf.frameLength = AVAudioFrameCount(out.count)
        for i in 0..<out.count { ch[i] = Float(out[i]) / 32768.0 }

        let rms = AudioBridgeProto.rmsLevel(out)
        let smooth = max(rms, prevLevel * 0.72)
        lock.lock(); level = smooth; activeCodec = pkt.codec; lock.unlock()
        if shouldPushLevel, let levelCb {
            DispatchQueue.main.async { levelCb(smooth) }
        }

        player.scheduleBuffer(buf) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.pendingBuffers = max(0, self.pendingBuffers - 1)
            self.lock.unlock()
        }
    }

    public func stop() {
        lock.lock()
        let eng = engine, node = player
        engine = nil; player = nil; format = nil
        pendingBuffers = 0
        level = 0
        running = false
        let levelCb = onLevel
        lock.unlock()
        node?.stop()
        eng?.stop()
        if let levelCb { DispatchQueue.main.async { levelCb(0) } }
        linkLog("audio: Mac speaker sink stopped")
    }
}
