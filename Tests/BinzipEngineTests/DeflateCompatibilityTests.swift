import XCTest
@testable import BinzipEngine

final class DeflateCompatibilityTests: XCTestCase {
    func testLimitedHuffmanTreeIsComplete() {
        for (limit, symbols) in [(7, 19), (15, 24), (17, 26)] {
            var frequencies = [Int](repeating: 0, count: symbols + 3)
            frequencies[0] = 1
            frequencies[1] = 1
            for i in 2..<symbols { frequencies[i] = frequencies[i - 1] + frequencies[i - 2] }
            let lengths = huffmanLengths(frequencies, limit: limit)
            var slots = 0
            for i in 0..<symbols {
                XCTAssertTrue((1...limit).contains(Int(lengths[i])))
                slots += 1 << (limit - Int(lengths[i]))
            }
            XCTAssertEqual(slots, 1 << limit, "limit \(limit)")
            XCTAssertTrue(lengths.suffix(3).allSatisfy { $0 == 0 })
        }
    }

    func testSkewedInputWithIndependentZlibAndZipReader() throws {
        guard let python = LZMAEncoderTests.tool(["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]) else {
            throw XCTSkip("python3 required for independent zlib/ZIP interoperability")
        }
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = TestData.fixture("regressions/deflate-length-limit.bin")
        let input = try Array(Data(contentsOf: fixture))
        for level in [1, 6, 9] {
            let packed = dir.appendingPathComponent("raw-\(level).deflate")
            try Data(Deflate.compress(input, level: level)).write(to: packed)
            let script = "import sys,zlib; assert zlib.decompress(open(sys.argv[1],'rb').read(),-15)==open(sys.argv[2],'rb').read()"
            XCTAssertEqual(try LZMAEncoderTests.run(python, ["-I", "-c", script, packed.path, fixture.path]), 0, "level \(level)")
        }
        let archive = dir.appendingPathComponent("plain.zip")
        let writer = try ZipWriter(url: archive)
        try writer.addFile(at: fixture, path: "skewed.bin")
        try writer.finish()
        let script = "import sys,zipfile; z=zipfile.ZipFile(sys.argv[1]); assert z.testzip() is None; assert z.read('skewed.bin')==open(sys.argv[2],'rb').read()"
        XCTAssertEqual(try LZMAEncoderTests.run(python, ["-I", "-c", script, archive.path, fixture.path]), 0)
    }
}
