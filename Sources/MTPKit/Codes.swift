import Foundation

/// MTP / PTP operation codes used by MTPKit (PTP: ISO 15740; MTP: USB-IF MTP 1.1; Android extensions from AOSP mtp.h).
public enum OpCode {
    public static let getDeviceInfo: UInt16 = 0x1001
    public static let openSession: UInt16 = 0x1002
    public static let closeSession: UInt16 = 0x1003
    public static let getStorageIDs: UInt16 = 0x1004
    public static let getStorageInfo: UInt16 = 0x1005
    public static let getObjectHandles: UInt16 = 0x1007
    public static let getObjectInfo: UInt16 = 0x1008
    public static let getObject: UInt16 = 0x1009
    public static let deleteObject: UInt16 = 0x100B
    public static let sendObjectInfo: UInt16 = 0x100C
    public static let sendObject: UInt16 = 0x100D
    public static let moveObject: UInt16 = 0x1019
    public static let copyObject: UInt16 = 0x101A
    public static let getPartialObject: UInt16 = 0x101B
    public static let getObjectPropValue: UInt16 = 0x9803
    public static let setObjectPropValue: UInt16 = 0x9804
    public static let getObjectPropList: UInt16 = 0x9805
    public static let getPartialObject64: UInt16 = 0x95C1
    public static let sendPartialObject: UInt16 = 0x95C2
    public static let truncateObject: UInt16 = 0x95C3
    public static let beginEditObject: UInt16 = 0x95C4
    public static let endEditObject: UInt16 = 0x95C5
}

public enum ResponseCode {
    public static let ok: UInt16 = 0x2001
    /// Ferry's own code (vendor range): the phone hasn't allowed All files access, so Phone Files over the link waits.
    public static let ferryNeedsFileAccess: UInt16 = 0xAF01
    /// Ferry's own codes (P3.4): a Phone Files copy over 20 MB while the phone is far apart. 0xAF02: turning on
    /// "Phone Screen and Big Files over Mobile Data" would let it go; 0xAF03: it is on (relay: near or a direct path).
    public static let ferryFarApart: UInt16 = 0xAF02
    public static let ferryFarApartOptInOn: UInt16 = 0xAF03
    public static let sessionAlreadyOpen: UInt16 = 0x201E

    public static func name(_ c: UInt16) -> String {
        switch c {
        case 0x2001: return "OK"
        case 0x2002: return "general error"
        case 0x2003: return "session not open"
        case 0x2004: return "invalid transaction ID"
        case 0x2005: return "operation not supported"
        case 0x2006: return "parameter not supported"
        case 0x2007: return "incomplete transfer"
        case 0x2008: return "invalid storage ID"
        case 0x2009: return "invalid object handle"
        case 0x200C: return "storage full"
        case 0x200D: return "object write-protected"
        case 0x200E: return "storage read-only"
        case 0x200F: return "access denied"
        case 0x2012: return "partial deletion"
        case 0x2013: return "storage not available"
        case 0x2019: return "device busy"
        case 0x201A: return "invalid parent object"
        case 0x201D: return "invalid parameter"
        case 0x201E: return "session already open"
        case 0x201F: return "transaction cancelled"
        case 0xAF01: return "file access not allowed on the phone"
        case 0xAF02, 0xAF03: return "big file while far apart"
        case 0xA801: return "invalid object property code"
        case 0xA802: return "invalid object property format"
        case 0xA803: return "invalid object property value"
        case 0xA808: return "specification by group unsupported"
        case 0xA809: return "object too large"
        case 0xA80A: return "object property not supported"
        case 0xA811: return "specification by depth unsupported"
        default: return String(format: "unknown response 0x%04X", c)
        }
    }
}

public enum ObjectFormat {
    public static let undefined: UInt16 = 0x3000
    public static let association: UInt16 = 0x3001   // folder
}

public enum PropCode {
    public static let storageID: UInt16 = 0xDC01
    public static let objectFormat: UInt16 = 0xDC02
    public static let objectSize: UInt16 = 0xDC04
    public static let fileName: UInt16 = 0xDC07
    public static let dateModified: UInt16 = 0xDC09
    public static let parentObject: UInt16 = 0xDC0B
}

/// PTP data type codes (ISO 15740 table 3).
enum DataType {
    static let int8: UInt16 = 0x0001, uint8: UInt16 = 0x0002, int16: UInt16 = 0x0003, uint16: UInt16 = 0x0004
    static let int32: UInt16 = 0x0005, uint32: UInt16 = 0x0006, int64: UInt16 = 0x0007, uint64: UInt16 = 0x0008
    static let int128: UInt16 = 0x0009, uint128: UInt16 = 0x000A, string: UInt16 = 0xFFFF

