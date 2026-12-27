import XCTest
@testable import BinzipEngine

final class DecoderOptimizationTests: XCTestCase {
    private func read(_ stream: ReadStream, chunk: Int) throws -> [UInt8] {
        var output: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: chunk)
        while true {
            let count = try buffer.withUnsafeMutableBytes { try stream.read(into: $0) }
            if count == 0 { return output }
            output.append(contentsOf: buffer[..<count])
        }
    }

    func testStoredDeflateAcrossInputOutputAndWindowBoundaries() throws {
        let input = TestData.random(140_003)
        var packed: [UInt8] = []
        for offset in stride(from: 0, to: input.count, by: 32749) {
            let count = min(32749, input.count - offset)
            let inverse = count ^ 0xffff
            packed += [offset + count == input.count ? 1 : 0, UInt8(count & 255), UInt8(count >> 8),
                       UInt8(inverse & 255), UInt8(inverse >> 8)]
            packed += input[offset..<offset + count]
        }
        let trailer: [UInt8] = [0xde, 0xad, 0xbe, 0xef]
        for chunk in [1, 17, 65536] {
            for outputChunk in [7, 65537] {
                let source = FragmentedInput(packed + trailer, chunk: chunk)
                let decoder = InflateStream(source)
                XCTAssertEqual(try read(decoder, chunk: outputChunk), input)
                XCTAssertEqual(try decoder.takeUnusedInput() + source.readAll(), trailer)
            }
        }
        XCTAssertThrowsError(try Inflate.decompress(Array(packed.dropLast())))
    }

    func testStoredLZMA2DictionaryWrapAndExactConsumption() throws {
        let input = TestData.random(140_003)
        var packed: [UInt8] = []
        for offset in stride(from: 0, to: input.count, by: 65536) {
            let count = min(65536, input.count - offset)
            packed += [offset == 0 ? 1 : 2, UInt8((count - 1) >> 8), UInt8((count - 1) & 255)]
            packed += input[offset..<offset + count]
        }
        let truncated = Array(packed.dropLast())
        packed.append(0)
        let trailer: [UInt8] = [0xde, 0xad, 0xbe, 0xef]
        for chunk in [1, 17, 65536] {
            for outputChunk in [7, 65537] {
                let source = FragmentedInput(packed + trailer, chunk: chunk)
                let decoder = LZMA2DecodeStream(source, dictionarySize: 4096)
                XCTAssertEqual(try read(decoder, chunk: outputChunk), input)
                XCTAssertEqual(decoder.inputConsumed, Int64(packed.count))
                XCTAssertEqual(try decoder.remainingBuffered() + source.readAll(), trailer)
            }
        }
        XCTAssertThrowsError(try LZMA2DecodeStream(MemoryReadStream(truncated), dictionarySize: 4096).readAll())

        // Verify the ring's contents as well as output; later compressed chunks
        // may refer back to any of these stored bytes.
        let core = LZMACore(dictSize: 4096)
        var output = [UInt8](repeating: 0, count: input.count)
        output.withUnsafeMutableBufferPointer { out in
            input.withUnsafeBytes { core.putUncompressed($0, into: out.baseAddress!) }
        }
        XCTAssertEqual(output, input)
        XCTAssertEqual(core.totalPos, Int64(input.count))
        for position in (input.count - 4096)..<input.count {
            XCTAssertEqual(core.dict[position % 4096], input[position])
        }
    }

    func testByteInputBulkReadTracksPartialConsumption() throws {
        let bytes = TestData.random(70_003)
        let input = ByteInput(FragmentedInput(bytes, chunk: 17))
        XCTAssertEqual(try input.bytes(0), [])
        XCTAssertEqual(try input.byte(), bytes[0])
        XCTAssertEqual(try input.bytes(70_000), Array(bytes[1..<70_001]))
        XCTAssertEqual(input.consumed, 70_001)
        XCTAssertThrowsError(try input.bytes(3))
        XCTAssertEqual(input.consumed, Int64(bytes.count))
    }

    func testOverlappingMatchesAcrossReadAndDictionaryBoundaries() throws {
        let pattern = TestData.random(17)
        let block = TestData.random(32_000)
        let inputs = [[UInt8](repeating: 42, count: 160_000),
                      Array(repeating: pattern, count: 10_000).flatMap { $0 },
                      block + block + block + block + block]
        for input in inputs {
            let packed = try Deflate.compress(input, level: 6)
            for chunk in [3, 17, 65537] {
                XCTAssertEqual(try read(InflateStream(MemoryReadStream(packed)), chunk: chunk), input)
            }
        }
    }
}

private final class FragmentedInput: ReadStream {
    private let base: MemoryReadStream
    private let chunk: Int
    init(_ bytes: [UInt8], chunk: Int) { base = MemoryReadStream(bytes); self.chunk = chunk }
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        try base.read(into: UnsafeMutableRawBufferPointer(rebasing: buffer[..<min(chunk, buffer.count)]))
    }
}
