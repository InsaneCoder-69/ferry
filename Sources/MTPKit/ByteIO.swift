import Foundation

/// Little-endian writer for PTP datasets.
public struct ByteWriter {
    public private(set) var bytes: [UInt8] = []
    public init() {}
    public mutating func u8(_ v: UInt8) { bytes.append(v) }
    public mutating func u16(_ v: UInt16) { bytes.append(UInt8(v & 0xFF)); bytes.append(UInt8(v >> 8)) }
    public mutating func u32(_ v: UInt32) { u16(UInt16(v & 0xFFFF)); u16(UInt16(v >> 16)) }
    public mutating func u64(_ v: UInt64) { u32(UInt32(v & 0xFFFF_FFFF)); u32(UInt32(v >> 32)) }
    /// PTP string: UInt8 count of UTF-16 code units including the terminating NUL; 0 means empty.
    public mutating func string(_ s: String) {
        if s.isEmpty { u8(0); return }
        let units = Array(s.utf16.prefix(254)) + [0]
        u8(UInt8(units.count))
        units.forEach { u16($0) }
    }
    public var data: Data { Data(bytes) }
}

/// Bounds-checked little-endian reader for PTP datasets.
public struct ByteReader {
    let bytes: [UInt8]
    public private(set) var offset = 0
    public init(_ data: Data) { bytes = Array(data) }
    public var remaining: Int { bytes.count - offset }

    mutating func need(_ n: Int) throws {
        if offset + n > bytes.count { throw MTPError.protocolError("dataset truncated (need \(n) bytes at \(offset), have \(bytes.count))") }
    }
    public mutating func u8() throws -> UInt8 { try need(1); defer { offset += 1 }; return bytes[offset] }
    public mutating func u16() throws -> UInt16 {
        try need(2); defer { offset += 2 }
        return UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }
    public mutating func u32() throws -> UInt32 { UInt32(try u16()) | UInt32(try u16()) << 16 }
    public mutating func u64() throws -> UInt64 { UInt64(try u32()) | UInt64(try u32()) << 32 }
    public mutating func skip(_ n: Int) throws { try need(n); offset += n }
    public mutating func string() throws -> String {
        let n = Int(try u8())
        var units: [UInt16] = []
        units.reserveCapacity(n)
        for _ in 0..<n { units.append(try u16()) }
        while units.last == 0 { units.removeLast() }
        return String(decoding: units, as: UTF16.self)
    }
    public mutating func u16Array() throws -> [UInt16] {
        let n = Int(try u32())
        try need(n * 2)
        return try (0..<n).map { _ in try u16() }
    }
    public mutating func u32Array() throws -> [UInt32] {
        let n = Int(try u32())
        try need(n * 4)
        return try (0..<n).map { _ in try u32() }
    }
    /// Reads a value of PTP data type `type`, returning it as an integer when it fits, or a string.
    mutating func value(type: UInt16) throws -> PropValue {
        if type == DataType.string { return .string(try string()) }
        if let size = DataType.scalarSize(type) {
            switch size {
            case 1: return .int(UInt64(try u8()))
            case 2: return .int(UInt64(try u16()))
            case 4: return .int(UInt64(try u32()))
            case 8: return .int(try u64())
            default: try skip(size); return .other
            }
        }
        if type & 0x4000 != 0, let elem = DataType.scalarSize(type & 0x0FFF) {   // array: UInt32 count + elements
            let n = Int(try u32())
            try skip(n * elem)
            return .other
        }
        throw MTPError.protocolError(String(format: "unknown data type 0x%04X", type))
    }
}

enum PropValue {
    case int(UInt64)
    case string(String)
    case other
    var int: UInt64? { if case .int(let v) = self { return v }; return nil }
    var string: String? { if case .string(let v) = self { return v }; return nil }
}

/// PTP date strings: "YYYYMMDDThhmmss[.s][Z|+hhmm|-hhmm]". Without a zone, local time.
enum PTPDate {
    static func parse(_ s: String) -> Date? {
        let c = Array(s.utf8)
        guard c.count >= 15, c[8] == UInt8(ascii: "T") else { return nil }
        func num(_ a: Int, _ n: Int) -> Int? {
            var v = 0
            for i in a..<(a + n) { guard c[i] >= 48, c[i] <= 57 else { return nil }; v = v * 10 + Int(c[i] - 48) }
            return v
        }
        guard let y = num(0, 4), let mo = num(4, 2), let d = num(6, 2), let h = num(9, 2), let mi = num(11, 2), let se = num(13, 2) else { return nil }
        var comps = DateComponents(year: y, month: mo, day: d, hour: h, minute: mi, second: se)
        var cal = Calendar(identifier: .gregorian)
        let rest = String(decoding: c[15...], as: UTF8.self)
        if rest.contains("Z") {
            cal.timeZone = TimeZone(identifier: "UTC")!
        } else if let r = rest.firstIndex(where: { $0 == "+" || $0 == "-" }), rest[r...].count >= 5,
                  let off = Int(rest[rest.index(after: r)...].prefix(4)) {
            let secs = ((off / 100) * 3600 + (off % 100) * 60) * (rest[r] == "-" ? -1 : 1)
            cal.timeZone = TimeZone(secondsFromGMT: secs) ?? .current
        } else {
            cal.timeZone = .current
        }
        comps.calendar = cal
        return cal.date(from: comps)
    }

    static func format(_ date: Date) -> String {
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents(in: .current, from: date)
        return String(format: "%04d%02d%02dT%02d%02d%02d", c.year ?? 1970, c.month ?? 1, c.day ?? 1, c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }
}
