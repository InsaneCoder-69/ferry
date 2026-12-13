import Foundation
import CoreMedia
import VideoToolbox
import LinkCore

/// 12-13 Phone Screen in H.265: NAL parsing, codec detection from the header, format and a real decode.
/// Vectors made on 2026-12-13 with ffmpeg 8 (libx265 / libx264), one 64x64 testsrc frame each, yuv420p (H.265 Main,
/// H.264 Baseline), SEI units removed: `ffmpeg -f lavfi -i testsrc=size=64x64:rate=1 -frames:v 1 -pix_fmt yuv420p
/// -c:v libx265 -f hevc m.h265` (and `-profile:v baseline -c:v libx264 -f h264 m.h264`).
enum VideoVectors {
    static let hevcVPS = "40010c01ffff01600000030090000003000003001e959809"
    static let hevcSPS = "42010101600000030090000003000003001ea020810596566924caf016808000000300800000030084"
    static let hevcPPS = "4401c172b42240"
    static let hevcIDR =
        "2801af13808bc773f195dcbff5f3b193d5a0c2acab16d3b95857c1f174216a6ae6eea12353dc66a0ffc8d4e2e773960c4be6fb22d5f65339" +
        "ffb6a770552d6bef45279cc42ad805f4a42e05fffe2821c399ffe5fb5c27c1bbc557ccb3b95d510154a56cdf08083aeb5c957292397e05bf" +
        "bd7abe2e70fd72fafa0095cd6f55a3e995a2c84b13bc1f5ca263337f68c3e71eabffa7a80c69c350b8d42fd52027852b412dcfad9f9d1cca" +
        "7dc156ab3f6c09b7151dad2623eeea42957600303030380e195132cb6908ecad8afdef117ce5e23fac7efbe86add904cccddb64c2ff54ffa" +
        "f2c6ec8502190f4b150d7c9d0ffbf703760fd9a1521cae4be555c177acc0b309f2486df18e4e59a3eeedd0cb02ee784383e762c953832f45" +
        "06f07448ee422b96e9e413ad78dc32dcd4d333f2bfff591151de44409b8ddb766a1537d333b47c866296723cbd70e465c2ac73fae4188b08" +
        "8b43f2ee24dd7cce6ff8e0be10e1fb20f7c7a6bd9b84ae4f849e69e3082f3109e20dc817eb4c029c814bf904fb9927bf9c129819b4ae5ade" +
        "0c473c894ae3c80f0f6593c2f105c469f308e28ed74df283f4ef274de15300066735cbd8d7f2696e1fd684b4e971f5e7e8f3ab30d4483071" +
        "91efab4951daa4b29d84ec56eddbb26d6b8e9310871fae4417bbe88e6a3c67755a9e77e183cc1765cf9ce39d97f5e694e8f9bb762d1625e6" +
        "17b5dc181634cde9d8313d6a476d86ac51d7f53825bc57cfb536971dd06a8a6a95c02ce24e1c993221da5995c66b53ecd5ad63bf8fd214ad" +
        "977483c500f139f3ced45ec8c4dd4227f65d86a4ff836c93841c8a5ed082150bb1e924353010d4ba51f3a45b436dcfaa558f17264759d9db" +
        "2d30a18ed2a2402324d62ba4297b2bd6f8f5e03da60951cfb2c1d3b2ae064b907dbd37d0382a418d8fbdb5d6f3d96f2dd1dd3d684591bb5f" +
        "5be206bebce43b7378122679dfc89423452a372296f64d2a0e00d79eaa63dc5e3ed71c88bc609a626e9a21a5af5bc484223a14ffa74a0a0e" +
        "788556520f29e187275aa32d8bd36d23e4a1d5a6776ff5a65ebee6fc7acf2c11331808296b33ee178cd1f33d2fad9ac09b8203e0f2e3c0df" +
        "b693fcf8d2ca3d2a8fdbe64344c8d2e3a4"
    static let avcSPS = "6742c00ad90426c044000003000400000300083c489920"
    static let avcPPS = "68cb83cb20"
    static let avcIDR =
        "6588845ff87c9fe2800081cf8a0002025c00595af59ab072c41faeb800b004aa0ba515a603cf840fd74003c769a416665cfe60380e20001c" +
        "014880002076000203c600404cf4123b8423a67b0d5dc2001a1aaa0cec68deb0b281712220cec60ce30b2dc89c4b84bc6c0030bd56fa0001" +
        "012564f7da7d6560d5b6fff683f186b1c5e5d574181d644141fdf080048001c000e080004014000420401006b7c4151a267de0251755803b" +
        "ef500a1b3183fdf040a8244ca4b004aae22452c3f10f0ff86a038001300a09084b7f03c0c02b20232d340ebcfc2004000400809000106908" +
        "00040040c00cd900005006089600be8c0b1a628201df3fdf8759cb005f43098e8c58a0b667fbf0c7e00010559c19b28f1337e691058376e0" +
        "e001e69be4126a68e6efdffe001e8ca77203c237f6f80b1188ac82b3524258d0e80068a0b8517a6838ffebaf08000e0016c0382000103b00" +
        "0107f4000667b47302531fbe0c0a679ad1a4cfd0997f50898407a4548383020d106ca22e92425ac0eccc41da1f85e00168c34132d773d1df" +
        "ff5e666c3777be5738757834387ceb8b739c942cd0fc13104e9db76ad5f869a18db334d4ca5e9c5e1e94fa418edfe88001da0005c33991d3" +
        "aaac67ffbe0451084ce69be4391e356f8c4bc8763a58e44fa19e7eaf95f04545843fff05b038000801000081681e83007a18eaf108b44582" +
        "6089eaf7951966d062a5e3b2d6cb14f2a2aca2a5aa979454b552c53cc8a395b961d4e5eaa5ad97fffecc17603800080180020068a2640090" +
        "de009a856d417f5acfff2eb65fe3b2f10c7860a01c9800800080b202a0020741e540106a0e1df802a007f0c2263efc1db623767e07e3aec3" +
        "3d00067e01214f5a22d621d4bfdbac3088000815800080b000081186000206c000209200020d82000029582f1459b280c853c9e00b3bd038" +
        "950a7e71b6002ac37bc002dc1403b08e89e012665442d1f8908f9d24fe8ff20250041e0e40f8500069cf3c49f8903046584dc27196007d2f" +
        "a261a009bb7655bea47ae070210c06cb28f798d0a67519f54b45ea41c200010080001067380d08000f8000812d00008038bf101e60fb2000" +
        "3acc6e11cb2d0c05b0bf7b94e7032a5f00a4f8bc8404cc62a4c6788776b40601a519ef18030526e7ff844401dc80c0274050083a0f1c20bc" +
        "1c42f80a032e38be143a6a2638efce3f1c019029b14fc86574c1f191e5907b03881001000104e7800082204000203a050006e87b980eb085" +
        "9c6b3000da0c2233c0274b6cb68040032deff85600eb17a007585406f15b33c02592d8d555020209aaffb0c3b3940003838dc2e1a73878a7" +
        "e04b22def40b14a9fb19c1236493e000001006f8f011c90a965fef03004060404002000201000b284558598780098dc510b5eedcaff96355" +
        "832801d3995c9a61bf285a5e2052431f3fe20088e970"
}

