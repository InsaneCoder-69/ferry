import Foundation
import CoreMedia
import VideoToolbox

/// 12-13 (owner: "let Ferry choose the best, fastest encoder itself"): Phone Screen arrives as H.264 or, from a phone with
/// a hardware HEVC encoder, H.265 (better picture per bit on a ~1-2 Mbit/s mobile uplink). Both are Annex B; only the NAL
/// header differs. The pure parts live here (not in FerryLink's H264Feed) so ferry-harness checks them.
public enum VideoCodec: String, Sendable {
    case avc, hevc

    /// What this Mac can decode in hardware, best first, for mirror_start's "codecs". AVC always (every Mac decodes it).
    public static func macDecodes() -> [String] {
        VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? ["hevc", "avc"] : ["avc"]
    }

    /// NAL unit type: H.264 is the low 5 bits of the first byte, H.265 the 6 bits after the forbidden bit.
    public func type(_ nal: Data) -> Int {
        let b0 = Int(nal.first ?? 0)
        return self == .avc ? b0 & 0x1F : (b0 >> 1) & 0x3F
    }
    /// Stream header units: SPS/PPS (7, 8) for H.264; VPS/SPS/PPS (32, 33, 34) for H.265.
    public func isParameterSet(_ t: Int) -> Bool { self == .avc ? (t == 7 || t == 8) : (32...34).contains(t) }
    /// Units left out of a sample: the parameter sets (they live in the format) and access unit delimiters (9; 35).
    public func isDropped(_ t: Int) -> Bool { isParameterSet(t) || t == (self == .avc ? 9 : 35) }
    /// A frame that starts a picture with no earlier one: IDR (5) for H.264; IRAP (16–21: BLA, IDR, CRA) for H.265.
    public func isKeyframe(_ t: Int) -> Bool { self == .avc ? t == 5 : (16...21).contains(t) }
    /// The SPS type, the unit an in-band header is recognised by.
    public var spsType: Int { self == .avc ? 7 : 33 }
}

public enum VideoNal {
    /// Annex B → NAL units (start codes and the zero of a following 4-byte start code removed).
    public static func split(_ d: Data) -> [Data] {
        var out: [Data] = []
        let b = [UInt8](d)
        var i = 0, start = -1
        while i + 2 < b.count {
            if b[i] == 0, b[i + 1] == 0, b[i + 2] == 1 {
                if start >= 0 { out.append(trim(b, start, i)) }
                i += 3; start = i
            } else { i += 1 }
        }
        if start >= 0, start < b.count { out.append(trim(b, start, b.count)) }
        return out.filter { !$0.isEmpty }
    }

    private static func trim(_ b: [UInt8], _ s: Int, _ e: Int) -> Data {
        var e = e
        while e > s, b[e - 1] == 0 { e -= 1 }      // the zero of a following 4-byte start code
        return Data(b[s..<e])
    }

    /// The codec a stream header (the phone's flags-1 frame) is in, from its parameter sets, or nil if it is neither.
    /// Unambiguous on a header: an H.265 NAL header's first byte is always even (its low bit is the top bit of the
    /// layer id, 0), so H.264's SPS 0x67/0x27 (odd, & 0x1F == 7) can't be H.265, and H.265's VPS/SPS/PPS 0x40/0x42/0x44
    /// read as H.264 types 0/2/4, never 7. Per frame it would be ambiguous (H.265 IDR 0x28 & 0x1F is 8, H.264's PPS),
    /// so the codec is taken from the header once and kept.
    public static func codec(ofHeader units: [Data]) -> VideoCodec? {
        let avc = Set(units.map { VideoCodec.avc.type($0) }), hevc = Set(units.map { VideoCodec.hevc.type($0) })
        if avc.contains(7), avc.contains(8) { return .avc }
        if hevc.contains(32), hevc.contains(33), hevc.contains(34) { return .hevc }
        return nil
    }

    /// The format description for a header's parameter sets (4-byte lengths, as `sample` writes them).
    public static func format(_ codec: VideoCodec, units: [Data]) -> (CMVideoFormatDescription?, OSStatus) {
        let sets: [Data]
        switch codec {
        case .avc:
            guard let sps = units.first(where: { codec.type($0) == 7 }), let pps = units.first(where: { codec.type($0) == 8 }) else { return (nil, -1) }
            sets = [sps, pps]
        case .hevc:
            guard let vps = units.first(where: { codec.type($0) == 32 }), let sps = units.first(where: { codec.type($0) == 33 }),
                  let pps = units.first(where: { codec.type($0) == 34 }) else { return (nil, -1) }
            sets = [vps, sps, pps]
        }
        // Copies held for the call: the pointers must stay valid together.
        let bufs = sets.map { d -> UnsafeMutablePointer<UInt8> in
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: d.count); d.copyBytes(to: p, count: d.count); return p
        }
        defer { bufs.forEach { $0.deallocate() } }
        let ptrs = bufs.map { UnsafePointer($0) }, sizes = sets.map(\.count)
        var fmt: CMFormatDescription?
        let st: OSStatus = codec == .avc
            ? CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            : CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: sets.count, parameterSetPointers: ptrs,
                parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)
        return (st == noErr ? fmt : nil, st)
    }

    /// A frame's units as 4-byte length-prefixed data (what a CMSampleBuffer carries), headers and AUDs left out.
    public static func lengthPrefixed(_ codec: VideoCodec, units: [Data]) -> Data {
        var out = Data()
        for n in units where !codec.isDropped(codec.type(n)) {
            var len = UInt32(n.count).bigEndian
            out.append(Data(bytes: &len, count: 4)); out.append(n)
        }
        return out
    }
}
