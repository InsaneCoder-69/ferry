import Foundation

public struct DeviceInfo {
    public var standardVersion: UInt16 = 100
    public var vendorExtensionID: UInt32 = 0
    public var vendorExtensionVersion: UInt16 = 0
    public var extensions = ""
    public var functionalMode: UInt16 = 0
    public var operations: [UInt16] = []
    public var events: [UInt16] = []
    public var deviceProperties: [UInt16] = []
    public var captureFormats: [UInt16] = []
    public var playbackFormats: [UInt16] = []
    public var manufacturer = ""
    public var model = ""
    public var deviceVersion = ""
    public var serialNumber = ""

    public init() {}
    public init(parsing data: Data) throws {
        var r = ByteReader(data)
        standardVersion = try r.u16()
        vendorExtensionID = try r.u32()
        vendorExtensionVersion = try r.u16()
        extensions = try r.string()
        functionalMode = try r.u16()
        operations = try r.u16Array()
        events = try r.u16Array()
        deviceProperties = try r.u16Array()
        captureFormats = try r.u16Array()
        playbackFormats = try r.u16Array()
        manufacturer = try r.string()
        model = try r.string()
        deviceVersion = try r.string()
        serialNumber = (try? r.string()) ?? ""
    }
    public func encoded() -> Data {
        var w = ByteWriter()
        w.u16(standardVersion); w.u32(vendorExtensionID); w.u16(vendorExtensionVersion); w.string(extensions); w.u16(functionalMode)
        for a in [operations, events, deviceProperties, captureFormats, playbackFormats] { w.u32(UInt32(a.count)); a.forEach { w.u16($0) } }
        w.string(manufacturer); w.string(model); w.string(deviceVersion); w.string(serialNumber)
        return w.data
    }
    public func supports(_ op: UInt16) -> Bool { operations.contains(op) }
    public var isAndroid: Bool { extensions.contains("android.com") }
}

public struct StorageInfo {
    public var storageType: UInt16 = 3
    public var filesystemType: UInt16 = 2
    public var accessCapability: UInt16 = 0
    public var maxCapacity: UInt64 = 0
    public var freeSpace: UInt64 = 0
    public var freeObjects: UInt32 = 0
    public var description = ""
    public var volumeIdentifier = ""

    public init() {}
    public init(parsing data: Data) throws {
        var r = ByteReader(data)
        storageType = try r.u16(); filesystemType = try r.u16(); accessCapability = try r.u16()
        maxCapacity = try r.u64(); freeSpace = try r.u64(); freeObjects = try r.u32()
        description = try r.string(); volumeIdentifier = (try? r.string()) ?? ""
    }
    public func encoded() -> Data {
        var w = ByteWriter()
        w.u16(storageType); w.u16(filesystemType); w.u16(accessCapability); w.u64(maxCapacity); w.u64(freeSpace); w.u32(freeObjects)
        w.string(description); w.string(volumeIdentifier)
        return w.data
    }
    public var isReadOnly: Bool { accessCapability != 0 }
}

/// The PTP ObjectInfo dataset (used for GetObjectInfo and SendObjectInfo).
public struct ObjectInfo {
    public var storageID: UInt32 = 0
    public var format: UInt16 = ObjectFormat.undefined
    public var protection: UInt16 = 0
    public var compressedSize: UInt32 = 0           // 0xFFFFFFFF when the object is 4 GB or larger
    public var parent: UInt32 = 0
    public var associationType: UInt16 = 0
    public var associationDesc: UInt32 = 0
    public var fileName = ""
    public var captureDate = ""
    public var modificationDate = ""
    public var keywords = ""

    public init() {}
    public init(parsing data: Data) throws {
        var r = ByteReader(data)
        storageID = try r.u32(); format = try r.u16(); protection = try r.u16(); compressedSize = try r.u32()
        _ = try r.u16(); _ = try r.u32(); _ = try r.u32(); _ = try r.u32()   // thumb format, size, width, height
        _ = try r.u32(); _ = try r.u32(); _ = try r.u32()                    // image width, height, bit depth
        parent = try r.u32(); associationType = try r.u16(); associationDesc = try r.u32(); _ = try r.u32()  // sequence
        fileName = try r.string()
        captureDate = (try? r.string()) ?? ""
        modificationDate = (try? r.string()) ?? ""
        keywords = (try? r.string()) ?? ""
    }
    public func encoded() -> Data {
        var w = ByteWriter()
        w.u32(storageID); w.u16(format); w.u16(protection); w.u32(compressedSize)
        w.u16(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0); w.u32(0)
        w.u32(parent); w.u16(associationType); w.u32(associationDesc); w.u32(0)
        w.string(fileName); w.string(captureDate); w.string(modificationDate); w.string(keywords)
        return w.data
    }
}

/// A file or folder on the phone.
public struct MTPObject: Equatable {
    public var handle: UInt32
    public var storageID: UInt32
    public var parent: UInt32          // 0 for objects at the root of a storage
    public var name: String
    public var format: UInt16
    public var size: UInt64
    public var modified: Date?
    public var isFolder: Bool { format == ObjectFormat.association }

    public init(handle: UInt32, storageID: UInt32, parent: UInt32, name: String, format: UInt16, size: UInt64, modified: Date?) {
        self.handle = handle; self.storageID = storageID; self.parent = parent; self.name = name
        self.format = format; self.size = size; self.modified = modified
    }
    init(handle: UInt32, info: ObjectInfo) {
        self.init(handle: handle, storageID: info.storageID, parent: info.parent, name: info.fileName, format: info.format,
                  size: UInt64(info.compressedSize), modified: PTPDate.parse(info.modificationDate))
    }
}

/// Parses a GetObjectPropList dataset into objects. Elements: handle u32, property u16, type u16, value.
func parsePropList(_ data: Data) throws -> [MTPObject] {
    var r = ByteReader(data)
    let n = Int(try r.u32())
    var order: [UInt32] = []
    var byHandle: [UInt32: MTPObject] = [:]
    var hasFormat = Set<UInt32>()
    for _ in 0..<n {
        let h = try r.u32(), prop = try r.u16(), type = try r.u16()
        let v = try r.value(type: type)
        if byHandle[h] == nil {
            order.append(h)
            byHandle[h] = MTPObject(handle: h, storageID: 0, parent: 0, name: "", format: ObjectFormat.undefined, size: 0, modified: nil)
        }
        switch prop {
        case PropCode.storageID: byHandle[h]!.storageID = UInt32(truncatingIfNeeded: v.int ?? 0)
        case PropCode.objectFormat: byHandle[h]!.format = UInt16(truncatingIfNeeded: v.int ?? 0); hasFormat.insert(h)
        case PropCode.objectSize: byHandle[h]!.size = v.int ?? 0
        case PropCode.fileName: byHandle[h]!.name = v.string ?? ""
        case PropCode.dateModified: byHandle[h]!.modified = v.string.flatMap(PTPDate.parse)
        case PropCode.parentObject: byHandle[h]!.parent = UInt32(truncatingIfNeeded: v.int ?? 0)
        default: break
        }
    }
    guard order.allSatisfy({ hasFormat.contains($0) }) else {
        throw MTPError.protocolError("property list is missing ObjectFormat")
    }
    return order.map { byHandle[$0]! }
}