private func vhex(_ s: String) -> Data {
    var d = Data(), i = s.startIndex
    while i < s.endIndex { let j = s.index(i, offsetBy: 2); d.append(UInt8(s[i..<j], radix: 16)!); i = j }
    return d
}
/// Annex B the way MediaCodec writes it: a 4-byte start code before each unit.
private func annexB(_ units: [Data]) -> Data { units.reduce(into: Data()) { $0.append(contentsOf: [0, 0, 0, 1]); $0.append($1) } }

/// Decodes one frame (header units + one picture's Annex B) with VideoToolbox; the picture's size, or nil.
private func decodeSize(_ codec: VideoCodec, header: [Data], frame: Data) -> (Int, Int)? {
    guard let fmt = VideoNal.format(codec, units: header).0 else { return nil }
    let body = VideoNal.lengthPrefixed(codec, units: VideoNal.split(frame))
    var block: CMBlockBuffer?
    guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: body.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: body.count, flags: 0, blockBufferOut: &block) == noErr, let block,
          body.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: body.count) }) == noErr
    else { return nil }
    var sb: CMSampleBuffer?
    var size = body.count
    guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: fmt, sampleCount: 1, sampleTimingEntryCount: 0,
            sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sb) == noErr, let sb else { return nil }
    var session: VTDecompressionSession?
    guard VTDecompressionSessionCreate(allocator: nil, formatDescription: fmt, decoderSpecification: nil,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &session) == noErr, let session else { return nil }
    defer { VTDecompressionSessionInvalidate(session) }
    var got: (Int, Int)?
    let st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sb, flags: [], infoFlagsOut: nil) { st, _, img, _, _ in
        if st == noErr, let img { got = (CVPixelBufferGetWidth(img), CVPixelBufferGetHeight(img)) }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(session)
    return st == noErr ? got : nil
}

