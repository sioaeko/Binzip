// SPDX-License-Identifier: MIT
// BinzipEngine - CRC-32 (IEEE 802.3, reflected) with slicing-by-16, CRC-32/BZIP2 and CRC-64/XZ
// with sliced tables, and CRC-32 combination for units checksummed in parallel.

/// Sliced lookup tables, built once and kept for the life of the process.
private enum CRCTables {
    /// crc32[k * 256 + b]: CRC-32 state after byte `b` followed by `k` zero bytes (16 slices).
    static let crc32: UnsafePointer<UInt32> = {
        let t = UnsafeMutablePointer<UInt32>.allocate(capacity: 16 * 256)
        for i in 0..<256 {
            var c = UInt32(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
            t[i] = c
        }
        for k in 1..<16 {
            for i in 0..<256 {
                let previous = t[(k - 1) * 256 + i]
                t[k * 256 + i] = t[Int(previous & 0xFF)] ^ (previous >> 8)
            }
        }
        return UnsafePointer(t)
    }()

    /// bzip2[k * 256 + b]: MSB-first CRC state after byte `b` followed by `k` zero bytes (4 slices).
    static let bzip2: UnsafePointer<UInt32> = {
        let t = UnsafeMutablePointer<UInt32>.allocate(capacity: 4 * 256)
        for i in 0..<256 {
            var c = UInt32(i) << 24
            for _ in 0..<8 { c = (c & 0x8000_0000) != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
            t[i] = c
        }
        for k in 1..<4 {
            for i in 0..<256 {
                let previous = t[(k - 1) * 256 + i]
                t[k * 256 + i] = (previous << 8) ^ t[Int(previous >> 24)]
            }
        }
        return UnsafePointer(t)
    }()

    /// crc64[k * 256 + b]: CRC-64/XZ state after byte `b` followed by `k` zero bytes (8 slices).
    static let crc64: UnsafePointer<UInt64> = {
        let t = UnsafeMutablePointer<UInt64>.allocate(capacity: 8 * 256)
        for i in 0..<256 {
            var c = UInt64(i)
            for _ in 0..<8 { c = (c & 1) != 0 ? 0xC96C_5795_D787_0F42 ^ (c >> 1) : c >> 1 }
            t[i] = c
        }
        for k in 1..<8 {
            for i in 0..<256 {
                let previous = t[(k - 1) * 256 + i]
                t[k * 256 + i] = t[Int(previous & 0xFF)] ^ (previous >> 8)
            }
        }
        return UnsafePointer(t)
    }()
}

public struct CRC32 {
    private var crc: UInt32 = 0xFFFF_FFFF

    public init() {}

    public var value: UInt32 { crc ^ 0xFFFF_FFFF }

    public mutating func update(_ buffer: UnsafeRawBufferPointer) {
        guard var p = buffer.baseAddress else { return }
        var n = buffer.count
        var c = crc
        let t = CRCTables.crc32
        // Sixteen bytes per step: each byte indexes the table for its distance from the
        // end of the group, and the sixteen lookups are independent of one another.
        while n >= 16 {
            let w0 = UInt32(littleEndian: p.loadUnaligned(as: UInt32.self)) ^ c
            let w1 = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
            let w2 = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            let w3 = UInt32(littleEndian: p.loadUnaligned(fromByteOffset: 12, as: UInt32.self))
            let a0: UInt32 = t[15 * 256 + Int(w0 & 0xFF)] ^ t[14 * 256 + Int((w0 >> 8) & 0xFF)]
            let a1: UInt32 = t[13 * 256 + Int((w0 >> 16) & 0xFF)] ^ t[12 * 256 + Int(w0 >> 24)]
            let b0: UInt32 = t[11 * 256 + Int(w1 & 0xFF)] ^ t[10 * 256 + Int((w1 >> 8) & 0xFF)]
            let b1: UInt32 = t[9 * 256 + Int((w1 >> 16) & 0xFF)] ^ t[8 * 256 + Int(w1 >> 24)]
            let c0: UInt32 = t[7 * 256 + Int(w2 & 0xFF)] ^ t[6 * 256 + Int((w2 >> 8) & 0xFF)]
            let c1: UInt32 = t[5 * 256 + Int((w2 >> 16) & 0xFF)] ^ t[4 * 256 + Int(w2 >> 24)]
            let d0: UInt32 = t[3 * 256 + Int(w3 & 0xFF)] ^ t[2 * 256 + Int((w3 >> 8) & 0xFF)]
            let d1: UInt32 = t[1 * 256 + Int((w3 >> 16) & 0xFF)] ^ t[Int(w3 >> 24)]
            c = (a0 ^ a1) ^ (b0 ^ b1) ^ (c0 ^ c1) ^ (d0 ^ d1)
            p += 16
            n &-= 16
        }
        while n > 0 {
            c = t[Int((c ^ UInt32(p.load(as: UInt8.self))) & 0xFF)] ^ (c >> 8)
            p += 1
            n &-= 1
        }
        crc = c
    }

    public mutating func update(_ bytes: [UInt8]) {
        bytes.withUnsafeBytes { update($0) }
    }

    @inline(__always)
    public mutating func update(byte: UInt8) {
        crc = CRCTables.crc32[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }

    public static func checksum(_ bytes: [UInt8]) -> UInt32 {
        var c = CRC32()
        c.update(bytes)
        return c.value
    }

    /// Raw table step used by ZipCrypto key updates.
    @inline(__always)
    static func step(_ crc: UInt32, _ byte: UInt8) -> UInt32 {
        CRCTables.crc32[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }

    /// x^(2^k) mod P for k = 0...63, in the reflected bit order the CRC uses.
    private static let powerOfX: [UInt32] = {
        var p = [UInt32](repeating: 0, count: 64)
        p[0] = 0x4000_0000 // x^1
        for k in 1..<64 { p[k] = multiplyModP(p[k - 1], p[k - 1]) }
        return p
    }()

    /// Product of two polynomials over GF(2) modulo the CRC polynomial (bit 31 is x^0).
    private static func multiplyModP(_ a: UInt32, _ b: UInt32) -> UInt32 {
        var product: UInt32 = 0
        var b = b
        var bit: UInt32 = 0x8000_0000
        while bit != 0 {
            if a & bit != 0 { product ^= b }
            b = (b & 1) != 0 ? (b >> 1) ^ 0xEDB8_8320 : b >> 1
            bit >>= 1
        }
        return product
    }

    /// CRC of the concatenation A + B from the CRC of A, the CRC of B and the length of B.
    /// Lets independent units be checksummed in parallel and folded together in order.
    public static func combine(_ crcA: UInt32, _ crcB: UInt32, lengthB: Int64) -> UInt32 {
        if lengthB <= 0 { return crcA }
        // Appending B multiplies A's remainder by x^(8 * lengthB).
        var shift: UInt32 = 0x8000_0000 // x^0
        var bits = UInt64(lengthB) << 3
        var k = 0
        while bits != 0 {
            if bits & 1 != 0 { shift = multiplyModP(shift, powerOfX[k]) }
            bits >>= 1
            k += 1
        }
        return multiplyModP(shift, crcA) ^ crcB
    }
}

/// CRC-32 used by bzip2 (non-reflected, polynomial 0x04C11DB7).
struct CRC32BZip2 {
    var crc: UInt32 = 0xFFFF_FFFF
    var value: UInt32 { ~crc }

    @inline(__always)
    mutating func update(byte: UInt8) {
        crc = (crc << 8) ^ CRCTables.bzip2[Int((crc >> 24) ^ UInt32(byte))]
    }

    mutating func update(_ buffer: UnsafeRawBufferPointer) {
        guard var p = buffer.baseAddress else { return }
        var n = buffer.count
        var c = crc
        let t = CRCTables.bzip2
        while n >= 4 {
            let w = UInt32(bigEndian: p.loadUnaligned(as: UInt32.self)) ^ c
            let hi: UInt32 = t[3 * 256 + Int(w >> 24)] ^ t[2 * 256 + Int((w >> 16) & 0xFF)]
            let lo: UInt32 = t[1 * 256 + Int((w >> 8) & 0xFF)] ^ t[Int(w & 0xFF)]
            c = hi ^ lo
            p += 4
            n &-= 4
        }
        while n > 0 {
            c = (c << 8) ^ t[Int((c >> 24) ^ UInt32(p.load(as: UInt8.self)))]
            p += 1
            n &-= 1
        }
        crc = c
    }

    /// Adds `count` copies of one byte (a run in bzip2's first run-length stage).
    mutating func updateRun(_ value: UInt8, count: Int) {
        var c = crc
        let t = CRCTables.bzip2
        let v = UInt32(value)
        var left = count
        while left > 0 {
            c = (c << 8) ^ t[Int((c >> 24) ^ v)]
            left &-= 1
        }
        crc = c
    }
}

/// CRC-64 (ECMA-182, as used by .xz).
struct CRC64 {
    private var crc: UInt64 = ~0
    var value: UInt64 { ~crc }

    mutating func update(_ buffer: UnsafeRawBufferPointer) {
        guard var p = buffer.baseAddress else { return }
        var n = buffer.count
        var c = crc
        let t = CRCTables.crc64
        while n >= 8 {
            let w = UInt64(littleEndian: p.loadUnaligned(as: UInt64.self)) ^ c
            let a: UInt64 = t[7 * 256 + Int(w & 0xFF)] ^ t[6 * 256 + Int((w >> 8) & 0xFF)]
            let b: UInt64 = t[5 * 256 + Int((w >> 16) & 0xFF)] ^ t[4 * 256 + Int((w >> 24) & 0xFF)]
            let d: UInt64 = t[3 * 256 + Int((w >> 32) & 0xFF)] ^ t[2 * 256 + Int((w >> 40) & 0xFF)]
            let e: UInt64 = t[1 * 256 + Int((w >> 48) & 0xFF)] ^ t[Int(w >> 56)]
            c = (a ^ b) ^ (d ^ e)
            p += 8
            n &-= 8
        }
        while n > 0 {
            c = t[Int((c ^ UInt64(p.load(as: UInt8.self))) & 0xFF)] ^ (c >> 8)
            p += 1
            n &-= 1
        }
        crc = c
    }
}
