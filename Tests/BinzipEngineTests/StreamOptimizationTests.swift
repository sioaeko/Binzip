import XCTest
@testable import BinzipEngine

final class StreamOptimizationTests: XCTestCase {
    func testReadAllLimitDoesNotConsumeFollowingBytes() throws {
        let data = TestData.random(150_000)
        let stream = MemoryReadStream(data)
        XCTAssertEqual(try stream.readAll(limit: 0), [])
        XCTAssertEqual(try stream.readAll(limit: 4096), Array(data[..<4096]))
        XCTAssertEqual(try stream.readAll(limit: 70_000), Array(data[4096..<74_096]))
        XCTAssertEqual(try stream.readAll(), Array(data[74_096...]))
    }

    func testConcatenationKeepsStreamsOnEmptyReadAndReleasesConsumedStreams() throws {
        var first: MemoryReadStream? = MemoryReadStream([1, 2, 3])
        let isFirstAlive = { [weak first] in first != nil }
        let stream = ConcatReadStream([first!, MemoryReadStream([]), MemoryReadStream([4, 5])])
        first = nil
        XCTAssertEqual(try stream.read(into: UnsafeMutableRawBufferPointer(start: nil, count: 0)), 0)
        XCTAssertEqual(try stream.readAll(), [1, 2, 3, 4, 5])
        XCTAssertFalse(isFirstAlive())
    }

    func testManyConcatenatedStreamsAndSplitVolumeBoundaries() throws {
        let parts = (0..<4096).map { MemorySource([UInt8(truncatingIfNeeded: $0)]) }
        let multi = MultiFileSource(parts: parts)
        XCTAssertEqual(try multi.stream(from: 0).readAll(), (0..<4096).map { UInt8(truncatingIfNeeded: $0) })
        for offset in [0, 1, 2048, 4095, 4096] {
            XCTAssertEqual(multi.partIndex(for: Int64(offset)), min(offset, 4095))
        }
        let concat = ConcatReadStream(parts.map { MemoryReadStream($0.data) })
        XCTAssertEqual(try concat.readAll(), try multi.bytes(at: 0, count: 4096))
        let emptyParts = MultiFileSource(parts: [MemorySource([]), MemorySource([1]), MemorySource([]), MemorySource([2])])
        XCTAssertEqual(try emptyParts.stream(from: 0).readAll(), [1, 2])
    }

    func testTARIndexSkipsFileBodies() throws {
        let bytes = TestData.random(4 * 1024 * 1024)
        let output = MemoryWriteStream()
        let writer = TarWriter(output: output)
        try writer.add(path: "large.bin", size: Int64(bytes.count), mode: 0o644, mtime: Date(timeIntervalSince1970: 0), content: MemoryReadStream(bytes))
        try writer.add(path: "tail.txt", size: 3, mode: 0o644, mtime: Date(timeIntervalSince1970: 0), content: MemoryReadStream([1, 2, 3]))
        try writer.finish()
        let source = CountingSource(output.data)
        let reader = try TarReader(source: source, compression: nil, opener: { source.stream(from: 0) })
        XCTAssertEqual(reader.entries.map(\.path), ["large.bin", "tail.txt"])
        XCTAssertLessThan(source.bytesRead, 16 * 1024, "indexing must not read file payloads")
        XCTAssertEqual(try reader.openEntry(reader.entries[1], password: nil).readAll(), [1, 2, 3])
        XCTAssertEqual(try reader.openEntry(reader.entries[0], password: nil).readAll(), bytes)
    }

    func testTARIndexRetainsTruncatedEntry() throws {
        let output = MemoryWriteStream()
        let writer = TarWriter(output: output)
        try writer.add(path: "partial.bin", size: 1000, mode: 0o644, mtime: Date(timeIntervalSince1970: 0), content: MemoryReadStream([UInt8](repeating: 1, count: 1000)))
        try writer.finish()
        let source = MemorySource(Array(output.data.prefix(600)))
        let reader = try TarReader(source: source, compression: nil, opener: { source.stream(from: 0) })
        XCTAssertEqual(reader.entries.count, 1)
        XCTAssertThrowsError(try reader.openEntry(reader.entries[0], password: nil).readAll())
    }

    func testLargeWritesRemainCorrectAcrossFlushSplitAndPatch() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = TestData.random(3 * 1024 * 1024 + 17)
        let file = dir.appendingPathComponent("plain")
        let writer = try FileWriteStream(url: file)
        try writer.write([99])
        try writer.write(data)
        try writer.close()
        XCTAssertEqual(try Data(contentsOf: file), Data([99] + data))

        let split = try VolumeWriter(url: dir.appendingPathComponent("split"), splitSize: 700_000, naming: .numbered)
        try split.write([99])
        try split.write(data)
        try split.patch(disk: 0, offset: 699_999, bytes: [10, 11, 12])
        let urls = try split.finish()
        XCTAssertGreaterThan(urls.count, 1)
        var expected = [99] + data
        expected.replaceSubrange(699_999..<700_002, with: [10, 11, 12])
        let actual = try urls.flatMap { Array(try Data(contentsOf: $0)) }
        XCTAssertEqual(actual, expected)
        XCTAssertEqual(split.totalWritten, Int64(expected.count))
    }

    func testVolumeWriterRejectsWritesAfterClose() throws {
        let dir = TestData.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let finished = try VolumeWriter(url: dir.appendingPathComponent("finished"))
        try finished.finish()
        XCTAssertThrowsError(try finished.write([1]))
        let aborted = try VolumeWriter(url: dir.appendingPathComponent("aborted"))
        aborted.abort()
        XCTAssertThrowsError(try aborted.write([1]))
    }
}

private final class CountingSource: RandomAccessSource {
    private let base: MemorySource
    var bytesRead = 0
    init(_ bytes: [UInt8]) { base = MemorySource(bytes) }
    var size: Int64 { base.size }
    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        let count = try base.read(at: offset, into: buffer)
        bytesRead += count
        return count
    }
}
