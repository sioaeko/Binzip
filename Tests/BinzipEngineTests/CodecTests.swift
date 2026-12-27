import XCTest
@testable import BinzipEngine
#if canImport(Compression)
import Compression
#endif

final class CodecTests: XCTestCase {
    func testCRC32() {
        XCTAssertEqual(CRC32.checksum(Array("123456789".utf8)), 0xCBF4_3926)
        XCTAssertEqual(CRC32.checksum([]), 0)
        let big = TestData.random(100_003)
        var a = CRC32()
        a.update(Array(big[0..<5]))
        a.update(Array(big[5...]))
        XCTAssertEqual(a.value, CRC32.checksum(big))
    }

    func testDeflateRoundTripAllLevels() throws {
        let inputs: [[UInt8]] = [
            [], [65], Array("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".utf8),
            TestData.text(300_000), TestData.random(150_000),
            [UInt8](repeating: 0, count: 200_000),
            TestData.text(70_000) + TestData.random(70_000) + TestData.text(70_000),
        ]
        for level in 0...9 {
            for input in inputs {
                let packed = try Deflate.compress(input, level: level)
                let unpacked = try Inflate.decompress(packed)
                XCTAssertEqual(unpacked, input, "level \(level) size \(input.count)")
            }
        }
    }

    func testDeflateCompresses() throws {
        let text = TestData.text(500_000)
        let packed = try Deflate.compress(text, level: 6)
        XCTAssertLessThan(packed.count, text.count / 3)
        let random = TestData.random(100_000)
        let packedRandom = try Deflate.compress(random, level: 9)
        XCTAssertLessThan(packedRandom.count, random.count + 100) // stored fallback
    }

    func testInflateSmallReads() throws {
        let text = TestData.text(100_000)
        let packed = try Deflate.compress(text, level: 9)
        let s = InflateStream(MemoryReadStream(packed))
        var out: [UInt8] = []
        var buf = [UInt8](repeating: 0, count: 7)
        while true {
            let n = try buf.withUnsafeMutableBytes { try s.read(into: $0) }
            if n == 0 { break }
            out.append(contentsOf: buf[0..<n])
        }
        XCTAssertEqual(out, text)
    }

    func testInflateRejectsGarbage() {
        XCTAssertThrowsError(try Inflate.decompress([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
        let packed = try! Deflate.compress(TestData.text(10_000), level: 6)
        XCTAssertThrowsError(try Inflate.decompress(Array(packed[0..<packed.count / 2])))
    }

    #if canImport(Compression)
    /// Cross-checks against Apple's zlib (raw deflate) in both directions.
    func testInteropWithSystemZlib() throws {
        let input = TestData.text(400_000) + TestData.random(20_000)
        // ours -> system
        let ours = try Deflate.compress(input, level: 6)
        let decoded = try systemInflate(ours, expected: input.count)
        XCTAssertEqual(decoded, input)
        // system -> ours
        let theirs = systemDeflate(input)
        XCTAssertEqual(try Inflate.decompress(theirs), input)
    }

    private func systemDeflate(_ input: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: input.count + 1024)
        let n = compression_encode_buffer(&out, out.count, input, input.count, nil, COMPRESSION_ZLIB)
        return Array(out[0..<n])
    }

    private func systemInflate(_ input: [UInt8], expected: Int) throws -> [UInt8] {
        var out = [UInt8](repeating: 0, count: expected + 16)
        let n = compression_decode_buffer(&out, out.count, input, input.count, nil, COMPRESSION_ZLIB)
        return Array(out[0..<n])
    }
    #endif

    func testDeflatePerformanceSmoke() throws {
        let data = TestData.text(4_000_000)
        let start = Date()
        let packed = try Deflate.compress(data, level: 6)
        let mid = Date()
        let back = try Inflate.decompress(packed)
        let end = Date()
        XCTAssertEqual(back.count, data.count)
        print("deflate 4MB: \(mid.timeIntervalSince(start))s, inflate: \(end.timeIntervalSince(mid))s, ratio \(Double(packed.count) / Double(data.count))")
    }
}

final class BZip2EncoderTests: XCTestCase {
    func testRoundTrip() throws {
        let inputs: [[UInt8]] = [[], [7], [UInt8](repeating: 0, count: 300_000), TestData.text(1_200_000), TestData.random(150_000),
                                 Array("abababababababababababab".utf8), [UInt8](repeating: 65, count: 1000) + TestData.random(100)]
        for (i, input) in inputs.enumerated() {
            for level in [1, 9] {
                let packed = try BZip2.compress(input, level: level)
                XCTAssertEqual(try BZip2DecodeStream(MemoryReadStream(packed)).readAll(), input, "input \(i) level \(level)")
            }
        }
        let text = TestData.text(500_000)
        XCTAssertLessThan(try BZip2.compress(text).count, text.count / 3)
    }

    func testRotationSort() {
        let data = Array("banana".utf8)
        let sa = BZip2WriteStream.sortRotations(data)
        let rotations = sa.map { s in Array(data[Int(s)...] + data[..<Int(s)]) }
        XCTAssertEqual(rotations, rotations.sorted { $0.lexicographicallyPrecedes($1) })
    }
}
