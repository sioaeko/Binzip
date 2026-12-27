import XCTest
@testable import BinzipEngine

final class ChecksumTests: XCTestCase {
    // Bit-at-a-time references, written independently of the table code.
    private func crc32Step(_ state: UInt32, _ byte: UInt8) -> UInt32 {
        var c = state ^ UInt32(byte)
        for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 }
        return c
    }

    private func bzip2Step(_ state: UInt32, _ byte: UInt8) -> UInt32 {
        var c = state ^ (UInt32(byte) << 24)
        for _ in 0..<8 { c = (c & 0x8000_0000) != 0 ? (c << 1) ^ 0x04C1_1DB7 : c << 1 }
        return c
    }

    private func crc64Step(_ state: UInt64, _ byte: UInt8) -> UInt64 {
        var c = state ^ UInt64(byte)
        for _ in 0..<8 { c = (c & 1) != 0 ? (c >> 1) ^ 0xC96C_5795_D787_0F42 : c >> 1 }
        return c
    }

    func testCheckValues() {
        let check = Array("123456789".utf8)
        XCTAssertEqual(CRC32.checksum(check), 0xCBF4_3926)
        var b = CRC32BZip2()
        check.withUnsafeBytes { b.update($0) }
        XCTAssertEqual(b.value, 0xFC89_1918)
        var c = CRC64()
        check.withUnsafeBytes { c.update($0) }
        XCTAssertEqual(c.value, 0x995D_C9BB_DF19_39FA)
        XCTAssertEqual(CRC32().value, 0)
        XCTAssertEqual(CRC32BZip2().value, 0)
        XCTAssertEqual(CRC64().value, 0)
    }

    func testEveryLengthAndAlignmentMatchesBitwiseReference() {
        let data = TestData.random(1100 + 16, seed: 9)
        data.withUnsafeBytes { bytes in
            for offset in 0..<16 {
                var r32: UInt32 = 0xFFFF_FFFF, rbz: UInt32 = 0xFFFF_FFFF, r64: UInt64 = ~0
                for length in 0...1100 {
                    let slice = UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + length])
                    var a = CRC32()
                    a.update(slice)
                    var b = CRC32BZip2()
                    b.update(slice)
                    var c = CRC64()
                    c.update(slice)
                    if a.value != r32 ^ 0xFFFF_FFFF || b.value != ~rbz || c.value != ~r64 {
                        XCTFail("offset \(offset) length \(length)")
                        return
                    }
                    let next = data[offset + length]
                    r32 = crc32Step(r32, next)
                    rbz = bzip2Step(rbz, next)
                    r64 = crc64Step(r64, next)
                }
            }
        }
    }

    func testPiecesBytesAndRunsAgreeWithOnePass() {
        let data = TestData.random(70_001, seed: 3)
        var whole32 = CRC32(), wholeBz = CRC32BZip2(), whole64 = CRC64()
        data.withUnsafeBytes {
            whole32.update($0)
            wholeBz.update($0)
            whole64.update($0)
        }
        for piece in [1, 3, 15, 16, 17, 4099] {
            var a = CRC32(), b = CRC32BZip2(), c = CRC64()
            data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let n = min(piece, bytes.count - offset)
                    let part = UnsafeRawBufferPointer(rebasing: bytes[offset..<offset + n])
                    a.update(part)
                    b.update(part)
                    c.update(part)
                    offset += n
                }
            }
            XCTAssertEqual(a.value, whole32.value, "piece \(piece)")
            XCTAssertEqual(b.value, wholeBz.value, "piece \(piece)")
            XCTAssertEqual(c.value, whole64.value, "piece \(piece)")
        }
        var a = CRC32(), b = CRC32BZip2()
        for byte in data.prefix(5000) {
            a.update(byte: byte)
            b.update(byte: byte)
        }
        XCTAssertEqual(a.value, CRC32.checksum(Array(data.prefix(5000))))
        var expected = CRC32BZip2()
        data.prefix(5000).withUnsafeBytes { expected.update($0) }
        XCTAssertEqual(b.value, expected.value)

        // Runs: n copies of one byte, mixed with ordinary bytes.
        var runs = CRC32BZip2(), plain = CRC32BZip2()
        for (i, count) in [0, 1, 3, 4, 5, 255, 256, 259, 1000].enumerated() {
            let value = UInt8(truncatingIfNeeded: i &* 37 &+ 11)
            runs.updateRun(value, count: count)
            runs.update(byte: 0xA5)
            [UInt8](repeating: value, count: count).withUnsafeBytes { plain.update($0) }
            plain.update(byte: 0xA5)
        }
        XCTAssertEqual(runs.value, plain.value)
    }

    func testChecksumThroughputSmoke() {
        let data = [UInt8](repeating: 0x5A, count: 32 << 20)
        func rate(_ body: () -> Void) -> Double {
            var best = Double.infinity
            for _ in 0..<5 {
                let start = Date()
                body()
                best = min(best, Date().timeIntervalSince(start))
            }
            return Double(data.count) / 1_048_576 / best
        }
        let r32 = rate { _ = CRC32.checksum(data) }
        let rbz = rate {
            var c = CRC32BZip2()
            data.withUnsafeBytes { c.update($0) }
        }
        let r64 = rate {
            var c = CRC64()
            data.withUnsafeBytes { c.update($0) }
        }
        print(String(format: "checksums: CRC-32 %.0f MiB/s, bzip2 CRC %.0f MiB/s, CRC-64 %.0f MiB/s", r32, rbz, r64))
    }
}