func videoNalTests() {
    let vps = vhex(VideoVectors.hevcVPS), sps = vhex(VideoVectors.hevcSPS), pps = vhex(VideoVectors.hevcPPS), idr = vhex(VideoVectors.hevcIDR)
    let aud = Data([0x46, 0x01, 0x50])          // H.265 access unit delimiter (type 35)

    test("H.265 Phone Screen: header parsed, codec told from the header, format and a real decode") {
        let h = VideoCodec.hevc
        let units = VideoNal.split(annexB([vps, sps, pps]))
        check(units == [vps, sps, pps], "header splits into VPS, SPS, PPS (start codes and 4-byte zero removed)")
        check(units.map { h.type($0) } == [32, 33, 34], "types (b0 >> 1) & 0x3F: 32, 33, 34")
        check(units.allSatisfy { h.isParameterSet(h.type($0)) }, "all three are parameter sets")
        check(VideoNal.codec(ofHeader: units) == .hevc, "header → hevc")
        check(!units.contains { VideoCodec.avc.type($0) == 7 }, "the H.264 mask sees no SPS in an H.265 header")
        check(VideoNal.codec(ofHeader: [vps, sps]) == nil, "no PPS: not a header")
        let (fmt, st) = VideoNal.format(h, units: units)
        check(st == noErr && fmt != nil, "CMVideoFormatDescriptionCreateFromHEVCParameterSets: \(st)")
        if let fmt {
            let d = CMVideoFormatDescriptionGetDimensions(fmt)
            check(d.width == 64 && d.height == 64, "format is 64x64 (\(d.width)x\(d.height))")
            check(CMFormatDescriptionGetMediaSubType(fmt) == kCMVideoCodecType_HEVC, "format is HEVC")
        }
        let frame = VideoNal.split(annexB([aud, idr]))
        check(frame.map { h.type($0) } == [35, 20], "AUD 35, IDR_N_LP 20")
        check(h.isKeyframe(20) && h.isKeyframe(16) && h.isKeyframe(21) && !h.isKeyframe(15) && !h.isKeyframe(22) && !h.isKeyframe(1), "IRAP 16–21 are keyframes, others not")
        let lp = VideoNal.lengthPrefixed(h, units: VideoNal.split(annexB([vps, sps, pps, aud, idr])))
        check(lp.count == 4 + idr.count && lp.prefix(4) == Data([0, 0, UInt8(idr.count >> 8), UInt8(idr.count & 0xFF)]) && lp.dropFirst(4) == idr,
              "sample keeps only the picture: VPS/SPS/PPS/AUD dropped, 4-byte length")
        let size = decodeSize(h, header: units, frame: annexB([aud, idr]))
        check(size.map { $0 == (64, 64) } == true, "VideoToolbox decodes the H.265 frame to 64x64 (\(String(describing: size)))")
    }

    test("H.264 Phone Screen unchanged: same parse, format and decode as before 12-13") {
        let a = VideoCodec.avc
        let asps = vhex(VideoVectors.avcSPS), apps = vhex(VideoVectors.avcPPS), aidr = vhex(VideoVectors.avcIDR), aaud = Data([0x09, 0xF0])
        let units = VideoNal.split(annexB([asps, apps]))
        check(units.map { a.type($0) } == [7, 8], "types b0 & 0x1F: 7, 8")
        check(VideoNal.codec(ofHeader: units) == .avc, "header → avc")
        let (fmt, st) = VideoNal.format(a, units: units)
        check(st == noErr && fmt.map { CMVideoFormatDescriptionGetDimensions($0).width == 64 && CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_H264 } == true,
              "CMVideoFormatDescriptionCreateFromH264ParameterSets: 64 wide, H.264 (\(st))")
        check(a.isKeyframe(a.type(aidr)) && !a.isKeyframe(1), "IDR 5 is a keyframe, a P slice not")
        // The pre-12-13 sample loop, kept here: skip 7, 8, 9, length-prefix the rest. Must match byte for byte.
        let mixed = annexB([aaud, asps, apps, Data([0x06, 0x05, 0x01, 0x80]), aidr, Data([0x41, 0x9A, 0x02]), Data([0x0C, 0xFF])])
        var old = Data()
        for n in VideoNal.split(mixed) {
            let t = (n.first ?? 0) & 0x1F
            if t == 7 || t == 8 || t == 9 { continue }
            var len = UInt32(n.count).bigEndian
            old.append(Data(bytes: &len, count: 4)); old.append(n)
        }
        check(VideoNal.lengthPrefixed(a, units: VideoNal.split(mixed)) == old, "AVC sample bytes identical to the old loop")
        let size = decodeSize(a, header: units, frame: annexB([aaud, aidr]))
        check(size.map { $0 == (64, 64) } == true, "VideoToolbox decodes the H.264 frame to 64x64 (\(String(describing: size)))")
    }

    test("codec only from a header: single frames are ambiguous") {
        check(VideoCodec.avc.type(idr) == 8, "H.265 IDR (0x28) reads as an H.264 PPS: why the codec is taken from the header and kept")
        check(VideoNal.codec(ofHeader: [idr]) == nil, "a lone H.265 picture is not a header")
        let pslice = Data([0x41, 0x9A, 0x02])
        check(VideoCodec.hevc.type(pslice) == 32 && VideoNal.codec(ofHeader: [pslice]) == nil, "H.264 P slice 0x41 reads as an H.265 VPS, still not a header")
        check(VideoNal.codec(ofHeader: VideoNal.split(annexB([vhex(VideoVectors.avcSPS), vhex(VideoVectors.avcPPS), idr]))) == .avc, "H.264 SPS+PPS → avc")
        check(VideoCodec.hevc.spsType == 33 && VideoCodec.avc.spsType == 7, "in-band header looked for by the current codec's SPS")
        let mac = VideoCodec.macDecodes()
        check(mac.last == "avc" && Set(mac).isSubset(of: ["hevc", "avc"]), "mirror_start codecs: \(mac), avc always last")
    }
}