    /// Size in bytes of a scalar type, nil for strings / arrays / unknown.
    static func scalarSize(_ t: UInt16) -> Int? {
        switch t {
        case 0x0001, 0x0002: return 1
        case 0x0003, 0x0004: return 2
        case 0x0005, 0x0006: return 4
        case 0x0007, 0x0008: return 8
        case 0x0009, 0x000A: return 16
        default: return nil
        }
    }
}

public enum MTPError: Error, CustomStringConvertible, Equatable {
    case noDevice
    case deviceBusy(owner: String)
    case openFailed(String)
    case noStorage
    case timeout
    case usb(String)
    case response(op: UInt16, code: UInt16)
    case protocolError(String)
    case notFound(String)
    case notAFolder(String)
    case isAFolder(String)
    case alreadyExists(String)
    case unsupported(String)
    case cancelled
    case disconnected
    case io(String)

    /// P5.4: what to do about a phone's refusal, in plain words (the code name stays after it for bug reports).
    public static func advice(_ code: UInt16) -> String {
        switch code {
        case 0x200C: return "The phone's storage is full. Free some space on the phone, then try again."
        case 0x200D, 0x200E, 0x200F: return "The phone won't let Ferry change that item. Try another folder, such as Download."
        case 0x2013, 0x2008: return "The phone's storage isn't available right now. Unlock the phone, then try again."
        case 0x2019: return "The phone is busy. Wait a moment, then try again."
        case 0x2009, 0x201A: return "That item changed on the phone. Refresh the list, then try again."
        case 0x2007, 0x201F: return "The transfer was cut off. Try again."
        case 0x2005, 0x2006, 0x201D: return "This phone doesn't support that. Try copying the file another way, such as Send to Phone."
        case 0xA809: return "That file is too big for the phone's storage. Free some space or send a smaller file."
        default: return "The phone couldn't do that. Unlock it and try again; if it keeps happening, unplug the cable and plug it back in."
        }
    }

    public var description: String {
        switch self {
        case .noDevice:
            return "No Android phone in file-transfer mode found. Unlock the phone, tap its USB notification and choose \"File transfer\"."
        case .deviceBusy(let owner):
            if owner.contains("ptpcamerad") {
                return "macOS (Photos / Image Capture / Preview) is using the phone. Quit those apps, then try again."
            }
            return "Another program is using the phone (\(owner)). Close it and try again."
        case .openFailed(let s): return "Ferry couldn't open the phone. Unlock it; if that doesn't help, unplug the cable and plug it back in. (\(s))"
        case .noStorage: return "The phone shows no storage. Unlock it and keep the screen on."
        case .timeout: return "The phone stopped responding. Unlock it; if it stays stuck, unplug the cable and plug it back in."
        case .usb(let s): return "The USB connection had a problem. Unplug the cable and plug it back in, then try again. (\(s))"
        case .response(_, 0xAF01): return "On the phone, turn on \"Allow access to manage all files\" for Ferry. Its page is open there, or tap Ferry's notification \"Let your Mac see this phone's files\". The files appear here by themselves."
        // Same words as LinkCore's FarGuard.copyNote (the harness compares them).
        case .response(_, 0xAF02): return "Files over 20 MB copy only when the phone is near (same Wi-Fi or the cable), never through the far-apart relay. To copy them over the phone's mobile data, turn on “Phone Screen and Big Files over Mobile Data” in Ferry's menu."
        case .response(_, 0xAF03): return "Files over 20 MB copy only when the phone is near (same Wi-Fi or the cable), never through the far-apart relay. They also copy once a direct path to the phone forms: try again in a minute, or bring the phone near."
        case .response(let op, let code): return MTPError.advice(code) + String(format: " (the phone said: %@, to 0x%04X)", ResponseCode.name(code), op)
        case .protocolError(let s): return "The phone answered in a way Ferry didn't expect. Unplug the cable and plug it back in, then try again. (\(s))"
        case .notFound(let p): return "\(p) is no longer on the phone. Refresh the list, then try again."
        case .notAFolder(let p): return "\(p) is a file, not a folder. Pick a folder instead."
        case .isAFolder(let p): return "\(p) is a folder. Open it and pick a file, or copy the whole folder."
        case .alreadyExists(let p): return "\(p) already exists on the phone. Rename the file or pick another folder."
        case .unsupported(let s): return "This phone doesn't support that. Try copying the file another way, such as Send to Phone. (\(s))"
        case .cancelled: return "Cancelled."
        case .disconnected: return "The phone was disconnected. Plug it back in, then try again."
        case .io(let s): return s
        }
    }
}
