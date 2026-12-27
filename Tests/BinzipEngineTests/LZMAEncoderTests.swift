import XCTest
@testable import BinzipEngine

/// LZMA2 / XZ encoder round trips and interop with xz and Python's lzma module.
final class LZMAEncoderTests: XCTestCase {
    func lzma2(_ data: [UInt8], level: Int, fit: Bool = true) throws -> ([UInt8], UInt8) {
        var o = LZMAEncoderOptions(level: level)
        if fit { o.fit(inputSize: Int64(data.count)) }
        let sink = MemoryWriteStream()
        let enc = LZMA2EncodeStream(sink, options: o)
        // uneven writes exercise the window handling
        var off = 0, step = 1
        while off < data.count {
            let n = min(step, data.count - off)
            try data[off..<off + n].withUnsafeBytes { try enc.write($0) }
            off += n
            step = step * 3 + 7
        }
        try enc.finish()
        return (sink.data, enc.dictionaryProperty)
    }

    func decodeLZMA2(_ packed: [UInt8], _ prop: UInt8) throws -> [UInt8] {
        try LZMA2DecodeStream(MemoryReadStream(packed), dictionarySize: LZMA2DecodeStream.dictionarySize(property: prop)).readAll()
    }

    static let mixed: [UInt8] = {
        // text, incompressible noise, long runs and repeats at odd distances
        var d = TestData.text(150_000)
        d += TestData.random(90_000, seed: 9)
        d += [UInt8](repeating: 0x41, count: 70_000)
        d += Array(d[1000..<41_000])
        d += TestData.random(3000, seed: 3) + Array(d[5..<6000]) + TestData.text(20_000)
        return d
    }()

    func testRoundTripAllLevels() throws {
        for level in 0...9 {
            let (packed, prop) = try lzma2(LZMAEncoderTests.mixed, level: level)
            XCTAssertEqual(try decodeLZMA2(packed, prop), LZMAEncoderTests.mixed, "level \(level)")
            XCTAssertLessThan(packed.count, LZMAEncoderTests.mixed.count * 6 / 10, "level \(level)")
        }
    }

    func testPortableLog2() {
        for x in [1.0 / 256, 0.004, 0.1, 0.5, 0.75, 0.99, 1.0, 3.0, 1e6] {
            XCTAssertEqual(LZMA2EncodeStream.log2(x), log2(x), accuracy: 1e-9, "\(x)")
        }
    }

    func testSmallAndEdgeInputs() throws {
        let inputs: [[UInt8]] = [[], [7], [1, 2], [0, 0, 0], Array("abcabcabcabc".utf8), [UInt8](repeating: 0, count: 1000),
                                 TestData.random(10, seed: 1), TestData.random(70_000, seed: 2)]
        for d in inputs {
            for level in [0, 3, 6, 9] {
                let (packed, prop) = try lzma2(d, level: level)
                XCTAssertEqual(try decodeLZMA2(packed, prop), d, "\(d.count) bytes, level \(level)")
            }
        }
    }

    func testChunkingAndStoredChunks() throws {
        // > 2 MiB to cross LZMA2 chunk limits; noise in the middle forces stored chunks and state resets.
        var d = TestData.text(1_500_000)
        d += TestData.random(300_000, seed: 5)
        d += TestData.text(1_200_000)
        d += Array(d[0..<400_000])
        for level in [1, 6] {
            let (packed, prop) = try lzma2(d, level: level, fit: false)
            XCTAssertEqual(try decodeLZMA2(packed, prop), d, "level \(level)")
        }
    }

    func testSmallDictionarySlidesWindow() throws {
        var o = LZMAEncoderOptions(level: 6)
        o.dictionarySize = 64 * 1024
        let d = TestData.text(2_000_000) + TestData.random(200_000) + TestData.text(600_000)
        let sink = MemoryWriteStream()
        let enc = LZMA2EncodeStream(sink, options: o)
        try d.withUnsafeBytes { try enc.write($0) }
        try enc.finish()
        XCTAssertEqual(try decodeLZMA2(sink.data, enc.dictionaryProperty), d)
    }

    func xz(_ data: [UInt8], level: Int) throws -> [UInt8] {
        let sink = MemoryWriteStream()
        var o = LZMAEncoderOptions(level: level)
        o.fit(inputSize: Int64(data.count))
        let w = try XZWriteStream(sink, options: o)
        try w.write(data)
        try w.finish()
        return sink.data
    }

    func testXZRoundTrip() throws {
        for d in [[], [42], TestData.text(100_000), LZMAEncoderTests.mixed] {
            let packed = try xz(d, level: 6)
            XCTAssertEqual(try XZDecodeStream(MemoryReadStream(packed)).readAll(), d)
        }
    }

    // MARK: interop

