import Foundation

/// Compact zero-dependency Audio Bridge wire protocol:
/// - `codecImaAdpcm (1)`: 4-bit IMA-ADPCM (4:1 compression vs PCM16) for slow relay/direct links (`16 kHz` = `8 KB/s`).
/// - `codecPcm16Mono (2)`: uncompressed signed 16-bit LE mono PCM (`48 kHz` = `96 KB/s`) for crystal-clear USB/Wi-Fi.
/// Matches `android/src/io/github/ferry_mtp/ferry/AudioBridge.java` bit-for-bit (shared test vectors).
public enum AudioBridgeProto {
    public static let version: UInt8 = 1
    public static let dirPhoneToMac: UInt8 = 1
    public static let dirMacToPhone: UInt8 = 2
    public static let codecImaAdpcm: UInt8 = 1
    public static let codecPcm16Mono: UInt8 = 2
    public static let headerBytes = 12

    // Standard IMA-ADPCM step table (89 entries) and index adjustment table (16 entries).
    static let stepTable: [Int32] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31,
        34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143,
        157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658,
        724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024,
        3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899,
        15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767
    ]
    static let indexTable: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8]

    public struct State: Equatable, Sendable {
        public var predictor: Int32
        public var index: Int
        public init(predictor: Int32 = 0, index: Int = 0) {
            self.predictor = max(-32768, min(32767, predictor))
            self.index = max(0, min(88, index))
        }
    }

    public struct Packet: Equatable, Sendable {
        public let direction: UInt8
        public let codec: UInt8
        public let sampleRate: UInt16
        public let seq: UInt16
        public let predictor: Int16
        public let stepIndex: UInt8
        public let payload: Data

        public init(direction: UInt8, codec: UInt8 = AudioBridgeProto.codecImaAdpcm, sampleRate: UInt16, seq: UInt16,
                    predictor: Int16, stepIndex: UInt8, payload: Data) {
            self.direction = direction
            self.codec = codec
            self.sampleRate = sampleRate
            self.seq = seq
            self.predictor = predictor
            self.stepIndex = stepIndex
            self.payload = payload
        }

        public func encode() -> Data {
            var d = Data(capacity: AudioBridgeProto.headerBytes + payload.count)
            d.append(AudioBridgeProto.version)
            d.append(direction)
            d.append(codec)
            d.append(stepIndex)
            d.append(UInt8(sampleRate >> 8)); d.append(UInt8(sampleRate & 0xFF))
            d.append(UInt8(seq >> 8)); d.append(UInt8(seq & 0xFF))
            let p = UInt16(bitPattern: predictor)
            d.append(UInt8(p >> 8)); d.append(UInt8(p & 0xFF))
            let len = UInt16(min(payload.count, 0xFFFF))
            d.append(UInt8(len >> 8)); d.append(UInt8(len & 0xFF))
            d.append(payload)
            return d
        }

        public static func decode(_ data: Data) -> Packet? {
            guard data.count >= AudioBridgeProto.headerBytes else { return nil }
            let b = [UInt8](data)
            let codec = b[2]
            guard b[0] == AudioBridgeProto.version,
                  (codec == AudioBridgeProto.codecImaAdpcm || codec == AudioBridgeProto.codecPcm16Mono),
                  (codec == AudioBridgeProto.codecPcm16Mono || b[3] <= 88) else { return nil }
            let sr = UInt16(b[4]) << 8 | UInt16(b[5])
            let seq = UInt16(b[6]) << 8 | UInt16(b[7])
            let pred = Int16(bitPattern: UInt16(b[8]) << 8 | UInt16(b[9]))
            let len = Int(UInt16(b[10]) << 8 | UInt16(b[11]))
            guard AudioBridgeProto.headerBytes + len == b.count else { return nil }
            if codec == AudioBridgeProto.codecPcm16Mono && (len % 2 != 0) { return nil }
            return Packet(direction: b[1], codec: codec, sampleRate: sr, seq: seq, predictor: pred, stepIndex: b[3],
                          payload: Data(b[AudioBridgeProto.headerBytes..<b.count]))
        }
    }

    /// Encodes mono 16-bit PCM samples as little-endian bytes (`codecPcm16Mono`).
    public static func encodePcm16(_ samples: [Int16]) -> Data {
        var out = Data(capacity: samples.count * 2)
        for s in samples {
            let u = UInt16(bitPattern: s)
            out.append(UInt8(u & 0xFF))
            out.append(UInt8(u >> 8))
        }
        return out
    }

    /// Decodes little-endian `codecPcm16Mono` bytes back into mono 16-bit PCM samples.
    public static func decodePcm16(_ data: Data) -> [Int16] {
        let count = data.count / 2
        guard count > 0 else { return [] }
        let b = [UInt8](data)
        var out: [Int16] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let u = UInt16(b[i * 2]) | (UInt16(b[i * 2 + 1]) << 8)
            out.append(Int16(bitPattern: u))
        }
        return out
    }

    /// Computes normalized RMS amplitude (`0.0...1.0`) for UI level meters.
    public static func rmsLevel(_ samples: [Int16]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var sumSq: Double = 0
        for s in samples {
            let f = Double(s) / 32768.0
            sumSq += f * f
        }
        let rms = sqrt(sumSq / Double(samples.count))
        return Float(min(1.0, max(0.0, rms * 2.2)))
    }

    /// Auto-selects crystal-clear 48 kHz PCM16 on fast local transports (USB / Wi-Fi) and 16 kHz IMA-ADPCM elsewhere.
    public static func preferredFormat(transportKind: String) -> (codec: UInt8, sampleRate: Int) {
        if transportKind == "usb" || transportKind == "wifi" {
            return (codecPcm16Mono, 48000)
        }
        return (codecImaAdpcm, 16000)
    }

    /// Encodes mono 16-bit PCM samples into 4-bit IMA-ADPCM nibbles (low nibble first).
    public static func encodeAdpcm(_ samples: [Int16], state: inout State) -> Data {
        var out = Data(capacity: (samples.count + 1) / 2)
        var byte: UInt8 = 0
        var low = true
        for s in samples {
            let nibble = encodeSample(Int32(s), state: &state)
            if low {
                byte = nibble & 0x0F
                low = false
            } else {
                byte |= (nibble & 0x0F) << 4
                out.append(byte)
                low = true
            }
        }
        if !low { out.append(byte) }
        return out
    }

    /// Decodes 4-bit IMA-ADPCM bytes back into mono 16-bit PCM samples.
    public static func decodeAdpcm(_ data: Data, sampleCount: Int, state: inout State) -> [Int16] {
        var out: [Int16] = []
        out.reserveCapacity(sampleCount)
        for byte in data {
            if out.count >= sampleCount { break }
            out.append(decodeSample(byte & 0x0F, state: &state))
            if out.count >= sampleCount { break }
            out.append(decodeSample((byte >> 4) & 0x0F, state: &state))
        }
        return out
    }

    private static func encodeSample(_ sample: Int32, state: inout State) -> UInt8 {
        let step = stepTable[state.index]
        var diff = sample - state.predictor
        var code: UInt8 = 0
        if diff < 0 { code = 8; diff = -diff }
        var vpdiff = step >> 3
        if diff >= step { code |= 4; diff -= step; vpdiff += step }
        if diff >= (step >> 1) { code |= 2; diff -= (step >> 1); vpdiff += (step >> 1) }
        if diff >= (step >> 2) { code |= 1; vpdiff += (step >> 2) }
        if (code & 8) != 0 { state.predictor -= vpdiff } else { state.predictor += vpdiff }
        state.predictor = max(-32768, min(32767, state.predictor))
        state.index = max(0, min(88, state.index + indexTable[Int(code)]))
        return code
    }

    private static func decodeSample(_ code: UInt8, state: inout State) -> Int16 {
        let step = stepTable[state.index]
        var vpdiff = step >> 3
        if (code & 4) != 0 { vpdiff += step }
        if (code & 2) != 0 { vpdiff += step >> 1 }
        if (code & 1) != 0 { vpdiff += step >> 2 }
        if (code & 8) != 0 { state.predictor -= vpdiff } else { state.predictor += vpdiff }
        state.predictor = max(-32768, min(32767, state.predictor))
        state.index = max(0, min(88, state.index + indexTable[Int(code & 0x0F)]))
        return Int16(state.predictor)
    }

    /// Bounded 20–60 ms jitter ring buffer for audio frames (strict byte cap, drops oldest on overflow).
    public struct JitterBuffer: Sendable {
        public let maxBytes: Int
        private var buf: [Int16] = []
        private var head = 0
        public private(set) var droppedSamples = 0

        public init(sampleRate: Int = 16000, maxMs: Int = 60) {
            let maxSamples = max(160, (sampleRate * max(20, min(maxMs, 60))) / 1000)
            self.maxBytes = maxSamples * 2
        }

        public var availableSamples: Int { buf.count - head }
        public var byteCount: Int { availableSamples * 2 }

        public mutating func push(_ samples: [Int16]) {
            let cap = maxBytes / 2
            if availableSamples + samples.count > cap {
                let drop = min(availableSamples, (availableSamples + samples.count) - cap)
                head += drop
                droppedSamples += drop
            }
            if head > 0 && (head >= cap / 2 || head == buf.count) {
                buf.removeFirst(head)
                head = 0
            }
            buf.append(contentsOf: samples)
            if buf.count > cap {
                let extra = buf.count - cap
                buf.removeFirst(extra)
                head = max(0, head - extra)
                droppedSamples += extra
            }
        }

        public mutating func pop(count: Int) -> [Int16] {
            let n = min(count, availableSamples)
            guard n > 0 else { return [] }
            let out = Array(buf[head..<(head + n)])
            head += n
            if head == buf.count {
                buf.removeAll(keepingCapacity: true)
                head = 0
            }
            return out
        }

        public mutating func clear() {
            buf.removeAll(keepingCapacity: false)
            head = 0
        }
    }

    /// Shared test vector input for Swift & Java parity check.
    public static let vectorSamples: [Int16] = [0, 1200, 3400, 5200, 4100, 1000, -1500, -4200, -6000, -2100, 0, 800]
}
