import Foundation

/// Tiny zero-dependency Wi-Fi guest QR payload builder + pure-Swift QR matrix encoder (Versions 1–4, Byte mode,
/// Error Correction Level L, ISO 18004). Matches `android/src/io/github/ferry_mtp/ferry/QrMatrix.java`.
/// On Mac UI, CoreImage's `CIQRCodeGenerator` can render any size; this pure core enables host tests and Android parity.
public enum QrCode {
    /// Escapes and formats a standard `WIFI:` QR payload (recognized natively by Android & iOS Camera apps).
    public static func wifiPayload(ssid: String, password: String, security: String = "WPA", hidden: Bool = false) -> String {
        func esc(_ s: String) -> String {
            var out = ""
            for ch in s {
                if "\\;,:\"".contains(ch) { out.append("\\") }
                out.append(ch)
            }
            return out
        }
        let sec = password.isEmpty ? "nopass" : (security.uppercased().contains("WEP") ? "WEP" : "WPA")
        return "WIFI:T:\(sec);S:\(esc(ssid));P:\(esc(password));H:\(hidden ? "true" : "false");;"
    }

    /// Generates a square boolean matrix (true = dark module) for UTF-8 strings up to 78 bytes (Version 4-L).
    /// Returns nil if the input exceeds 78 bytes.
    public static func encode(_ text: String) -> [[Bool]]? {
        let bytes = [UInt8](text.utf8)
        // Version 1-4 L capacities (data codewords, EC codewords, byte capacity).
        let specs: [(ver: Int, size: Int, dataCW: Int, ecCW: Int, maxBytes: Int, align: [Int])] = [
            (1, 21, 19, 7, 17, []),
            (2, 25, 34, 10, 32, [6, 18]),
            (3, 29, 55, 15, 53, [6, 22]),
            (4, 33, 80, 20, 78, [6, 26]),
        ]
        guard let spec = specs.first(where: { bytes.count <= $0.maxBytes }) else { return nil }
        var bits: [Bool] = []
        func push(_ val: Int, _ count: Int) {
            for i in stride(from: count - 1, through: 0, by: -1) { bits.append(((val >> i) & 1) != 0) }
        }
        push(0b0100, 4)                  // Byte mode
        push(bytes.count, 8)             // Count (versions 1-9)
        for b in bytes { push(Int(b), 8) }
        push(0, min(4, spec.dataCW * 8 - bits.count))
        while bits.count % 8 != 0 { bits.append(false) }
        var data = [UInt8](repeating: 0, count: spec.dataCW)
        let nBytes = bits.count / 8
        for i in 0..<nBytes {
            var v: UInt8 = 0
            for j in 0..<8 { if bits[i * 8 + j] { v |= UInt8(1 << (7 - j)) } }
            data[i] = v
        }
        var pad: UInt8 = 0xEC
        for i in nBytes..<spec.dataCW { data[i] = pad; pad = (pad == 0xEC) ? 0x11 : 0xEC }

        let ec = reedSolomon(data: data, ecCount: spec.ecCW)
        let allCW = data + ec
        let size = spec.size
        var m = [[Bool]](repeating: [Bool](repeating: false, count: size), count: size)
        var reserved = [[Bool]](repeating: [Bool](repeating: false, count: size), count: size)

        func set(_ r: Int, _ c: Int, _ dark: Bool, reserve: Bool = true) {
            guard r >= 0, r < size, c >= 0, c < size else { return }
            m[r][c] = dark
            if reserve { reserved[r][c] = true }
        }
        func finder(_ r0: Int, _ c0: Int) {
            for r in -1...7 {
                for c in -1...7 {
                    let inBox = (0...6).contains(r) && (0...6).contains(c)
                    let dark = inBox && (r == 0 || r == 6 || c == 0 || c == 6 || ((2...4).contains(r) && (2...4).contains(c)))
                    set(r0 + r, c0 + c, dark)
                }
            }
        }
        finder(0, 0); finder(0, size - 7); finder(size - 7, 0)
        for i in 8..<(size - 8) {
            set(6, i, i % 2 == 0)
            set(i, 6, i % 2 == 0)
        }
        if !spec.align.isEmpty {
            let ac = spec.align[1]
            for r in -2...2 {
                for c in -2...2 {
                    let dark = max(abs(r), abs(c)) != 1
                    set(ac + r, ac + c, dark)
                }
            }
        }
        set(size - 8, 8, true)           // dark module
        // Reserve format info strips
        for i in 0...8 {
            if !reserved[8][i] { set(8, i, false) }
            if !reserved[i][8] { set(i, 8, false) }
        }
        for i in 0..<8 {
            if !reserved[8][size - 1 - i] { set(8, size - 1 - i, false) }
            if !reserved[size - 1 - i][8] { set(size - 1 - i, 8, false) }
        }

        // Place data bits in zig-zag columns (mask 0: (r + c) % 2 == 0).
        var bitIdx = 0
        let totalBits = allCW.count * 8
        var up = true
        var col = size - 1
        while col > 0 {
            if col == 6 { col -= 1 }
            let rows = up ? Array(stride(from: size - 1, through: 0, by: -1)) : Array(0..<size)
            for r in rows {
                for dx in 0...1 {
                    let c = col - dx
                    if reserved[r][c] { continue }
                    var dark = false
                    if bitIdx < totalBits {
                        dark = ((allCW[bitIdx / 8] >> (7 - (bitIdx % 8))) & 1) != 0
                        bitIdx += 1
                    }
                    if (r + c) % 2 == 0 { dark.toggle() }
                    m[r][c] = dark
                }
            }
            col -= 2
            up.toggle()
        }

        // Format info for EC Level L (01) + Mask 0 (000) -> 0x77C4 after BCH + XOR mask 0x5412.
        let fmt = 0x77C4
        for i in 0..<15 {
            let dark = ((fmt >> i) & 1) != 0
            // Vertical copy (top-left) + horizontal copy (top-left)
            if i < 6 { m[i][8] = dark }
            else if i == 6 { m[7][8] = dark }
            else if i == 7 { m[8][8] = dark }
            else if i == 8 { m[8][7] = dark }
            else { m[8][14 - i] = dark }
            // Bottom-left vertical + top-right horizontal copy
            if i < 8 { m[8][size - 1 - i] = dark }
            else { m[size - 15 + i][8] = dark }
        }
        return m
    }

    private static func gfMul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        var x = Int(a), y = Int(b), r = 0
        for _ in 0..<8 {
            if (y & 1) != 0 { r ^= x }
            x <<= 1
            if (x & 0x100) != 0 { x ^= 0x11D }
            y >>= 1
        }
        return UInt8(r)
    }

    private static func reedSolomon(data: [UInt8], ecCount: Int) -> [UInt8] {
        var gen: [UInt8] = [1]
        var root: UInt8 = 1
        for _ in 0..<ecCount {
            var next = [UInt8](repeating: 0, count: gen.count + 1)
            for i in 0..<gen.count {
                next[i] ^= gen[i]
                next[i + 1] ^= gfMul(gen[i], root)
            }
            gen = next
            root = gfMul(root, 2)
        }
        var rem = [UInt8](repeating: 0, count: ecCount)
        for byte in data {
            let factor = byte ^ rem[0]
            rem.removeFirst()
            rem.append(0)
            for i in 0..<ecCount {
                rem[i] ^= gfMul(gen[i + 1], factor)
            }
        }
        return rem
    }
}
