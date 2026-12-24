import Foundation
import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import ObjectiveC.runtime
import ScreenCaptureKit
import VideoToolbox
import LinkCore

/// Opt-in Android Tablet Sidecar (OFF by default).
/// Uses ABI-safe `@convention(c)` selector lookups for macOS's private `CGVirtualDisplay` API (verified present
/// on macOS 27.3.1), captures it via public `ScreenCaptureKit` (`SCStream`), encodes low-latency H.264 via
/// `VideoToolbox` (`VTCompressionSession`) into Annex-B (`u8 flags ‖ Annex B`), and delivers frames over chunk
/// `0x6F00_0020` with a bounded 2-frame drop-oldest send gate.
/// Strictly lazy: allocates zero virtual displays, capture streams, encoders, or buffers until started.
public final class SidecarDisplay: NSObject, SCStreamOutput, SCStreamDelegate {
    public enum Status: Equatable, Sendable {
        case off
        case unavailable(String)
        case active(displayID: CGDirectDisplayID, width: Int, height: Int)
    }

    public static var enabledByUser: Bool {
        get { UserDefaults.standard.bool(forKey: "sidecarEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "sidecarEnabled") }
    }

    public private(set) var status: Status = .off
    private var virtualDisplay: NSObject?
    private var displayID: CGDirectDisplayID = 0
    private var displayWidth: Int = 0
    private var displayHeight: Int = 0
    private var stream: SCStream?
    private var encoder: VTCompressionSession?
    private var onFrame: ((UInt8, Data, @escaping () -> Void) -> Void)?
    private var frameQueue = AppStream.BoundedFrameQueue<Data>(capacity: 2)
    private let encQueue = DispatchQueue(label: "ferry.sidecar.enc", qos: .userInteractive)
    private var inFlight = false
    private let lock = NSLock()
    private var frameIndex: Int64 = 0

    public override init() { super.init() }
    deinit { stop(send: nil) }

    public static func isPrivateApiAvailable() -> Bool {
        guard let desc = NSClassFromString("CGVirtualDisplayDescriptor"),
              let mode = NSClassFromString("CGVirtualDisplayMode"),
              let settings = NSClassFromString("CGVirtualDisplaySettings"),
              let vd = NSClassFromString("CGVirtualDisplay") else { return false }
        return class_getInstanceMethod(desc, sel_registerName("setName:")) != nil
            && class_getInstanceMethod(desc, sel_registerName("setMaxPixelsWide:")) != nil
            && class_getInstanceMethod(desc, sel_registerName("setMaxPixelsHigh:")) != nil
            && class_getInstanceMethod(desc, sel_registerName("setDispatchQueue:")) != nil
            && class_getInstanceMethod(mode, sel_registerName("initWithWidth:height:refreshRate:")) != nil
            && class_getInstanceMethod(settings, sel_registerName("setModes:")) != nil
            && class_getInstanceMethod(vd, sel_registerName("initWithDescriptor:")) != nil
            && class_getInstanceMethod(vd, sel_registerName("displayID")) != nil
            && class_getInstanceMethod(vd, sel_registerName("applySettings:")) != nil
    }

    private static func createVirtualDisplay(width: UInt32, height: UInt32, queue: DispatchQueue) -> (NSObject, CGDirectDisplayID)? {
        guard let descCls = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
              let modeCls = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
              let setCls = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
              let vdCls = NSClassFromString("CGVirtualDisplay") as? NSObject.Type else { return nil }

        let desc = descCls.init()
        typealias SetObj = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        typealias SetU32 = @convention(c) (AnyObject, Selector, UInt32) -> Void
        typealias SetSize = @convention(c) (AnyObject, Selector, CGSize) -> Void
        // init* selectors consume `self` and return a +1 retained object: use Unmanaged for exact ARC ownership.
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>
        typealias InitMode = @convention(c) (Unmanaged<AnyObject>, Selector, UInt32, UInt32, Double) -> Unmanaged<AnyObject>?
        typealias InitVD = @convention(c) (Unmanaged<AnyObject>, Selector, AnyObject) -> Unmanaged<AnyObject>?
        typealias GetU32 = @convention(c) (AnyObject, Selector) -> UInt32
        typealias ApplySet = @convention(c) (AnyObject, Selector, AnyObject) -> Bool

        func imp(_ cls: AnyClass, _ sel: String) -> IMP? {
            class_getInstanceMethod(cls, sel_registerName(sel)).map { method_getImplementation($0) }
        }
        guard let iAllocMode = class_getClassMethod(modeCls, sel_registerName("alloc")).map({ method_getImplementation($0) }),
              let iAllocVD = class_getClassMethod(vdCls, sel_registerName("alloc")).map({ method_getImplementation($0) }),
              let iName = imp(descCls, "setName:"),
              let iW = imp(descCls, "setMaxPixelsWide:"),
              let iH = imp(descCls, "setMaxPixelsHigh:"),
              let iV = imp(descCls, "setVendorID:"),
              let iP = imp(descCls, "setProductID:"),
              let iS = imp(descCls, "setSerialNum:"),
              let iQ = imp(descCls, "setDispatchQueue:"),
              let iSz = imp(descCls, "setSizeInMillimeters:"),
              let iMode = imp(modeCls, "initWithWidth:height:refreshRate:"),
              let iModes = imp(setCls, "setModes:"),
              let iVD = imp(vdCls, "initWithDescriptor:"),
              let iID = imp(vdCls, "displayID"),
              let iApply = imp(vdCls, "applySettings:") else { return nil }

        unsafeBitCast(iName, to: SetObj.self)(desc, sel_registerName("setName:"), "Ferry Sidecar" as NSString)
        unsafeBitCast(iW, to: SetU32.self)(desc, sel_registerName("setMaxPixelsWide:"), width)
        unsafeBitCast(iH, to: SetU32.self)(desc, sel_registerName("setMaxPixelsHigh:"), height)
        unsafeBitCast(iV, to: SetU32.self)(desc, sel_registerName("setVendorID:"), 0xF312)
        unsafeBitCast(iP, to: SetU32.self)(desc, sel_registerName("setProductID:"), 0x0001)
        unsafeBitCast(iS, to: SetU32.self)(desc, sel_registerName("setSerialNum:"), 1)
        unsafeBitCast(iQ, to: SetObj.self)(desc, sel_registerName("setDispatchQueue:"), queue)
        unsafeBitCast(iSz, to: SetSize.self)(desc, sel_registerName("setSizeInMillimeters:"), CGSize(width: 240, height: 150))

        let rawVD = unsafeBitCast(iAllocVD, to: AllocFn.self)(vdCls, sel_registerName("alloc"))
        guard let vdObj = unsafeBitCast(iVD, to: InitVD.self)(rawVD, sel_registerName("initWithDescriptor:"), desc)?.takeRetainedValue() as? NSObject else {
            return nil
        }
        let rawMode = unsafeBitCast(iAllocMode, to: AllocFn.self)(modeCls, sel_registerName("alloc"))
        guard let mode = unsafeBitCast(iMode, to: InitMode.self)(rawMode, sel_registerName("initWithWidth:height:refreshRate:"), width, height, 60.0)?.takeRetainedValue() else {
            return nil
        }
        let settings = setCls.init()
        if let iHi = imp(setCls, "setHiDPI:") {
            unsafeBitCast(iHi, to: SetU32.self)(settings, sel_registerName("setHiDPI:"), 0)
        }
        unsafeBitCast(iModes, to: SetObj.self)(settings, sel_registerName("setModes:"), [mode] as NSArray)
        guard unsafeBitCast(iApply, to: ApplySet.self)(vdObj, sel_registerName("applySettings:"), settings) else {
            return nil
        }
        let id = unsafeBitCast(iID, to: GetU32.self)(vdObj, sel_registerName("displayID"))
        return id != 0 ? (vdObj, id) : nil
    }

    @discardableResult
    public func start(width: Int = 1280, height: Int = 800,
                      send: @escaping ([String: Any]) -> Void,
                      sendFrame: @escaping (UInt8, Data, @escaping () -> Void) -> Void) -> Status {
        guard Self.enabledByUser else {
            status = .unavailable("Sidecar is off by default. Enable it in Continuity settings first.")
            return status
        }
        guard Self.isPrivateApiAvailable() else {
            status = .unavailable("Private CGVirtualDisplay selectors are unavailable on this macOS build.")
            return status
        }
        stop(send: nil)
        let w = (max(800, min(width, 2560)) & ~1)
        let h = (max(600, min(height, 1600)) & ~1)
        guard let (vd, id) = Self.createVirtualDisplay(width: UInt32(w), height: UInt32(h), queue: encQueue) else {
            status = .unavailable("Could not create a virtual display on this macOS build.")
            return status
        }
        virtualDisplay = vd
        displayID = id
        displayWidth = w
        displayHeight = h
        onFrame = sendFrame
        status = .active(displayID: id, width: w, height: h)
        send(["t": "sidecar_open", "w": w, "h": h])
        setupEncoder(width: Int32(w), height: Int32(h))
        startCapture(displayID: id, width: w, height: h, attemptsLeft: 5)
        linkLog("sidecar: active display=\(id) \(w)x\(h)")
        return status
    }

    private func setupEncoder(width: Int32, height: Int32) {
        var session: VTCompressionSession?
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let cb: VTCompressionOutputCallback = { outputRef, _, status, _, sample in
            guard status == noErr, let outputRef, let sample else { return }
            let me = Unmanaged<SidecarDisplay>.fromOpaque(outputRef).takeUnretainedValue()
            me.handleEncoded(sample)
        }
        guard VTCompressionSessionCreate(allocator: nil, width: width, height: height,
                                         codecType: kCMVideoCodecType_H264,
                                         encoderSpecification: nil, imageBufferAttributes: nil,
                                         compressedDataAllocator: nil, outputCallback: cb,
                                         refcon: refcon, compressionSessionOut: &session) == noErr,
              let session else { return }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: 3_000_000))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: 30))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: 60))
        VTCompressionSessionPrepareToEncodeFrames(session)
        encoder = session
    }

    private func startCapture(displayID: CGDirectDisplayID, width: Int, height: Int, attemptsLeft: Int) {
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { [weak self] content, err in
            guard let self else { return }
            guard case .active(let curID, _, _) = self.status, curID == displayID else { return }
            if err != nil || content?.displays.first(where: { $0.displayID == displayID }) == nil {
                if attemptsLeft > 1 {
                    self.encQueue.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                        self?.startCapture(displayID: displayID, width: width, height: height, attemptsLeft: attemptsLeft - 1)
                    }
                    return
                }
                linkLog("sidecar: ScreenCaptureKit could not find virtual display \(displayID) after retries (grant Screen Recording permission if prompted)")
                return
            }
            guard let disp = content?.displays.first(where: { $0.displayID == displayID }) else { return }
            let filter = SCContentFilter(display: disp, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            cfg.width = width
            cfg.height = height
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.queueDepth = 2
            cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            do {
                try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.encQueue)
                self.stream = s
                s.startCapture { e in
                    if let e { linkLog("sidecar: capture start failed (\(e.localizedDescription))") }
                }
            } catch {
                linkLog("sidecar: capture setup failed (\(error.localizedDescription))")
            }
        }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, let enc = encoder, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMTime(value: frameIndex, timescale: 30)
        frameIndex += 1
        VTCompressionSessionEncodeFrame(enc, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: nil, sourceFrameRefcon: nil, infoFlagsOut: nil)
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        linkLog("sidecar: capture stopped (\(error.localizedDescription))")
    }

    private func handleEncoded(_ sample: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sample),
              let fmt = CMSampleBufferGetFormatDescription(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let isKey = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let startCode = Data([0, 0, 0, 1])

        if isKey {
            var spsData = Data()
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr,
                   let ptr, size > 0 {
                    spsData.append(startCode)
                    spsData.append(ptr, count: size)
                }
            }
            if !spsData.isEmpty { emitFrame(flags: 1, data: spsData) }
        }

        var totalLen = 0
        var rawPtr: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &totalLen, dataPointerOut: &rawPtr) == noErr,
              let rawPtr, totalLen > 4 else { return }
        var annexB = Data(capacity: totalLen + 32)
        var off = 0
        while off + 4 <= totalLen {
            let n = Int(UInt32(bigEndian: rawPtr.advanced(by: off).withMemoryRebound(to: UInt32.self, capacity: 1) { $0.pointee }))
            off += 4
            guard n > 0, off + n <= totalLen else { break }
            annexB.append(startCode)
            annexB.append(Data(bytes: rawPtr.advanced(by: off), count: n))
            off += n
        }
        if !annexB.isEmpty { emitFrame(flags: isKey ? 2 : 0, data: annexB) }
    }

    private func emitFrame(flags: UInt8, data: Data) {
        var packet = Data(capacity: 1 + data.count)
        packet.append(flags)
        packet.append(data)
        lock.lock()
        frameQueue.push(packet)
        let sendNow = !inFlight
        if sendNow { inFlight = true }
        lock.unlock()
        if sendNow { drainNext() }
    }

    private func drainNext() {
        lock.lock()
        guard let next = frameQueue.pop(), let cb = onFrame, next.count > 1 else {
            inFlight = false
            lock.unlock()
            return
        }
        let flags = next[next.startIndex]
        let payload = Data(next[(next.startIndex + 1)...])
        lock.unlock()
        // Real completion-based backpressure: only pop the next queued frame once the transport finishes sending this one.
        var finished = false
        let doneLock = NSLock()
        cb(flags, payload) { [weak self] in
            doneLock.lock()
            let first = !finished
            finished = true
            doneLock.unlock()
            guard first, let self else { return }
            self.encQueue.async { [weak self] in self?.drainNext() }
        }
    }

    /// Maps normalized touch/stylus coordinates (`0...1`) from the tablet back into the virtual display bounds.
    public func handleInput(_ m: [String: Any]) {
        guard case .active(let id, _, _) = status, AXIsProcessTrusted() else { return }
        let bounds = CGDisplayBounds(id)
        let nx = max(0, min(1, (m["x"] as? NSNumber)?.doubleValue ?? 0))
        let ny = max(0, min(1, (m["y"] as? NSNumber)?.doubleValue ?? 0))
        let pt = CGPoint(x: bounds.origin.x + nx * bounds.width, y: bounds.origin.y + ny * bounds.height)
        let action = (m["a"] as? NSNumber)?.intValue ?? -1
        let type: CGEventType = action == 0 ? .leftMouseDown : action == 1 ? .leftMouseDragged : .leftMouseUp
        CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    public func enqueueEncodedFrame(_ data: Data) {
        guard case .active = status else { return }
        lock.lock(); frameQueue.push(data); lock.unlock()
    }

    public func stop(send: (([String: Any]) -> Void)? = nil) {
        if case .active = status { send?(["t": "sidecar_close"]) }
        let s = stream; stream = nil
        s?.stopCapture { _ in }
        if let enc = encoder {
            VTCompressionSessionInvalidate(enc)
            encoder = nil
        }
        virtualDisplay = nil
        displayID = 0
        onFrame = nil
        lock.lock(); frameQueue.clear(); inFlight = false; lock.unlock()
        status = .off
        linkLog("sidecar: stopped")
    }
}