    static func tool(_ names: [String]) -> String? {
        var candidates = names
        if names.contains(where: { $0.hasSuffix("/7z") || $0.hasSuffix("/7zz") }),
           let exe = ProcessInfo.processInfo.environment["BINZIP_7Z"],
           (exe as NSString).isAbsolutePath {
            candidates.insert(exe, at: 0)
        }
        #if os(Windows)
        let path = ProcessInfo.processInfo.environment["Path"] ?? ProcessInfo.processInfo.environment["PATH"] ?? ""
        for name in Set(names.map { URL(fileURLWithPath: $0).lastPathComponent }) {
            let executables = name == "7zz" ? ["7zz.exe", "7z.exe"] :
                name == "python3" ? ["python3.exe", "python.exe"] : [name + ".exe"]
            for directory in path.split(separator: ";") {
                for executable in executables {
                    candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent(executable).path)
                }
            }
        }
        #endif
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    @discardableResult
    static func run(_ tool: String, _ args: [String], input: String? = nil, stdout: URL? = nil) throws -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let stdin = Pipe()
        p.standardInput = stdin
        if let o = stdout {
            FileManager.default.createFile(atPath: o.path, contents: nil)
            p.standardOutput = try FileHandle(forWritingTo: o)
        } else {
            p.standardOutput = FileHandle.nullDevice
        }
        // Keep external codec diagnostics available when a tool exits unsuccessfully.
        p.standardError = FileHandle.standardError
        try p.run()
        if let text = input { stdin.fileHandleForWriting.write(Data((text + "\n").utf8)) }
        try stdin.fileHandleForWriting.close()
        p.waitUntilExit()
        return p.terminationStatus
    }

    func testPythonLZMAReadsOurXZ() throws {
        guard let python = LZMAEncoderTests.tool(["/usr/bin/python3", "/opt/homebrew/bin/python3", "/usr/local/bin/python3"]) else {
            throw XCTSkip("python3 not installed")
        }
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, d) in [("empty", [UInt8]()), ("mixed", LZMAEncoderTests.mixed), ("text", TestData.text(400_000))] {
            let packed = dir.appendingPathComponent("\(name).xz")
            try Data(try xz(d, level: 6)).write(to: packed)
            let out = dir.appendingPathComponent("\(name).out")
            let script = "import lzma,sys; open(sys.argv[2],'wb').write(lzma.open(sys.argv[1]).read())"
            XCTAssertEqual(try LZMAEncoderTests.run(python, ["-I", "-c", script, packed.path, out.path]), 0, name)
            XCTAssertEqual(try Array(Data(contentsOf: out)), d, name)
        }
    }

    func testXZToolReadsOurXZ() throws {
        guard let xzTool = LZMAEncoderTests.tool(["/opt/homebrew/bin/xz", "/usr/local/bin/xz", "/usr/bin/xz"]) else {
            throw XCTSkip("xz not installed")
        }
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let packed = dir.appendingPathComponent("mixed.xz")
        try Data(try xz(LZMAEncoderTests.mixed, level: 9)).write(to: packed)
        let out = dir.appendingPathComponent("mixed.out")
        XCTAssertEqual(try LZMAEncoderTests.run(xzTool, ["-dc", packed.path], stdout: out), 0)
        XCTAssertEqual(try Array(Data(contentsOf: out)), LZMAEncoderTests.mixed)
    }

    /// Level 6 should land close to `xz -6` on text.
    func testRatioComparedToXZ() throws {
        guard let xzTool = LZMAEncoderTests.tool(["/opt/homebrew/bin/xz", "/usr/local/bin/xz", "/usr/bin/xz"]) else {
            throw XCTSkip("xz not installed")
        }
        // real text: this package's own Swift sources, plus the text fixture
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        var sources: [UInt8] = []
        if let en = FileManager.default.enumerator(at: root.appendingPathComponent("Sources"), includingPropertiesForKeys: nil) {
            for case let u as URL in en where u.pathExtension == "swift" {
                sources += try Array(Data(contentsOf: u))
            }
        }
        let fixture = try Array(Data(contentsOf: TestData.fixture("text.txt")))
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, d) in [("sources", sources), ("text.txt", fixture)] where !d.isEmpty {
            let raw = dir.appendingPathComponent(name)
            try Data(d).write(to: raw)
            let ref = dir.appendingPathComponent(name + ".ref.xz")
            XCTAssertEqual(try LZMAEncoderTests.run(xzTool, ["-6", "-c", raw.path], stdout: ref), 0)
            let theirs = try Data(contentsOf: ref).count
            let ours = try xz(d, level: 6).count
            print("ratio \(name): \(d.count) bytes, ours \(ours), xz -6 \(theirs) (\(String(format: "%.3f", Double(ours) / Double(theirs))))")
            XCTAssertLessThanOrEqual(Double(ours), Double(theirs) * 1.15, name)
        }
    }
}
