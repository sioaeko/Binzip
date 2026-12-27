import XCTest
@testable import BinzipEngine

final class CompressionOptimizationTests: XCTestCase {
    func testHuffmanPreservesTieOrdering() {
        // Independent reference using the original repeatedly sorted tree.
        // Matching lengths protects compressed size and byte determinism when
        // frequencies tie between leaves and newly merged nodes.
        func reference(_ frequencies: [Int]) -> [UInt8] {
            let used = frequencies.indices.filter { frequencies[$0] > 0 }
            var weights = used.map { frequencies[$0] }
            var parents = [Int](repeating: -1, count: used.count)
            var active = Array(used.indices)
            while active.count > 1 {
                active.sort { weights[$0] == weights[$1] ? $0 < $1 : weights[$0] < weights[$1] }
                let a = active.removeFirst(), b = active.removeFirst()
                parents[a] = weights.count
                parents[b] = weights.count
                weights.append(weights[a] + weights[b])
                parents.append(-1)
                active.append(weights.count - 1)
            }
            var result = [UInt8](repeating: 0, count: frequencies.count)
            for (node, symbol) in used.enumerated() {
                var current = node, depth = 0
                while parents[current] >= 0 {
                    current = parents[current]
                    depth += 1
                }
                result[symbol] = UInt8(max(1, depth))
            }
            return result
        }

        for count in [19, 30, 286] {
            for seed in 0..<12 {
                let frequencies = TestData.random(count, seed: UInt64(seed + 1)).map {
                    seed == 0 ? 1 : Int($0) % (seed + 2)
                }
                XCTAssertEqual(huffmanLengths(frequencies, limit: 15), reference(frequencies))
            }
        }
    }

    func testDeflateMatchesAcrossWordAndWindowBoundaries() throws {
        let pattern = TestData.random(300, seed: 42)
        var input: [UInt8] = []
        for _ in 0..<4 {
            for length in 0...258 {
                input += pattern
                input += pattern.prefix(length)
                input.append(pattern[length] ^ 0xFF)
            }
        }
        for level in [1, 6, 9] {
            let whole = try Deflate.compress(input, level: level)
            var fragmented: [UInt8] = []
            let encoder = DeflateEncoder(level: level) { fragmented.append(contentsOf: $0) }
            try input.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let end = min(offset + 251, bytes.count)
                    try encoder.write(UnsafeRawBufferPointer(rebasing: bytes[offset..<end]))
                    offset = end
                }
            }
            try encoder.finish()
            XCTAssertEqual(fragmented, whole, "level \(level)")
            XCTAssertEqual(try Inflate.decompress(whole), input, "level \(level)")
        }
    }

    func testLZMAOptimalPricesForAllPositionBits() throws {
        let input = TestData.text(30_000) + TestData.random(15_000, seed: 17) + TestData.text(30_000)
        for positionBits in 0...4 {
            var options = LZMAEncoderOptions(level: 6)
            options.dictionarySize = 4096
            options.pb = positionBits
            options.lc = 2
            options.lp = 1
            let output = MemoryWriteStream()
            let encoder = LZMA2EncodeStream(output, options: options)
            try input.withUnsafeBytes { try encoder.write($0) }
            try encoder.finish()
            let dictionarySize = try LZMA2DecodeStream.dictionarySize(property: encoder.dictionaryProperty)
            let decoded = try LZMA2DecodeStream(MemoryReadStream(output.data), dictionarySize: dictionarySize).readAll()
            XCTAssertEqual(decoded, input, "pb \(positionBits)")
        }
    }
}
