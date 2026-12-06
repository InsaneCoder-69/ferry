import AppKit
import CoreMedia
import VideoToolbox
import LinkCore

/// Test hook support: decodes the next keyframe to a PNG, because screen captures of a video layer come out black.
enum MirrorSnapshot {
    static func write(_ sample: CMSampleBuffer, format: CMVideoFormatDescription, to path: String) {
        var session: VTDecompressionSession?
        guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil,
                imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary,
                outputCallback: nil, decompressionSessionOut: &session) == noErr, let session else { return linkLog("snapshot: no decoder") }
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { st, _, img, _, _ in
            guard st == noErr, let img else { return linkLog("snapshot: decode failed \(st)") }
            let rep = NSBitmapImageRep(ciImage: CIImage(cvPixelBuffer: img))
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            linkLog("snapshot: wrote \(path) \(CVPixelBufferGetWidth(img))x\(CVPixelBufferGetHeight(img))")
        }
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionInvalidate(session)
    }
}
